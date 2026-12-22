;;; ghostel-setup.el --- Shared elate startup for plain-ghostel scenarios -*- lexical-binding: t; -*-

;; Loaded from a scenario's session.eval:
;;   (load ".../test/elate/lib/ghostel-setup.el")
;; Sets up ghostel from THIS checkout (self-locating) without evil.

;;; Code:

(let* ((here (file-name-directory (or load-file-name buffer-file-name)))
       (repo (expand-file-name "../../../" here)))
  (add-to-list 'load-path (expand-file-name "lisp" repo)))

(require 'ghostel)

;; macOS `login(1)' would reset HOME/SHELL from the passwd DB, ignoring the
;; elate sandbox HOME; disable it so the sandbox stays isolated.  VC probing
;; can hang a sandboxed GUI Emacs on "Waiting for git".
(setq ghostel-macos-login-shell nil
      ring-bell-function 'ignore
      vc-handled-backends nil)

(when-let* ((sh (getenv "ELATE_GHOSTEL_SHELL")))
  (setq ghostel-shell sh))

(defun ghostel-elate--vt (string &optional sentinel)
  "Feed STRING to the terminal as raw bytes, bypassing the line editor.
With SENTINEL, echo it afterwards so a `wait text' step can synchronise on it."
  (let ((file (expand-file-name "elate-vt" (or (getenv "ELATE_SCRATCH")
                                               temporary-file-directory)))
        (coding-system-for-write 'utf-8-unix))
    (with-temp-file file (insert string))
    (ghostel-send-string
     (format "cat %s%s\n" (shell-quote-argument file)
             (if sentinel (format "; echo %s" sentinel) "")))))

(defun ghostel-elate--kitty-solid (id cols rows)
  "Transmit a solid image ID whose aspect ratio fits COLS by ROWS exactly."
  (let* ((scale (ghostel--cell-pixel-scale))
         (width (* cols (default-font-width) scale))
         (height (* rows (ghostel--cell-height) scale)))
    (format "\e_Ga=t,i=%d,f=24,s=%d,v=%d,q=2;%s\e\\"
            id width height
            (base64-encode-string (make-string (* width height 3) 127) t))))

(defun ghostel-elate--kitty-cells ()
  "Return (LINE . COL) for every image span in the current buffer.
Lines are 1-based and columns 0-based."
  (let (cells)
    (save-excursion
      (let ((pos (point-min)))
        (while (< pos (point-max))
          (when (and (get-text-property pos 'ghostel-kitty)
                     (get-text-property pos 'display))
            (goto-char pos)
            (push (cons (line-number-at-pos) (current-column)) cells))
          (setq pos (next-single-property-change pos 'display nil (point-max))))))
    (nreverse cells)))

(defun ghostel-elate--kitty-slices ()
  "Return (DLINE COL X W) for each row image, relative to the first.
X is the horizontal slice offset in pixels; W is its width in terminal cells."
  (let ((cw (default-font-width)) base slices)
    (dolist (cell (ghostel-elate--kitty-cells))
      (save-excursion
        (goto-char (point-min))
        (forward-line (1- (car cell)))
        (move-to-column (cdr cell))
        (let ((slice (car (get-text-property (point) 'display))))
          (unless base (setq base (car cell)))
          (push (list (- (car cell) base) (cdr cell) (nth 1 slice)
                      (/ (nth 3 slice) cw))
                slices))))
    (nreverse slices)))

(defun ghostel-elate--kitty-data ()
  "Return the distinct PNG data strings of image spans in cell order."
  (let (data)
    (dolist (cell (ghostel-elate--kitty-cells))
      (save-excursion
        (goto-char (point-min))
        (forward-line (1- (car cell)))
        (move-to-column (cdr cell))
        (push (image-property (cadr (get-text-property (point) 'display)) :data) data)))
    (delete-dups (nreverse data))))

(defun ghostel-elate--line-wrap-columns ()
  "Return the columns where line mode breaks the input, in order."
  (sort (mapcar (lambda (ov)
                  (save-excursion (goto-char (overlay-end ov))
                                  (current-column)))
                (seq-filter (lambda (ov) (overlay-get ov 'ghostel-line-wrap))
                            (overlays-in (point-min) (point-max))))
        #'<))

(defun ghostel-elate--screen-row (pos)
  "Return the window row POS is displayed on in a TTY frame, nil if out of view."
  (nth 1 (pos-visible-in-window-p pos nil t)))

(defun ghostel-elate--input-row ()
  "Return the window row the line-mode input starts on."
  (ghostel-elate--screen-row ghostel--line-input-start))

(defun ghostel-elate--has-line (regexp)
  "Non-nil when a whole buffer line matches REGEXP."
  (save-excursion
    (goto-char (point-min))
    (and (re-search-forward (concat "^" regexp "$") nil t) t)))

(defun ghostel-elate--has-text (regexp)
  "Non-nil when REGEXP matches anywhere in the buffer."
  (save-excursion
    (goto-char (point-min))
    (and (re-search-forward regexp nil t) t)))

(defun ghostel-elate--count-lines (regexp)
  "Return the number of whole buffer lines matching REGEXP."
  (save-excursion
    (goto-char (point-min))
    (let ((n 0))
      (while (re-search-forward (concat "^" regexp "$") nil t)
        (setq n (1+ n)))
      n)))

(defun ghostel-elate--in-order-p (&rest regexps)
  "Non-nil when whole buffer lines match REGEXPS in this order."
  (save-excursion
    (goto-char (point-min))
    (cl-every (lambda (re) (re-search-forward (concat "^" re "$") nil t))
              regexps)))

;; Anchoring probe, for GUI frames only.

(defun ghostel-elate--anchor ()
  "Return (GAP VSCROLL START-LINES) for the current buffer's window as drawn.
GAP is the pixels between the last screen row, blank or not, and the
window's bottom.  START-LINES is the number of lines from the window's
start to the buffer's end."
  (redisplay t)
  (let ((window (get-buffer-window)))
    (list (- (window-body-height window t)
             (cdar (last (window-lines-pixel-dimensions window))))
          (window-vscroll window t)
          (count-lines (window-start window) (point-max)))))

;; Prompt navigation probes: where `ghostel-previous-prompt' /
;; `ghostel-next-prompt' / imenu jumps leave point.

(defun ghostel-elate--here ()
  "Return \"COLUMN|LINE-TEXT\" for point."
  (format "%d|%s" (current-column)
          (buffer-substring-no-properties (line-beginning-position)
                                          (line-end-position))))

(defun ghostel-elate--prompt-landings (forward)
  "Return the landing of each prompt stop, in visiting order.
Walks with `ghostel-previous-prompt' from the buffer end until point stops;
when FORWARD, then walks back with `ghostel-next-prompt' from that first
prompt, so the first prompt itself is not a stop."
  (save-excursion
    (goto-char (point-max))
    (let (stops last)
      (dolist (step (if forward '(prev next) '(prev)))
        (when (eq step 'next) (setq stops nil))
        (while (progn (setq last (point))
                      (if (eq step 'next)
                          (ghostel-next-prompt 1)
                        (ghostel-previous-prompt 1))
                      (/= last (point)))
          (push (ghostel-elate--here) stops)))
      (nreverse stops))))

(defun ghostel-elate--imenu-landing (regexp)
  "Return the landing of the imenu entry whose label matches REGEXP."
  (let ((entry (seq-find (lambda (e) (string-match-p regexp (car e)))
                         (ghostel--imenu-create-index))))
    (save-excursion
      (ghostel--imenu-goto (car entry) (cdr entry))
      (ghostel-elate--here))))

;; Mouse-report probes, for a terminal whose program tracks the mouse and
;; reads without printing, so that the tty's echo shows each SGR report:
;;   printf '\e[?1002h\e[?1006h'; cat
;; `ghostel-elate--push-event' queues the event types that `send_events'
;; has no token for.

(defun ghostel-elate--mouse-reports ()
  "Return the mouse reports echoed in the buffer, in order.
Each is \"BUTTON;COL;ROW\" plus M for a press or motion, m for a release.
The echo has no line breaks of its own, so a report can span a row wrap."
  (let ((text (replace-regexp-in-string
               "\n" "" (buffer-substring-no-properties (point-min) (point-max))))
        (pos 0)
        reports)
    (while (string-match "\\[<\\([0-9]+;[0-9]+;[0-9]+[Mm]\\)" text pos)
      (push (match-string 1 text) reports)
      (setq pos (match-end 0)))
    (nreverse reports)))

(defun ghostel-elate--push-event (type line col)
  "Queue an event of TYPE at LINE and COL of the selected window.
LINE is 1-based and COL 0-based."
  (setq unread-command-events
        (append unread-command-events
                (list (list type
                            (with-current-buffer (window-buffer)
                              (save-excursion
                                (goto-char (point-min))
                                (forward-line (1- line))
                                (move-to-column col)
                                (posn-at-point))))))))

(provide 'ghostel-setup)
;;; ghostel-setup.el ends here
