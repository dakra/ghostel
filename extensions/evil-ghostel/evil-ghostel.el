;;; evil-ghostel.el --- Evil-mode integration for ghostel -*- lexical-binding: t; -*-

;; Copyright (c) 2026 Daniel Kraus <daniel@kraus.my>

;; Author: Daniel Kraus <daniel@kraus.my>
;; URL: https://github.com/dakra/ghostel
;; Version: 0.70.0
;; Package-Requires: ((emacs "28.1") (evil "1.0") (ghostel "0.65.0"))
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is NOT part of GNU Emacs.

;;; Commentary:

;; Evil-mode integration for the ghostel terminal emulator, modeled on
;; `evil-collection-vterm'.
;;
;; Like vterm's, the surface area is tiny.  Basic motions (h l w b e $ 0)
;; stay vanilla Evil, so point moves freely over the rendered row.  Only
;; the commands that drive the shell's line editor are customized:
;; operators (d c x s r and line variants) clamp their range to
;; [input-start, input-end] and apply it over the PTY (arrows, backspaces,
;; bracketed paste); i a I A drive the shell cursor to point; ^ jumps past
;; the prompt; j / G stay on the live prompt; p / P paste; u sends
;; readline undo.
;;
;; Outside semi-char input mode (`line' / `copy' / `emacs' / `char' modes,
;; or an alt-screen TUI) every command falls through to `evil-*'.
;;
;; In alt-screen apps (vim, less, fullscreen TUIs like Claude Code)
;; insert-state ESC is by default routed to the app instead of switching
;; to normal state, so the app keeps its ESC key.  `C-c C-r'
;; (`evil-ghostel-toggle-send-escape') toggles the routing per buffer;
;; the `evil-ghostel-escape' option sets the default.  `C-c <escape>'
;; switches to normal state once without changing the routing (GUI
;; frames; on a tty it needs the kitty keyboard protocol via kkp.el).
;;
;; Enable by adding to your init:
;;
;;   (use-package evil-ghostel
;;     :after (ghostel evil)
;;     :hook (ghostel-mode . evil-ghostel-mode))

;;; Code:

(require 'evil)
(require 'ghostel)

(defvar evil-ghostel-mode)


;; Customization

(defgroup evil-ghostel nil
  "Evil-mode integration for ghostel."
  :group 'ghostel
  :prefix "evil-ghostel-")

(defcustom evil-ghostel-initial-state 'insert
  "Initial evil state for new `ghostel-mode' buffers.
Setting via Customize, `setopt', or `customize-set-variable' applies the
change immediately through `evil-set-initial-state'."
  :type '(choice (const :tag "Emacs" emacs)
                 (const :tag "Insert" insert)
                 (const :tag "Normal" normal)
                 (symbol :tag "Other state"))
  :set (lambda (sym val)
         (set-default-toplevel-value sym val)
         (evil-set-initial-state 'ghostel-mode val)))

(defcustom evil-ghostel-escape 'auto
  "Where insert-state ESC is routed in ghostel buffers.

`auto'     - to the terminal in alt-screen mode (vim, less, htop, …);
             otherwise evil's binding switches to normal state.
`terminal' - always send ESC to the terminal.
`evil'     - always run evil's binding.

Sets the initial value of the buffer-local routing mode; change it per
buffer with \\[evil-ghostel-toggle-send-escape]."
  :type '(choice (const :tag "Auto (alt-screen heuristic)" auto)
                 (const :tag "Always to terminal" terminal)
                 (const :tag "Always to evil" evil)))

(defcustom evil-ghostel-sync-render-max-iterations 10
  "Cap, in 50 ms steps, on the wait for terminal output to settle.
The default bounds the wait at ~500 ms."
  :type 'integer)

(defvar evil-ghostel-syntax-table (make-syntax-table ghostel-mode-syntax-table)
  "Syntax table installed in ghostel buffers while `evil-ghostel-mode' is on.
Realized from `evil-ghostel-word-boundaries' for printable ASCII;
non-ASCII characters inherit from `ghostel-mode-syntax-table'.")

(defcustom evil-ghostel-word-boundaries "!\"#$%&'()*+,-./:;<=>?@[\\]^`{|}~"
  "Characters that terminate words for Evil motions in ghostel buffers.

The default matches Vim's iskeyword: letters, digits, and underscore are word
constituents, so `w', `b', `e', and `ciw' stop at path components (`bar' in
`~/src/foo/bar.txt') instead of spanning the whole path.

The table drives every syntax-based word command, not only Evil's: while
`evil-ghostel-mode' is on, double-click, `*', dabbrev, and line-mode
`M-f' likewise see path components, not the whole path.
Link clicking, `ghostel-find-file-at-point', and the whitespace-delimited
WORD motions (\"W\", \"ciW\") are unaffected.

nil keeps ghostel's path-aware `ghostel-mode-syntax-table'.  While a
string is installed it takes precedence for printable ASCII, so
`ghostel-word-boundary-string' only governs non-ASCII characters.

The option is global (buffer-local values are ignored) and realized into
`evil-ghostel-syntax-table'; use `setopt' or `customize-set-variable' so
live buffers pick up the change."
  :type '(choice (const :tag "Keep ghostel's path-aware boundaries" nil)
                 (string :tag "Boundary characters"))
  :initialize #'custom-initialize-default
  :set (lambda (sym newval)
         (set-default-toplevel-value sym newval)
         (dolist (buf (buffer-list))
           (when (buffer-local-value 'evil-ghostel-mode buf)
             (with-current-buffer buf
               (evil-ghostel--restore-word-boundaries)
               (evil-ghostel--install-word-boundaries))))))

;; Apply at load: a plain `setq' before load skips the `:set' above.
(evil-set-initial-state 'ghostel-mode evil-ghostel-initial-state)


;; Guard predicates

(defun evil-ghostel--prompt-active-p ()
  "Return non-nil when evil-ghostel drives the shell's line editor.
`evil-ghostel--terminal-live-p' on the main screen (not an alt-screen TUI):
the state in which `evil-ghostel-*' commands route keys to the PTY instead of
running `evil-*'."
  (and (evil-ghostel--terminal-live-p)
       (not (ghostel-alt-screen-p))))

(defun evil-ghostel--terminal-live-p ()
  "Return non-nil while a live semi-char terminal can receive keys.
Gates raw passthrough keys (Ctrl, Delete) a TUI still wants."
  (and evil-ghostel-mode
       ghostel--term
       (or ghostel--pty-out-function (process-live-p ghostel--process))
       (eq ghostel--input-mode 'semi-char)))

(defun evil-ghostel--line-mode-active-p ()
  "Return non-nil when line mode editing is in effect.
Then shell input is plain buffer text between `ghostel--line-input-start'
and `ghostel--line-input-end', so evil's operators apply directly."
  (and evil-ghostel-mode
       (eq ghostel--input-mode 'line)
       (markerp ghostel--line-input-start)
       (markerp ghostel--line-input-end)))


;; Cursor synchronization

(defun evil-ghostel--scrollback-lines ()
  "Return the count of scrollback lines above the viewport."
  (max 0 (- (count-lines (point-min) (point-max)) ghostel--term-rows)))

(defun evil-ghostel--reset-cursor-point ()
  "Move Emacs point to the terminal cursor."
  (cond
   ((ghostel-cursor-point) (goto-char (ghostel-cursor-point)))
   ((and ghostel--term ghostel--term-rows ghostel--cursor-pos)
    (goto-char (point-min))
    (forward-line (+ (evil-ghostel--scrollback-lines) (cdr ghostel--cursor-pos)))
    (move-to-column (car ghostel--cursor-pos)))))

(defun evil-ghostel--point-viewport-row ()
  "Return the viewport row of point, 0-indexed, or nil.
Comparable to `ghostel--cursor-pos''s row."
  (when ghostel--term-rows
    (- (line-number-at-pos (point) t) 1 (evil-ghostel--scrollback-lines))))

(defun evil-ghostel--following-window-p ()
  "Return non-nil when the buffer's window follows the live output.
No window showing the buffer counts as following."
  (let ((win (get-buffer-window (current-buffer) t)))
    (or (null win) (ghostel--window-anchored-p win))))

(defun evil-ghostel--cursor-bol ()
  "Return the start of the terminal cursor's line, or nil."
  (when (ghostel-cursor-point)
    (save-excursion
      (goto-char (ghostel-cursor-point))
      (line-beginning-position))))

;; Redraw: preserve Evil point/visual semantics.  Point follows the
;; cursor in insert/emacs state; in normal/motion state it follows
;; exactly while parked at the cursor, and keeps its column and its row
;; offset from the cursor while elsewhere on or below the cursor's row.
;; Above that row point stays put.  Visual markers are restored around
;; the redraw.

(defun evil-ghostel--around-redraw (orig-fn term &optional full force-sync)
  "Apply Evil point/visual handling around `ghostel--redraw'.
ORIG-FN is the advised function (TERM, FULL, FORCE-SYNC).  Skipped in
alt-screen and when the native renderer defers synchronized output."
  (if (and evil-ghostel-mode
           (not (ghostel-alt-screen-p)))
      (let* ((visual-p (eq evil-state 'visual))
             ;; Sampled pre-render (window check included): only then does
             ;; point on or below the cursor's row mean the user has not
             ;; left the prompt; the render advances the cursor and a burst
             ;; un-anchors the window.
             (cursor-bol (evil-ghostel--cursor-bol))
             (riding (and (memq evil-state '(normal motion))
                          (eq ghostel--input-mode 'semi-char)
                          cursor-bol
                          (>= (point) cursor-bol)
                          (evil-ghostel--following-window-p)))
             (tracked (and riding (= (point) (ghostel-cursor-point))))
             (saved-rows (and riding (not tracked)
                              ;; `count-lines' narrows the buffer, which costs
                              ;; a full window layout in the next redisplay.
                              (how-many "\n" cursor-bol (line-beginning-position))))
             (saved-col (and saved-rows (current-column)))
             (saved-vb (and visual-p (bound-and-true-p evil-visual-beginning)
                            (marker-position evil-visual-beginning)))
             (saved-ve (and visual-p (bound-and-true-p evil-visual-end)
                            (marker-position evil-visual-end)))
             (rendered (funcall orig-fn term full force-sync)))
        (when rendered
          (cond
           ;; Exact target; column geometry can diverge on wide glyphs.
           (tracked
            (when (ghostel-cursor-point)
              (goto-char (ghostel-cursor-point))))
           ;; Roamed on or below the cursor's row: keep the row offset and
           ;; the column.
           (saved-col
            (when (ghostel-cursor-point)
              (goto-char (ghostel-cursor-point))
              (forward-line saved-rows)
              ;; The buffer ends in an empty line below the last row.
              (when (and (eobp) (bolp))
                (forward-line -1))
              (move-to-column saved-col)))
           ;; Don't drag point to the cursor while the user reads scrollback;
           ;; redisplay would yank the viewport back to the bottom each frame.
           ;; A `ghostel-inhibit-anchor-functions' veto (e.g. a compile
           ;; buffer with `compilation-scroll-output' nil) blocks the drag
           ;; the same way it blocks the window anchor.
           ((and (memq evil-state '(insert emacs))
                 (evil-ghostel--following-window-p)
                 (not (run-hook-with-args-until-success
                       'ghostel-inhibit-anchor-functions
                       (get-buffer-window (current-buffer) t) nil)))
            (evil-ghostel--reset-cursor-point)))
          (when visual-p
            (let ((pmax (point-max)))
              (when saved-vb
                (set-marker evil-visual-beginning (min saved-vb pmax)))
              (when saved-ve
                (set-marker evil-visual-end (min saved-ve pmax))))))
        rendered)
    (funcall orig-fn term full force-sync)))

(defun evil-ghostel--anchor-inhibit (_window force)
  "Keep ghostel's redraw anchor off a point roaming off the live cursor.
A `ghostel-inhibit-anchor-functions' entry for a motion-capable evil state
with point off the cursor: returns t above the cursor's row and `keep-point'
on or below it.  Returns nil when FORCE."
  (and (not force)
       (evil-ghostel--prompt-active-p)
       (memq evil-state '(normal visual operator motion))
       (ghostel-cursor-point)
       (/= (point) (ghostel-cursor-point))
       (if (< (point) (evil-ghostel--cursor-bol)) t 'keep-point)))

;; Cursor style: let evil control cursor shape

(defun evil-ghostel--override-cursor-style (orig-fn)
  "Let evil control cursor shape instead of the terminal.
ORIG-FN is the advised setter (STYLE, VISIBLE); deferred to in alt-screen."
  (if (and evil-ghostel-mode
           ghostel--term
           (not (ghostel-alt-screen-p)))
      ;; Evil owns the cursor now; end any terminal-driven blink that a
      ;; full-screen app left running before we exited the alt-screen.
      (progn (ghostel--cursor-blink-stop)
             (evil-refresh-cursor))
    (funcall orig-fn)))


;; Evil state hooks

(defun evil-ghostel--insert-state-entry ()
  "Drive the terminal cursor to point on insert/emacs entry (safety net).
On a different row, snap point back to the cursor instead,
up/down arrows would be read as shell history navigation.
Insert entry first leaves copy or Emacs mode."
  (when (derived-mode-p 'ghostel-mode)
    (evil-ghostel--sync-readonly-switches)
    (when (and (eq evil-state 'insert)
               (memq ghostel--input-mode '(copy emacs)))
      ;; The exit moves point to the live cursor; keep a column on its row,
      ;; but not inside a detected prompt.
      (let ((col (and (ghostel-point-on-cursor-row-p) (current-column))))
        (ghostel-readonly-exit)
        (evil-ghostel--reset-cursor-point)
        (when col
          (move-to-column col)
          (when-let* ((start (evil-ghostel--cursor-left-limit)))
            (goto-char (max (point) start))))))
    (when (evil-ghostel--prompt-active-p)
      (let ((trow (cdr ghostel--cursor-pos))
            (erow (or (evil-ghostel--point-viewport-row) 0)))
        (if (= erow trow)
            (evil-ghostel-goto-input-position (point))
          (evil-ghostel--reset-cursor-point))))))

(defun evil-ghostel--readonly-enter ()
  "Leave insert state so motion keys browse the read-only buffer."
  (when (evil-insert-state-p)
    (evil-normal-state)))

(defconst evil-ghostel--switch-hooks
  '(evil-normal-state-entry-hook
    evil-motion-state-entry-hook
    evil-local-mode-hook)
  "Hooks running `evil-ghostel--sync-readonly-switches'.
Entering insert or Emacs state runs it from `evil-ghostel--insert-state-entry'.")

(defun evil-ghostel--sync-readonly-switches ()
  "Keep prompt jumps and search landings in semi-char in normal/motion state.
These states browse the buffer themselves, and the terminal-aware
j / G / i / a act only in semi-char."
  (if (memq evil-state '(normal motion))
      (setq-local ghostel-prompt-navigation-input-mode nil
                  ghostel-point-leave-input-mode nil)
    (kill-local-variable 'ghostel-prompt-navigation-input-mode)
    (kill-local-variable 'ghostel-point-leave-input-mode)))

(defun evil-ghostel--escape-stay ()
  "Disable `evil-move-cursor-back': moving back on ESC desyncs point."
  (setq-local evil-move-cursor-back nil))


;; Input region: boundaries on the cursor row.  ghostel core provides the
;; prompt boundary (`ghostel-input-start-point'); we add the right edge.

(defun evil-ghostel--suggestion-p (cursor region-end)
  "Non-nil when [CURSOR, REGION-END) looks like an autosuggestion.
That is a single greyed-out color run to the region end, past typed input;
see `ghostel--suggestion-p'."
  (and (evil-ghostel--input-start)            ; typed input precedes the cursor
       (< cursor region-end)                  ; a trailing run exists
       (ghostel--suggestion-p cursor region-end (1- cursor))))

(defun evil-ghostel--input-end ()
  "Return the position just after typed input on the cursor row, or nil.
Prefers the first `ghostel-input' region (OSC 133), else end-of-line minus
padding; a trailing autosuggestion is excluded (boundary at the cursor)."
  (when (ghostel-cursor-point)
    (save-excursion
      (goto-char (ghostel-cursor-point))
      (let* ((bol (line-beginning-position))
             (eol (line-end-position))
             (region-start (text-property-any bol eol 'ghostel-input t))
             (region-end (and region-start
                              (next-single-property-change
                               region-start 'ghostel-input nil eol)))
             (cursor (ghostel-cursor-point)))
        (cond
         ((and region-end (< cursor region-end)
               (evil-ghostel--suggestion-p cursor region-end))
          cursor)
         (region-end)
         ;; No `ghostel-input' region: strip renderer padding back from
         ;; EOL, but never past the live cursor — on an empty prompt that
         ;; would strip the prompt's trailing space and land A / $ / the
         ;; operator clamp inside the prompt.
         (t (goto-char eol)
            (skip-chars-backward " \t" bol)
            (max (point) cursor)))))))

(defun evil-ghostel--input-start ()
  "Return the prompt boundary on the cursor row, or nil if undetected.
Unlike `ghostel-input-start-point', returns nil (not the cursor) when no
prompt is recognized, so an operator's BEG stays unclamped rather than
collapsing the range — vterm's behaviour for shells without prompt tracking."
  (let ((s (ghostel-input-start-point)))
    (and s (ghostel-cursor-point) (< s (ghostel-cursor-point)) s)))

(defun evil-ghostel--cursor-left-limit ()
  "Return the input start the terminal cursor cannot move left of, or nil.
A prompt ending at the cursor counts only when `ghostel-prompt-regexp' ends
there too: a shell that sends OSC 133 A without B marks typed text as prompt."
  (when-let* ((cursor (ghostel-cursor-point))
              (start (ghostel--cursor-row-input-start))
              ((or (< start cursor)
                   (eql cursor (ghostel--regex-prompt-end cursor)))))
    start))

(defun evil-ghostel--clamp (beg end)
  "Clamp BEG..END to the editable input region; return a (BEG . END) cons.
BEG is raised to `evil-ghostel--input-start', END lowered to
`evil-ghostel--input-end', so motion overshoot (e.g. `dw' on the last
word) can't over-delete past the live input.  END is never below BEG."
  (let* ((start (evil-ghostel--input-start))
         (input-end (evil-ghostel--input-end))
         (beg (or beg (point)))
         (end (or end beg))
         (b (if start (max beg start) beg))
         (e (if input-end (min end input-end) end)))
    (cons b (max b e))))

(defun evil-ghostel--line-mode-clamp (beg end type)
  "Clamp BEG..END of TYPE to the line-mode input; return (BEG END TYPE).
A range that does not touch the input, or a block, is returned as is.
A linewise range becomes exclusive, so `dd' and `cc' clear the input
without reaching the read-only text around it."
  (let ((start (marker-position ghostel--line-input-start))
        (input-end (marker-position ghostel--line-input-end)))
    (if (or (eq type 'block) (> beg input-end) (< end start))
        (list beg end type)
      (let ((b (min (max beg start) input-end)))
        (list b (max b (min end input-end))
              (if (memq type '(line screen-line)) 'exclusive type))))))


;; PTY-driven input editing.  Drive the shell's line editor (readline /
;; zle / prompt_toolkit) with arrow keys, backspaces, and bracketed paste
;; over the PTY.  Only meaningful in semi-char input mode.

(defun evil-ghostel--sync-render ()
  "Drain pending terminal output so cursor state reflects the latest echo.
Waits until the output pauses for 50 ms (capped by
`evil-ghostel-sync-render-max-iterations'), then flushes any deferred redraw."
  (when (or ghostel--process ghostel--pty-out-function)
    (if ghostel--process
        (let ((iter 0))
          (while (and (< iter evil-ghostel-sync-render-max-iterations)
                      (accept-process-output ghostel--process 0.05 nil t))
            (setq iter (1+ iter))))
      ;; A bridged terminal's output arrives on a process of its client, so
      ;; the wait is on every process.  A redraw, run or scheduled, marks
      ;; output of this terminal; until the first one, any output does.
      (let* ((now (float-time))
             (end (+ now (* 0.05 evil-ghostel-sync-render-max-iterations)))
             (quiet (+ now 0.05))
             (pos ghostel--cursor-pos)
             (timer ghostel--redraw-timer)
             seen)
        (while (< (setq now (float-time)) (min quiet end))
          (let* ((output (accept-process-output
                          nil (- (min quiet end) now) nil t))
                 (redrawn (or (not (eq pos ghostel--cursor-pos))
                              (and ghostel--redraw-timer (not timer)))))
            (setq pos ghostel--cursor-pos
                  timer ghostel--redraw-timer
                  seen (or seen redrawn))
            (when (or redrawn (and output (not seen)))
              (setq quiet (+ (float-time) 0.05)))))))
    (when ghostel--redraw-timer
      (ghostel--redraw-now (current-buffer)))))

(defun evil-ghostel-goto-input-position (pos)
  "Drive the terminal cursor and Emacs point to buffer position POS.
On the cursor row a rightward target is clamped to `evil-ghostel--input-end',
so the move never right-arrows across a trailing autosuggestion, which the
shell would accept (zsh-autosuggestions / fish).  A leftward one is clamped
to the input start after a detected prompt.  Only meaningful in semi-char
mode.  Returns non-nil when it ran.
Both ends of the horizontal move are measured in buffer columns, so a
cell the renderer hides under an oversized glyph counts the same for
the cursor and the target."
  (when (and ghostel--term ghostel--cursor-pos)
    (let* ((start-col (if (ghostel-cursor-point)
                          (save-excursion (goto-char (ghostel-cursor-point))
                                          (current-column))
                        (car ghostel--cursor-pos)))
           (start-row-vp (cdr ghostel--cursor-pos))
           (target-row-vp (or (ghostel--viewport-row-at pos) start-row-vp))
           (dy (- target-row-vp start-row-vp)))
      ;; The shell cannot move left into the prompt.
      (when (and (zerop dy) (ghostel-cursor-point))
        (if (> pos (ghostel-cursor-point))
            (setq pos (min pos (or (evil-ghostel--input-end) pos)))
          (when-let* ((start (evil-ghostel--cursor-left-limit)))
            (setq pos (max pos start)))))
      (let ((dx (- (save-excursion (goto-char pos) (current-column)) start-col)))
        (cond ((> dy 0) (dotimes (_ dy) (ghostel--send-encoded "down" "")))
              ((< dy 0) (dotimes (_ (abs dy)) (ghostel--send-encoded "up" ""))))
        (cond ((> dx 0) (dotimes (_ dx) (ghostel--send-encoded "right" "")))
              ((< dx 0) (dotimes (_ (abs dx)) (ghostel--send-encoded "left" ""))))
        (when (or (/= dx 0) (/= dy 0))
          (evil-ghostel--sync-render))
        (goto-char pos)
        t))))

(defun evil-ghostel-delete-input-region (beg end)
  "Delete BEG..END from input by backspacing over the PTY; return the count.
Soft-wrap newlines are skipped (renderer artifacts).  Leaves point at BEG;
the delete lands when the shell echoes it.  Semi-char only."
  (let ((count (length (ghostel--filter-soft-wraps (buffer-substring beg end)))))
    (when (> count 0)
      (evil-ghostel-goto-input-position end)
      (dotimes (_ count)
        (ghostel--send-encoded "backspace" ""))
      ;; Keep cursor state current for commands that continue editing.
      (evil-ghostel--sync-render)
      (goto-char beg))
    count))

(defun evil-ghostel-replace-input-region (beg end string)
  "Replace the BEG..END range with STRING via the terminal PTY.
Deletes the range with `evil-ghostel-delete-input-region', then pastes
STRING through bracketed paste.  Only meaningful in `semi-char' mode."
  (let ((deleted (evil-ghostel-delete-input-region beg end)))
    (when (and (> deleted 0) string (not (string-empty-p string)))
      (ghostel--paste-text string))
    deleted))


;; Motions (the few that must be prompt-aware)

(evil-define-motion evil-ghostel-first-non-blank ()
  "Move to the first input character after the prompt."
  :type exclusive
  (if (or (evil-ghostel--prompt-active-p)
          (evil-ghostel--line-mode-active-p))
      (ghostel-beginning-of-input-or-line)
    (evil-first-non-blank)))

(evil-define-motion evil-ghostel-end-of-line (count)
  "Move to the last character of typed input on the cursor row.
Like `evil-end-of-line' but stops before a trailing autosuggestion,
right-aligned prompt, or padding (ghostel paints the whole row, so vanilla
$ would walk into non-typed cells).  In line mode, from inside the input,
stops at its end.  Off the cursor row, unchanged."
  :type inclusive
  (if (and (evil-ghostel--line-mode-active-p)
           (<= ghostel--line-input-start (point) ghostel--line-input-end))
      (let ((start (marker-position ghostel--line-input-start))
            (input-end (marker-position ghostel--line-input-end)))
        (evil-end-of-line count)
        (when (>= (point) input-end)
          ;; At end of line `evil-end-of-line' makes the motion exclusive.
          (goto-char (if (eq evil-this-type 'exclusive)
                         input-end
                       (max start (1- input-end))))))
    (let ((input-end (and (evil-ghostel--prompt-active-p)
                          (ghostel-point-on-cursor-row-p)
                          (evil-ghostel--input-end))))
      (evil-end-of-line count)
      (when (and input-end (>= (point) input-end)
                 (ghostel-point-on-cursor-row-p)
                 (> input-end (line-beginning-position)))
        (goto-char (1- input-end))))))

(evil-define-motion evil-ghostel-next-line (count)
  "Move COUNT lines down, but not past the terminal cursor's row."
  :type line
  (if (not (evil-ghostel--prompt-active-p))
      (evil-next-line count)
    (let ((cursor-line (and ghostel--cursor-pos
                            (save-excursion
                              (evil-ghostel--reset-cursor-point)
                              (1- (line-number-at-pos (point) t)))))
          (col (current-column)))
      (condition-case _err
          (evil-next-line count)
        ((beginning-of-buffer end-of-buffer) nil))
      (when (and cursor-line
                 (> (1- (line-number-at-pos (point) t)) cursor-line))
        (goto-char (point-min))
        (forward-line cursor-line)
        (move-to-column col)))))

(evil-define-motion evil-ghostel-goto-cursor (count)
  "Move point to the live terminal cursor, or `evil-goto-line' when inactive."
  ;; A motion, not a plain command: `:keep-visual t' stops evil's line-visual
  ;; expand/contract from reverting the jumped point.
  :type line
  :jump t
  (if (evil-ghostel--prompt-active-p)
      (evil-ghostel--reset-cursor-point)
    (evil-goto-line count)))


;; Insert / Append

(defun evil-ghostel-insert ()
  "Enter insert state at point, driving the shell cursor to match."
  (interactive)
  (cond
   ((not (evil-ghostel--prompt-active-p))
    (call-interactively #'evil-insert))
   ((not (ghostel-point-on-cursor-row-p))
    (when-let* ((target (ghostel-input-start-point)))
      (evil-ghostel-goto-input-position target))
    (evil-insert-state 1))
   (t
    (let* ((input-end (evil-ghostel--input-end))
           (target (if input-end (min (point) input-end) (point))))
      (evil-ghostel-goto-input-position target))
    (evil-insert-state 1))))

(defun evil-ghostel-insert-line ()
  "Move to the start of input on the current line, then enter insert."
  (interactive)
  (cond
   ((evil-ghostel--prompt-active-p)
    (when-let* ((target (ghostel-input-start-point)))
      (evil-ghostel-goto-input-position target))
    (evil-insert-state 1))
   ((evil-ghostel--line-mode-active-p)
    (goto-char (marker-position ghostel--line-input-start))
    (evil-insert-state 1))
   (t (call-interactively #'evil-insert-line))))

(defun evil-ghostel-append ()
  "Append after point, driving the shell cursor to match."
  (interactive)
  (cond
   ((not (evil-ghostel--prompt-active-p))
    (call-interactively #'evil-append))
   ((not (ghostel-point-on-cursor-row-p))
    (when-let* ((target (ghostel-input-start-point)))
      (evil-ghostel-goto-input-position target))
    (evil-insert-state 1))
   (t
    (let* ((cur (ghostel-cursor-point))
           (target
            (if (and cur (>= (point) cur)
                     (save-excursion
                       (goto-char cur)
                       (or (eolp) (looking-at-p "[ \t]"))))
                (point)
              (let ((input-end (evil-ghostel--input-end)))
                (min (1+ (point)) (or input-end (1+ (point))))))))
      (evil-ghostel-goto-input-position target))
    (evil-insert-state 1))))

(defun evil-ghostel-append-line ()
  "Move to the end of input on the current line, then enter insert."
  (interactive)
  (cond
   ((evil-ghostel--prompt-active-p)
    (when-let* ((target (evil-ghostel--input-end)))
      (evil-ghostel-goto-input-position target))
    (evil-insert-state 1))
   ((evil-ghostel--line-mode-active-p)
    (goto-char (marker-position ghostel--line-input-end))
    (evil-insert-state 1))
   (t (call-interactively #'evil-append-line))))


;; Delete

(evil-define-operator evil-ghostel-delete
  (beg end type register yank-handler)
  "Delete BEG..END through the terminal when editing live input.
Ranges are limited to the current input, including per-row handling for
block deletes.  Covers d, dd, x, and X."
  (interactive "<R><x><y>")
  (cond
   ((evil-ghostel--line-mode-active-p)
    (pcase-let ((`(,b ,e ,clamped-type)
                 (evil-ghostel--line-mode-clamp beg end type)))
      ;; Like `dd' on a buffer's last line, take the newline before it.
      (when (and (memq type '(line screen-line))
                 (= e ghostel--line-input-end)
                 (> b ghostel--line-input-start)
                 (eq (char-before b) ?\n))
        (setq b (1- b)))
      ;; A range the clamp emptied leaves the registers alone.
      (unless (and (= b e) (< beg end))
        (evil-delete b e clamped-type register yank-handler))))
   ((not (evil-ghostel--prompt-active-p))
    (evil-delete beg end type register yank-handler))
   (t
    (let* ((clamped (evil-ghostel--clamp beg end))
           (beg (car clamped))
           (end (cdr clamped)))
      (unless register
        (let ((text (filter-buffer-substring beg end)))
          (unless (string-match-p "\n" text)
            (evil-set-register ?- text))))
      (let ((evil-was-yanked-without-register nil))
        (evil-yank beg end type register yank-handler))
      (cond
       ((eq type 'block)
        (evil-apply-on-block #'evil-ghostel-delete-input-region beg end nil))
       (t (evil-ghostel-delete-input-region beg end)))))))

(evil-define-operator evil-ghostel-delete-line
  (beg end type register yank-handler)
  "Delete from point through end of line, PTY-routed in semi-char.
In visual state the range is expanded linewise (like `evil-delete-line');
otherwise routes through `evil-ghostel-delete' with END at line end.
Covers D."
  :motion nil
  :keep-visual t
  (interactive "<R><x><y>")
  (if (not (or (evil-ghostel--prompt-active-p)
               (evil-ghostel--line-mode-active-p)))
      (evil-delete-line beg end type register yank-handler)
    (let* ((beg (or beg (point)))
           (end (or end beg))
           (line-end (save-excursion (goto-char beg) (line-end-position))))
      (when (evil-visual-state-p)
        (unless (memq type '(line screen-line block))
          (let ((range (evil-expand beg end 'line)))
            (setq beg (evil-range-beginning range)
                  end (evil-range-end range)
                  type (evil-type range))))
        (evil-exit-visual-state))
      (cond
       ((eq type 'block)
        (evil-ghostel-delete beg end 'block register yank-handler))
       ((memq type '(line screen-line))
        (evil-ghostel-delete beg end type register yank-handler))
       (t
        (evil-ghostel-delete beg line-end type register yank-handler))))))

(evil-define-operator evil-ghostel-delete-char (beg end type register)
  "Delete the current character.  PTY-routed in semi-char."
  :motion evil-forward-char
  (interactive "<R><x>")
  (evil-ghostel-delete beg end type register))

(evil-define-operator evil-ghostel-delete-backward-char (beg end type register)
  "Delete the previous character.  PTY-routed in semi-char."
  :motion evil-backward-char
  (interactive "<R><x>")
  (evil-ghostel-delete beg end type register))


;; Change

(evil-define-operator evil-ghostel-change
  (beg end type register yank-handler delete-func)
  "Change BEG..END via the PTY then enter insert state.
PTY-routed in semi-char, else `evil-change'.  `evil-ghostel-insert'
drives the cursor itself, so empty ranges need no extra sync.
Covers c, cc, s."
  (interactive "<R><x><y>")
  (cond
   ((evil-ghostel--line-mode-active-p)
    (pcase-let ((`(,b ,e ,clamped-type)
                 (evil-ghostel--line-mode-clamp beg end type)))
      ;; In visual state `evil-insert' would jump to the selection start.
      (when (evil-visual-state-p)
        (evil-exit-visual-state))
      (goto-char b)
      (if (and (= b e) (< beg end))
          (evil-insert-state 1)
        (evil-change b e clamped-type register yank-handler delete-func))))
   ((not (evil-ghostel--prompt-active-p))
    (evil-change beg end type register yank-handler delete-func))
   (t
    (evil-ghostel-delete beg end type register yank-handler)
    (evil-ghostel-insert))))

(evil-define-operator evil-ghostel-change-line
  (beg end type register yank-handler)
  "Change from point through end of line.  PTY-routed in semi-char.

Covers C."
  :motion evil-end-of-line-or-visual-line
  (interactive "<R><x><y>")
  (cond
   ((evil-ghostel--line-mode-active-p)
    (evil-ghostel-change beg end type register yank-handler))
   ((not (evil-ghostel--prompt-active-p))
    (evil-change-line beg end type register yank-handler))
   (t
    (evil-ghostel-delete-line beg end type register yank-handler)
    (evil-ghostel-insert))))

(evil-define-operator evil-ghostel-substitute (beg end type register)
  "Substitute the next character.  Covers s."
  :motion evil-forward-char
  (interactive "<R><x>")
  (evil-ghostel-change beg end type register))

(evil-define-operator evil-ghostel-substitute-line
  (beg end register yank-handler)
  "Substitute the current line.  Covers S."
  :motion evil-line-or-visual-line
  :type line
  (interactive "<r><x>")
  (evil-ghostel-change beg end 'line register yank-handler))

;; Mark our change operator as a change so `cw' / `cW' stop at the end of
;; the word (vim's quirk) like `ce' / `cE', instead of eating the trailing
;; space like `dw'.
(add-to-list 'evil-change-commands 'evil-ghostel-change)


;; Replace

(evil-define-operator evil-ghostel-replace (beg end type char)
  "Replace BEG..END with CHAR via the PTY.  Covers r.
Reads CHAR with `evil-read-key' like `evil-replace', then deletes the
clamped range and pastes the replacement so the count matches."
  :motion evil-forward-char
  (interactive "<R>"
               (unwind-protect
                   (let ((evil-force-cursor 'replace))
                     (evil-refresh-cursor)
                     (list (evil-read-key)))
                 (evil-refresh-cursor)))
  (if (not (evil-ghostel--prompt-active-p))
      (evil-replace beg end type char)
    (when char
      (let* ((clamped (evil-ghostel--clamp beg end))
             (b (car clamped))
             (e (cdr clamped))
             (count (length (ghostel--filter-soft-wraps (buffer-substring b e)))))
        (when (> count 0)
          (evil-ghostel-replace-input-region b e (make-string count char)))))))


;; Paste

(defun evil-ghostel--do-paste (count register advance)
  "Bracketed-paste the register/kill text COUNT times at the cursor.
REGISTER selects the source register (nil = latest kill).  With ADVANCE,
send one right arrow first so the paste lands after the cursor cell —
unless at end-of-input, where a right arrow would accept a suggestion."
  (let ((text (if register (evil-get-register register) (current-kill 0)))
        (n (prefix-numeric-value count)))
    (when text
      (evil-ghostel-goto-input-position (point))
      (when advance
        (let ((ie (evil-ghostel--input-end)))
          (unless (and ie (>= (point) ie))
            (ghostel--send-encoded "right" ""))))
      (dotimes (_ n)
        (ghostel--paste-text text)))))

(defun evil-ghostel-paste-after (&optional count register yank-handler)
  "Paste after the cursor via bracketed paste COUNT times from REGISTER.
YANK-HANDLER is used by Evil outside live terminal input.  Covers p."
  (interactive (list current-prefix-arg evil-this-register))
  (if (evil-ghostel--prompt-active-p)
      (evil-ghostel--do-paste count register t)
    (evil-paste-after count register yank-handler)))

(defun evil-ghostel-paste-before (&optional count register yank-handler)
  "Paste before the cursor via bracketed paste COUNT times from REGISTER.
YANK-HANDLER is used by Evil outside live terminal input.  Covers P."
  (interactive (list current-prefix-arg evil-this-register))
  (if (evil-ghostel--prompt-active-p)
      (evil-ghostel--do-paste count register nil)
    (evil-paste-before count register yank-handler)))


;; Undo / Redo

(defun evil-ghostel-undo (count)
  "Send Ctrl-_ (readline undo) COUNT times.  Covers u."
  (interactive "p")
  (if (not (evil-ghostel--prompt-active-p))
      (evil-undo count)
    (dotimes (_ (or count 1))
      (ghostel--send-encoded "_" "ctrl"))))

(defun evil-ghostel-redo (count)
  "Run Evil redo COUNT times when not editing live terminal input."
  (interactive "p")
  (if (not (evil-ghostel--prompt-active-p))
      (evil-redo count)
    (message "Redo not supported in terminal")))


;; Keymap and insert-state Ctrl passthrough

(defvar evil-ghostel-mode-map (make-sparse-keymap)
  "Keymap for `evil-ghostel-mode'.
Bindings for normal/visual editing commands and insert-state Ctrl
passthrough are installed via `evil-define-key*'.")

(defconst evil-ghostel--ctrl-passthrough-keys
  '("a" "b" "d" "e" "f" "k" "l" "n" "o" "p" "q" "r" "s" "t" "u" "v" "w" "y")
  "Ctrl+key combinations to pass through to the terminal in insert state.
These have standard readline/zle bindings that evil's insert-state commands
would otherwise shadow.  Mirrors vterm's set but leaves `C-z' to evil,
keeping `evil-emacs-state' reachable.")

(defun evil-ghostel--fallback-key (keys)
  "Run KEYS's binding from the local map, else evil's insert-state map.
Lets line mode's own bindings win over evil's insert-state defaults when
PTY passthrough is inactive.  KEYS is a key vector."
  (let* ((local (current-local-map))
         (cmd (or (and local (lookup-key local keys))
                  (lookup-key evil-insert-state-map keys))))
    (when (commandp cmd)
      (call-interactively cmd))))

(defun evil-ghostel--passthrough-ctrl (key)
  "Send Ctrl+KEY to the terminal PTY, else fall back to evil's binding.
Off semi-char the local map wins first, so line mode's own \\`C-a' →
`ghostel-beginning-of-input-or-line' beats evil's default."
  (if (evil-ghostel--terminal-live-p)
      (ghostel--send-encoded key "ctrl")
    (evil-ghostel--fallback-key (kbd (concat "C-" key)))))

(dolist (key evil-ghostel--ctrl-passthrough-keys)
  (let ((k key))
    (evil-define-key* 'insert evil-ghostel-mode-map
                      (kbd (concat "C-" k))
                      (defalias (intern (format "evil-ghostel--passthrough-ctrl-%s" k))
                        (lambda ()
                          (interactive)
                          (evil-ghostel--passthrough-ctrl k))
                        (format "Send C-%s to the terminal or fall back to evil." k)))))

(defun evil-ghostel--passthrough-delete ()
  "Forward-delete in the terminal in semi-char, else fall back to evil.
Evil binds the delete key to `delete-char', which would edit buffer text
rather than forward-delete in the shell."
  (interactive)
  (if (evil-ghostel--terminal-live-p)
      (ghostel--send-encoded "delete" "")
    (evil-ghostel--fallback-key (kbd "<delete>"))))

(evil-define-key* 'insert evil-ghostel-mode-map
                  (kbd "<delete>") #'evil-ghostel--passthrough-delete)

;; Editing operators in normal + visual.  Bindings remap the evil-* command
;; (not literal keys) so user remappings flow through to our PTY variants.
;; Basic motions (h l w b e $ 0) stay vanilla Evil; the operators clamp
;; their range via `evil-ghostel--clamp', trimming overshoot at the operator.
(evil-define-key* '(normal visual) evil-ghostel-mode-map
                  [remap evil-delete]               #'evil-ghostel-delete
                  [remap evil-delete-line]          #'evil-ghostel-delete-line
                  [remap evil-delete-char]          #'evil-ghostel-delete-char
                  [remap evil-delete-backward-char] #'evil-ghostel-delete-backward-char
                  [remap evil-change]               #'evil-ghostel-change
                  [remap evil-change-line]          #'evil-ghostel-change-line
                  [remap evil-substitute]           #'evil-ghostel-substitute
                  [remap evil-change-whole-line]    #'evil-ghostel-substitute-line
                  [remap evil-replace]              #'evil-ghostel-replace
                  [remap evil-paste-after]          #'evil-ghostel-paste-after
                  [remap evil-paste-before]         #'evil-ghostel-paste-before
                  [remap evil-undo]                 #'evil-ghostel-undo
                  [remap evil-redo]                 #'evil-ghostel-redo)

;; Insert/append are normal-only (visual has its own behaviour for `i').
(evil-define-key* 'normal evil-ghostel-mode-map
                  [remap evil-insert]               #'evil-ghostel-insert
                  [remap evil-insert-line]          #'evil-ghostel-insert-line
                  [remap evil-append]               #'evil-ghostel-append
                  [remap evil-append-line]          #'evil-ghostel-append-line
                  [remap evil-next-line]            #'evil-ghostel-next-line
                  [remap evil-goto-line]            #'evil-ghostel-goto-cursor
                  "[["                              #'ghostel-previous-prompt
                  "]]"                              #'ghostel-next-prompt)

;; `^' / `<home>' and `$' are the input-aware edges of the line, reachable in
;; every state that can take a motion so `d^' / `d$' and visual `^' / `$' stop
;; at the input boundaries too.  `0' and other basic motions stay vanilla Evil.
(evil-define-key* '(normal visual operator motion) evil-ghostel-mode-map
                  [remap evil-first-non-blank]      #'evil-ghostel-first-non-blank
                  [home]                            #'evil-ghostel-first-non-blank
                  [remap evil-end-of-line]          #'evil-ghostel-end-of-line)


;; ESC routing: terminal vs evil

(defvar-local evil-ghostel--escape-mode nil
  "Buffer-local override for ESC routing.
Initialized from `evil-ghostel-escape' when the minor mode turns on.
Valid values: `auto', `terminal', `evil'.")

(defvar evil-ghostel--escape-hint-shown nil
  "Non-nil after the one-time hint about ESC routing has been shown.")

(defconst evil-ghostel--escape-modes '(auto terminal evil)
  "Prefix-argument order (1/2/3) for `evil-ghostel-toggle-send-escape'.")

(defun evil-ghostel--escape ()
  "Dispatch insert-state ESC based on `evil-ghostel--escape-mode'.
Terminal-bound ESC runs through `ghostel--on-user-input'.  Falling back to
evil uses `evil-force-normal-state' when the `evil-insert-state-map'
binding is missing or a chord prefix (e.g. `evil-escape''s `jk'), so the
keystroke is never dropped."
  (interactive)
  (let* ((mode evil-ghostel--escape-mode)
         (to-terminal (or (eq mode 'terminal)
                          (and (eq mode 'auto)
                               (ghostel-alt-screen-p)))))
    (if to-terminal
        (progn
          (ghostel--on-user-input)
          (ghostel--send-encoded "escape" "")
          (when (and (eq mode 'auto) (not evil-ghostel--escape-hint-shown))
            (setq evil-ghostel--escape-hint-shown t)
            (message (substitute-command-keys
                      "ESC sent to the terminal app (alt-screen); \
\\[evil-ghostel-toggle-send-escape] routes it to evil instead"))))
      (let ((cmd (lookup-key evil-insert-state-map (kbd "<escape>"))))
        (call-interactively (if (commandp cmd) cmd #'evil-force-normal-state))))))

(defun evil-ghostel-toggle-send-escape (&optional arg)
  "Toggle or set the ESC routing mode for the current buffer.
Without ARG, toggle: from `auto' switch to whichever mode differs from
auto's current effect (`evil' while an alt-screen app runs, `terminal'
otherwise); from an explicit mode switch back to `auto'.  With numeric
prefix 1/2/3 set `auto'/`terminal'/`evil'; other prefixes signal a
`user-error'.  The mode is buffer-local; see `evil-ghostel-escape' for
the default."
  (interactive "P")
  (let ((target
         (cond (arg
                (let ((n (prefix-numeric-value arg)))
                  (or (and (> n 0) (nth (1- n) evil-ghostel--escape-modes))
                      (user-error
                       "Invalid prefix %d; use 1 (auto), 2 (terminal), or 3 (evil)"
                       n))))
               ((eq evil-ghostel--escape-mode 'auto)
                (if (ghostel-alt-screen-p) 'evil 'terminal))
               (t 'auto))))
    (setq evil-ghostel--escape-mode target)
    (if (eq target 'auto)
        (message "evil-ghostel ESC mode: auto (now → %s)"
                 (if (ghostel-alt-screen-p) 'terminal 'evil))
      (message "evil-ghostel ESC mode: %s" target))))

(evil-define-key* 'insert evil-ghostel-mode-map
                  (kbd "<escape>") #'evil-ghostel--escape)

(define-key evil-ghostel-mode-map (kbd "C-c C-r")
            #'evil-ghostel-toggle-send-escape)

;; The <escape> function-key event exists on GUI frames, on ttys with
;; the kitty keyboard protocol (kkp.el), and on legacy ttys in ghostel
;; terminal-input buffers via ghostel's lone-ESC `input-decode-map'
;; filter.  Fast C-c M-... chords still decode as meta there: the
;; filter sees the pending follow-up byte and leaves ESC alone.
(define-key evil-ghostel-mode-map (kbd "C-c <escape>")
            #'evil-force-normal-state)


;; evil-escape

(defun evil-ghostel--evil-escape-skip-insert ()
  "Return nil in ghostel buffers, gating `evil-escape--insert'.
Its speculative first-key preview would be forwarded to the PTY by the
foreign-edit interceptor before evil-escape can revert it, leaking the key
to the shell; without the preview the chord still works via `read-event'."
  (not (derived-mode-p 'ghostel-mode)))

(advice-add 'evil-escape--insert :before-while
            #'evil-ghostel--evil-escape-skip-insert)


;; Minor mode

(defvar-local evil-ghostel--saved-syntax-table nil
  "Syntax table that was current before `evil-ghostel-syntax-table' replaced it.
Non-nil only while the evil table is installed in this buffer.")

(defun evil-ghostel--install-word-boundaries ()
  "Realize and install `evil-ghostel-syntax-table' in the current buffer.
No-op outside `ghostel-mode' buffers, when `evil-ghostel-word-boundaries'
is nil, or when the table is already installed."
  (let ((boundaries (default-value 'evil-ghostel-word-boundaries)))
    (when (and (derived-mode-p 'ghostel-mode)
               (stringp boundaries)
               (not evil-ghostel--saved-syntax-table))
      (ghostel--realize-word-boundaries evil-ghostel-syntax-table boundaries)
      (setq evil-ghostel--saved-syntax-table (syntax-table))
      (set-syntax-table evil-ghostel-syntax-table))))

(defun evil-ghostel--restore-word-boundaries ()
  "Restore the syntax table that was current before the evil table."
  (when evil-ghostel--saved-syntax-table
    (set-syntax-table evil-ghostel--saved-syntax-table)
    (setq evil-ghostel--saved-syntax-table nil)))

(defun evil-ghostel--any-active-elsewhere-p (except-buffer)
  "Return non-nil if any buffer but EXCEPT-BUFFER has `evil-ghostel-mode' on.
Decides whether the global advice can be removed on the last disable."
  (catch 'found
    (dolist (b (buffer-list))
      (when (and (not (eq b except-buffer))
                 (buffer-local-value 'evil-ghostel-mode b))
        (throw 'found t)))))

;;;###autoload
(define-minor-mode evil-ghostel-mode
  "Minor mode for Evil integration in ghostel terminal buffers.
Binds Evil operators to terminal-aware variants and keeps point aligned
with the terminal cursor across Evil state transitions.

Enabling installs global advice while any buffer has the mode enabled."
  :lighter nil
  :keymap evil-ghostel-mode-map
  (if evil-ghostel-mode
      (progn
        (setq evil-ghostel--escape-mode evil-ghostel-escape)
        (evil-ghostel--escape-stay)
        ;; Evil owns selection here (visual state + the visual operators), so
        ;; opt this buffer out of ghostel's keyboard-mark->copy-mode switch:
        ;; otherwise `v' activates the mark and `ghostel--mark-activated' flips
        ;; the buffer to copy mode before Evil's terminal-aware operators run.
        ;; Mouse selection stays governed by `ghostel-mouse-drag-input-mode',
        ;; so it still picks its own mode.
        (setq-local ghostel-mark-activation-input-mode nil)
        ;; Visual and operator states keep the values of the state they
        ;; were entered from.
        (dolist (hook evil-ghostel--switch-hooks)
          (add-hook hook #'evil-ghostel--sync-readonly-switches nil t))
        (evil-ghostel--sync-readonly-switches)
        (evil-ghostel--install-word-boundaries)
        (add-hook 'evil-insert-state-entry-hook
                  #'evil-ghostel--insert-state-entry nil t)
        ;; Reuse the insert-state sync when entering emacs-state — both
        ;; states expect point to follow the terminal cursor.
        (add-hook 'evil-emacs-state-entry-hook
                  #'evil-ghostel--insert-state-entry nil t)
        ;; Let normal/visual/operator/motion-state navigation roam point off
        ;; the live cursor without the per-redraw anchor snapping it back.
        ;; Late, so that another function's full veto wins over `keep-point'.
        (add-hook 'ghostel-inhibit-anchor-functions
                  #'evil-ghostel--anchor-inhibit 90 t)
        (add-hook 'ghostel-readonly-enter-hook
                  #'evil-ghostel--readonly-enter nil t)
        (advice-add 'ghostel--redraw :around #'evil-ghostel--around-redraw)
        (advice-add 'ghostel--apply-cursor-style :around
                    #'evil-ghostel--override-cursor-style)
        (evil-refresh-cursor)
        ;; Evil caches the active keymaps per buffer.
        (when (bound-and-true-p evil-local-mode)
          (evil-normalize-keymaps)))
    (remove-hook 'evil-insert-state-entry-hook
                 #'evil-ghostel--insert-state-entry t)
    (remove-hook 'evil-emacs-state-entry-hook
                 #'evil-ghostel--insert-state-entry t)
    (remove-hook 'ghostel-inhibit-anchor-functions
                 #'evil-ghostel--anchor-inhibit t)
    (remove-hook 'ghostel-readonly-enter-hook
                 #'evil-ghostel--readonly-enter t)
    (dolist (hook evil-ghostel--switch-hooks)
      (remove-hook hook #'evil-ghostel--sync-readonly-switches t))
    (kill-local-variable 'ghostel-mark-activation-input-mode)
    (kill-local-variable 'ghostel-prompt-navigation-input-mode)
    (kill-local-variable 'ghostel-point-leave-input-mode)
    (evil-ghostel--restore-word-boundaries)
    (kill-local-variable 'evil-ghostel--saved-syntax-table)
    (unless (evil-ghostel--any-active-elsewhere-p (current-buffer))
      (advice-remove 'ghostel--redraw #'evil-ghostel--around-redraw)
      (advice-remove 'ghostel--apply-cursor-style
                     #'evil-ghostel--override-cursor-style))))

(provide 'evil-ghostel)
;;; evil-ghostel.el ends here
