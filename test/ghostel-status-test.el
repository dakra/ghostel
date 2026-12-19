;;; ghostel-status-test.el --- Tests for ghostel: program status -*- lexical-binding: t; -*-

;;; Commentary:

;; OSC 7501 program status records, the OSC 9;4 mapping onto them, the
;; mode-line and notification members, and the title precedence.

;;; Code:

(require 'ghostel-test-helpers)

(defmacro ghostel-status-test--with-log (log &rest body)
  "Run BODY in a temp buffer with the status hook pushing (ID OLD NEW) onto LOG."
  (declare (indent 1))
  `(let* ((,log nil)
          (ghostel-program-status-functions
           (list (lambda (id old new) (push (list id old new) ,log)))))
     (with-temp-buffer ,@body)))

(defun ghostel-status-test--report (state &optional id kind progress app title msg)
  "Apply a report with STATE, ID, KIND, PROGRESS, APP, TITLE and MSG."
  (ghostel--osc-program-status state id kind progress app title msg))

(ert-deftest ghostel-status-test-report-replaces-record ()
  "A report replaces its record completely and the hook sees old and new."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "working" nil nil 40 "cargo")
    (should (equal '(("" :state working :progress 40 :app "cargo"))
                   ghostel-program-status))
    (ghostel-status-test--report "done")
    (should (equal '(("" :state done)) ghostel-program-status))
    (should (equal '(("" (:state working :progress 40 :app "cargo") (:state done))
                     ("" nil (:state working :progress 40 :app "cargo")))
                   log))))

(ert-deftest ghostel-status-test-unknown-state-ignored ()
  "A state the module does not know leaves the store alone."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "bogus")
    (should-not ghostel-program-status)
    (should-not log)))

(ert-deftest ghostel-status-test-clear-removes-subtree ()
  "`clear' removes the record and its children; without an id, every record."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "working")
    (ghostel-status-test--report "working" "deploy")
    (ghostel-status-test--report "blocked" "deploy/eu" "permission")
    (ghostel-status-test--report "working" "deployer")
    (setq log nil)
    (ghostel-status-test--report "clear" "deploy")
    (should (equal '("deployer" "") (mapcar #'car ghostel-program-status)))
    (should (equal '(("deploy" (:state working) nil)
                     ("deploy/eu" (:state blocked :kind permission) nil))
                   log))
    (ghostel-status-test--report "clear")
    (should-not ghostel-program-status)))

