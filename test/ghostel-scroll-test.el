;;; ghostel-scroll-test.el --- Tests for ghostel scrolling behavior -*- lexical-binding: t; -*-

;;; Commentary:

;; User-visible scrolling, viewport following, and scrollback preservation.
;; Renderer-internal position preservation belongs in ghostel-render-test.el.

;;; Code:

(require 'ghostel-test-helpers)

(defmacro ghostel-test-scroll--with-buffer (spec &rest body)
  "Run BODY in a displayed ghostel buffer with a native terminal.
SPEC is (BUFFER TERM ROWS COLS SCROLLBACK)."
  (declare (indent 1))
  (pcase-let ((`(,buffer ,term ,rows ,cols ,scrollback) spec))
    `(let ((,buffer (generate-new-buffer " *ghostel-test-scroll*"))
           (orig-buf (window-buffer (selected-window))))
       (unwind-protect
           (with-current-buffer ,buffer
             (ghostel-mode)
             (set-window-buffer (selected-window) ,buffer)
             (let* ((,term (ghostel--new ,rows ,cols ,scrollback))
                    (ghostel--term ,term)
                    (ghostel--term-rows ,rows)
                    (ghostel--term-cols ,cols)
                    (inhibit-read-only t))
               ,@body))
         (when (buffer-live-p orig-buf)
           (set-window-buffer (selected-window) orig-buf))
         (kill-buffer ,buffer)))))

(defun ghostel-test-scroll--write-lines (term prefix count)
  "Write COUNT numbered lines with PREFIX to TERM."
  (dotimes (i count)
    (ghostel--write-vt term (format "%s-%02d\r\n" prefix i))))

(defun ghostel-test-scroll--at-viewport-p (&optional win)
  "Return non-nil when WIN's start is at the current viewport."
  (= (window-start (or win (selected-window)))
     (ghostel--viewport-start)))

(defun ghostel-test-scroll--bottom-position ()
  "Return the beginning position of the last content row."
  (save-excursion
    (goto-char (point-max))
    (skip-chars-backward "\n")
    (line-beginning-position)))

(defun ghostel-test-scroll--bottom-visible-p (win)
  "Return non-nil when WIN shows the last content row."
  (with-current-buffer (window-buffer win)
    (let ((start (window-start win))
          (bottom (ghostel-test-scroll--bottom-position))
          (lines (floor (with-selected-window win
                          (window-screen-lines)))))
      (and (<= start bottom)
           (< (count-lines start bottom) lines)))))

(defun ghostel-test-scroll--line-position (line)
  "Return the beginning position of zero-based LINE."
  (save-excursion
    (goto-char (point-min))
    (forward-line line)
    (line-beginning-position)))

(defun ghostel-test-scroll--anchor-window (win)
  "Put WIN at the live bottom-row view."
  (set-window-point win (ghostel-test-scroll--bottom-position))
  (ghostel--anchor-window win)
  (should (ghostel-test-scroll--bottom-visible-p win)))

(defun ghostel-test-scroll--scroll-window-to-history (win)
  "Put WIN in scrollback, away from the live bottom row."
  (let ((pos (ghostel-test-scroll--line-position 3)))
    (set-window-start win pos t)
    (set-window-point win pos)
    (should-not (ghostel-test-scroll--bottom-visible-p win))))

(defmacro ghostel-test-scroll--with-anchored-and-history-windows (spec &rest body)
  "Run BODY with one anchored and one history window on the same buffer.
SPEC is (BUFFER TERM ANCHORED-WINDOW HISTORY-WINDOW)."
  (declare (indent 1))
  (pcase-let ((`(,buffer ,term ,anchored-window ,history-window) spec))
    `(let ((orig-config (current-window-configuration)))
       (unwind-protect
           (ghostel-test-scroll--with-buffer (,buffer ,term 10 40 200)
              (delete-other-windows)
              (set-window-buffer (selected-window) ,buffer)
              (let ((,anchored-window (selected-window))
                    (,history-window (split-window-vertically)))
                (set-window-buffer ,history-window ,buffer)
                (ghostel-test-scroll--write-lines ,term "scroll" 80)
                (ghostel--redraw ,term t)
                (ghostel-test-scroll--anchor-window ,anchored-window)
                (ghostel-test-scroll--scroll-window-to-history ,history-window)
                ,@body))
         (set-window-configuration orig-config)))))

(ert-deftest ghostel-test-clear-scrollback-scrolls-to-viewport ()
  "Clearing scrollback leaves the window at the live viewport."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 30)
    (ghostel--redraw term t)
    (set-window-start (selected-window) (point-min) t)
    (ghostel-clear-scrollback)
    (when (timerp ghostel--redraw-timer)
        (cancel-timer ghostel--redraw-timer)
        (setq ghostel--redraw-timer nil))
    (ghostel--redraw term t)
    (should (ghostel-test-scroll--at-viewport-p))))

(ert-deftest ghostel-test-clear-keeps-scrollback-with-mid-screen-prompt ()
  "Clearing the screen keeps output even when the prompt is not on the last row."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "keep" 3)
    (ghostel-clear)
    (should (ghostel-test--terminal-text-line-p "keep-00"))))

(ert-deftest ghostel-test-redraw-with-new-output-preserves-window-anchor-states ()
  "New output keeps anchored windows at bottom and history windows untouched."
  :tags '(native)
  (ghostel-test-scroll--with-anchored-and-history-windows
   (buf term anchored history)
   (let ((history-start-before (window-start history))
         (history-point-before (window-point history)))
     (ghostel--write-vt term "extra\r\n")
     (ghostel--redraw-now buf)
     (should (ghostel-test-scroll--bottom-visible-p anchored))
     (should (= history-start-before (window-start history)))
     (should (= history-point-before (window-point history)))
     (should-not (ghostel-test-scroll--bottom-visible-p history)))))

(ert-deftest ghostel-test-redraw-resets-hscroll-when-terminal-fits ()
  "New output scrolls a following window back to column 0.
A terminal wider than the window keeps its horizontal scroll."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((win (selected-window)))
      (ghostel-test-scroll--write-lines term "scroll" 30)
      (ghostel--redraw term t)
      (ghostel-test-scroll--anchor-window win)
      (set-window-hscroll win 5)
      (ghostel--write-vt term "fits\r\n")
      (ghostel--redraw-now buf)
      (should (= 0 (window-hscroll win)))
      (ghostel--set-size term 10 (+ 10 (window-max-chars-per-line win)))
      (setq ghostel--force-next-redraw t)
      (ghostel--redraw-now buf)
      (set-window-hscroll win 5)
      (ghostel--write-vt term "wider\r\n")
      (ghostel--redraw-now buf)
      (should (= 5 (window-hscroll win))))))

(ert-deftest ghostel-test-resize-preserves-window-anchor-states ()
  "Resize keeps anchored windows at bottom and history windows untouched."
  :tags '(native)
  (ghostel-test-scroll--with-anchored-and-history-windows
   (buf term anchored history)
   (let ((history-start-before (window-start history))
         (history-point-before (window-point history)))
     (ghostel--set-size term 6 40)
     (setq ghostel--term-rows 6)
     (setq ghostel--force-next-redraw t)
     (ghostel--redraw-now buf)
     (should (ghostel-test-scroll--bottom-visible-p anchored))
     (should (= history-start-before (window-start history)))
     (should (= history-point-before (window-point history)))
     (should-not (ghostel-test-scroll--bottom-visible-p history)))))

