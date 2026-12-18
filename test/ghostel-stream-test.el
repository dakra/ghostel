;;; ghostel-stream-test.el --- Tests for ghostel: terminal streams -*- lexical-binding: t; -*-

;;; Commentary:

;; A bridged terminal whose output the native module reads from a
;; WebSocket connection, tested against a server in this Emacs.  For TLS
;; a Python process in front of that server speaks it.

;;; Code:

(require 'ghostel-test-helpers)

(defvar ghostel-stream-test--log nil
  "What the server received, newest first, as (EVENT . DATA).")

(defvar ghostel-stream-test--events nil
  "The events of the stream's handler, newest first, as (EVENT . DATA).")

(defconst ghostel-stream-test--marker "\e_m;"
  "The marker of the messages in the test streams.")

(defun ghostel-stream-test--frame (opcode payload &optional more)
  "Return a server frame of OPCODE with PAYLOAD.
MORE non-nil makes it a fragment that others follow."
  (let ((len (length payload)))
    (concat (unibyte-string (logior opcode (if more 0 128)))
            (cond ((< len 126) (unibyte-string len))
                  ((< len 65536)
                   (unibyte-string 126 (ash len -8) (logand len 255)))
                  (t (apply #'unibyte-string 127
                            (mapcar (lambda (shift)
                                      (logand (ash len (- shift)) 255))
                                    '(56 48 40 32 24 16 8 0)))))
            payload)))

(defun ghostel-stream-test--binary (bytes &optional size)
  "Return BYTES as binary frames of SIZE bytes, one frame by default."
  (if (null size)
      (ghostel-stream-test--frame 2 bytes)
    (let ((pos 0) frames)
      (while (< pos (length bytes))
        (push (ghostel-stream-test--frame
               2 (substring bytes pos (min (length bytes) (+ pos size))))
              frames)
        (setq pos (+ pos size)))
      (apply #'concat (nreverse frames)))))

(defun ghostel-stream-test--close (&optional status reason)
  "Return a close frame with STATUS and REASON, empty without STATUS."
  (ghostel-stream-test--frame
   8 (if status
         (concat (unibyte-string (ash status -8) (logand status 255)) reason)
       "")))

(defun ghostel-stream-test--upgrade (conn head)
  "Accept on CONN the upgrade request HEAD."
  (string-match "^Sec-WebSocket-Key: \\([^\r\n]+\\)" head)
  (process-send-string
   conn
   (format (concat "HTTP/1.1 101 Switching Protocols\r\n"
                   "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                   "Sec-WebSocket-Accept: %s\r\n\r\n")
           (base64-encode-string
            (secure-hash 'sha1 (concat (match-string 1 head)
                                       "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                         nil nil t)))))

(defun ghostel-stream-test--answering (&rest wire)
  "Return a plan that accepts the upgrade and answers the HELLO with WIRE.
WIRE is strings to send as they are; a function among them is called
with the connection instead."
  (lambda (conn event data)
    (pcase event
      ('request (ghostel-stream-test--upgrade conn data))
      ('binary (dolist (part wire)
                 (if (functionp part)
                     (funcall part conn)
                   (process-send-string conn part)))))))

(defun ghostel-stream-test--take-frame (buf)
  "Return (EVENT PAYLOAD REST) for the client frame that starts BUF.
Nil while the frame is cut.  EVENT is `unmasked' for a frame without a
mask."
  (when (>= (length buf) 2)
    (let ((len (logand (aref buf 1) 127))
          (pos 2))
      (when (= len 126)
        (setq len (and (>= (length buf) 4)
                       (+ (ash (aref buf 2) 8) (aref buf 3)))
              pos 4))
      (when (and len (>= (length buf) (+ pos 4 len)))
        (let ((mask (substring buf pos (+ pos 4)))
              (payload (substring buf (+ pos 4) (+ pos 4 len))))
          (dotimes (i len)
            (aset payload i (logxor (aref payload i) (aref mask (% i 4)))))
          (list (if (zerop (logand (aref buf 1) 128))
                    'unmasked
                  (pcase (logand (aref buf 0) 15)
                    (1 'text) (2 'binary) (8 'close) (9 'ping) (10 'pong)))
                payload
                (substring buf (+ pos 4 len))))))))

(defun ghostel-stream-test--server-event (conn event data)
  "Log EVENT with DATA and hand both to the plan of CONN."
  (push (cons event data) ghostel-stream-test--log)
  (funcall (process-get conn 'plan) conn event data))

(defun ghostel-stream-test--server-filter (conn bytes)
  "Handle BYTES that the server received on CONN."
  (let ((buf (concat (process-get conn 'buf) bytes))
        frame)
    (unless (process-get conn 'upgraded)
      (when-let* ((end (string-search "\r\n\r\n" buf)))
        (process-put conn 'upgraded t)
        (let ((head (substring buf 0 end)))
          (setq buf (substring buf (+ end 4)))
          (ghostel-stream-test--server-event conn 'request head))))
    (when (process-get conn 'upgraded)
      (while (setq frame (ghostel-stream-test--take-frame buf))
        (setq buf (nth 2 frame))
        (ghostel-stream-test--server-event conn (car frame) (nth 1 frame))))
    (process-put conn 'buf buf)))

(defun ghostel-stream-test--server-sentinel (conn status)
  "Log that the client ended CONN, as STATUS tells."
  (when (string-prefix-p "connection broken" status)
    (ghostel-stream-test--server-event conn 'eof nil)))

(defun ghostel-stream-test--tls-front (port cut)
  "Start a TLS server in front of the TCP server at PORT; return its port.
Its certificate is the fixture's, valid for 127.0.0.1.  CUT non-nil
means that it ends a connection without a close notify."
  (let* ((fixtures (ghostel-test--fixture-directory))
         (output "")
         (front (make-process
                 :name "ghostel-stream-test-tls"
                 :command `(,(ghostel-test--python)
                            ,(expand-file-name "tls_front.py" fixtures)
                            ,(expand-file-name "tls-cert.pem" fixtures)
                            ,(expand-file-name "tls-key.pem" fixtures)
                            ,(number-to-string port)
                            ,@(and cut '("cut")))
                 :connection-type 'pipe
                 :noquery t
                 :filter (lambda (_front text)
                           (setq output (concat output text))))))
    (process-put front 'ghostel-stream-test t)
    (ghostel-test--wait-until (lambda () (string-search "\n" output)) front)
    (string-to-number output)))

(defun ghostel-stream-test--listen (plan &optional kind)
  "Start a WebSocket server that runs PLAN and return its endpoint.
The endpoint is a Unix socket, or a port of this host where Emacs has
no Unix sockets.  With KIND `tcp' it is a port of this host, and with
`tls' or `tls-cut' a TLS port, see `ghostel-stream-test--tls-front'.
PLAN is called with a connection, an event and its data: `request' and
the head of the upgrade request, the frame types `binary', `text',
`ping', `pong' and `close' with their payload, `unmasked' for a frame
without a mask, and `eof' when the client ended the connection."
  (let* ((kind (or kind
                   (and (not (featurep 'make-network-process
                                       '(:family local)))
                        'tcp)))
         (path (and (not kind)
                    (make-temp-name
                     (expand-file-name "ghostel-stream-"
                                       temporary-file-directory))))
         (server (apply #'make-network-process
                        :name "ghostel-stream-test"
                        :server t
                        :coding 'binary
                        :noquery t
                        :filter #'ghostel-stream-test--server-filter
                        :sentinel #'ghostel-stream-test--server-sentinel
                        :plist (list 'plan plan 'ghostel-stream-test t)
                        (if kind
                            '(:host "127.0.0.1" :service t)
                          (list :family 'local :service path))))
         (port (and kind (process-contact server :service))))
    (pcase kind
      ('nil path)
      ('tcp (list 'tcp "127.0.0.1" port))
      (_ (list 'tls "127.0.0.1"
               (ghostel-stream-test--tls-front port (eq kind 'tls-cut)))))))

(defun ghostel-stream-test--call-with-server (plan kind body)
  "Call BODY in a bridged terminal with the endpoint of a server of PLAN.
KIND is as for `ghostel-stream-test--listen'.  A TLS stream trusts the
certificate of the server's fixture."
  (let* ((ghostel-stream-test--log nil)
         (ghostel-stream-test--events nil)
         (ghostel--stream-ca-file
          (expand-file-name "tls-cert.pem" (ghostel-test--fixture-directory)))
         (buffer (ghostel-make-terminal " *ghostel-stream-test*"
                                        :size '(40 . 10)))
         endpoint)
    (unwind-protect
        (progn
          (setq endpoint (ghostel-stream-test--listen plan kind))
          (with-current-buffer buffer
            (funcall body endpoint)))
      (when (buffer-live-p buffer)
        (kill-buffer buffer))
      (dolist (process (process-list))
        (when (process-get process 'ghostel-stream-test)
          (delete-process process)))
      (when (stringp endpoint)
        (delete-file endpoint)))))

(defmacro ghostel-stream-test--with-server (plan &rest body)
  "Run BODY in a bridged terminal while a WebSocket server runs PLAN.
`endpoint' is bound to the server's endpoint.  See
`ghostel-stream-test--listen' for it and for PLAN."
  (declare (indent 1))
  `(ghostel-stream-test--call-with-server
    ,plan nil (lambda (endpoint) (ignore endpoint) ,@body)))

(defun ghostel-stream-test--handler (event data)
  "Record EVENT with DATA, and accept the stream with the test marker."
  (push (cons event data) ghostel-stream-test--events)
  (when (eq event 'open)
    (ghostel-stream-accept ghostel-stream-test--marker)))

(defun ghostel-stream-test--open (endpoint &rest keys)
  "Open a stream to ENDPOINT with the recording handler and KEYS."
  (apply #'ghostel-open-stream endpoint "/data" "test.v1" "HELLO"
         #'ghostel-stream-test--handler keys))

(defun ghostel-stream-test--closed ()
  "Wait for the stream's `closed' event and return its data."
  (cdr (ghostel-test--wait-until
        (lambda () (assq 'closed ghostel-stream-test--events)))))

(defun ghostel-stream-test--logged (event)
  "Wait until the server has received EVENT and return its data."
  (cdr (ghostel-test--wait-until
        (lambda () (assq event ghostel-stream-test--log)))))

(defun ghostel-stream-test--busy-wait (seconds)
  "Let SECONDS pass without Emacs reading from any process."
  (let ((end (+ (float-time) seconds)))
    (while (< (float-time) end))))

(defun ghostel-stream-test--closed-by (endpoint plan &rest keys)
  "Return the `closed' data of a stream to a server of PLAN.
The stream is opened with KEYS.  ENDPOINT is the server's kind, see
`ghostel-stream-test--listen', or where the stream connects instead of
to the server."
  (let ((kind (symbolp endpoint)))
    (ghostel-stream-test--call-with-server
     plan (and kind endpoint)
     (lambda (served)
       (apply #'ghostel-stream-test--open (if kind served endpoint) keys)
       (ghostel-stream-test--closed)))))

;;; Tests

(ert-deftest ghostel-test-stream-snapshot-and-output ()
  "A stream ends with the text of its snapshot restored and its output written."
  :tags '(native)
  (let* ((snapshot (ghostel-test--snapshot-fixture))
         (output "\r\none \e[1mtwo\e[0m\r\nthree")
         (expected (with-current-buffer
                       (ghostel-make-terminal " *ghostel-stream-test-ref*"
                                              :size '(40 . 10))
                     (ghostel-restore-snapshot snapshot)
                     (ghostel-write-output output)
                     (prog1 (ghostel-test--terminal-text)
                       (kill-buffer)))))
    (ghostel-stream-test--with-server
        (ghostel-stream-test--answering
         (ghostel-stream-test--binary "WELCOME")
         (ghostel-stream-test--binary (concat snapshot output) 7)
         (ghostel-stream-test--close 1000))
      (ghostel-stream-test--open endpoint :snapshot t)
      (should (equal '(close 1000 "") (ghostel-stream-test--closed)))
      (should (equal expected (ghostel-test--terminal-text)))
      (should (equal '((closed close 1000 "") (snapshot) (open . "WELCOME"))
                     ghostel-stream-test--events))
      (should (= (+ (length snapshot) (length output))
                 (ghostel-stream-received)))
      (should (string-prefix-p
               (format "GET /data HTTP/1.1\r\nHost: %s\r\n"
                       (if (stringp endpoint)
                           "localhost"
                         (format "127.0.0.1:%d" (nth 2 endpoint))))
               (ghostel-stream-test--logged 'request)))
      (should (string-match-p "\r\nSec-WebSocket-Protocol: test.v1\\(\r\\|\\'\\)"
                              (ghostel-stream-test--logged 'request)))
      (should-not (string-match-p "Origin"
                                  (ghostel-stream-test--logged 'request)))
      (should (equal "HELLO" (ghostel-stream-test--logged 'binary)))
      (should-not (assq 'unmasked ghostel-stream-test--log)))))

(ert-deftest ghostel-test-stream-message-holds-output ()
  "Output after a message is parsed only once its handler has returned."
  :tags '(native)
  (let (seen)
    (ghostel-stream-test--with-server
        (ghostel-stream-test--answering
         (ghostel-stream-test--binary "W")
         (ghostel-stream-test--binary
          (concat "\e]2;first\e\\before" ghostel-stream-test--marker "{\"a\":1}"
                  "\e\\after\e]2;second\e\\")
          5)
         (ghostel-stream-test--close))
      (ghostel-open-stream
       endpoint "/data" "test.v1" "HELLO"
       (lambda (event data)
         (ghostel-stream-test--handler event data)
         (when (eq event 'message)
           ;; A wait runs the filters of all processes again.
           (accept-process-output nil 0.2)
           (setq seen (list data ghostel-title
                            (ghostel-test--terminal-text))))))
      (should (equal '(close nil "") (ghostel-stream-test--closed)))
      (should (equal '("{\"a\":1}" "first" "before") seen))
      (should (equal "beforeafter" (ghostel-test--terminal-text)))
      (should (equal "second" ghostel-title)))))

(ert-deftest ghostel-test-stream-events-in-order-during-wait ()
  "An event that arrives while a handler waits is handled after it."
  :tags '(native)
  (let (order)
    (ghostel-stream-test--with-server
        (ghostel-stream-test--answering
         (ghostel-stream-test--binary "W")
         (ghostel-stream-test--binary
          (concat ghostel-stream-test--marker "one\e\\"))
         (ghostel-stream-test--close))
      (ghostel-open-stream
       endpoint "/data" "test.v1" "HELLO"
       (lambda (event data)
         (ghostel-stream-test--handler event data)
         (when (eq event 'open)
           (accept-process-output nil 0.3))
         (push event order)))
      (ghostel-stream-test--closed)
      (should (equal '(closed message open) order)))))

(ert-deftest ghostel-test-stream-wakes-once-per-redraw ()
  "Output wakes Emacs once until the terminal is redrawn; an event always."
  :tags '(native)
  (let* ((filter (symbol-function 'ghostel--stream-filter))
         (wakes 0)
         conn)
    (cl-letf (((symbol-function 'ghostel--stream-filter)
               (lambda (&rest args)
                 (setq wakes (1+ wakes))
                 (apply filter args))))
      (ghostel-stream-test--with-server
          (ghostel-stream-test--answering
           (ghostel-stream-test--binary "W")
           (lambda (c) (setq conn c)))
        (cl-flet ((send (output)
                    (process-send-string
                     conn (ghostel-stream-test--binary output)))
                  (wait-for-text (text)
                    (ghostel-test--wait-until
                     (lambda () (equal text (ghostel-test--terminal-text))))))
          (ghostel-stream-test--open endpoint)
          (ghostel-test--wait-until
           (lambda () (and conn ghostel-stream-test--events)))
          (setq wakes 0)
          (send "a")
          (ghostel-test--wait-until (lambda () (= 1 wakes)))
          (dolist (text '("ab" "abc" "abcd"))
            (send (substring text -1))
            (wait-for-text text))
          (accept-process-output nil 0.05)
          (should (= 1 wakes))
          (send "\e]2;title\e\\")
          (ghostel-test--wait-until (lambda () (equal "title" ghostel-title)))
          (should (= 2 wakes))
          (ghostel-test--with-rendered-output
            (ghostel--redraw ghostel--term t))
          (send "e")
          (ghostel-test--wait-until (lambda () (= 3 wakes)))
          (wait-for-text "abcde"))))))

(ert-deftest ghostel-test-stream-redraws-shown-buffer ()
  "Output of a stream is drawn into a displayed buffer, redraw after redraw."
  :tags '(native)
  (let (conn)
    (ghostel-stream-test--with-server
        (ghostel-stream-test--answering
         (ghostel-stream-test--binary "W")
         (lambda (c) (setq conn c)))
      (save-window-excursion
        (set-window-buffer (selected-window) (current-buffer))
        (ghostel-stream-test--open endpoint)
        (ghostel-test--wait-until (lambda () conn))
        (dolist (text '("one" "two" "three"))
          (process-send-string conn (ghostel-stream-test--binary text))
          (ghostel-test--wait-until
           (lambda () (string-search text (buffer-string)))))))))

(ert-deftest ghostel-test-stream-event-during-redraw-wait ()
  "An event that arrives while the filter's redraw waits is handled."
  :tags '(native)
  (let ((invalidate (symbol-function 'ghostel--invalidate))
        conn armed)
    (cl-letf (((symbol-function 'ghostel--invalidate)
               (lambda ()
                 (funcall invalidate)
                 ;; A redraw that waits for process output.
                 (when armed
                   (setq armed nil)
                   (process-send-string
                    conn (ghostel-stream-test--binary
                          (concat ghostel-stream-test--marker "msg\e\\")))
                   (accept-process-output nil 0.3)))))
      (ghostel-stream-test--with-server
          (ghostel-stream-test--answering
           (ghostel-stream-test--binary "W")
           (lambda (c) (setq conn c)))
        (ghostel-stream-test--open endpoint)
        (ghostel-test--wait-until
         (lambda () (and conn ghostel-stream-test--events)))
        (setq armed t)
        (process-send-string conn (ghostel-stream-test--binary "a"))
        (ghostel-test--wait-until
         (lambda () (assq 'message ghostel-stream-test--events)))
        (should-not armed)))))

(ert-deftest ghostel-test-stream-handler-kills-buffer ()
  "A handler that kills its buffer leaves the events of other streams alone."
  :tags '(native)
  (let ((other (ghostel-make-terminal " *ghostel-stream-test-other*"
                                      :size '(40 . 10)))
        conns accepted guarded)
    (unwind-protect
        (ghostel-stream-test--with-server
            (lambda (conn event data)
              (pcase event
                ('request (ghostel-stream-test--upgrade conn data))
                ('binary
                 (push (cons data conn) conns)
                 (process-send-string
                  conn (concat (ghostel-stream-test--binary "W")
                               (if (equal data "killed")
                                   (ghostel-stream-test--close)
                                 ""))))))
          (with-current-buffer other
            (ghostel-open-stream
             endpoint "/data" "test.v1" "other"
             (lambda (event _data)
               (pcase event
                 ('open (ghostel-stream-accept ghostel-stream-test--marker)
                        (setq accepted t))
                 ('message
                  (push (and (memq other ghostel--stream-dispatching) t)
                        guarded))))))
          (ghostel-test--wait-until (lambda () accepted))
          (ghostel-open-stream
           endpoint "/data" "test.v1" "killed"
           (lambda (event _data)
             (pcase event
               ('open (ghostel-stream-accept))
               ('closed
                ;; The other stream's event is queued and not yet taken.
                (process-send-string
                 (cdr (assoc "other" conns))
                 (ghostel-stream-test--binary
                  (concat ghostel-stream-test--marker "m\e\\")))
                (ghostel-stream-test--busy-wait 0.2)
                (kill-buffer (current-buffer))
                (set-buffer other)))))
          (ghostel-test--wait-until (lambda () guarded))
          (should (equal '(t) guarded)))
      (kill-buffer other))))

(ert-deftest ghostel-test-stream-quit-in-effect ()
  "A quit in an effect loses neither the event after it nor the stream."
  :tags '(native)
  (cl-letf (((symbol-function 'ghostel--set-title)
             (lambda (&rest _) (signal 'quit nil))))
    (ghostel-stream-test--with-server
        (ghostel-stream-test--answering
         (ghostel-stream-test--binary "W")
         (ghostel-stream-test--binary
          (concat "\e]2;title\e\\" ghostel-stream-test--marker "msg\e\\after"))
         (ghostel-stream-test--close))
      (ghostel-stream-test--open endpoint)
      (should (equal '(close nil "") (ghostel-stream-test--closed)))
      (should (equal "msg" (cdr (assq 'message ghostel-stream-test--events))))
      (should (equal "after" (ghostel-test--terminal-text))))))

(ert-deftest ghostel-test-stream-open-fails-after-attach ()
  "An open that fails with its connection made leaves no connection behind."
  :tags '(native)
  (ghostel-stream-test--with-server
      (ghostel-stream-test--answering (ghostel-stream-test--binary "W"))
    (let ((open (symbol-function 'ghostel--stream-open)))
      (cl-letf (((symbol-function 'ghostel--stream-open)
                 (lambda (&rest args)
                   (apply open args)
                   ;; Batch Emacs dies of SIGPIPE if the server answers a
                   ;; connection that is closed already.
                   (ghostel-stream-test--logged 'binary)
                   (error "After the connection is made"))))
        (should-error (ghostel-stream-test--open endpoint))))
    (should-not ghostel--stream-pipe)
    (ghostel-stream-test--open endpoint)
    (should (equal "W" (cdr (ghostel-test--wait-until
                             (lambda ()
                               (assq 'open ghostel-stream-test--events))))))))

(ert-deftest ghostel-test-stream-snapshot-title ()
  "The handler's `snapshot' event finds the snapshot's title set, also none."
  :tags '(native)
  (dolist (case `((,(ghostel-test--titled-snapshot-fixture "✳ Título")
                   . "✳ Título")
                  (,(ghostel-test--snapshot-fixture) . nil)))
    (let ((seen 'unset))
      (ghostel-stream-test--with-server
          (ghostel-stream-test--answering
           (ghostel-stream-test--binary "W")
           (ghostel-stream-test--binary (car case))
           (ghostel-stream-test--close))
        (ghostel--set-title "before")
        (ghostel-open-stream endpoint "/data" "test.v1" "HELLO"
                             (lambda (event data)
                               (when (eq event 'snapshot)
                                 (setq seen ghostel-title))
                               (ghostel-stream-test--handler event data))
                             :snapshot t)
        (should (equal '(close nil "") (ghostel-stream-test--closed)))
        (should (equal (cdr case) seen))
        (should (equal (cdr case) ghostel-title))))))

(ert-deftest ghostel-test-stream-snapshot-error-goes-on ()
  "A stream goes on when bringing the buffer up to date with its snapshot fails."
  :tags '(native)
  (cl-letf (((symbol-function 'ghostel--after-restore)
             (lambda (_title) (error "Not up to date"))))
    (ghostel-stream-test--with-server
        (ghostel-stream-test--answering
         (ghostel-stream-test--binary "W")
         (ghostel-stream-test--binary
          (concat (ghostel-test--snapshot-fixture) "\e]2;after\e\\"))
         (ghostel-stream-test--close))
      (ghostel-stream-test--open endpoint :snapshot t)
      (should (equal '(close nil "") (ghostel-stream-test--closed)))
      (should (equal "after" ghostel-title)))))

(defun ghostel-stream-test--resumed (kind stream cut)
  "Return how STREAM ends when its connection is cut after CUT bytes.
The stream starts with a snapshot, is served by a server of KIND and
resumed at its count.  The value is that count, the terminal's text and
title, the final count and the events but `open'."
  (let (resumed-at)
    (ghostel-stream-test--call-with-server
     (lambda (conn event data)
       (pcase event
         ('request (ghostel-stream-test--upgrade conn data))
         ('binary
          (process-send-string conn (ghostel-stream-test--binary "W"))
          (if (equal data "HELLO")
              (progn
                (process-send-string
                 conn (ghostel-stream-test--binary (substring stream 0 cut) 11))
                (delete-process conn))
            (process-send-string
             conn
             (concat (ghostel-stream-test--binary
                      (substring stream (string-to-number data)))
                     (ghostel-stream-test--close)))))))
     kind
     (lambda (endpoint)
       (ghostel-stream-test--open endpoint :snapshot t)
       (should (equal '(eof) (ghostel-stream-test--closed)))
       (setq resumed-at (ghostel-stream-received))
       (setq ghostel-stream-test--events
             (assq-delete-all 'closed ghostel-stream-test--events))
       (ghostel-open-stream
        endpoint "/data" "test.v1" (number-to-string resumed-at)
        #'ghostel-stream-test--handler :resume t :snapshot t)
       (should (equal '(close nil "") (ghostel-stream-test--closed)))
       (list resumed-at
             (ghostel-test--terminal-text)
             ghostel-title
             (ghostel-stream-received)
             (seq-remove (lambda (event) (eq (car event) 'open))
                         ghostel-stream-test--events))))))

(defun ghostel-stream-test--resume-stream ()
  "Return a stream with a snapshot, output and messages for a resume test."
  (concat (ghostel-test--snapshot-fixture) "\r\nab\e[1mcd\e[0m"
          ghostel-stream-test--marker "first\e\\"
          "ef\e]2;title\e\\gh"
          ghostel-stream-test--marker "second\e\\ij"))

(ert-deftest ghostel-test-stream-resume-after-cut ()
  "A stream cut anywhere and resumed at its count ends like an uncut one."
  :tags '(native)
  (let* ((snapshot (ghostel-test--snapshot-fixture))
         (stream (ghostel-stream-test--resume-stream))
         (offsets (append (number-sequence 0 (length snapshot) 149)
                          (number-sequence (length snapshot)
                                           (length stream))))
         (uncut (ghostel-stream-test--resumed nil stream (length stream))))
    (should (equal (list (length stream) "title" (length stream)
                         '((closed close nil "") (message . "second")
                           (message . "first") (snapshot)))
                   (cons (car uncut) (cddr uncut))))
    (dolist (cut offsets)
      (should (equal (cons cut (cdr uncut))
                     (ghostel-stream-test--resumed nil stream cut))))))

(ert-deftest ghostel-test-stream-close-keeps-unhandled-message ()
  "A message that a closed connection left unhandled comes with the resume."
  :tags '(native)
  (let ((stream (concat "ab" ghostel-stream-test--marker "one\e\\cd"
                        ghostel-stream-test--marker "two\e\\ef")))
    (ghostel-stream-test--with-server
        (lambda (conn event data)
          (pcase event
            ('request (ghostel-stream-test--upgrade conn data))
            ('binary
             (process-send-string
              conn (concat (ghostel-stream-test--binary "W")
                           (ghostel-stream-test--binary
                            (substring stream (string-to-number data)))
                           (ghostel-stream-test--close))))))
      (ghostel-open-stream
       endpoint "/data" "test.v1" "0"
       (lambda (event _data)
         (when (eq event 'open)
           (ghostel-stream-accept ghostel-stream-test--marker)
           ;; The connection reaches the first message meanwhile.
           (ghostel-stream-test--busy-wait 0.2)
           (ghostel-close-stream))))
      (ghostel-test--wait-until (lambda () (null ghostel--stream-pipe)))
      (should (equal "\x03\xe8" (ghostel-stream-test--logged 'close)))
      (let ((count (ghostel-stream-received)))
        (should (<= count (length stream)))
        (ghostel-open-stream endpoint "/data" "test.v1"
                             (number-to-string count)
                             #'ghostel-stream-test--handler :resume t))
      (ghostel-stream-test--closed)
      (should (equal "abcdef" (ghostel-test--terminal-text)))
      (should (equal '((message . "two") (message . "one"))
                     (seq-filter (lambda (event) (eq (car event) 'message))
                                 ghostel-stream-test--events))))))

(ert-deftest ghostel-test-stream-close-in-handler ()
  "Closing inside a handler ends the stream, which a resume continues."
  :tags '(native)
  (let ((stream (concat "ab" ghostel-stream-test--marker "one\e\\cd")))
    (ghostel-stream-test--with-server
        (lambda (conn event data)
          (pcase event
            ('request (ghostel-stream-test--upgrade conn data))
            ('binary
             (process-send-string
              conn (concat (ghostel-stream-test--binary "W")
                           (ghostel-stream-test--binary
                            (substring stream (string-to-number data)))
                           (ghostel-stream-test--close))))))
      (ghostel-open-stream
       endpoint "/data" "test.v1" "0"
       (lambda (event data)
         (ghostel-stream-test--handler event data)
         (when (eq event 'message)
           (ghostel-close-stream))))
      (ghostel-test--wait-until
       (lambda () (assq 'message ghostel-stream-test--events)))
      (should-not ghostel--stream-pipe)
      (should (equal "\x03\xe8" (ghostel-stream-test--logged 'close)))
      (ghostel-stream-test--logged 'eof)
      ;; The bytes behind the message were read and not taken.
      (should (= (- (length stream) 2) (ghostel-stream-received)))
      (should (equal "ab" (ghostel-test--terminal-text)))
      (should-not (assq 'closed ghostel-stream-test--events))
      (ghostel-open-stream endpoint "/data" "test.v1"
                           (number-to-string (ghostel-stream-received))
                           #'ghostel-stream-test--handler :resume t)
      (should (equal '(close nil "") (ghostel-stream-test--closed)))
      (should (equal "abcd" (ghostel-test--terminal-text)))
      (should (= 1 (seq-count (lambda (event) (eq (car event) 'message))
                              ghostel-stream-test--events))))))

(ert-deftest ghostel-test-stream-first-message-and-control-frames ()
  "The first message is assembled, pings are answered and text is dropped."
  :tags '(native)
  (let (replies)
    (ghostel-stream-test--call-with-server
     (ghostel-stream-test--answering
      (ghostel-stream-test--frame 2 "WEL" t)
      (ghostel-stream-test--frame 9 "ping-1")
      (ghostel-stream-test--frame 0 "CO" t)
      (ghostel-stream-test--frame 0 "ME")
      (ghostel-stream-test--frame 1 "text")
      (ghostel-stream-test--frame 2 "ab" t)
      (ghostel-stream-test--frame 9 "ping-2")
      (ghostel-stream-test--frame 10 "")
      (ghostel-stream-test--frame 0 "c\e[6n")
      (ghostel-stream-test--close 4001 "bye"))
     nil
     (lambda (endpoint)
       (setq ghostel--pty-out-function (lambda (data) (push data replies)))
       (ghostel-stream-test--open endpoint)
       (should (equal '(close 4001 "bye") (ghostel-stream-test--closed)))
       (should (equal '(open . "WELCOME")
                      (car (last ghostel-stream-test--events))))
       (should (equal "abc" (ghostel-test--terminal-text)))
       (should-not replies)
       (ghostel-stream-test--logged 'eof)
       (should (equal '((eof) (close . "\x0f\xa1") (pong . "ping-2")
                        (pong . "ping-1") (binary . "HELLO"))
                      (butlast ghostel-stream-test--log)))))))

(ert-deftest ghostel-test-stream-tcp ()
  "A stream connects to a TCP endpoint and names it as its host."
  :tags '(native)
  (let ((plan (ghostel-stream-test--answering
               (ghostel-stream-test--binary "W")
               (ghostel-stream-test--binary "tcp")
               (ghostel-stream-test--close))))
    (ghostel-stream-test--call-with-server
     plan 'tcp
     (lambda (endpoint)
       (ghostel-stream-test--open endpoint)
       (ghostel-stream-test--closed)
       (should (equal "tcp" (ghostel-test--terminal-text)))
       (should (string-match-p
                (format "\r\nHost: 127.0.0.1:%d\r\n" (nth 2 endpoint))
                (ghostel-stream-test--logged 'request)))))
    (ghostel-stream-test--call-with-server
     plan 'tcp
     (lambda (endpoint)
       (ghostel-stream-test--open endpoint :host "rex.example")
       (ghostel-stream-test--closed)
       (should (string-match-p "\r\nHost: rex.example\r\n"
                               (ghostel-stream-test--logged 'request)))))))

(ert-deftest ghostel-test-stream-closed-connect-unix ()
  "A Unix socket that does not exist closes the stream with the reason."
  :tags '(native posix)
  (should (equal '(connect "FileNotFound")
                 (ghostel-stream-test--closed-by
                  (expand-file-name "ghostel-stream-none"
                                    temporary-file-directory)
                  #'ignore))))

(ert-deftest ghostel-test-stream-closed-connect ()
  "A port that nothing listens on closes the stream with the reason."
  :tags '(native)
  (let* ((server (make-network-process :name "ghostel-stream-test-port"
                                       :server t :host "127.0.0.1"
                                       :service t :noquery t))
         (port (process-contact server :service)))
    (delete-process server)
    (should (equal '(connect "ConnectionRefused")
                   (ghostel-stream-test--closed-by
                    (list 'tcp "127.0.0.1" port) #'ignore)))))

(ert-deftest ghostel-test-stream-closed-handshake ()
  "An answer that is no valid 101 closes the stream with the reason."
  :tags '(native)
  (should (equal '(handshake "NotUpgraded")
                 (ghostel-stream-test--closed-by
                  nil (lambda (conn event _data)
                        (when (eq event 'request)
                          (process-send-string
                           conn "HTTP/1.1 403 Forbidden\r\n\r\n"))))))
  (should (equal '(handshake "WrongAccept")
                 (ghostel-stream-test--closed-by
                  nil (lambda (conn event _data)
                        (when (eq event 'request)
                          (ghostel-stream-test--upgrade
                           conn "Sec-WebSocket-Key: other")))))))

(ert-deftest ghostel-test-stream-closed-timeout ()
  "A server that stays silent closes the stream with a timeout."
  :tags '(native)
  ;; No answer to the upgrade request.
  (should (equal '(timeout)
                 (ghostel-stream-test--closed-by nil #'ignore :timeout 0.2)))
  ;; No first message.
  (should (equal '(timeout)
                 (ghostel-stream-test--closed-by
                  nil (ghostel-stream-test--answering) :timeout 0.2)))
  ;; No answer to a keep-alive ping.
  (ghostel-stream-test--with-server
      (ghostel-stream-test--answering (ghostel-stream-test--binary "W"))
    (ghostel-stream-test--open endpoint :timeout 0.2 :keepalive 0.1)
    (should (equal '(timeout) (ghostel-stream-test--closed)))
    (should (< 0 (length (ghostel-stream-test--logged 'ping))))))

(ert-deftest ghostel-test-stream-keepalive-answered ()
  "A stream whose pings are answered stays open."
  :tags '(native)
  (let ((pings 0))
    (ghostel-stream-test--with-server
        (lambda (conn event data)
          (pcase event
            ('request (ghostel-stream-test--upgrade conn data))
            ('binary (process-send-string
                      conn (ghostel-stream-test--binary "W")))
            ('ping
             (setq pings (1+ pings))
             (process-send-string
              conn (if (< pings 3)
                       (ghostel-stream-test--frame 10 data)
                     (ghostel-stream-test--close))))))
      (ghostel-stream-test--open endpoint :timeout 0.2 :keepalive 0.05)
      (should (equal '(close nil "") (ghostel-stream-test--closed)))
      (should (= 3 pings)))))

(defun ghostel-stream-test--check-probe (kind)
  "Check a probe that is answered and one that is not, on a server of KIND."
  (let ((timeout (* 0.3 ghostel-test--timeout-scale))
        answer)
    (ghostel-stream-test--call-with-server
     (lambda (conn event data)
       (pcase event
         ('request (ghostel-stream-test--upgrade conn data))
         ('binary (process-send-string
                   conn (concat (ghostel-stream-test--binary "W")
                                (ghostel-stream-test--binary "x"))))
         ('ping (when answer
                  (process-send-string
                   conn (ghostel-stream-test--frame 10 data))))))
     kind
     (lambda (endpoint)
       (ghostel-stream-test--open endpoint :timeout timeout)
       (ghostel-test--wait-until
        (lambda () (equal "x" (ghostel-test--terminal-text))))
       (setq answer t)
       (ghostel-stream-probe)
       (ghostel-stream-test--logged 'ping)
       (let ((end (+ (float-time) timeout 0.2)))
         (while (< (float-time) end)
           (accept-process-output nil 0.05)))
       (should-not (assq 'closed ghostel-stream-test--events))
       (setq answer nil
             ghostel-stream-test--log nil)
       (ghostel-stream-probe)
       (should (equal '(timeout) (ghostel-stream-test--closed)))
       (should (assq 'ping ghostel-stream-test--log))))))

(ert-deftest ghostel-test-stream-probe ()
  "A probe pings at once and times out unless something arrives."
  :tags '(native)
  (ghostel-stream-test--check-probe nil))

(ert-deftest ghostel-test-stream-closed-close-and-eof ()
  "The server's close frame and the end of the connection close the stream."
  :tags '(native)
  (should (equal '(close 1001 "going away")
                 (ghostel-stream-test--closed-by
                  nil (ghostel-stream-test--answering
                       (ghostel-stream-test--close 1001 "going away")))))
  (should (equal '(close nil "")
                 (ghostel-stream-test--closed-by
                  nil (ghostel-stream-test--answering
                       (ghostel-stream-test--binary "W")
                       (ghostel-stream-test--close)))))
  (should (equal '(eof)
                 (ghostel-stream-test--closed-by
                  nil (ghostel-stream-test--answering
                       (ghostel-stream-test--binary "W")
                       #'delete-process))))
  (should (equal '(eof)
                 (ghostel-stream-test--closed-by
                  nil (lambda (conn event _data)
                        (when (eq event 'request)
                          (delete-process conn)))))))

(ert-deftest ghostel-test-stream-closed-error ()
  "A connection that is reset closes the stream with the failed read."
  :tags '(native)
  (should (equal '(error "ConnectionReset")
                 (ghostel-stream-test--closed-by
                  'tcp (lambda (conn event data)
                         (when (eq event 'request)
                           (ghostel-stream-test--upgrade conn data)
                           ;; Closing with the HELLO unread resets the
                           ;; connection.
                           (stop-process conn)
                           (run-at-time 0.2 nil #'delete-process conn)))))))

(ert-deftest ghostel-test-stream-closed-invalid ()
  "A server that breaks the protocol or a limit closes the stream as invalid."
  :tags '(native)
  (should (equal '(invalid "MaskedFrame")
                 (ghostel-stream-test--closed-by
                  nil (ghostel-stream-test--answering
                       (unibyte-string #x82 #x81 1 2 3 4 5)))))
  (should (equal '(invalid "FirstMessageTooLong")
                 (ghostel-stream-test--closed-by
                  nil (ghostel-stream-test--answering
                       (ghostel-stream-test--binary
                        (make-string 65537 ?x))))))
  (should (equal '(open . "W")
                 (ghostel-stream-test--call-with-server
                  (ghostel-stream-test--answering
                   (ghostel-stream-test--binary (make-string 65536 ?x))
                   (ghostel-stream-test--close))
                  nil
                  (lambda (endpoint)
                    (ghostel-open-stream
                     endpoint "/data" "test.v1" "HELLO"
                     (lambda (event data)
                       (ghostel-stream-test--handler
                        event (if (equal data (make-string 65536 ?x))
                                  "W"
                                data))))
                    (ghostel-stream-test--closed)
                    (car (last ghostel-stream-test--events))))))
  (should (equal '(invalid "NotASnapshot")
                 (ghostel-stream-test--closed-by
                  nil (ghostel-stream-test--answering
                       (ghostel-stream-test--binary "W")
                       (ghostel-stream-test--binary "no snapshot at all"))
                  :snapshot t))))

(ert-deftest ghostel-test-stream-refused-snapshot ()
  "A snapshot that the terminal refuses closes the stream as invalid."
  :tags '(native)
  (ghostel-stream-test--with-server
      (ghostel-stream-test--answering
       (ghostel-stream-test--binary "W")
       (ghostel-stream-test--binary
        ;; A header and a FINISH record alone.
        (concat "GHOSTSNP\1\0" (unibyte-string 6 0 0 0 0 0 0 0 0 0) "after")))
    (ghostel-stream-test--open endpoint :snapshot t)
    (should (eq 'invalid (car (ghostel-stream-test--closed))))
    (should-not (assq 'snapshot ghostel-stream-test--events))
    (should-not ghostel--stream-pipe)
    (should (equal "\x03\xe8" (ghostel-stream-test--logged 'close)))
    (should (equal "" (ghostel-test--terminal-text)))))

(ert-deftest ghostel-test-stream-close ()
  "Closing a stream sends a close frame and calls the handler no more."
  :tags '(native)
  (ghostel-stream-test--with-server
      (ghostel-stream-test--answering
       (ghostel-stream-test--binary "W")
       (ghostel-stream-test--binary "\e]2;title\e\\text"))
    (ghostel-stream-test--open endpoint)
    (ghostel-test--wait-until
     (lambda () (equal "text" (ghostel-test--terminal-text))))
    (ghostel-close-stream)
    (should (equal "title" ghostel-title))
    (should (equal "\x03\xe8" (ghostel-stream-test--logged 'close)))
    (ghostel-stream-test--logged 'eof)
    (should (equal '((open . "W")) ghostel-stream-test--events))
    (should (= (length "\e]2;title\e\\text") (ghostel-stream-received)))
    (should-not ghostel--stream-pipe)
    (ghostel-close-stream)))

(ert-deftest ghostel-test-stream-replaced-by-open ()
  "Opening a stream closes the terminal's open connection without an event."
  :tags '(native)
  (ghostel-stream-test--with-server
      (lambda (conn event data)
        (pcase event
          ('request (ghostel-stream-test--upgrade conn data))
          ('binary (process-send-string
                    conn (concat (ghostel-stream-test--binary "W")
                                 (ghostel-stream-test--binary data))))))
    (ghostel-stream-test--open endpoint)
    (ghostel-test--wait-until
     (lambda () (equal "HELLO" (ghostel-test--terminal-text))))
    (ghostel-open-stream endpoint "/data" "test.v1" "-again"
                         #'ghostel-stream-test--handler)
    (ghostel-test--wait-until
     (lambda () (equal "HELLO-again" (ghostel-test--terminal-text))))
    (should (equal "\x03\xe8" (ghostel-stream-test--logged 'close)))
    (should (= 6 (ghostel-stream-received)))
    (should (equal '((open . "W") (open . "W")) ghostel-stream-test--events))))

(ert-deftest ghostel-test-stream-killed-buffer ()
  "Killing the buffer ends the connection of its stream."
  :tags '(native)
  (dolist (waiting '(nil t))
    (ghostel-stream-test--with-server
        (ghostel-stream-test--answering
         (ghostel-stream-test--binary "W")
         (ghostel-stream-test--binary "text"))
      (ghostel-open-stream
       endpoint "/data" "test.v1" "HELLO"
       (lambda (event data)
         (push (cons event data) ghostel-stream-test--events)
         (unless waiting (ghostel-stream-accept))))
      (ghostel-test--wait-until (lambda () ghostel-stream-test--events))
      (unless waiting
        (ghostel-test--wait-until
         (lambda () (equal "text" (ghostel-test--terminal-text)))))
      (kill-buffer)
      (should (equal "\x03\xe8" (ghostel-stream-test--logged 'close)))
      (ghostel-stream-test--logged 'eof)
      (should (equal '((open . "W")) ghostel-stream-test--events)))))

(ert-deftest ghostel-test-stream-ended-terminal ()
  "Ending or replacing the terminal closes its stream."
  :tags '(native)
  (dolist (end (list #'ghostel-end-terminal
                     (lambda () (ghostel-make-terminal (current-buffer)))))
    (ghostel-stream-test--with-server
        (ghostel-stream-test--answering (ghostel-stream-test--binary "W"))
      (ghostel-stream-test--open endpoint)
      (ghostel-test--wait-until (lambda () ghostel-stream-test--events))
      (funcall end)
      (should-not ghostel--stream-pipe)
      (should (equal "\x03\xe8" (ghostel-stream-test--logged 'close)))
      (ghostel-stream-test--logged 'eof))))

(defun ghostel-stream-test--check-several (kind)
  "Check that four streams to a server of KIND each feed their terminal."
  (let ((output (lambda (name) (mapconcat (lambda (n) (format "%s-%d" name n))
                                          (number-sequence 1 400) "\r\n")))
        buffers)
    (ghostel-stream-test--call-with-server
     (lambda (conn event data)
       (pcase event
         ('request (ghostel-stream-test--upgrade conn data))
         ('binary (process-send-string
                   conn (concat (ghostel-stream-test--binary "W")
                                (ghostel-stream-test--binary
                                 (funcall output data) 1000)
                                (ghostel-stream-test--close))))))
     kind
     (lambda (endpoint)
       (unwind-protect
           (progn
             (dolist (name '("one" "two" "three" "four"))
               (with-current-buffer
                   (ghostel-make-terminal
                    (format " *ghostel-stream-test-%s*" name) :size '(40 . 10))
                 (push (current-buffer) buffers)
                 (setq-local ghostel-stream-test--name name)
                 (ghostel-open-stream
                  endpoint "/data" "test.v1" name
                  (lambda (event _data)
                    (pcase event
                      ('open (ghostel-stream-accept))
                      ('closed (setq-local ghostel-stream-test--done t)))))))
             (dolist (buffer buffers)
               (with-current-buffer buffer
                 (ghostel-test--wait-until
                  (lambda () (bound-and-true-p ghostel-stream-test--done)))
                 (should (equal (string-replace
                                 "\r" "" (funcall output
                                                  ghostel-stream-test--name))
                                (ghostel-test--terminal-text))))))
         (mapc #'kill-buffer buffers))))))

(ert-deftest ghostel-test-stream-several-at-once ()
  "Streams of several terminals each feed their own."
  :tags '(native)
  (ghostel-stream-test--check-several nil))

(ert-deftest ghostel-test-stream-open-errors ()
  "Opening a stream signals an error for what cannot have one."
  :tags '(native)
  (ghostel-stream-test--with-server #'ignore
    (let ((ghostel--process t))
      (should-error (ghostel-stream-test--open endpoint)))
    (should-error (ghostel-stream-test--open '(udp "localhost" 443)))
    (should-error (ghostel-stream-test--open '(tcp "localhost" "80")))
    (should-error (ghostel-stream-test--open '(tls "localhost")))
    (should-error (ghostel-stream-test--open endpoint :timeout nil))
    (should-error (ghostel-open-stream endpoint "/data" "test.v1" "HELLO" nil))
    (should-not ghostel--stream-pipe)
    (should (= 0 (ghostel-stream-received)))
    (ghostel-stream-probe)
    (ghostel-stream-accept "m")
    (ghostel-close-stream)))

(ert-deftest ghostel-test-stream-tls ()
  "A stream over TLS ends like one without it."
  :tags '(native)
  (let* ((snapshot (ghostel-test--snapshot-fixture))
         ;; Both longer than two TLS records.  The HELLO's frame is one
         ;; output buffer of the TLS client and 16607 bytes: more than a
         ;; buffer encrypts (16601) and no more than it holds (16645).
         (hello (make-string 33200 ?h))
         (output (concat (mapconcat (lambda (n)
                                      (format "\e[H\e[2Jround %d %s" n
                                              (make-string 90 ?x)))
                                    (number-sequence 1 400))
                         ghostel-stream-test--marker "note\e\\"
                         "\e]2;title\e\\ end"))
         (expected (with-current-buffer
                       (ghostel-make-terminal " *ghostel-stream-test-ref*"
                                              :size '(40 . 10))
                     (ghostel-restore-snapshot snapshot)
                     (ghostel-write-output
                      (string-replace (concat ghostel-stream-test--marker
                                              "note\e\\")
                                      "" output))
                     (prog1 (ghostel-test--terminal-text)
                       (kill-buffer)))))
    (ghostel-stream-test--call-with-server
     (ghostel-stream-test--answering
      (ghostel-stream-test--binary "WELCOME")
      (ghostel-stream-test--binary (concat snapshot output) 30000)
      (ghostel-stream-test--close 1000))
     'tls
     (lambda (endpoint)
       (ghostel-open-stream endpoint "/data" "test.v1" hello
                            #'ghostel-stream-test--handler :snapshot t)
       (should (equal '(close 1000 "") (ghostel-stream-test--closed)))
       (should (equal expected (ghostel-test--terminal-text)))
       (should (equal "title" ghostel-title))
       (should (equal '((closed close 1000 "") (message . "note") (snapshot)
                        (open . "WELCOME"))
                      ghostel-stream-test--events))
       (should (= (+ (length snapshot) (length output))
                  (ghostel-stream-received)))
       (should (string-match-p
                (format "\\`GET /data HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n"
                        (nth 2 endpoint))
                (ghostel-stream-test--logged 'request)))
       (should (equal hello (ghostel-stream-test--logged 'binary)))
       ;; The answer to the server's close frame, then the end.
       (should (equal "\x03\xe8" (ghostel-stream-test--logged 'close)))
       (ghostel-stream-test--logged 'eof)))))

(ert-deftest ghostel-test-stream-tls-default-host ()
  "The Host header of a TLS stream leaves the port 443 out."
  :tags '(native)
  (ghostel-stream-test--with-server #'ignore
    (let (seen)
      (cl-letf (((symbol-function 'ghostel--stream-open)
                 (lambda (&rest args)
                   (push (list (nth 5 args) (nth 12 args)) seen)
                   (error "Not opened"))))
        (dolist (endpoint '((tls "rex.example" 443) (tls "rex.example" 8443)
                            (tls "::1" 443) (tcp "rex.example" 443)))
          (should-error (ghostel-stream-test--open endpoint)))
        (let ((ghostel--stream-ca-file nil))
          (should-error
           (ghostel-stream-test--open '(tls "rex.example" 443)))))
      (should (equal `(("rex.example" t)
                       ("rex.example:443" nil)
                       ("[::1]" ,ghostel--stream-ca-file)
                       ("rex.example:8443" ,ghostel--stream-ca-file)
                       ("rex.example" ,ghostel--stream-ca-file))
                     seen)))))

(ert-deftest ghostel-test-stream-tls-resume-after-cut ()
  "A TLS stream cut with or without a close notify resumes like any other."
  :tags '(native)
  (let* ((snapshot (ghostel-test--snapshot-fixture))
         (stream (ghostel-stream-test--resume-stream))
         (uncut (ghostel-stream-test--resumed nil stream (length stream))))
    (dolist (kind '(tls tls-cut))
      (dolist (cut (list 0 (/ (length snapshot) 2) (+ (length snapshot) 9)
                         (- (length stream) 1) (length stream)))
        (should (equal (cons cut (cdr uncut))
                       (ghostel-stream-test--resumed kind stream cut)))))))

(ert-deftest ghostel-test-stream-tls-several-at-once ()
  "TLS streams of several terminals each feed their own."
  :tags '(native)
  (ghostel-stream-test--check-several 'tls))

(ert-deftest ghostel-test-stream-tls-probe ()
  "A probe wakes a TLS stream out of its read and leaves it readable."
  :tags '(native)
  (ghostel-stream-test--check-probe 'tls))

(ert-deftest ghostel-test-stream-tls-closed-connect ()
  "A TLS handshake that fails closes the stream like a failed connection."
  :tags '(native)
  ;; A certificate that the system's roots do not vouch for.
  (ghostel-stream-test--call-with-server
   #'ignore 'tls
   (lambda (endpoint)
     (let ((ghostel--stream-ca-file nil))
       (ghostel-stream-test--open endpoint))
     (should (equal '(connect "TlsCertificateNotVerified")
                    (ghostel-stream-test--closed)))))
  ;; A certificate for another host.
  (ghostel-stream-test--call-with-server
   #'ignore 'tls
   (lambda (endpoint)
     (ghostel-stream-test--open (list 'tls "localhost" (nth 2 endpoint)))
     (should (equal '(connect "CertificateHostMismatch")
                    (ghostel-stream-test--closed)))))
  ;; A server that does not speak TLS.
  (let* ((server (make-network-process
                  :name "ghostel-stream-test-plain" :server t
                  :host "127.0.0.1" :service t :coding 'binary :noquery t
                  :plist '(ghostel-stream-test t)
                  ;; One answer, while the client still reads.
                  :filter (lambda (conn _bytes)
                            (unless (process-get conn 'answered)
                              (process-put conn 'answered t)
                              (process-send-string
                               conn "HTTP/1.1 400 Bad Request\r\n\r\n")))))
         (closed (ghostel-stream-test--closed-by
                  (list 'tls "127.0.0.1" (process-contact server :service))
                  #'ignore)))
    (should (eq 'connect (car closed)))))

(ert-deftest ghostel-test-stream-tls-handshake-ended ()
  "A TLS handshake ends with the stream's timeout, a close and a killed buffer."
  :tags '(native)
  ;; These servers read the handshake's first message and stay silent.
  (ghostel-stream-test--call-with-server
   #'ignore 'tcp
   (lambda (endpoint)
     (ghostel-stream-test--open (cons 'tls (cdr endpoint)) :timeout 0.2)
     (should (equal '(timeout) (ghostel-stream-test--closed)))))
  (dolist (end (list #'ghostel-close-stream #'kill-buffer))
    (ghostel-stream-test--call-with-server
     #'ignore 'tcp
     (lambda (endpoint)
       (ghostel-stream-test--open (cons 'tls (cdr endpoint)))
       (ghostel-test--wait-until
        (lambda ()
          (seq-some (lambda (process)
                      (and (process-get process 'ghostel-stream-test)
                           (process-get process 'buf)))
                    (process-list))))
       (funcall end)
       (ghostel-stream-test--logged 'eof)
       (should-not ghostel-stream-test--events)))))

(provide 'ghostel-stream-test)
;;; ghostel-stream-test.el ends here