(ert-deftest ghostel-status-test-record-cap-evicts-oldest ()
  "Past 256 records the least recently updated one is evicted."
  (ghostel-status-test--with-log log
    (dotimes (i 257)
      (ghostel-status-test--report "idle" (format "r%d" i)))
    (should (= 256 (length ghostel-program-status)))
    (should-not (assoc "r0" ghostel-program-status))
    (should (member '("r0" (:state idle) nil) log))))

(ert-deftest ghostel-status-test-drop-running-keeps-finished ()
  "A new prompt or exit drops every record but done and error."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "working" "a")
    (ghostel-status-test--report "blocked" "b")
    (ghostel-status-test--report "done" "c")
    (ghostel-status-test--report "error" "d")
    (ghostel-status-test--report "idle" "e")
    (ghostel-status--drop-running)
    (should (equal '("d" "c") (mapcar #'car ghostel-program-status)))))

(ert-deftest ghostel-status-test-input-acknowledges-finished ()
  "User input drops done and error records unless the option is nil."
  (ghostel-status-test--with-log log
    (setq-local ghostel-status-auto-acknowledge 'input)
    (ghostel-status-test--report "done" "c")
    (ghostel-status-test--report "working" "a")
    (let ((ghostel-status-auto-acknowledge nil))
      (ghostel--on-user-input)
      (should (= 2 (length ghostel-program-status))))
    (ghostel--on-user-input)
    (should (equal '("a") (mapcar #'car ghostel-program-status)))))

(ert-deftest ghostel-status-test-acknowledge-command-drops-finished ()
  "The command drops done and error records, keeps working and blocked."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "done" "c")
    (ghostel-status-test--report "error" "d")
    (ghostel-status-test--report "blocked" "b")
    (ghostel-status-test--report "working" "a")
    (ghostel-status-acknowledge)
    (should (equal '("a" "b") (mapcar #'car ghostel-program-status)))
    (should (member '("c" (:state done) nil) log))))

(ert-deftest ghostel-status-test-acknowledge-keeps-running-root-idle ()
  "Acknowledging a reporting program leaves its root idle with app and title."
  (dolist (state '("done" "error"))
    (ghostel-status-test--with-log log
      (ghostel-status-test--report state "child" nil nil "sub")
      (ghostel-status-test--report state nil nil nil "claude-code" "T" "Finished")
      (setq log nil)
      (ghostel-status-acknowledge)
      (should (equal '(("" :state idle :app "claude-code" :title "T"))
                     ghostel-program-status))
      (should (equal "claude-code" (ghostel-status-app "")))
      (should (equal `(("child" (:state ,(intern state) :app "sub") nil)
                       ("" (:state ,(intern state) :app "claude-code"
                                   :title "T" :msg "Finished")
                        (:state idle :app "claude-code" :title "T")))
                     log))
      (ghostel-status-acknowledge)
      (should (= 2 (length log)))
      (ghostel-status--drop-running)
      (should-not ghostel-program-status))))

(ert-deftest ghostel-status-test-acknowledge-drops-exited-root ()
  "Acknowledging a program gone since the last prompt drops its root."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "done" nil nil nil "brew")
    (ghostel-status--drop-running)
    (should (equal "brew" (ghostel-status-app "")))
    (ghostel-status-acknowledge)
    (should-not ghostel-program-status)
    ;; OSC 9;4 does not tell whether the program still runs.
    (ghostel--osc-progress "error" nil)
    (ghostel-status-acknowledge)
    (should-not ghostel-program-status)))

(ert-deftest ghostel-status-test-seen-acknowledges-when-looked-at ()
  "With `seen', finished records go once the buffer is looked at."
  (let ((focused nil)
        (ghostel-status-auto-acknowledge 'seen))
    (cl-letf (((symbol-function 'ghostel-buffer-focused-p)
               (lambda (_buf) focused)))
      (ghostel-status-test--with-log log
        (ghostel-status-test--report "done" "c")
        (ghostel-status--acknowledge-seen)
        (should (equal '("c") (mapcar #'car ghostel-program-status)))
        (setq focused t)
        (ghostel-status--acknowledge-seen)
        (should-not ghostel-program-status)
        ;; Arriving while looked at is seen at once.
        (ghostel-status-test--report "error" "d")
        (ghostel-status-test--report "working" "a")
        (should (equal '("a") (mapcar #'car ghostel-program-status)))
        (should (member '("d" (:state error) nil) log))))))

(ert-deftest ghostel-status-test-kill-buffer-clears-records ()
  "A terminal being killed drops every record through the hook."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "blocked" "b")
    (ghostel-status-test--report "done")
    (setq log nil)
    (ghostel-status--kill-buffer)
    (should-not ghostel-program-status)
    (should (equal '(("b" (:state blocked) nil) ("" (:state done) nil))
                   (sort log (lambda (a b) (string> (car a) (car b))))))))

(ert-deftest ghostel-status-test-focused-p-counts-unknown-focus ()
  "A buffer in the selected window is looked at unless the frame lost focus."
  (let ((state 'unknown))
    (cl-letf (((symbol-function 'frame-focus-state) (lambda (&optional _) state)))
      (with-temp-buffer
        (let ((buf (current-buffer)))
          (set-window-buffer (selected-window) buf)
          (should (ghostel-buffer-focused-p buf))
          (setq state t)
          (should (ghostel-buffer-focused-p buf))
          (setq state nil)
          (should-not (ghostel-buffer-focused-p buf))
          (setq state t)
          (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
          (should-not (ghostel-buffer-focused-p buf)))))))

;;; Across terminals

(defmacro ghostel-status-test--with-terminals (names &rest body)
  "Run BODY with fake ghostel buffers bound to NAMES, killing them after."
  (declare (indent 1))
  `(let ,(mapcar (lambda (name)
                   `(,name (with-current-buffer
                               (generate-new-buffer ,(format "*%s*" name))
                             (setq major-mode 'ghostel-mode)
                             (current-buffer))))
                 names)
     (unwind-protect (progn ,@body)
       ,@(mapcar (lambda (name) `(kill-buffer ,name)) names))))

(ert-deftest ghostel-status-test-buffer-state-most-urgent ()
  "A terminal's state is its most urgent record state among the notify states."
  (ghostel-status-test--with-log log
    (should-not (ghostel-status-buffer-state (current-buffer)))
    (ghostel-status-test--report "working")
    (should-not (ghostel-status-buffer-state (current-buffer)))
    (ghostel-status-test--report "done")
    (should (eq 'done (ghostel-status-buffer-state (current-buffer))))
    (ghostel-status-test--report "blocked" "child" "permission")
    (should (eq 'blocked (ghostel-status-buffer-state (current-buffer))))
    (let ((ghostel-status-notify-states '(done)))
      (should (eq 'done (ghostel-status-buffer-state (current-buffer)))))))

(ert-deftest ghostel-status-test-buffers-most-urgent-first ()
  "`ghostel-status-buffers' orders by urgency, then by name, skipping the rest."
  (ghostel-status-test--with-terminals (a b c d e)
    (let ((ghostel-program-status-functions nil))
      (with-current-buffer a (ghostel-status-test--report "done"))
      (with-current-buffer b (ghostel-status-test--report "error"))
      (with-current-buffer c (ghostel-status-test--report "blocked"))
      (with-current-buffer d (ghostel-status-test--report "working"))
      (with-current-buffer e (ghostel-status-test--report "done" "x"))
      (should (equal (list c b a e) (ghostel-status-buffers))))))

(ert-deftest ghostel-status-test-next-walks-attention-terminals ()
  "`ghostel-status-next' cycles the attention terminals, most urgent first."
  (ghostel-status-test--with-terminals (a b c)
    (let ((ghostel-program-status-functions nil)
          popped)
      (should-error (ghostel-status-next) :type 'user-error)
      (with-current-buffer a (ghostel-status-test--report "done"))
      (with-current-buffer c (ghostel-status-test--report "blocked"))
      (cl-letf (((symbol-function 'pop-to-buffer)
                 (lambda (buf &rest _) (setq popped buf))))
        (with-current-buffer b (ghostel-status-next))
        (should (eq popped c))
        (with-current-buffer c (ghostel-status-next))
        (should (eq popped a))
        (with-current-buffer a (ghostel-status-next))
        (should (eq popped c))))))

(ert-deftest ghostel-status-test-indicator-counts-terminals ()
  "The indicator shows one label per distinct label with the terminal count."
  (ghostel-status-test--with-terminals (a b c)
    (unwind-protect
        (let ((ghostel-program-status-functions nil)
              (ghostel-status-mode-line-labels 'words))
          (ghostel-status-indicator-mode 1)
          (should (memq 'ghostel-status--indicator global-mode-string))
          (should-not ghostel-status--indicator)
          (with-current-buffer a
            (ghostel-status-test--report "blocked" nil "permission" nil nil nil "Apply?"))
          (with-current-buffer b (ghostel-status-test--report "blocked" "x" "question"))
          (with-current-buffer c (ghostel-status-test--report "done"))
          (should (equal " [blocked: permission] [blocked: question] [done]"
                         ghostel-status--indicator))
          (should (equal (format "%s: Apply?" (buffer-name a))
                         (get-text-property 0 'help-echo ghostel-status--indicator)))
          (should (eq ghostel-status--indicator-map
                      (get-text-property 0 'local-map ghostel-status--indicator)))
          (with-current-buffer c (ghostel-status--kill-buffer))
          (with-current-buffer b (ghostel-status-test--report "blocked" "x" "permission"))
          (should (equal " [blocked: permission ×2]" ghostel-status--indicator))
          (should (equal (format "%s: Apply?\n%s: blocked" (buffer-name a) (buffer-name b))
                         (get-text-property 0 'help-echo ghostel-status--indicator))))
      (ghostel-status-indicator-mode -1)
      (should-not (memq 'ghostel-status--indicator global-mode-string)))))

(ert-deftest ghostel-status-test-indicator-states-own-list ()
  "The indicator counts `ghostel-status-indicator-states', not the attention states."
  (ghostel-status-test--with-terminals (a b)
    (unwind-protect
        (let ((ghostel-program-status-functions nil)
              (ghostel-status-mode-line-labels 'words))
          (ghostel-status-indicator-mode 1)
          (with-current-buffer a (ghostel-status-test--report "working"))
          (with-current-buffer b
            (ghostel-status-test--report "working" nil nil 42)
            ;; The root stands for the terminal over a newer child.
            (ghostel-status-test--report "working" "child"))
          (should (equal " [working] [42%]" ghostel-status--indicator))
          (should-not (ghostel-status-buffers))
          (should (eq 'working (ghostel-status-buffer-state a '(working))))
          (should (equal (list a b) (ghostel-status-buffers '(working))))
          (with-current-buffer a (ghostel-status--drop-running))
          (should (equal " [42%]" ghostel-status--indicator))
          (dolist (states '((done) nil))
            (let ((ghostel-status-indicator-states states))
              (ghostel-status--update-indicator)
              (should-not ghostel-status--indicator))))
      (ghostel-status-indicator-mode -1))))

(ert-deftest ghostel-status-test-annotation-shows-status ()
  "Picker annotations carry the mode-line status before the title."
  (ghostel-status-test--with-terminals (a)
    (let ((ghostel-program-status-functions nil)
          (ghostel-status-mode-line-labels 'words))
      (should-not (ghostel-annotate-buffer a))
      (with-current-buffer a (setq ghostel-title "make"))
      (should (equal "  make" (ghostel-annotate-buffer (buffer-name a))))
      (with-current-buffer a (ghostel-status-test--report "done"))
      (should (equal " [done]  make" (ghostel-annotate-buffer a)))
      (with-current-buffer a (setq ghostel-title nil))
      (should (equal " [done]" (ghostel-annotate-buffer a)))
      (with-current-buffer a (ghostel-status-test--report "working" nil nil 42))
      (should (equal " [42%]" (ghostel-annotate-buffer a))))))

(ert-deftest ghostel-status-test-osc9-progress-maps-to-root ()
  "OSC 9;4 states become root record states."
  (ghostel-status-test--with-log log
    (pcase-dolist (`(,state ,progress ,record)
                   '(("set" 50 (:state working :progress 50))
                     ("set" nil (:state working :progress 0))
                     ("indeterminate" nil (:state working))
                     ("pause" 10 (:state blocked :progress 10))
                     ("error" 99 (:state error))))
      (ghostel--osc-progress state progress)
      (should (equal record (cdr (assoc "" ghostel-program-status)))))
    (ghostel--osc-progress "remove" nil)
    (should-not ghostel-program-status)
    (ghostel--osc-progress "bogus" 1)
    (should-not ghostel-program-status)))

(ert-deftest ghostel-status-test-osc9-progress-ignored-after-osc7501 ()
  "Once a program used OSC 7501, OSC 9;4 is ignored until a full reset."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "working")
    (ghostel--osc-progress "set" 50)
    (should (equal '(:state working) (cdr (assoc "" ghostel-program-status))))
    (ghostel--osc-program-status "clear" nil nil nil nil nil nil)
    (ghostel--program-status-reset)
    (should-not ghostel-program-status)
    (ghostel--osc-progress "set" 50)
    (should (equal '(:state working :progress 50)
                   (cdr (assoc "" ghostel-program-status))))))

(ert-deftest ghostel-status-test-osc7501-child-ends-progress ()
  "The first OSC 7501 child report drops running OSC 9;4 progress, not an error."
  (pcase-dolist (`(,state ,kept) '(("set" nil)
                                   ("pause" nil)
                                   ("error" (("" :state error)))))
    (ghostel-status-test--with-log log
      (ghostel--osc-progress state 40)
      (ghostel-status-test--report "working" "build")
      (should (equal `(("build" :state working) ,@kept)
                     ghostel-program-status)))))

(ert-deftest ghostel-status-test-osc7501-root-replaces-progress ()
  "An OSC 7501 root report replaces OSC 9;4 progress in one change."
  (ghostel-status-test--with-log log
    (ghostel--osc-progress "pause" nil)
    (ghostel-status-test--report "blocked" nil "auth")
    (should (equal '(("" (:state blocked) (:state blocked :kind auth))
                     ("" nil (:state blocked)))
                   log))))

(ert-deftest ghostel-status-test-osc9-remove-keeps-earlier-records ()
  "OSC 9;4 remove drops only progress, not what an earlier program left."
  (dolist (state '("done" "error"))
    (ghostel-status-test--with-log log
      (ghostel-status-test--report "error" "build")
      (ghostel-status-test--report state nil nil nil "claude")
      (ghostel-status--drop-running)
      (let ((left ghostel-program-status))
        (ghostel--osc-progress "remove" nil)
        (should (equal left ghostel-program-status)))
      (ghostel--osc-progress "set" 40)
      (ghostel--osc-progress "remove" nil)
      (should (equal '(("build" :state error)) ghostel-program-status)))))

(ert-deftest ghostel-status-test-reporting-p ()
  "Non-nil from an OSC 7501 report until a prompt or a root `clear'."
  (ghostel-status-test--with-log log
    (ghostel--osc-progress "indeterminate" nil)
    (should ghostel-program-status)
    (should-not (ghostel-status-reporting-p))
    (ghostel-status-test--report "done")
    (should (ghostel-status-reporting-p))
    (ghostel-status--drop-running)
    (should (equal '(("" :state done)) ghostel-program-status))
    (should-not (ghostel-status-reporting-p))
    (ghostel-status-test--report "working")
    (should (ghostel-status-reporting-p))
    (ghostel-status-test--report "clear")
    (should-not (ghostel-status-reporting-p))))

(defmacro ghostel-status-test--with-mode-line (&rest body)
  "Run BODY in a temp buffer with only the mode-line member and no spinner."
  (declare (indent 0))
  `(let ((ghostel-program-status-functions '(ghostel-status-mode-line))
         (ghostel-status-mode-line-labels 'words)
         (ghostel-spinner-type nil))
     (with-temp-buffer ,@body)))

(ert-deftest ghostel-status-test-mode-line-labels ()
  "The root record shows as a bracketed label per state, the message as tooltip.
A percent sign is doubled so the mode line prints it."
  (ghostel-status-test--with-mode-line
    (pcase-dolist (`(,state ,kind ,progress ,text)
                   '(("working" nil 42 " [42%%]")
                     ("working" nil nil " [working]")
                     ("blocked" "permission" nil " [blocked: permission]")
                     ("blocked" nil nil " [blocked]")
                     ("done" nil nil " [done]")
                     ("error" nil nil " [error]")))
      (ghostel-status-test--report state nil kind progress)
      (should (equal text ghostel--mode-line-status))
      (should (equal (list text) mode-line-process))
      (should-not (get-text-property 0 'help-echo ghostel--mode-line-status)))
    (ghostel-status-test--report "blocked" nil nil nil nil nil "Need approval")
    (should (equal "Need approval"
                   (get-text-property 0 'help-echo ghostel--mode-line-status)))
    (ghostel-status-test--report "idle")
    (should (null mode-line-process))))

(ert-deftest ghostel-status-test-mode-line-user-labels ()
  "A user alist gives `format-spec' labels per kind, progress and state.
A kind on another state is ignored, a literal percent survives the
mode line and the picker."
  (ghostel-status-test--with-mode-line
    (setq ghostel-status-mode-line-labels
          '((blocked . "%%B%k%x") (permission . "%%P%n")
            (progress . "%%%p") (done . "%%D%c")))
    (ghostel-status-test--report "blocked" nil "permission")
    (should (equal " %%P1" ghostel--mode-line-status))
    (should (eq 'warning (get-text-property 2 'face ghostel--mode-line-status)))
    (should (equal " %P1" (ghostel-annotate-buffer (buffer-name))))
    (ghostel-status-test--report "blocked" nil "auth")
    (should (equal " %%Bauth" ghostel--mode-line-status))
    (ghostel-status-test--report "blocked" "x" "auth")
    (should (equal " %%Bauth ×2" ghostel--mode-line-status))
    (ghostel-status-test--report "done" nil "permission")
    (ghostel-status-test--report "clear" "x")
    (should (equal " %%D" ghostel--mode-line-status))
    (ghostel-status-test--report "working" nil nil 42)
    (should (equal " %%42" ghostel--mode-line-status))))

(ert-deftest ghostel-status-test-mode-line-emoji-preset-and-fallback ()
  "The default emoji labels count compactly; words stand in where they cannot show."
  (let ((ghostel-program-status-functions '(ghostel-status-mode-line))
        (ghostel-spinner-type nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'char-displayable-p) (lambda (_) t)))
        (ghostel-status-test--report "working" nil nil 42)
        (ghostel-status-test--report "blocked" "a" "permission")
        (ghostel-status-test--report "done" "b")
        (ghostel-status-test--report "done" "c")
        (should (equal " 🔒 ✅2 42%%" ghostel--mode-line-status)))
      (cl-letf (((symbol-function 'char-displayable-p) (lambda (_) nil)))
        (ghostel-status-test--report "done" "c")
        (should (equal " [blocked: permission] [done ×2] [42%%]"
                       ghostel--mode-line-status))))))

(ert-deftest ghostel-status-test-mode-line-groups-records-by-urgency ()
  "Every record shows, one label per distinct label most urgent first.
Equal labels count together with a tooltip line each."
  (ghostel-status-test--with-mode-line
    (ghostel-status-test--report "working" nil nil 42 "deploy")
    (ghostel-status-test--report "blocked" "eu" "permission" nil nil nil "Approve eu")
    (should (equal " [blocked: permission] [42%%]" ghostel--mode-line-status))
    (should (equal "Approve eu"
                   (get-text-property 0 'help-echo ghostel--mode-line-status)))
    (ghostel-status-test--report "error" "us")
    (ghostel-status-test--report "working" "ap")
    (should (equal " [blocked: permission] [error] [working] [42%%]"
                   ghostel--mode-line-status))
    ;; The error child without text names its inherited app.
    (should (equal "deploy"
                   (get-text-property 23 'help-echo ghostel--mode-line-status)))
    (ghostel-status-test--report "done" "us")
    (ghostel-status-test--report "done" "ap")
    (should (equal " [blocked: permission] [done ×2] [42%%]" ghostel--mode-line-status))
    (should (equal "deploy\ndeploy"
                   (get-text-property 23 'help-echo ghostel--mode-line-status)))
    (ghostel-status-test--report "clear" "eu")
    (ghostel-status-test--report "idle" "us")
    (should (equal " [done] [42%%]" ghostel--mode-line-status))))

(ert-deftest ghostel-status-test-app-inherited-from-ancestors ()
  "A record without an app takes the nearest ancestor's, down to the root."
  (with-temp-buffer
    (let ((ghostel-program-status-functions nil))
      (ghostel-status-test--report "working" nil nil nil "root")
      (ghostel-status-test--report "working" "a/b" nil nil "mid")
      (ghostel-status-test--report "working" "a/b/c/d")
      (ghostel-status-test--report "working" "x")
      (should (equal "mid" (ghostel-status-app "a/b")))
      (should (equal "mid" (ghostel-status-app "a/b/c/d")))
      (should (equal "root" (ghostel-status-app "x")))
      (should (equal "root" (ghostel-status-app "missing/child")))
      (ghostel-status-test--report "clear")
      (should-not (ghostel-status-app "x")))))

(ert-deftest ghostel-status-test-label-mixed-records ()
  "Records of several terminals label most urgent first, equal labels counted.
A record without text inherits its app from an ancestor in RECORDS only."
  (let ((ghostel-status-mode-line-labels 'words)
        (records '(("" :state working :progress 42 :app "deploy")
                   ("eu" :state blocked :kind permission :msg "Approve eu")
                   ("us" :state done)
                   ("eu" :state done)
                   ("x" :state blocked :kind question))))
    (with-temp-buffer
      (setq ghostel-program-status '(("" :state idle :app "local")))
      (let ((label (ghostel-status-label records)))
        (should (equal " [blocked: permission] [blocked: question] [done ×2] [42%]"
                       label))
        (should (eq 'warning (get-text-property 1 'face label)))
        (should (equal "Approve eu" (get-text-property 1 'help-echo label)))
        (should (equal "deploy" (get-text-property 23 'help-echo label)))
        (should (equal "deploy\ndeploy" (get-text-property 44 'help-echo label)))
        (should (eq 'success (get-text-property 44 'face label))))
      (should-not (get-text-property
                   1 'help-echo (ghostel-status-label '(("" :state done :app "claude")
                                                        ("" :state blocked)))))
      (should (equal "claude\ncodex"
                     (get-text-property
                      1 'help-echo
                      (ghostel-status-label '(("" :state done :app "claude")
                                              ("" :state done :app "codex")))))))))

(ert-deftest ghostel-status-test-label-checks-records ()
  "An unknown state counts as idle, an unknown kind as none; idle shows nothing."
  (let ((ghostel-status-mode-line-labels 'words))
    (should (equal " [blocked]"
                   (ghostel-status-label '(("" :state bogus)
                                           ("a" :state blocked :kind bogus)
                                           ("b" :state "done")))))
    (should-not (ghostel-status-label '(("" :state idle) ("a" :state idle))))))

(defmacro ghostel-status-test--with-fonts (&rest body)
  "Run BODY on a graphic display with a text font of 11+3 pixels.
✅ comes from a font of 15+5 pixels at the same size."
  (declare (indent 0))
  `(cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
             ((symbol-function 'face-font)
              (lambda (_face &optional _frame char)
                (if (eq char ?✅) "emoji" "text")))
             ((symbol-function 'font-info)
              (lambda (name &rest _)
                ;; SIZE at 2, HEIGHT at 3, ASCENT at 8, DESCENT at 9.
                (if (equal name "emoji")
                    [nil nil 12 20 nil nil nil nil 15 5]
                  [nil nil 12 14 nil nil nil nil 11 3]))))
     ,@body))

(ert-deftest ghostel-status-test-fit-glyphs-scales-tall-glyph ()
  "A glyph taller than the face's font is scaled so that both sides fit.
Without a graphic display the string comes back as it is."
  (let* ((label " ✅2")
         (fit (ghostel-status-test--with-fonts
                (ghostel-fit-glyphs label 'mode-line))))
    ;; The descent allows 3/5 of 12 pixels, so 7.
    (should (equal `(height (* ,(/ 7 12.0) height))
                   (get-text-property 1 'display fit)))
    (should-not (get-text-property 0 'display fit))
    (should-not (get-text-property 2 'display fit))
    (should-not (get-text-property 1 'display label))
    (cl-letf (((symbol-function 'display-graphic-p) #'ignore))
      (should (eq label (ghostel-fit-glyphs label 'mode-line))))))

(ert-deftest ghostel-status-test-fit-glyphs-keeps-fitting-and-styled ()
  "A glyph that fits stays as it is, and so does one with a `display' property."
  (let ((fit (ghostel-status-test--with-fonts
               (ghostel-fit-glyphs
                (concat "×" (propertize "✅" 'display '(height 1.0)))
                'mode-line))))
    (should-not (get-text-property 0 'display fit))
    (should (equal '(height 1.0) (get-text-property 1 'display fit)))))

(ert-deftest ghostel-status-test-mode-line-fits-label ()
  "A label taller than the mode line's font is scaled in `mode-line-process'."
  (ghostel-status-test--with-mode-line
    (let ((ghostel-status-mode-line-labels '((done . "✅%c"))))
      (ghostel-status-test--with-fonts
        (ghostel-status-test--report "done"))
      (should (equal " ✅" ghostel--mode-line-status))
      (should (get-text-property 1 'display ghostel--mode-line-status)))))

(ert-deftest ghostel-status-test-mode-line-keeps-input-mode-tag ()
  "Status text composes with the input-mode tag in `mode-line-process'."
  (ghostel-status-test--with-mode-line
    (setq ghostel--mode-line-tag ":Line")
    (ghostel--mode-line-refresh)
    (ghostel--osc-progress "set" 42)
    (should (equal '(":Line" (" [42%%]")) mode-line-process))
    (ghostel--osc-progress "remove" nil)
    (should (equal ":Line" mode-line-process))))

(ert-deftest ghostel-status-test-spinner-while-working-without-percentage ()
  "Working without a percentage starts spinner.el once; anything else stops it."
  (let ((starts nil)
        (stops 0))
    (cl-letf (((symbol-function 'require) (lambda (&rest _) t))
              ((symbol-function 'spinner-start)
               (lambda (&rest args) (push args starts)))
              ((symbol-function 'spinner-stop)
               (lambda (&rest _) (cl-incf stops))))
      (let ((ghostel-program-status-functions '(ghostel-status-mode-line))
            (ghostel-status-mode-line-labels 'words)
            (ghostel-status--spinner-available t)
            (ghostel-spinner-type 'progress-bar))
        (with-temp-buffer
          (setq ghostel--mode-line-tag ":Char")
          (ghostel--osc-progress "indeterminate" nil)
          (ghostel--osc-progress "indeterminate" nil)
          (should (equal '((progress-bar)) starts))
          (should ghostel--spinner-active)
          (should (equal '(":Char" ("" spinner--mode-line-construct))
                         mode-line-process))
          (ghostel--osc-progress "set" 75)
          (should (= 1 stops))
          (should-not ghostel--spinner-active)
          (should (equal '(":Char" (" [75%%]")) mode-line-process))
          (ghostel--osc-progress "remove" nil)
          (should (equal ":Char" mode-line-process))
          ;; A second record shows as text beside the root instead.
          (ghostel-status-test--report "working")
          (should (equal '((progress-bar) (progress-bar)) starts))
          (ghostel-status-test--report "working" "c")
          (should (= 2 stops))
          (should (equal '(":Char" (" [working ×2]")) mode-line-process))
          (ghostel-status-test--report "clear" "c")
          (should (= 3 (length starts)))
          (should ghostel--spinner-active)
          (ghostel-status-test--report "clear")
          (should (= 3 stops))
          (should (equal ":Char" mode-line-process)))))))

(ert-deftest ghostel-status-test-spinner-alone-and-before-password ()
  "A lone or leading spinner is a list that starts with a string."
  (with-temp-buffer
    (setq ghostel--spinner-active t)
    (ghostel--mode-line-refresh)
    (should (equal '("" spinner--mode-line-construct) mode-line-process))
    (setq ghostel--password-mode-p t)
    (ghostel--mode-line-refresh)
    (should (equal '(("" spinner--mode-line-construct) " 🔒Password")
                   mode-line-process))))

(ert-deftest ghostel-status-test-notify-on-transition-when-not-looked-at ()
  "Any record entering a notify state while unfocused notifies, once."
  (let ((calls nil)
        (focused nil))
    (cl-letf (((symbol-function 'ghostel--defer)
               (lambda (fn &rest args) (apply fn args)))
              ((symbol-function 'ghostel-buffer-focused-p)
               (lambda (_buf) focused))
              (ghostel-notification-functions
               (list (lambda (title body) (push (cons title body) calls))))
              (ghostel-program-status-functions '(ghostel-status-notify)))
      (with-temp-buffer
        (ghostel-status-test--report "working" nil nil nil "cargo")
        (should-not calls)
        (ghostel-status-test--report "blocked" nil "permission" nil "cargo" nil "Apply plan?")
        (ghostel-status-test--report "blocked" nil "permission" nil "cargo" nil "Apply plan?")
        (should (equal '(("cargo" . "Apply plan?")) calls))
        (ghostel-status-test--report "blocked" nil "question")
        (should (equal '(("cargo" . "Apply plan?")) calls))
        ;; The root's last report had no app, so the child inherits none.
        (ghostel-status-test--report "done" "child")
        (should (equal '(("" . "done") ("cargo" . "Apply plan?")) calls))
        (ghostel-status-test--report "done")
        (should (equal '(("" . "done") ("" . "done") ("cargo" . "Apply plan?"))
                       calls))
        (setq focused t)
        (ghostel-status-test--report "error")
        (should (= 3 (length calls)))
        (setq focused nil)
        (let ((ghostel-status-notify-states '(blocked)))
          (ghostel-status-test--report "done")
          (should (= 3 (length calls)))
          (ghostel-status-test--report "blocked" nil "auth")
          (should (equal '("" . "blocked: auth") (car calls))))))))

(ert-deftest ghostel-status-test-osc7501-silences-notifications ()
  "OSC 9 / OSC 777 stop while the program reports OSC 7501; status still notifies."
  (let* ((calls nil)
         (ghostel-program-status-functions '(ghostel-status-notify))
         (ghostel-notification-functions
          (list (lambda (title body) (push (cons title body) calls)))))
    (cl-letf (((symbol-function 'ghostel--defer)
               (lambda (fn &rest args) (apply fn args)))
              ((symbol-function 'ghostel-buffer-focused-p) #'ignore))
      (with-temp-buffer
        (ghostel--handle-notification "T" "before")
        (should (equal '(("T" . "before")) calls))
        (ghostel-status-test--report "working")
        (ghostel--handle-notification "T" "after")
        (should (= 1 (length calls)))
        (ghostel-status-test--report "blocked")
        (should (equal '("" . "blocked") (car calls)))
        (ghostel-status-test--report "clear" "child")
        (ghostel--handle-notification "T" "child")
        (should (= 2 (length calls)))
        (ghostel-status-test--report "clear")
        (ghostel--handle-notification "T" "clear")
        (should (equal '("T" . "clear") (car calls)))
        (ghostel-status-test--report "working")
        (ghostel-status--drop-running)
        (ghostel--handle-notification "T" "prompt")
        (should (equal '("T" . "prompt") (car calls)))
        (ghostel-status-test--report "working")
        (ghostel--program-status-reset)
        (ghostel--handle-notification "T" "reset")
        (should (equal '("T" . "reset") (car calls)))))))

(ert-deftest ghostel-status-test-root-title-precedes-osc2 ()
  "The root record's title shows as `ghostel-title' and falls back to OSC 2."
  (let ((ghostel-program-status-functions nil))
    (with-temp-buffer
      (ghostel--set-title "shell")
      (should (equal "shell" ghostel-title))
      (ghostel-status-test--report "working" nil nil nil nil "Deploying")
      (should (equal "Deploying" ghostel-title))
      (ghostel--set-title "zsh")
      (should (equal "Deploying" ghostel-title))
      (ghostel-status-test--report "clear")
      (should (equal "zsh" ghostel-title)))))

;;; Setting the records as a whole

(ert-deftest ghostel-status-test-set-replaces-records ()
  "Setting runs the hook for additions, changes and removals, not equal records."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "working" "same" nil 10)
    (ghostel-status-test--report "working" "changed")
    (ghostel-status-test--report "done" "gone")
    (setq log nil)
    (ghostel-set-program-status
     '(("added" :state blocked :kind question)
       ("changed" :state done)
       ("same" :state working :progress 10)))
    (should (equal '(("added" :state blocked :kind question)
                     ("changed" :state done)
                     ("same" :state working :progress 10))
                   ghostel-program-status))
    (should (equal '(("gone" (:state done) nil)
                     ("added" nil (:state blocked :kind question))
                     ("changed" (:state working) (:state done)))
                   (nreverse log)))
    (setq log nil)
    (ghostel-set-program-status ghostel-program-status)
    (should-not log)))

(ert-deftest ghostel-status-test-set-keeps-child-of-removed-parent ()
  "Removing a parent leaves a child the new records keep."
  (ghostel-status-test--with-log log
    (ghostel-status-test--report "working" "deploy")
    (ghostel-status-test--report "blocked" "deploy/eu" "permission")
    (setq log nil)
    (ghostel-set-program-status '(("deploy/eu" :state blocked :kind permission)))
    (should (equal '(("deploy/eu" :state blocked :kind permission))
                   ghostel-program-status))
    (should (equal '(("deploy" (:state working) nil)) log))))

(ert-deftest ghostel-status-test-set-validates-records ()
  "An unknown state counts as idle; unknown kinds and out-of-range progress drop."
  (ghostel-status-test--with-log log
    (ghostel-set-program-status
     '(("a" :state bogus :msg "m")
       ("b" :state clear)
       ("c" :state blocked :kind bogus :progress 101)
       ("d" :state working :progress -1)
       ("e" :state working :progress 100)))
    (should (equal '(("a" :state idle :msg "m")
                     ("b" :state idle)
                     ("c" :state blocked)
                     ("d" :state working)
                     ("e" :state working :progress 100))
                   ghostel-program-status))))

(ert-deftest ghostel-status-test-set-quiet-does-not-notify ()
  "A quiet set notifies nobody; the hooks still see the attention states."
  (let ((calls nil)
        (seen nil))
    (cl-letf (((symbol-function 'ghostel--defer)
               (lambda (fn &rest args) (apply fn args)))
              ((symbol-function 'ghostel-buffer-focused-p) #'ignore)
              (ghostel-notification-functions
               (list (lambda (title body) (push (cons title body) calls)))))
      (ghostel-status-test--with-terminals (a)
        (let ((ghostel-program-status-functions
               (list #'ghostel-status-notify
                     (lambda (&rest _)
                       (push (list ghostel-status-notify-states
                                   (ghostel-status-buffers))
                             seen)))))
          (with-current-buffer a
            (ghostel-set-program-status
             '(("" :state blocked :app "agent") ("x" :state done)) t)
            (should-not calls)
            (should (equal (make-list 2 (list '(blocked done error) (list a)))
                           seen))
            ;; Without QUIET it notifies as a live report does.
            (ghostel-set-program-status
             '(("" :state blocked :app "agent") ("x" :state error)))
            (should (equal '(("agent" . "error")) calls))))))))

(ert-deftest ghostel-status-test-set-silences-osc9 ()
  "Records set count as OSC 7501 use; an empty set accepts OSC 9 again."
  (let ((calls nil)
        (ghostel-program-status-functions nil))
    (cl-letf (((symbol-function 'ghostel--defer)
               (lambda (fn &rest args) (apply fn args)))
              (ghostel-notification-functions
               (list (lambda (title body) (push (cons title body) calls)))))
      (with-temp-buffer
        (ghostel-set-program-status '(("" :state working)))
        (ghostel--handle-notification "T" "set")
        (ghostel--osc-progress "set" 50)
        (should-not calls)
        (should (equal '(("" :state working)) ghostel-program-status))
        (ghostel-set-program-status nil)
        (ghostel--handle-notification "T" "empty")
        (should (equal '(("T" . "empty")) calls))))))

(ert-deftest ghostel-status-test-set-root-title ()
  "The set root record's title shows as `ghostel-title' until it goes."
  (let ((ghostel-program-status-functions nil))
    (with-temp-buffer
      (ghostel--set-title "shell")
      (ghostel-set-program-status '(("" :state working :title "Deploying")))
      (should (equal "Deploying" ghostel-title))
      (ghostel-set-program-status '(("x" :state working)))
      (should (equal "shell" ghostel-title)))))

(ert-deftest ghostel-status-test-set-acknowledges-when-seen ()
  "With `seen', finished records set into the buffer looked at are acknowledged."
  (let ((ghostel-status-auto-acknowledge 'seen))
    (cl-letf (((symbol-function 'ghostel-buffer-focused-p) (lambda (_) t)))
      (ghostel-status-test--with-log log
        (ghostel-set-program-status
         '(("a" :state working) ("b" :state done) ("c" :state error)))
        (should (equal '(("a" :state working)) ghostel-program-status))
        (should (member '("b" (:state done) nil) log))
        (ghostel-set-program-status '(("" :state done :app "claude-code")))
        (should (equal '(("" :state idle :app "claude-code"))
                       ghostel-program-status))))))

(ert-deftest ghostel-status-test-osc7501-report-reaches-store ()
  "An OSC 7501 report from the PTY becomes a record with decoded text."
  :tags '(native)
  (ghostel-test--with-pty-matrix backend
    (ghostel-test--with-raw-echo-buffer (buf proc)
      (let ((ghostel-program-status-functions nil))
        (ghostel--write-vt
         ghostel--term
         (format "\e]7501;state=blocked:kind=permission:app=terraform:progress=40:title=%s:msg=%s\e\\"
                 (base64-encode-string (encode-coding-string "等待批准 ✓" 'utf-8) t)
                 (base64-encode-string "Apply plan?")))
        (ghostel-test--wait-until (lambda () ghostel-program-status) proc 5)
        (should (equal '(("" :state blocked :kind permission :progress 40
                          :app "terraform" :title "等待批准 ✓" :msg "Apply plan?"))
                       ghostel-program-status))
        ;; Text arrives decoded as UTF-8, not as raw bytes.
        (should (multibyte-string-p
                 (plist-get (cdr (assoc "" ghostel-program-status)) :title)))
        (ghostel--write-vt ghostel--term "\e]7501;state=clear\e\\")
        (ghostel-test--wait-until (lambda () (null ghostel-program-status)) proc 5)))))

(ert-deftest ghostel-status-test-full-reset-clears-records ()
  "RIS removes every record and lets OSC 9;4 drive the root record again."
  :tags '(native)
  (ghostel-test--with-pty-matrix backend
    (ghostel-test--with-raw-echo-buffer (buf proc)
      (let ((ghostel-program-status-functions nil))
        (ghostel--write-vt ghostel--term "\e]7501;state=working\e\\")
        (ghostel-test--wait-until (lambda () ghostel-program-status) proc 5)
        (ghostel--write-vt ghostel--term "\ec")
        (ghostel-test--wait-until
         (lambda () (and (null ghostel-program-status)
                         (not ghostel-status--osc7501-seen)))
         proc 5)
        (ghostel--write-vt ghostel--term "\e]9;4;1;50\e\\")
        (ghostel-test--wait-until (lambda () ghostel-program-status) proc 5)
        (should (equal '(:state working :progress 50)
                       (cdr (assoc "" ghostel-program-status))))))))

(ert-deftest ghostel-status-test-prompt-start-drops-running ()
  "An OSC 133 A prompt drops a working record and keeps a done one."
  :tags '(native)
  (ghostel-test--with-pty-matrix backend
    (ghostel-test--with-raw-echo-buffer (buf proc)
      (let ((ghostel-program-status-functions nil))
        (ghostel--write-vt ghostel--term
                           "\e]7501;state=working\e\\\e]7501;state=done:id=x\e\\")
        (ghostel-test--wait-until
         (lambda () (= 2 (length ghostel-program-status))) proc 5)
        (ghostel--write-vt ghostel--term "\e]133;A\e\\")
        (ghostel-test--wait-until
         (lambda () (= 1 (length ghostel-program-status))) proc 5)
        (should (equal '("x") (mapcar #'car ghostel-program-status)))))))

(ert-deftest ghostel-status-test-osc7501-query-reply ()
  "The support query, ST- or BEL-terminated, is answered with the states and kinds."
  :tags '(native)
  (ghostel-test--with-pty-matrix backend
    (ghostel-test--with-exec-buffer
        (buf proc (ghostel-test--python)
             (list "-c" ghostel-test--pty-reply-probe-script
                   (ghostel-test--fixture-directory) "0.15"
                   (ghostel-test--hex-encode-string "\e]7501;?\e\\")
                   (ghostel-test--hex-encode-string "\e]7501;?\a")))
      ;; The reply ends with the query's own terminator.
      (cl-loop for terminator in '("\e\\" "\a")
               for i from 0
               do (should (equal (downcase
                                  (ghostel-test--hex-encode-string
                                   (concat "\e]7501;?:states=idle,working,done,blocked,error"
                                           ":kinds=permission,question,auth" terminator)))
                                 (ghostel-test--wait-for-pty-reply i proc 6)))))))

(provide 'ghostel-status-test)
;;; ghostel-status-test.el ends here