(ert-deftest ghostel-test-minibuffer-open-and-close-preserves-window-anchor-states ()
  "Minibuffer open/close keeps bottom windows anchored and history untouched."
  :tags '(native)
  (ghostel-test-scroll--with-anchored-and-history-windows (buf term anchored history)
                                                          (let ((history-start-before (window-start history))
          (history-point-before (window-point history))
          timer-fn)
      ;; Opening the minibuffer leaves only the bottom window anchored.
      (should (ghostel-test-scroll--bottom-visible-p anchored))
      (should (= history-start-before (window-start history)))
      (should (= history-point-before (window-point history)))
      (should-not (ghostel-test-scroll--bottom-visible-p history))
      ;; Closing the minibuffer schedules a deferred re-anchor, after
      ;; redisplay/Vertico have had a chance to perturb window-start.
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_secs _repeat function &rest args)
                   (setq timer-fn (lambda () (apply function args)))
                   'ghostel-test-timer)))
        (ghostel--minibuffer-exit))
      (set-window-start anchored (point-min) t)
      (should-not (ghostel-test-scroll--bottom-visible-p anchored))
      (funcall timer-fn)
      (should (ghostel-test-scroll--bottom-visible-p anchored))
      (should (= history-start-before (window-start history)))
      (should (= history-point-before (window-point history)))
      (should-not (ghostel-test-scroll--bottom-visible-p history)))))

(ert-deftest ghostel-test-minibuffer-exit-preserves-copy-mode-point ()
  "Minibuffer exit does not re-anchor frozen copy-mode windows."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 80)
    (ghostel--redraw term t)
    (ghostel-test-scroll--anchor-window (selected-window))
    (setq ghostel--input-mode 'copy)
    (let ((target (save-excursion
                    (goto-char (point-max))
                    (forward-line -3)
                    (line-beginning-position)))
          timer-fn)
      (set-window-point (selected-window) target)
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_secs _repeat function &rest args)
                   (setq timer-fn (lambda () (apply function args)))
                   'ghostel-test-timer)))
        (ghostel--minibuffer-exit))
      (should timer-fn)
      (funcall timer-fn)
      (should (= target (window-point))))))

(ert-deftest ghostel-test-window-buffer-change-anchors-from-other-buffer ()
  "Before Emacs 31 the hook anchors a window while another buffer is current."
  (let ((orig-config (current-window-configuration))
        (ghostel-buf (generate-new-buffer " *ghostel-test-wbc*"))
        (other-buf (generate-new-buffer " *ghostel-test-wbc-other*"))
        anchored)
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer ghostel-buf (ghostel-mode))
          (let ((win (split-window)))
            (set-window-buffer win ghostel-buf)
            (cl-letf (((symbol-function 'ghostel--anchor-window)
                       (lambda (window &rest _) (push window anchored))))
              (with-current-buffer other-buf
                (let ((emacs-major-version 30))
                  (ghostel--window-buffer-change win))
                (should (equal (list win) anchored))
                (setq anchored nil)
                (let ((emacs-major-version 31))
                  (ghostel--window-buffer-change win))
                (should-not anchored)))))
      (set-window-configuration orig-config)
      (kill-buffer ghostel-buf)
      (kill-buffer other-buf))))

(ert-deftest ghostel-test-minibuffer-exit-skips-replaced-window-buffer ()
  "A deferred minibuffer re-anchor only applies to the captured buffer."
  (let ((orig-config (current-window-configuration))
        (ghostel-buf (generate-new-buffer " *ghostel-test-minibuffer*"))
        (doc-buf (generate-new-buffer " *ghostel-test-doc*"))
        timer-fn)
    (unwind-protect
        (progn
          (delete-other-windows)
          (with-current-buffer ghostel-buf
            (ghostel-mode))
          (set-window-buffer (selected-window) ghostel-buf)
          (should (ghostel--window-anchored-p (selected-window)))
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_secs _repeat function &rest args)
                       (setq timer-fn (lambda () (apply function args)))
                       'ghostel-test-timer)))
            (ghostel--minibuffer-exit))
          (should timer-fn)
          (with-current-buffer doc-buf
            (dotimes (i 500)
              (insert (format "line %d\n" i)))
            (goto-char (point-min)))
          (set-window-buffer (selected-window) doc-buf)
          (set-window-start (selected-window) (point-min) t)
          (set-window-point (selected-window) (point-min))
          (funcall timer-fn)
          (should (= (window-start) (point-min)))
          (should (= (window-point) (point-min))))
      (set-window-configuration orig-config)
      (when (buffer-live-p ghostel-buf)
        (kill-buffer ghostel-buf))
      (when (buffer-live-p doc-buf)
        (kill-buffer doc-buf)))))

(defun ghostel-test-scroll--set-gui-anchor-start (win)
  "Park WIN's `window-start' at the GUI-anchored steady state.
The graphical branch of `ghostel--anchor-window' parks `window-start' one
line above the topmost grid row to make room for its partial-top-line
vscroll, so a bottom-anchored GUI window has
`ws-lines-to-end' = floor(window-screen-lines) + 1.  That branch is gated
on `display-graphic-p', which is never true in batch, so set
`window-start' directly to reproduce the same position."
  (let* ((target (1+ (floor (with-selected-window win
                              (window-screen-lines)))))
         (start (save-excursion
                  (goto-char (point-max))
                  (forward-line (- target))
                  (line-beginning-position))))
    (set-window-start win start t)))

(ert-deftest ghostel-test-window-anchored-p-survives-mode-line-toggle ()
  "`ghostel--window-anchored-p' ignores the mode-line's height (issue #373).
A GUI-anchored window's `window-start' sits floor(window-screen-lines)+1
lines above `point-max'.  The predicate must judge it \"following output\"
whether or not a mode-line is present.  Measuring the threshold from the
full `window-pixel-height' (mode-line included) only worked because the
mode-line donated the +1 line of slack; disabling it removed that slack
and stranded the cursor off-screen.

In batch the GUI anchor's `forward-line -1' (display-graphic-p only)
cannot run, so `window-start' is set directly; toggling the mode-line in
batch reproduces the GUI geometry shift (the window body grows by one line
while `window-pixel-height' stays constant)."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((win (selected-window)))
      (ghostel-test-scroll--write-lines term "scroll" 60)
      (ghostel--redraw term t)
      ;; Control: mode-line present — an anchored window reads as following.
      (ghostel-test-scroll--set-gui-anchor-start win)
      (should (ghostel--window-anchored-p win))
      ;; Disable the mode-line and let the geometry settle; the body grows
      ;; by one line.  Re-derive the anchored `window-start' for the larger
      ;; body and assert the predicate still follows.  (Fails on HEAD
      ;; before the fix; passes after.)
      (setq-local mode-line-format nil)
      (redisplay t)
      (ghostel-test-scroll--set-gui-anchor-start win)
      (should (ghostel--window-anchored-p win)))))

(ert-deftest ghostel-test-pixel-anchor-gate-matches-emacs-version ()
  "`ghostel--pixel-anchor-supported-p' gates on the Emacs 29 cons FROM form.
The cons-cell meaning of `window-text-pixel-size's FROM argument, which
`ghostel--pixel-anchor' relies on, arrived in Emacs 29.  The predicate
must therefore be nil on Emacs 28 (where a cons FROM signals
`wrong-type-argument') and non-nil from Emacs 29 on.  This guards against
regressing to a bare `fboundp' check, which is true on Emacs 28 because
`window-text-pixel-size' has existed since Emacs 25 (issue #384)."
  (should (eq (and ghostel--pixel-anchor-supported-p t)
              (>= emacs-major-version 29))))

(ert-deftest ghostel-test-pixel-anchor-row-heights ()
  "`ghostel--pixel-anchor' starts at the row crossing the window's top.
Batch frames have no pixel layout, so row heights are faked: 10 pixels
unless the case lists another.  As in a GUI, the vscroll a window already
has shortens heights measured from a plain position."
  (pcase-dolist
      (`(,rows ,body ,heights ,expected ,two-pass ,setup)
       ;; Row N holds the text "N"; EXPECTED is (ROW VSCROLL HEIGHT).
       '((9 50 nil (5 0 50) nil)
         (9 45 nil (5 5 50) nil)
         (3 50 nil (1 0 30) nil)
         ;; Rows a little taller, much taller and shorter than the default.
         (9 45 (("9" . 14)) (5 9 54) nil)
         (9 45 (("9" . 15)) (6 0 45) t)
         (9 50 (("8" . 25) ("7" . 20)) (7 5 55) t)
         (9 50 (("9" . 5) ("8" . 5)) (4 0 50) t)
         ;; Rows that can span several screen lines, or an unfinished one.
         (9 50 nil (5 0 50) t (setq truncate-lines nil))
         (9 50 nil (5 0 50) t (setq ghostel--input-mode 'line))
         (9 50 (("9" . 5)) (4 5 55) t (delete-char -1))))
    (with-temp-buffer
      (dotimes (i rows) (insert (format "%d\n" (1+ i))))
      (setq truncate-lines t)
      (setq-local ghostel--input-mode 'semi-char)
      (eval setup t)
      (goto-char 3)
      (let* ((used nil)
             (height
              (lambda (from to)
                (save-excursion
                  (goto-char from)
                  (let ((sum 0))
                    (while (< (point) to)
                      (cl-incf sum (alist-get (buffer-substring (point) (line-end-position))
                                              heights 10 nil #'equal))
                      (forward-line))
                    sum)))))
        (cl-letf (((symbol-function 'window-body-height) (lambda (&rest _) body))
                  ((symbol-function 'default-line-height) (lambda () 10))
                  ((symbol-function 'window-vscroll) (lambda (&rest _) 3))
                  ((symbol-function 'window-text-pixel-size)
                   (lambda (_window from to &rest _)
                     (if (integerp from)
                         (cons 0 (- (funcall height from to) 3))
                       (setq used t)
                       (save-excursion
                         (goto-char (car from))
                         (beginning-of-line)
                         (while (and (not (bobp))
                                     (< (funcall height (point) to) (- (cdr from))))
                           (forward-line -1))
                         (list 0 (funcall height (point) to) (point)))))))
          (pcase-let ((`(,start . ,rest)
                       (ghostel--pixel-anchor (selected-window) (point-max))))
            (should (equal expected (cons (line-number-at-pos start) rest)))
            (should (eq two-pass used))
            (should (= (point) 3))))))))

(ert-deftest ghostel-test-pixel-anchor-repainted-rows ()
  "`ghostel--pixel-anchor' sees that a redraw made rows taller.
Row heights are faked: 15 pixels with an \"x\" in the row, else 10."
  (with-temp-buffer
    (dotimes (i 9) (insert (format "%d\n" (1+ i))))
    (setq truncate-lines t)
    (setq-local ghostel--input-mode 'semi-char)
    (let ((window (selected-window))
          (row (lambda (n) (save-excursion (goto-char (point-min))
                                           (line-beginning-position n))))
          (height (lambda (from to)
                    (+ (* 10 (count-lines from to)) (* 5 (how-many "x" from to))))))
      (cl-letf (((symbol-function 'window-body-height) (lambda (&rest _) 50))
                ((symbol-function 'default-line-height) (lambda () 10))
                ((symbol-function 'window-text-pixel-size)
                 (lambda (_window from to &rest _)
                   (if (integerp from)
                       (cons 0 (funcall height from to))
                     (save-excursion
                       (goto-char (car from))
                       (while (< (funcall height (point) to) (- (cdr from)))
                         (forward-line -1))
                       (list 0 (funcall height (point) to) (point)))))))
        (let ((ghostel--uniform-windows (list window))
              (beg (funcall row 7)))
          (should (equal (ghostel--pixel-anchor window (point-max))
                         (list (funcall row 5) 0 50)))
          (delete-region beg (point-max))
          (goto-char beg)
          (insert "x\nx\n\n")
          (setq ghostel--repainted-region (cons beg (point-max)))
          (should (equal (ghostel--pixel-anchor window (point-max))
                         (list (funcall row 6) 0 50))))))))

(ert-deftest ghostel-test-uniform-rows-p ()
  "One taller row in the window is enough for `ghostel--uniform-rows-p' to fail.
The rows are 10 pixels high and the first one is cut off by 4."
  (with-temp-buffer
    (let ((window (selected-window)) last)
      (cl-letf (((symbol-function 'window-end) (lambda (&rest _) (point-max)))
                ((symbol-function 'default-line-height) (lambda () 10))
                ((symbol-function 'window-line-height)
                 (lambda (line _window) (if (eql line 0) '(6 0 -4 0) last))))
        (pcase-dolist (`(,row . ,uniform) '(((7 5 46 3) . t) ((2 5 51 8) . nil) (nil . nil)))
          (setq last row)
          (should (eq (and (ghostel--uniform-rows-p window) t) uniform)))))))

(ert-deftest ghostel-test-partial-redisplay-p ()
  "The window start stays unforced only where redisplay gains from it."
  (let ((orig-config (current-window-configuration))
        (buffer (generate-new-buffer " *ghostel-test-partial*")))
    (unwind-protect
        (cl-letf (((symbol-function 'display-graphic-p) #'always)
                  ((symbol-function 'window-screen-lines) (lambda () 50.0)))
          (delete-other-windows)
          (switch-to-buffer buffer)
          (setq major-mode 'ghostel-mode)
          (dotimes (_ 50) (insert "row\n"))
          (let* ((window (selected-window))
                 (other (split-window))
                 (repaint (lambda (rows)
                            (setq ghostel--repainted-region
                                  (save-excursion
                                    (goto-char (point-min))
                                    (cons (line-beginning-position 2)
                                          (line-beginning-position (+ 2 rows))))))))
            (set-window-buffer other (get-buffer-create "*scratch*"))
            (should (ghostel--partial-redisplay-p window))
            (funcall repaint 10)
            (should (ghostel--partial-redisplay-p window))
            (funcall repaint 11)
            (should-not (ghostel--partial-redisplay-p window))
            (funcall repaint 1)
            (setcar ghostel--repainted-region (window-start window))
            (should-not (ghostel--partial-redisplay-p window))
            (funcall repaint 1)
            (dolist (setting '((word-wrap . t)
                               (line-spacing . 0)
                               (show-trailing-whitespace . t)
                               (display-line-numbers . t)
                               (ghostel--top-pad . 5)))
              (let ((old (symbol-value (car setting))))
                (set (make-local-variable (car setting)) (cdr setting))
                (should-not (ghostel--partial-redisplay-p window))
                (set (car setting) old)))
            (should (ghostel--partial-redisplay-p window))
            (set-window-buffer other buffer)
            (should-not (ghostel--partial-redisplay-p window))
            (set-window-buffer other (get-buffer-create "*scratch*"))
            (with-selected-window other
              (should-not (ghostel--partial-redisplay-p window)))))
      (set-window-configuration orig-config)
      (kill-buffer buffer))))

(ert-deftest ghostel-test-second-window-does-not-disturb-scrollback ()
  "Opening another window on the buffer does not move a scrolled peer."
  :tags '(native)
  (let ((orig-config (current-window-configuration)))
    (unwind-protect
        (ghostel-test-scroll--with-buffer (buf term 10 40 200)
          (ghostel-test-scroll--write-lines term "scroll" 30)
          (ghostel--redraw term t)
          (let ((w1 (selected-window)))
            (set-window-start w1 (point-min) t)
            (set-window-point w1 (point-min))
            (let ((start-before (window-start w1))
                  (w2 (split-window w1)))
              (set-window-buffer w2 buf)
              (run-hook-with-args 'window-buffer-change-functions w2)
              (should (= start-before (window-start w1)))
              (should (ghostel--window-anchored-p w2)))))
      (set-window-configuration orig-config))))

(ert-deftest ghostel-test-user-rescroll-is-preserved ()
  "A later user scroll position is the position preserved by redraw."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 50)
    (ghostel--redraw term t)
    (let ((target-a (save-excursion
                        (goto-char (point-min))
                        (forward-line 5)
                        (line-beginning-position)))
            (target-b (save-excursion
                    (goto-char (point-min))
                    (forward-line 15)
                    (line-beginning-position))))
        (set-window-start (selected-window) target-a t)
        (set-window-point (selected-window) target-a)
        (ghostel--redraw-now buf)
        (set-window-start (selected-window) target-b t)
        (set-window-point (selected-window) target-b)
        (ghostel--redraw-now buf)
        (should (= target-b (window-start)))
        (should (= target-b (window-point))))))

(ert-deftest ghostel-test-redraw-resets-vscroll ()
  "Redraw resets `window-vscroll' when point is in the viewport.
Regression for issue #105: with `pixel-scroll-precision-mode',
a non-zero pixel vscroll left on the window clips the top line
after a redraw (e.g. `clear').  Anchoring `window-start' alone is
not enough; the pixel offset must also be cleared."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-vscroll*"))
        (orig-buf (window-buffer (selected-window)))
        ;; Simulated pixel vscroll state per window.  Batch-mode
        ;; `window-vscroll' always returns 0, so we track the value
        ;; ourselves via a mocked `set-window-vscroll'.
        (vscroll-by-window (make-hash-table :test 'eq)))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (let* ((term (ghostel--new 10 40 200))
                 (ghostel--term term)
                 (ghostel--term-rows 10)
                 (inhibit-read-only t))
            (dotimes (i 30)
              (ghostel--write-vt term (format "scroll-%02d\r\n" i)))
            (ghostel--write-vt term "prompt> ")
            (ghostel--redraw term t)
            (set-window-buffer (selected-window) buf)
            ;; Window was showing the viewport before the redraw — this
            ;; is the auto-follow case where vscroll must be reset.
            (goto-char (point-max))
            (set-window-point (selected-window) (point-max))
            (let ((vp-before (save-excursion
                               (goto-char (point-max))
                               (forward-line -9)
                               (line-beginning-position))))
              (set-window-start (selected-window) vp-before t))
            ;; Seed a non-zero pixel vscroll (simulating what
            ;; `pixel-scroll-precision-mode' leaves behind).
            (puthash (selected-window) 7 vscroll-by-window)
            (cl-letf (((symbol-function 'set-window-vscroll)
                       (lambda (win vscroll &optional pixels-p &rest _)
                         (should (eq pixels-p t))
                         (puthash win vscroll vscroll-by-window))))
              (ghostel--redraw-now buf))
            (should (= 0 (gethash (selected-window) vscroll-by-window)))))
      (when (buffer-live-p orig-buf)
        (set-window-buffer (selected-window) orig-buf))
      (kill-buffer buf))))

(ert-deftest ghostel-test-redraw-resets-vscroll-all-windows ()
  "Redraw resets `window-vscroll' on every window showing the buffer.
`ghostel--redraw-now' iterates `get-buffer-window-list' so both
windows must be anchored."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-vscroll-multi*"))
        (orig-config (current-window-configuration))
        (vscroll-by-window (make-hash-table :test 'eq)))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (let* ((term (ghostel--new 10 40 200))
                 (ghostel--term term)
                 (ghostel--term-rows 10)
                 (inhibit-read-only t))
            (dotimes (i 30)
              (ghostel--write-vt term (format "scroll-%02d\r\n" i)))
            (ghostel--write-vt term "prompt> ")
            (ghostel--redraw term t)
            (goto-char (point-max))
            (delete-other-windows)
            (set-window-buffer (selected-window) buf)
            (let ((w1 (selected-window))
                  (w2 (split-window-vertically))
                  (vp-before (save-excursion
                               (goto-char (point-max))
                               (forward-line -9)
                               (line-beginning-position))))
              (set-window-buffer w2 buf)
              (set-window-point w1 (point-max))
              (set-window-point w2 (point-max))
              ;; Both windows were at the viewport pre-redraw.
              (set-window-start w1 vp-before t)
              (set-window-start w2 vp-before t)
              (puthash w1 7 vscroll-by-window)
              (puthash w2 4 vscroll-by-window)
              (cl-letf (((symbol-function 'set-window-vscroll)
                         (lambda (win vscroll &optional pixels-p &rest _)
                           (should (eq pixels-p t))
                           (puthash win vscroll vscroll-by-window))))
                (ghostel--redraw-now buf))
              (should (= 0 (gethash w1 vscroll-by-window)))
              (should (= 0 (gethash w2 vscroll-by-window))))))
      (set-window-configuration orig-config)
      (kill-buffer buf))))

(ert-deftest ghostel-test-redraw-preserves-vscroll-in-scrollback ()
  "Redraw leaves `window-vscroll' alone when point is in scrollback.
The vscroll reset is gated on the same condition as `set-window-start':
a user reading history should not be pulled around by live redraws."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-vscroll-scrollback*"))
        (orig-buf (window-buffer (selected-window)))
        (vscroll-called nil))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (let* ((term (ghostel--new 10 40 200))
                 (ghostel--term term)
                 (ghostel--term-rows 10)
                 (inhibit-read-only t))
            (dotimes (i 30)
              (ghostel--write-vt term (format "scroll-%02d\r\n" i)))
            (ghostel--redraw term t)
            (set-window-buffer (selected-window) buf)
            ;; Seed the anchor by running a prior redraw so subsequent
            ;; scroll-preservation logic is in steady state.
            (goto-char (point-max))
            (set-window-point (selected-window) (point-max))
            (let ((vp (save-excursion
                        (goto-char (point-max))
                        (forward-line -9)
                        (line-beginning-position))))
              (set-window-start (selected-window) vp t))
            (setq ghostel--force-next-redraw t)
            (ghostel--redraw-now buf)
            ;; Simulate the user scrolling into scrollback: both
            ;; window-start and point move above the viewport (that's
            ;; what real Emacs scrollers — pixel-scroll-precision,
            ;; mouse-wheel, scroll-up-command — produce).
            (goto-char (point-min))
            (set-window-point (selected-window) (point-min))
            (set-window-start (selected-window) (point-min) t)
            (cl-letf (((symbol-function 'set-window-vscroll)
                       (lambda (&rest _) (setq vscroll-called t))))
              (ghostel--redraw-now buf))
            (should-not vscroll-called)))
      (when (buffer-live-p orig-buf)
        (set-window-buffer (selected-window) orig-buf))
      (kill-buffer buf))))

(ert-deftest ghostel-test-redraw-syncs-window-point-to-cursor ()
  "Anchored redraw syncs `window-point' to the terminal cursor.
When an OSC 52;e callback moved selection elsewhere and left the
ghostel window's `window-point' stale, the next redraw (which is
anchored because the window is at the viewport) must update it."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-wp-sync*"))
        (orig-buf (window-buffer (selected-window))))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (let* ((term (ghostel--new 10 40 200))
                 (ghostel--term term)
                 (ghostel--term-rows 10)
                 (inhibit-read-only t))
            (dotimes (i 30)
              (ghostel--write-vt term (format "scroll-%02d\r\n" i)))
            (ghostel--redraw term t)
            (set-window-buffer (selected-window) buf)
            (goto-char (point-max))
            (set-window-point (selected-window) (point-max))
            (let ((vp (save-excursion
                        (goto-char (point-max))
                        (forward-line -9)
                        (line-beginning-position))))
              (set-window-start (selected-window) vp t))
            ;; Simulate OSC 52;e leaving window-point stale.
            (set-window-point (selected-window) (point-min))
            (setq ghostel--force-next-redraw t)
            (ghostel--redraw-now buf)
            ;; Anchored window's window-point follows the cursor
            ;; (buffer-point after native redraw), not the stale value.
            (should (= (window-point (selected-window)) (point)))
            (should (> (window-point (selected-window)) 1))))
      (when (buffer-live-p orig-buf)
        (set-window-buffer (selected-window) orig-buf))
      (kill-buffer buf))))

(ert-deftest ghostel-test-viewport-start-skips-trailing-newline ()
  "`ghostel--viewport-start' must not be off-by-one on a trailing \\n.
Partial redraws can leave the buffer ending with \\n (e.g. after
trimming excess rows).  Emacs then counts an empty phantom line
past `point-max'; a naive `forward-line (- (1- tr))' lands one line
too deep and the anchored window clips the bottom content row.
The fix must return the start of row 1, covering exactly TR content
rows in the viewport — with or without the trailing newline."
  (with-temp-buffer
    (let ((tr 5))
      (dotimes (i tr)
        (insert (format "row-%d" (1+ i)))
        (when (< i (1- tr)) (insert "\n")))
      (let* ((ghostel--term-rows tr)
             (vs-no-nl (ghostel--viewport-start)))
        (should (= 1 vs-no-nl))
        (insert "\n")
        (let ((vs-nl (ghostel--viewport-start)))
          (should (= 1 vs-nl))
          (should (= tr (count-lines vs-nl (save-excursion
                                             (goto-char (point-max))
                                             (skip-chars-backward "\n")
                                             (point))))))))))

(defmacro ghostel-test--with-scroll-on-input-window (scroll-on-input &rest body)
  "Run BODY with SCROLL-ON-INPUT in a buffer scrolled above its live cursor."
  (declare (indent 1))
  `(let ((buf (generate-new-buffer " *ghostel-test-scroll-on-input*"))
         (previous-buffer (window-buffer (selected-window))))
     (unwind-protect
         (progn
           (set-window-buffer (selected-window) buf)
           (with-current-buffer buf
             (ghostel-mode)
             (let* ((rows (max 1 (window-body-height)))
                    (ghostel--term 'fake)
                    (ghostel--term-rows rows)
                    (ghostel--process 'fake-proc)
                    (ghostel-scroll-on-input ,scroll-on-input))
               (let ((inhibit-read-only t))
                 (dotimes (i (+ rows 20))
                   (insert (format "row-%02d\n" i))))
               (setq ghostel--cursor-char-pos (point-max))
               (goto-char (point-min))
               (set-window-start (selected-window) (point-min) t)
               ,@body)))
       (set-window-buffer (selected-window) previous-buffer)
       (kill-buffer buf))))

(ert-deftest ghostel-test-scroll-on-input-self-insert ()
  "Self-insert scrolls the window to the live cursor."
  (let (sent-key)
    (ghostel-test--with-scroll-on-input-window t
        (cl-letf (((symbol-function 'ghostel--send-string)
                  (lambda (str) (setq sent-key str)))
                ((symbol-function 'this-command-keys)
              (lambda () "a")))
        (let ((last-command-event ?a))
        (ghostel--self-insert)))
        (should (equal "a" sent-key))
        (should (> (window-start) (point-min))))))

(ert-deftest ghostel-test-scroll-on-input-send-event ()
  "Send-event scrolls the window to the live cursor."
  (let (sent-event)
    (ghostel-test--with-scroll-on-input-window t
        (cl-letf (((symbol-function 'ghostel--send-encoded)
                  (lambda (_key _mods &optional _utf8)
                (setq sent-event t))))
        (let ((last-command-event (aref (kbd "<return>") 0)))
        (ghostel--send-event)))
        (should sent-event)
        (should (> (window-start) (point-min))))))

(ert-deftest ghostel-test-scroll-on-input-disabled ()
  "Self-insert does not scroll when `ghostel-scroll-on-input' is nil."
  (let (sent-key)
    (ghostel-test--with-scroll-on-input-window nil
        (cl-letf (((symbol-function 'ghostel--send-string)
                  (lambda (str) (setq sent-key str)))
                ((symbol-function 'this-command-keys)
              (lambda () "a")))
        (let ((last-command-event ?a))
        (ghostel--self-insert)))
        (should (equal "a" sent-key))
        (should (= (point-min)
                  (window-start (selected-window)))))))

(ert-deftest ghostel-test-scroll-on-input-paste ()
  "Paste scrolls the window to the live cursor."
  (let ((kill-ring '("hello"))
        (kill-ring-yank-pointer nil)
        (interprogram-paste-function nil)
        sent-text)
    (ghostel-test--with-scroll-on-input-window t
      (cl-letf (((symbol-function 'ghostel--encode-paste)
                 (lambda (_term string)
                   (setq sent-text string))))
        (ghostel-paste))
      (should (equal "hello" sent-text))
      (should (> (window-start) (point-min))))))

(ert-deftest ghostel-test-emacs-mode-yank-scrolls-to-live-cursor ()
  "Yanking in Emacs mode scrolls the window to the live cursor."
  (let ((kill-ring '("hello"))
        (kill-ring-yank-pointer nil)
        (interprogram-paste-function nil)
        (ghostel--readonly-fast-exit nil)
        sent-text)
    (ghostel-test--with-scroll-on-input-window t
        (setq ghostel--input-mode 'emacs)
        (cl-letf (((symbol-function 'ghostel--encode-paste)
                   (lambda (_term string)
                     (setq sent-text string))))
        (ghostel-yank))
        (should (equal "hello" sent-text))
        (should (> (window-start) (point-min))))))

(ert-deftest ghostel-test-anchor-window-keeps-unterminated-last-row-visible ()
  "Anchoring fits the last row when `point-max' has no trailing newline.
Line mode trims the renderer's blank tail, leaving `point-max' at the end
of the prompt row rather than at a line start."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 60)
    (ghostel--redraw term t)
    (goto-char (ghostel-test-scroll--bottom-position))
    (delete-region (line-end-position) (point-max))
    (ghostel--anchor-window nil t)
    (should (= (floor (window-screen-lines))
               (count-lines (window-start) (point-max))))))

(ert-deftest ghostel-test-anchor-window-inhibit-functions-veto ()
  "`ghostel-inhibit-anchor-functions' vetoes anchoring per window.
A non-nil-returning hook (honoring FORCE) leaves both point and the viewport
put in semi-char mode, where the anchor would otherwise snap point to the live
cursor and scroll to the bottom.  FORCE bypasses the veto.  A `keep-point'
return scrolls the viewport and leaves point put."
  (let ((buf (generate-new-buffer " *ghostel-test-anchor-inhibit*"))
        (previous-buffer (window-buffer (selected-window))))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buf)
          (with-current-buffer buf
            (ghostel-mode)
            (setq ghostel--term 'fake)
            ;; Scrollback above the prompt so a bottom-anchor is observable.
            (let ((rows (max 1 (window-body-height))))
              (ghostel-test--with-rendered-output
                (dotimes (i (+ rows 20))
                  (insert (format "row-%02d\n" i)))))
            ;; Prompt on the cursor's row; terminal cursor right after it.
            (ghostel-test--insert-rendered "$ ")
            (setq ghostel--cursor-char-pos (point))
            (setq ghostel--cursor-pos (cons (current-column) 0))
            (should (eq ghostel--input-mode 'semi-char))
            (let* ((win (selected-window))
                   ;; Park point up in the scrollback, off the live cursor.
                   (parked (point-min))
                   ;; Stub mirrors evil-ghostel: veto unless FORCE.
                   (ghostel-inhibit-anchor-functions
                    (list (lambda (_window force) (not force)))))
              ;; Vetoed: neither point nor the viewport moves.
              (goto-char parked)
              (set-window-point win parked)
              (set-window-start win (point-min) t)
              (ghostel--anchor-window win)
              (should (= (window-point win) parked))
              (should (= (window-start win) (point-min)))
              ;; FORCE bypasses the veto: point snaps, viewport scrolls.
              (ghostel--anchor-window win t)
              (should (= (window-point win) ghostel--cursor-char-pos))
              (should (> (window-start win) (point-min)))
              ;; `keep-point': the viewport scrolls, point stays.
              (let ((ghostel-inhibit-anchor-functions
                     (list (lambda (_window _force) 'keep-point)))
                    (bol (save-excursion (goto-char ghostel--cursor-char-pos)
                                         (line-beginning-position))))
                (goto-char bol)
                (set-window-point win bol)
                (set-window-start win (point-min) t)
                (ghostel--anchor-window win)
                (should (= (window-point win) bol))
                (should (> (window-start win) (point-min)))))))
      (set-window-buffer (selected-window) previous-buffer)
      (kill-buffer buf))))

(ert-deftest ghostel-test-emacs-mode-follows-output-on-cursor ()
  "Emacs mode keeps following live output while point rides the cursor.
Two write/redraw rounds prove the follow loop self-sustains through the
post-render anchor's point snap."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 80)
    (ghostel--redraw term t)
    (let ((win (selected-window)))
      ;; Anchor in semi-char so window-point snaps to the live cursor,
      ;; then enter Emacs mode with point still riding it.
      (ghostel-test-scroll--anchor-window win)
      (setq ghostel--input-mode 'emacs)
      (dotimes (round 2)
        (ghostel-test-scroll--write-lines
         term (format "extra%d" round) 5)
        (ghostel--redraw-now buf)
        (should (ghostel-test-scroll--bottom-visible-p win))
        (should (= (window-point win) ghostel--cursor-char-pos))))))

(ert-deftest ghostel-test-emacs-mode-stops-following-off-cursor ()
  "Emacs mode stops following once point leaves the live cursor."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 80)
    (ghostel--redraw term t)
    (let ((win (selected-window)))
      (ghostel-test-scroll--anchor-window win)
      (setq ghostel--input-mode 'emacs)
      (let ((parked (save-excursion
                      (goto-char ghostel--cursor-char-pos)
                      (forward-line -3)
                      (line-beginning-position))))
        (set-window-point win parked)
        (let ((start-before (window-start win)))
          (ghostel-test-scroll--write-lines term "extra" 5)
          (ghostel--redraw-now buf)
          (should (= start-before (window-start win)))
          (should (= parked (window-point win)))
          (should-not (ghostel-test-scroll--bottom-visible-p win)))))))

(ert-deftest ghostel-test-emacs-mode-resumes-following-at-end ()
  "Emacs mode resumes following when point lands at or past the cursor.
Jumping to `point-max' (or anywhere past the cursor) counts as riding
the cursor, so an end-of-buffer jump resumes the follow."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 80)
    (ghostel--redraw term t)
    (let ((win (selected-window)))
      (ghostel-test-scroll--anchor-window win)
      (setq ghostel--input-mode 'emacs)
      ;; Stop the follow by navigating off the cursor.
      (ghostel-test-scroll--scroll-window-to-history win)
      (ghostel-test-scroll--write-lines term "extra" 5)
      (ghostel--redraw-now buf)
      (should-not (ghostel-test-scroll--bottom-visible-p win))
      ;; Jump to the end: the next redraw follows and snaps to the cursor.
      (set-window-point win (point-max))
      (ghostel--anchor-window win)
      (ghostel-test-scroll--write-lines term "more" 5)
      (ghostel--redraw-now buf)
      (should (ghostel-test-scroll--bottom-visible-p win))
      (should (= (window-point win) ghostel--cursor-char-pos)))))

(ert-deftest ghostel-test-emacs-mode-follow-is-per-window ()
  "In Emacs mode one window can follow while a peer reads scrollback."
  :tags '(native)
  (ghostel-test-scroll--with-anchored-and-history-windows
   (buf term anchored history)
   (setq ghostel--input-mode 'emacs)
   (let ((history-start-before (window-start history))
         (history-point-before (window-point history)))
     (ghostel--write-vt term "extra\r\n")
     (ghostel--redraw-now buf)
     (should (ghostel-test-scroll--bottom-visible-p anchored))
     (should (= (window-point anchored) ghostel--cursor-char-pos))
     (should (= history-start-before (window-start history)))
     (should (= history-point-before (window-point history)))
     (should-not (ghostel-test-scroll--bottom-visible-p history)))))

(ert-deftest ghostel-test-anchor-window-emacs-mode-following-arg ()
  "FOLLOWING anchors an Emacs-mode window whose point sits at the old cursor.
The redraw path decides \"was following\" before the native render
advances `ghostel--cursor-char-pos' away from the preserved window-point;
FOLLOWING carries that decision past the render.  Without FOLLOWING the
self-check sees the stale point and declines."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 80)
    (ghostel--redraw term t)
    (let ((win (selected-window)))
      (ghostel-test-scroll--anchor-window win)
      (setq ghostel--input-mode 'emacs)
      ;; Raw native render: cursor advances, window-point is preserved.
      (ghostel-test-scroll--write-lines term "extra" 5)
      (ghostel--redraw term t)
      (should-not (= (window-point win) ghostel--cursor-char-pos))
      (let ((start-before (window-start win)))
        (ghostel--anchor-window win)
        (should (= start-before (window-start win)))
        (ghostel--anchor-window win nil t)
        (should (ghostel-test-scroll--bottom-visible-p win))
        (should (= (window-point win) ghostel--cursor-char-pos))))))

(ert-deftest ghostel-test-window-follows-p-region-vetoes-semi-char ()
  "An active region stops a semi-char window from following output.
A selection left in semi-char mode would otherwise grow to the prompt
each time output or a resize snaps point to the live cursor."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 80)
    (ghostel--redraw term t)
    (let ((win (selected-window))
          (transient-mark-mode t)
          ;; Mouse handlers bypass the mark-activation switch; mirror that.
          (ghostel-mark-activation-input-mode nil)
          (pos (ghostel-test-scroll--line-position 75)))
      (ghostel-test-scroll--anchor-window win)
      (should (ghostel--window-follows-p win))
      (set-mark pos)
      (set-window-point win (+ pos 3))
      (should (region-active-p))
      (should-not (ghostel--window-follows-p win))
      (ghostel--anchor-window win)
      (should (= (window-point win) (+ pos 3)))
      (should (= (mark) pos))
      (deactivate-mark)
      (should (ghostel--window-follows-p win))
      (ghostel--anchor-window win)
      (should (= (window-point win) ghostel--cursor-char-pos)))))

(ert-deftest ghostel-test-window-on-cursor-p-riding-positions ()
  "Point on the cursor or at `point-max' rides; between them does not.
A region vetoes the ride except in a peer window of the selected one."
  (let ((buf (generate-new-buffer " *ghostel-test-on-cursor*"))
        (previous-buffer (window-buffer (selected-window)))
        (orig-config (current-window-configuration)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (set-window-buffer (selected-window) buf)
          (with-current-buffer buf
            (ghostel-mode)
            (ghostel-test--with-rendered-output
              (insert "out\n$ ls\n"))
            ;; Readline cursor moved back over the typed tail "ls".
            (setq ghostel--cursor-char-pos (- (point-max) 3))
            (let ((win (selected-window)))
              (set-window-point win ghostel--cursor-char-pos)
              (should (ghostel--window-on-cursor-p win))
              (set-window-point win (point-max))
              (should (ghostel--window-on-cursor-p win))
              ;; Between cursor and point-max: parked on content, no ride.
              (set-window-point win (1- (point-max)))
              (should-not (ghostel--window-on-cursor-p win))
              ;; A region vetoes the selected window, not a peer window.
              ;; Batch runs without `transient-mark-mode'; enable it so
              ;; `region-active-p' can report the activated mark.
              (let ((transient-mark-mode t)
                    (w2 (split-window)))
                (set-window-buffer w2 buf)
                (set-window-point win ghostel--cursor-char-pos)
                (set-window-point w2 ghostel--cursor-char-pos)
                (push-mark (point-min) t t)
                (should-not (ghostel--window-on-cursor-p win))
                (should (ghostel--window-on-cursor-p w2))
                ;; Selection left behind for another buffer: vetoed.
                (set-window-buffer win previous-buffer)
                (should-not (ghostel--window-on-cursor-p w2))
                (set-window-buffer win buf)
                (deactivate-mark)))))
      (set-window-configuration orig-config)
      (when (buffer-live-p previous-buffer)
        (set-window-buffer (selected-window) previous-buffer))
      (kill-buffer buf))))

(ert-deftest ghostel-test-line-mode-stops-following-in-scrollback ()
  "Line mode follows while point rides the end, stops in scrollback, resumes."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 80)
    (ghostel--redraw term t)
    (let ((win (selected-window)))
      (ghostel-test-scroll--anchor-window win)
      (setq ghostel--input-mode 'line)
      ;; Riding the streaming end (no input region): follows.
      (set-window-point win (point-max))
      (ghostel-test-scroll--write-lines term "extra" 5)
      (ghostel--redraw-now buf)
      (should (ghostel-test-scroll--bottom-visible-p win))
      ;; Parked in the scrollback: redraws leave the window alone.
      (ghostel-test-scroll--scroll-window-to-history win)
      (let ((start-before (window-start win))
            (point-before (window-point win)))
        (ghostel-test-scroll--write-lines term "more" 5)
        (ghostel--redraw-now buf)
        (should (= start-before (window-start win)))
        (should (= point-before (window-point win)))
        (should-not (ghostel-test-scroll--bottom-visible-p win)))
      ;; Back at the end: following resumes.
      (set-window-point win (point-max))
      (ghostel--anchor-window win)
      (ghostel-test-scroll--write-lines term "tail" 5)
      (ghostel--redraw-now buf)
      (should (ghostel-test-scroll--bottom-visible-p win)))))

(ert-deftest ghostel-test-line-mode-nonselected-window-follows ()
  "A non-selected line-mode window keeps following across redraws.
Its point carries no user intent, so the live-edge rule must not
apply to it."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (ghostel-test-scroll--write-lines term "scroll" 80)
    (ghostel--redraw term t)
    (let ((win (selected-window))
          (other (split-window)))
      (unwind-protect
          (progn
            (ghostel-test-scroll--anchor-window win)
            (setq ghostel--input-mode 'line)
            ;; Point off the live edge, as a collapsed input region
            ;; leaves it while a command streams.
            (set-window-point win (window-start win))
            (select-window other)
            (dotimes (_ 3)
              (ghostel-test-scroll--write-lines term "more" 5)
              (ghostel--redraw-now buf)
              (should (ghostel-test-scroll--bottom-visible-p win))))
        (select-window win)
        (delete-window other)))))

(ert-deftest ghostel-test-line-mode-on-live-edge-positions ()
  "The line-mode live edge is the input region, the cursor, or `point-max'."
  (let ((buf (generate-new-buffer " *ghostel-test-live-edge*"))
        (previous-buffer (window-buffer (selected-window))))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buf)
          (with-current-buffer buf
            (ghostel-mode)
            (ghostel-test--with-rendered-output
              (insert "out\n$ echo hi\n"))
            (let* ((win (selected-window))
                   (prompt-end (+ (point-min) 6))   ; after "out\n$ "
                   (input-end (+ prompt-end 7)))    ; after "echo hi"
              ;; Input region live: any position inside rides.
              (setq ghostel--line-input-start (copy-marker prompt-end))
              (setq ghostel--line-input-end (copy-marker input-end t))
              (dolist (pos (list prompt-end (+ prompt-end 3) input-end))
                (set-window-point win pos)
                (should (ghostel--line-mode-on-live-edge-p win)))
              (set-window-point win (point-min))
              (should-not (ghostel--line-mode-on-live-edge-p win))
              ;; No input region (command running): cursor or point-max.
              (set-marker ghostel--line-input-start nil)
              (setq ghostel--cursor-char-pos (1- (point-max)))
              (set-window-point win ghostel--cursor-char-pos)
              (should (ghostel--line-mode-on-live-edge-p win))
              (set-window-point win (point-max))
              (should (ghostel--line-mode-on-live-edge-p win))
              (set-window-point win (point-min))
              (should-not (ghostel--line-mode-on-live-edge-p win)))))
      (set-window-buffer (selected-window) previous-buffer)
      (kill-buffer buf))))

;;; Window padding balance

(defun ghostel-test-scroll--pad-px ()
  "Pixels the pad overlay adds above row 1, 0 without one."
  (let ((ov ghostel--top-pad-overlay))
    (if (and ov (overlay-buffer ov) (= (overlay-start ov) (point-min)))
        (get-text-property 0 'line-height (overlay-get ov 'before-string))
      0)))

(defmacro ghostel-test-scroll--with-pixel-layout (body-px vscrolls &rest body)
  "Run BODY under a simulated graphical layout of 20-px rows in a BODY-PX body.
`ghostel--pixel-anchor' is answered from line counts and never counts
the pad's display line, like the environments whose measurement
excludes it - the pad code must only measure with the pad cleared.
`set-window-vscroll' records into the hash table VSCROLLS."
  (declare (indent 2))
  `(let ((ghostel--pixel-anchor-supported-p t))
     (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
               ((symbol-function 'default-font-height) (lambda () 20))
               ((symbol-function 'window-body-height)
                (lambda (&optional _window _pixelwise) ,body-px))
               ((symbol-function 'set-window-vscroll)
                (lambda (win vscroll &optional _pixels-p &rest _)
                  (puthash win vscroll ,vscrolls)))
               ((symbol-function 'ghostel--pixel-anchor)
                (lambda (window target)
                  (let* ((body (window-body-height window t))
                         (lines (count-lines (point-min) target))
                         (rows (min lines (ceiling body 20)))
                         (start (save-excursion
                                  (goto-char target)
                                  (forward-line (- rows))
                                  (point)))
                         (height (* rows 20)))
                    (list start (max 0 (- height body)) height)))))
       ,@body)))

(ert-deftest ghostel-test-padding-balance-splits-alt-screen-leftover ()
  "On the alternate screen half of the fractional-row space pads row 1."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'center))
      (ghostel--write-vt term "\e[?1049h")
      (ghostel-test-scroll--write-lines term "alt" 9)
      (ghostel--redraw term t)
      ;; 10 rows of 20 px in a 212 px body: 12 px left over.
      (ghostel-test-scroll--with-pixel-layout 212 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 6 ghostel--top-pad))
        (should (= 6 (ghostel-test-scroll--pad-px)))
        (should (= 0 (gethash (selected-window) vscrolls)))
        (should (= (point-min) (window-start (selected-window))))
        ;; Steady state: the pad stays put across anchors.
        (ghostel--anchor-window (selected-window) t)
        (should (= 6 ghostel--top-pad))))))

(ert-deftest ghostel-test-padding-balance-survives-row-1-rewrite ()
  "A render that rewrites row 1 leaves the pad in place."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'center))
      (ghostel--write-vt term "\e[?1049hfirst\r\n")
      (ghostel--redraw term t)
      (ghostel-test-scroll--with-pixel-layout 212 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 6 ghostel--top-pad))
        (ghostel--write-vt term "\e[H\e[2Ka longer first row")
        (ghostel--redraw-now buf)
        (should (= 6 (ghostel-test-scroll--pad-px)))
        ;; An empty row 1 must not matter either.
        (ghostel--write-vt term "\e[H\e[2K")
        (ghostel--redraw-now buf)
        (should (= 6 (ghostel-test-scroll--pad-px)))))))

(ert-deftest ghostel-test-padding-balance-rebalances-after-sub-row-shrink ()
  "A shrink smaller than a row re-splits the remaining space in one anchor."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'center))
      (ghostel--write-vt term "\e[?1049h")
      (ghostel--redraw term t)
      (ghostel-test-scroll--with-pixel-layout 212 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 6 ghostel--top-pad)))
      (ghostel-test-scroll--with-pixel-layout 204 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 2 ghostel--top-pad))
        (should (= 0 (gethash (selected-window) vscrolls)))))))

(ert-deftest ghostel-test-padding-balance-dropped-on-major-mode-change ()
  "Changing the major mode of an exited terminal removes the pad overlay."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'center))
      (ghostel--write-vt term "\e[?1049h")
      (ghostel--redraw term t)
      (ghostel-test-scroll--with-pixel-layout 212 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 6 ghostel--top-pad)))
      (let ((ov ghostel--top-pad-overlay))
        (fundamental-mode)
        (should-not (overlay-buffer ov))))))

(ert-deftest ghostel-test-padding-balance-rounds-down-the-top ()
  "An odd leftover gives the bottom the extra pixel."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'center))
      (ghostel--write-vt term "\e[?1049h")
      (ghostel--redraw term t)
      (ghostel-test-scroll--with-pixel-layout 211 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 5 ghostel--top-pad))))))

(ert-deftest ghostel-test-padding-balance-toggles-with-option ()
  "The pad tracks the option value on the next anchor; t means `center'."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance nil))
      (ghostel--write-vt term "\e[?1049h")
      (ghostel--redraw term t)
      (ghostel-test-scroll--with-pixel-layout 212 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should-not ghostel--top-pad-overlay)
        (setq ghostel-window-padding-balance t)
        (ghostel--anchor-window (selected-window) t)
        (should (= 6 ghostel--top-pad))
        (setq ghostel-window-padding-balance 'bottom)
        (ghostel--anchor-window (selected-window) t)
        (should (= 12 ghostel--top-pad))
        (setq ghostel-window-padding-balance 'top)
        (ghostel--anchor-window (selected-window) t)
        (should (= 0 ghostel--top-pad))
        (should-not (overlay-buffer ghostel--top-pad-overlay))))))

(ert-deftest ghostel-test-padding-balance-bottom-takes-all-leftover ()
  "With `bottom' the whole fractional-row space pads row 1."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'bottom))
      (ghostel--write-vt term "\e[?1049h")
      (ghostel--redraw term t)
      ;; 10 rows of 20 px in a 212 px body: all 12 leftover px on top.
      (ghostel-test-scroll--with-pixel-layout 212 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 12 ghostel--top-pad))
        (should (= 0 (gethash (selected-window) vscrolls)))
        (should (= (point-min) (window-start (selected-window))))
        ;; Steady state: the pad stays put across anchors.
        (ghostel--anchor-window (selected-window) t)
        (should (= 12 ghostel--top-pad))))))

(ert-deftest ghostel-test-padding-balance-skips-unfilled-grid ()
  "A grid shorter than the window gets no pad; the gap is real bottom space."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'bottom))
      (ghostel--write-vt term "\e[?1049h")
      (ghostel--redraw term t)
      ;; 10 rows of 20 px in a 400 px body: the window is half empty.
      (ghostel-test-scroll--with-pixel-layout 400 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 0 ghostel--top-pad))))))

(ert-deftest ghostel-test-padding-balance-oversized-pad-recovers ()
  "A stale oversized pad re-settles to the true leftover in one anchor."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'bottom))
      (ghostel--write-vt term "\e[?1049h")
      (ghostel--redraw term t)
      (ghostel-test-scroll--with-pixel-layout 212 vscrolls
        (ghostel--top-pad-set 300)
        (ghostel--anchor-window (selected-window) t)
        (should (= 12 ghostel--top-pad))))))

(ert-deftest ghostel-test-padding-balance-yields-to-scrollback ()
  "Once scrollback precedes row 1 the pad goes and the anchor is re-measured."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'center))
      ;; Fresh primary screen: grid only, so the pad applies.
      (ghostel-test-scroll--write-lines term "row" 9)
      (ghostel--redraw term t)
      (ghostel-test-scroll--with-pixel-layout 212 vscrolls
        (ghostel--anchor-window (selected-window) t)
        (should (= 6 ghostel--top-pad))
        ;; One more line scrolls a row into scrollback.
        (ghostel--write-vt term "more\r\n")
        (ghostel--redraw term t)
        (ghostel--anchor-window (selected-window) t)
        (should (= 0 ghostel--top-pad))
        ;; 11 rows = 220 px in 212 px: 8 px clipped off the top, no pad.
        (should (= 8 (gethash (selected-window) vscrolls)))
        (should (= (point-min) (window-start (selected-window))))))))

(ert-deftest ghostel-test-padding-balance-follows-smallest-window ()
  "The buffer-wide pad fits the smallest graphical window showing the buffer."
  :tags '(native)
  (ghostel-test-scroll--with-buffer (buf term 10 40 200)
    (let ((vscrolls (make-hash-table :test 'eq))
          (ghostel-window-padding-balance 'center)
          (other (split-window)))
      (unwind-protect
          (progn
            (set-window-buffer other buf)
            (ghostel--write-vt term "\e[?1049h")
            (ghostel--redraw term t)
            ;; 204 px body in the other window: 4 px left over.
            (ghostel-test-scroll--with-pixel-layout 212 vscrolls
              (cl-letf* ((orig (symbol-function 'window-body-height))
                         ((symbol-function 'window-body-height)
                          (lambda (&optional window pixelwise)
                            (if (and pixelwise (eq window other))
                                204
                              (funcall orig window pixelwise)))))
                (ghostel--anchor-window (selected-window) t)
                (should (= 2 ghostel--top-pad)))))
        (delete-window other)))))

(provide 'ghostel-scroll-test)
;;; ghostel-scroll-test.el ends here
