;;; ghostel-links.el --- Hyperlinks and link detection for ghostel -*- lexical-binding: t; -*-

;; Author: Daniel Kraus <daniel@kraus.my>
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Everything that turns terminal output into navigable links:
;;
;; - `ghostel-link-map', opening links (OSC 8, `fileref:', URLs), and
;;   hyperlink navigation (`ghostel-next-hyperlink' and friends).
;; - Plain-text URL and file:line detection over logical lines: rows the
;;   terminal soft-wrapped are joined before matching, and every row of a
;;   match carries the whole target.
;; - thing-at-point providers, a `file-name-at-point-functions' member,
;;   and `ghostel-find-file-at-point', so `thing-at-point', embark,
;;   the find-file `M-n' default, and ffap-style commands see whole
;;   targets across soft-wrapped rows.
;;
;; `ghostel.el' requires this file (the renderer attaches
;; `ghostel-link-map' to OSC 8 spans) and calls `ghostel-links-setup'
;; from its mode setup.

;;; Code:

(require 'cl-lib)
(require 'compat)
(require 'seq)
(require 'text-property-search)
(require 'thingatpt)

(declare-function ghostel--enter-readonly-input-mode "ghostel")
(declare-function ghostel--file-uri-decode "ghostel" (path))
(declare-function ghostel-local-host-p "ghostel" (host))
(declare-function ghostel--tramp-path "ghostel" (host path))
(declare-function ghostel--windows-local-path "ghostel" (path))
(defvar ghostel--input-mode)
(defvar ghostel--cursor-char-pos)


;;; Options

(defcustom ghostel-enable-url-detection t
  "Make plain-text http(s) URLs in terminal output clickable."
  :type 'boolean
  :group 'ghostel)

(defcustom ghostel-enable-file-detection t
  "Make file:line[:col] references in terminal output clickable.
Off while `default-directory' is remote: each candidate would cost a
TRAMP round trip per redraw."
  :type 'boolean
  :group 'ghostel)

(defcustom ghostel-plain-link-detection-delay 0.1
  "Delay in seconds before a redraw's plain-text link detection runs.
Redraws within the delay share one scan; a value of 0 scans after every redraw.
OSC 8 hyperlinks are applied during the redraw itself."
  :type 'number
  :group 'ghostel)

(defcustom ghostel-file-detection-path-regex
  "[~[:alnum:]_.-]*/[^] \t\n\r:\"<>(){}[`']*[^] \t\n\r:\"<>(){}[`'.,;!?]"
  "Regex matching the PATH portion of a file:line[:col] reference.
Ghostel adds the leading boundary anchor and the `:LINE[:COL]' tail,
so the value must contain neither.  The final class excludes sentence
punctuation so a path ending a sentence links without the mark.
A match is resolved against `default-directory' and linked only if the file
exists; every distinct match costs a `file-exists-p' per scan, so a pattern
broad enough to match a bare `file.go' is expensive on slow filesystems.
Avoid unbounded backtracking: the scan covers every changed region."
  :type 'regexp
  :group 'ghostel)

(defconst ghostel--file-detection-leading-anchor
  "\\(?:^\\|[^[:alnum:]_./~-]\\)"
  "Fixed anchor placed before `ghostel-file-detection-path-regex'.")

(defconst ghostel--file-detection-tail
  "\\(?::[0-9]+\\(?::[0-9]+\\)?\\)?"
  "Fixed optional `:LINE[:COL]' tail.")

(defconst ghostel--url-regex
  (let ((chars "[^ \t\n\r\"<>()]")
        (group "([^ \t\n\r\"<>()]*)"))
    (concat "https?://" chars "*\\(?:" group chars "*\\)*"
            "\\(?:[^ \t\n\r\"<>.,;:!?()]\\|" group "\\)"))
  "Regex matching a plain-text http(s) URL.
A balanced `(...)' group is part of the URL, so a trailing `)' closing
one is kept while an unbalanced one, as in `(see https://x)', is not.")

(defconst ghostel--file-colon-location-regex
  ":\\([0-9]+\\)\\(?::\\([0-9]+\\)\\)?\\'"
  "Match a trailing `:LINE[:COL]' location (groups 1-2).")

(defconst ghostel--fileref-regex
  (concat "\\`fileref:\\(.*?\\)"
          "\\(?:" ghostel--file-colon-location-regex "\\)?\\'")
  "Match a `fileref:' URI into path (group 1), line (2), and column (3).")

(defconst ghostel--file-line-fragment-regex
  (concat "#L?\\([0-9]+\\)\\(?:C\\([0-9]+\\)\\)?"
          "\\(?:-L?\\([0-9]+\\)\\(?:C[0-9]+\\)?\\)?\\'")
  "Match a trailing file line fragment: line, column, end line (groups 1-3).")

(defconst ghostel--file-uri-regex
  (concat "\\`file://\\([^/]*\\)\\(/.*?\\)"
          "\\(?:" ghostel--file-line-fragment-regex "\\)?\\'")
  "Match a `file://' URI: host, path, line, column, end line (groups 1-5).
A `#' that does not start a trailing line fragment stays in the path.")


;;; Internal state

(defvar-local ghostel--link-id-counter 0
  "Source of `ghostel-link-id' values for detected multi-row links.
Counts up so an id stays unique after scrollback eviction shifts
buffer positions.")

(defvar-local ghostel--plain-link-detection-timer nil
  "Timer for delayed redraw-triggered plain-text link detection.")

(defvar-local ghostel--plain-link-detection-begin nil
  "Queued start bound for redraw-triggered plain-text link detection.
A marker: scrollback eviction deletes from the buffer start between
the queue and the scan, which would leave a plain position pointing
at unrelated text.")

(defvar-local ghostel--plain-link-detection-end nil
  "Queued end bound for redraw-triggered plain-text link detection.
A marker, for the reason given at `ghostel--plain-link-detection-begin'.")

(defvar ghostel--inhibit-active-line-skip nil
  "When non-nil, `ghostel--detect-urls' scans the cursor's line too.
That line is normally the prompt being typed at; a terminal that has
exited has no prompt, and its last row is output.")

(defconst ghostel--link-detection-chunk 100000
  "Characters `ghostel--run-queued-plain-link-detection' scans per tick.
One redraw can materialize megabytes; scanning it all would block Emacs.")


;;; Hyperlinks (OSC 8)

(defvar-keymap ghostel-link-map
  :doc "Keymap for clickable hyperlinks in ghostel buffers.
RET is not bound here, so a misdetected link inside a typed command
in semi-char/char mode never hijacks the key away from the PTY."
  "<mouse-1>" #'ghostel-open-link-at-click
  "<mouse-2>" #'ghostel-open-link-at-click)

(defun ghostel--uri-at-pos (pos)
  "Return the URI string stored in POS's `help-echo', or nil."
  (let ((uri (get-text-property pos 'help-echo)))
    (and (stringp uri) uri)))

(defun ghostel--eldoc-link (callback &rest _)
  "Report the hyperlink URI at point via eldoc CALLBACK.
For `eldoc-documentation-functions'."
  (when-let* (((eq (get-text-property (point) 'keymap) ghostel-link-map))
              (uri (ghostel--uri-at-pos (point)))
              (link (if (string-prefix-p "fileref:" uri)
                        (substring uri (length "fileref:"))
                      uri)))
    (funcall callback link :thing "Link" :face 'link)))

(defun ghostel--goto-file-location (line col &optional end-line)
  "Go to 1-based digit strings LINE and COL in the current buffer.
An END-LINE also marks the lines from LINE to END-LINE as the region."
  (when line
    (let ((start (max 1 (string-to-number line)))
          (end (and end-line (max 1 (string-to-number end-line)))))
      (deactivate-mark)
      (goto-char (point-min))
      (forward-line (1- (if end (min start end) start)))
      (when end
        (save-excursion
          (forward-line (1+ (abs (- end start))))
          (push-mark nil t t)))
      (when col (move-to-column (max 0 (1- (string-to-number col))))))))

(defun ghostel--open-file-at (file line col &optional end-line)
  "Open existing FILE in another window at LINE and COL.
END-LINE optionally marks a line range, as in `ghostel--goto-file-location'."
  (when (file-exists-p file)
    (find-file-other-window file)
    (ghostel--goto-file-location line col end-line)))

(defun ghostel--open-bare-file (target)
  "Open bare OSC 8 file TARGET on the terminal's host.
Parse any location suffix before percent-decoding the path."
  (unless (string-empty-p target)
    (let* ((suffix (or (string-match ghostel--file-line-fragment-regex target 1)
                       (string-match ghostel--file-colon-location-regex target 1)))
           (line (and suffix (match-string 1 target)))
           (col (and suffix (match-string 2 target)))
           (end-line (and suffix (match-string 3 target)))
           (file (ghostel--file-uri-decode (substring target 0 suffix))))
      (when file
        ;; `expand-file-name' alone resolves an absolute name locally.
        (let ((remote (file-remote-p default-directory)))
          (ghostel--open-file-at
           (expand-file-name
            (cond ((not (file-name-absolute-p file)) file)
                  (remote (concat remote file))
                  ((eq system-type 'windows-nt) (ghostel--windows-local-path file))
                  (t file)))
           line col end-line))))))

(defun ghostel--open-link (url)
  "Open URL by scheme.
`fileref:' and `file://' open in another window, a fileref at its line and
column, a file URI at its `#23', `#L23', `#L23C5' or `#L23-L42' fragment,
marking a line range.  A file URI opens even when the file does not exist;
without a host or with `localhost', it opens on the host of `default-directory'.
A bare path resolves against `default-directory' and accepts `:LINE[:COL]'
or the same line fragments as file URIs.  Use `%3A' or `%23' for a literal
`:' or `#' that would otherwise start a location suffix.
Anything else goes to `browse-url'."
  (when (stringp url)
    (cond
     ((string-match ghostel--fileref-regex url)
      (ghostel--open-file-at (match-string 1 url)
                             (match-string 2 url) (match-string 3 url)))
     ((string-match ghostel--file-uri-regex url)
      (let* ((host (downcase (match-string 1 url)))
             (path (match-string 2 url))
             (line (match-string 3 url))
             (col (match-string 4 url))
             (end-line (match-string 5 url))
             (file (ghostel--file-uri-decode path))
             (remote (file-remote-p default-directory)))
        (when file
          (find-file-other-window
           (cond ((not (ghostel-local-host-p host))
                  (ghostel--tramp-path host file))
                 ((and remote (member host '("" "localhost")))
                  (concat remote file))
                 ((eq system-type 'windows-nt)
                  (ghostel--windows-local-path file))
                 (t file)))
          (ghostel--goto-file-location line col end-line))))
     ;; A Windows drive letter is not a scheme, nor is NAME:LINE[:COL].
     ((and (not (file-name-absolute-p url))
           (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" url)
           (not (string-match-p (concat "\\`[^:/]+" ghostel--file-colon-location-regex)
                                url)))
      (browse-url url))
     (t (ghostel--open-bare-file url)))))

(defun ghostel-open-link-at-click (event)
  "Open the hyperlink at the mouse click EVENT position."
  (interactive "e")
  (ghostel--open-link (ghostel--uri-at-pos (posn-point (event-start event)))))

(defun ghostel-open-link-at-point ()
  "Open the hyperlink at point."
  (interactive)
  (ghostel--open-link (ghostel--uri-at-pos (point))))

(defun ghostel--find-link-1 (direction from)
  "Return the start of the next/previous hyperlink from FROM, or nil.
DIRECTION is `next' or `previous'.

Treats runs sharing a `ghostel-link-id' as one logical link: if FROM is
inside such a run, other runs with that id are skipped; for `previous',
the result is walked back to the earliest same-id run so a wrapped URL
lands at its start, not its last chunk."
  (let ((search-fn (if (eq direction 'next)
                       #'text-property-search-forward
                     #'text-property-search-backward))
        (skip-id (get-text-property from 'ghostel-link-id)))
    (save-excursion
      (goto-char from)
      (catch 'found
        (while-let ((match (funcall search-fn 'help-echo nil
                                    (lambda (_ v) v) t)))
          (let* ((pos (prop-match-beginning match))
                 (id (get-text-property pos 'ghostel-link-id)))
            (unless (and skip-id (equal skip-id id))
              (when (and (eq direction 'previous) id)
                (catch 'walked
                  (while-let ((earlier (text-property-search-backward
                                        'help-echo nil
                                        (lambda (_ v) v) t)))
                    (let ((earlier-pos (prop-match-beginning earlier)))
                      (if (equal id (get-text-property
                                     earlier-pos 'ghostel-link-id))
                          (setq pos earlier-pos)
                        (throw 'walked nil))))))
              (throw 'found pos))))))))

(defun ghostel--find-next-link (from)
  "Return start position of the first hyperlink after FROM, or nil.
A hyperlink is any region with a non-nil `help-echo' property."
  (ghostel--find-link-1 'next from))

(defun ghostel--find-previous-link (from)
  "Return start position of the first hyperlink before FROM, or nil."
  (ghostel--find-link-1 'previous from))

(defun ghostel--goto-hyperlink (direction)
  "Jump to the next/previous hyperlink.  DIRECTION is `next' or `previous'.
Wraps around when no link is found in the requested direction.
Signals `user-error' if the buffer has no hyperlinks at all."
  (let ((target (ghostel--find-link-1 direction (point))))
    (unless target
      (let ((wrap-from (if (eq direction 'next) (point-min) (point-max))))
        (setq target (ghostel--find-link-1 direction wrap-from))
        (when target (message "Wrapped"))))
    (if target
        (goto-char target)
      (user-error "No hyperlinks in buffer"))))

(defun ghostel-next-hyperlink (&optional n)
  "Enter `ghostel-readonly-default-mode' and move to the Nth next hyperlink.
Wraps to `point-min' when no link follows point."
  (interactive "p")
  (unless (memq ghostel--input-mode '(copy emacs))
    (ghostel--enter-readonly-input-mode 'default))
  (dotimes (_ (or n 1))
    (ghostel--goto-hyperlink 'next)))

(defun ghostel-previous-hyperlink (&optional n)
  "Enter `ghostel-readonly-default-mode' and move to the Nth previous hyperlink.
Wraps to `point-max' when no link precedes point."
  (interactive "p")
  (unless (memq ghostel--input-mode '(copy emacs))
    (ghostel--enter-readonly-input-mode 'default))
  (dotimes (_ (or n 1))
    (ghostel--goto-hyperlink 'previous)))

(eldoc-add-command #'ghostel-next-hyperlink #'ghostel-previous-hyperlink)

(defvar-keymap ghostel-hyperlink-repeat-map
  :doc "Repeat map for `ghostel-next-hyperlink' / `ghostel-previous-hyperlink'.
Active after either command when `repeat-mode' is enabled, so a
bare \\`n'/\\`p' or \\`C-n'/\\`C-p' keeps navigating."
  :repeat t
  "n"   #'ghostel-next-hyperlink
  "p"   #'ghostel-previous-hyperlink
  "C-n" #'ghostel-next-hyperlink
  "C-p" #'ghostel-previous-hyperlink)

(defconst ghostel--soft-wrap-row-limit 50
  "How many rows `ghostel--detect-urls' joins into one logical line.
Output like a minified JSON blob is a single line megabytes long;
joining all of it would cost more than any link is worth, and would hand the
patterns a match candidate long enough to overflow the regexp matcher.
Past the limit a row break is kept and joining starts over,
so a link straddling that break resolves to one side of it.")

(defun ghostel--soft-wrap-line-beginning (pos limit)
  "Return the start of POS's logical line, crossing soft-wrap newlines.
A line the terminal split to fit its width continues on the next
buffer line; the newline between them carries `ghostel-wrap'.
LIMIT caps how many rows the search walks back."
  (save-excursion
    (goto-char pos)
    (beginning-of-line)
    (let ((rows 0))
      (while (and (< rows limit)
                  (> (point) (point-min))
                  (get-text-property (1- (point)) 'ghostel-wrap))
        (forward-line -1)
        (setq rows (1+ rows))))
    (point)))

(defun ghostel--soft-wrap-line-end (pos limit)
  "Return the end of POS's logical line, crossing soft-wrap newlines.
LIMIT caps how many rows the search walks forward."
  (save-excursion
    (goto-char pos)
    (end-of-line)
    (let ((rows 0))
      (while (and (< rows limit)
                  (get-text-property (point) 'ghostel-wrap))
        (forward-line 1)
        (end-of-line)
        (setq rows (1+ rows))))
    (point)))

(defun ghostel--wrap-joined-region (begin end limit)
  "Return (STRING . CHUNKS) for BEGIN..END with soft-wrap newlines removed.
STRING is the region's text as the terminal program wrote it, so a
value split across rows matches as one token.  CHUNKS maps it back:
a vector of (STRING-OFFSET . BUFFER-POS) pairs, one per row, ascending.

LIMIT caps the rows joined into one logical line; a hard newline in
the region starts a new line and resets the count."
  (let ((chunks nil)
        (parts nil)
        (offset 0)
        (rows 0)
        (pos begin))
    (while (< pos end)
      (let* ((wrap (text-property-not-all pos end 'ghostel-wrap nil))
             (wrapped (and wrap (eq (char-after wrap) ?\n)))
             (join (and wrapped (< rows limit)))
             (piece (buffer-substring-no-properties
                     pos (cond (join wrap)
                               (wrapped (1+ wrap))
                               (t end)))))
        (push (cons offset pos) chunks)
        (push piece parts)
        ;; A hard newline inside PIECE ended the logical line the count was
        ;; for; the row being joined now is the first of a new one.
        (setq rows (cond ((not join) 0)
                         ((string-search "\n" piece) 1)
                         (t (1+ rows)))
              offset (+ offset (length piece))
              pos (if wrapped (1+ wrap) end))))
    (cons (string-join (nreverse parts))
          (vconcat (nreverse chunks)))))

(defun ghostel--wrap-offset-to-pos (offset chunks)
  "Return the buffer position for STRING OFFSET given CHUNKS.
CHUNKS is the map returned by `ghostel--wrap-joined-region'.
Binary search, so a region with thousands of rows stays cheap to map."
  (unless (zerop (length chunks))
    (let ((low 0)
          (high (1- (length chunks))))
      (while (< low high)
        (let ((mid (/ (+ low high 1) 2)))
          (if (<= (car (aref chunks mid)) offset)
              (setq low mid)
            (setq high (1- mid)))))
      (let ((chunk (aref chunks low)))
        (+ (cdr chunk) (- offset (car chunk)))))))

(defun ghostel--wrap-fragments (beg end)
  "Return the buffer ranges covering BEG..END, split at soft-wrap newlines.
Each element is a (START . STOP) cons; the wrap newlines themselves
are left out so link properties never cover a row break."
  (let ((fragments nil)
        (pos beg))
    (while (< pos end)
      (let ((wrap (text-property-not-all pos end 'ghostel-wrap nil)))
        (if (and wrap (eq (char-after wrap) ?\n))
            (progn
              (when (< pos wrap) (push (cons pos wrap) fragments))
              (setq pos (1+ wrap)))
          (push (cons pos end) fragments)
          (setq pos end))))
    (nreverse fragments)))

(defun ghostel--range-overlaps-p (beg end ranges)
  "Non-nil when BEG..END overlaps any (START . STOP) cons in RANGES."
  (seq-find (lambda (range) (and (< beg (cdr range)) (> end (car range))))
            ranges))

(defun ghostel--linkify (fragments uri raw)
  "Mark FRAGMENTS as a hyperlink to URI.
FRAGMENTS is the buffer ranges of one match, as `ghostel--wrap-fragments'
returns them.  RAW is the text the match was made of, kept so a later
scan can tell this link from one whose text has since changed.
A range broken by soft wraps is marked one row at a time, with a
shared `ghostel-link-id' so link navigation treats the rows as one
link.  The id is a cons, which never `equal's an OSC 8 id (those
are strings or integers)."
  (let ((props (list 'help-echo uri
                     'mouse-face 'highlight
                     'keymap ghostel-link-map
                     'ghostel-link-text raw
                     'ghostel-link-id (cons 'ghostel-detected
                                            (cl-incf ghostel--link-id-counter)))))
    (pcase-dolist (`(,start . ,stop) fragments)
      (add-text-properties start stop props))))

(defun ghostel--detected-link-p (pos)
  "Non-nil when the link at POS is one this scan attached earlier."
  (eq (car-safe (get-text-property pos 'ghostel-link-id)) 'ghostel-detected))

(defun ghostel--foreign-link-p (beg end)
  "Non-nil when BEG..END overlaps a link this scan did not attach.
An OSC 8 span keeps its own target even where a path pattern also
matches, so the whole range is checked, not just its first cell."
  (let ((pos beg)
        (foreign nil))
    (while (and (not foreign) (< pos end))
      (let ((echo (get-text-property pos 'help-echo)))
        (when (and echo (not (ghostel--detected-link-p pos)))
          (setq foreign t))
        (setq pos (next-single-property-change pos 'help-echo nil end))))
    foreign))

(defun ghostel--skip-match-p (fragments raw active-bounds)
  "Return non-nil if the link over FRAGMENTS should not be applied.
RAW is the match's text, ACTIVE-BOUNDS the (BOL . EOL) of the cursor's line,
or nil to scan it too.  Skips an OSC 8 span, the prompt, the cursor's line,
and a link already covering this same text.  A partly marked or changed match
is re-applied: the renderer repaints only changed rows, so the other rows of
a wrapped link would otherwise keep a stale target.
The test is on text, not target, so a `cd' leaves existing links as they are."
  (let ((skip nil)
        (current t))
    (pcase-dolist (`(,start . ,stop) fragments)
      (when (or (get-text-property start 'ghostel-prompt)
                (and active-bounds
                     (>= start (car active-bounds))
                     (<= start (cdr active-bounds)))
                (ghostel--foreign-link-p start stop))
        (setq skip t))
      (unless (and (ghostel--detected-link-p start)
                   (equal raw (get-text-property start 'ghostel-link-text)))
        (setq current nil)))
    (or skip current)))

(defun ghostel--drop-stranded-links (begin end matched urls files)
  "Remove this scan's links in BEGIN..END that no match covers.
MATCHED is the list of (START . STOP) ranges the scan matched, whatever
it then did with them.  A row repainted on its own can leave the other
rows of a wrapped link behind, pointing at text that is gone.
URLS and FILES say which patterns ran: a link of a kind that was not
scanned for is unexamined, not stranded."
  (let ((pos begin))
    (while (setq pos (text-property-not-all pos end 'ghostel-link-id nil))
      (let* ((stop (next-single-property-change pos 'ghostel-link-id nil end))
             (echo (get-text-property pos 'help-echo))
             (scanned (if (and (stringp echo)
                               (string-prefix-p "fileref:" echo))
                          files
                        urls)))
        (when (and scanned
                   (ghostel--detected-link-p pos)
                   (not (ghostel--range-overlaps-p pos stop matched)))
          (remove-text-properties pos stop
                                  '(help-echo nil mouse-face nil keymap nil
                                              ghostel-link-id nil
                                              ghostel-link-text nil)))
        (setq pos stop)))))

(defun ghostel--detect-urls (&optional begin end)
  "Scan a buffer region for plain-text URLs and file:line references.
BEGIN and END default to `point-min' and `point-max'.  OSC 8 links,
the prompt and the cursor's line are left alone.
Return the \(BEGIN . END) covered, the bounds widened to whole logical lines."
  (let* (;; Whole logical lines: a wrapped value is only whole once rows are
         ;; joined, and a mid-line start lets the `^' anchor match mid-line.
         (begin (ghostel--soft-wrap-line-beginning
                 (or begin (point-min)) ghostel--soft-wrap-row-limit))
         (end (ghostel--soft-wrap-line-end
               (or end (point-max)) ghostel--soft-wrap-row-limit))
         (inhibit-read-only t)
         (inhibit-modification-hooks t)
         ;; The cursor's line is the prompt being edited.  Captured once as
         ;; buffer positions so the per-match skip test is O(1).
         (active-bounds
          (unless ghostel--inhibit-active-line-skip
            (let ((active-pos (or ghostel--cursor-char-pos (point))))
              (cons (ghostel--soft-wrap-line-beginning
                     active-pos ghostel--soft-wrap-row-limit)
                    (ghostel--soft-wrap-line-end
                     active-pos ghostel--soft-wrap-row-limit)))))
         (joined (ghostel--wrap-joined-region
                  begin end ghostel--soft-wrap-row-limit))
         (text (car joined))
         (chunks (cdr joined))
         (files (and ghostel-enable-file-detection
                     (not (file-remote-p default-directory))))
         ;; Ranges a pattern matched, linkified or not; a detected link
         ;; outside them is stranded and dropped.
         (matched nil))
    ;; Pass 1: http(s) URLs
    (when ghostel-enable-url-detection
      (let ((offset 0))
        (while (string-match ghostel--url-regex text offset)
          (setq offset (match-end 0))
          (let* ((beg (ghostel--wrap-offset-to-pos (match-beginning 0) chunks))
                 (mend (ghostel--wrap-offset-to-pos (match-end 0) chunks))
                 (url (match-string-no-properties 0 text))
                 (fragments (ghostel--wrap-fragments beg mend)))
            (push (cons beg mend) matched)
            (unless (ghostel--skip-match-p fragments url active-bounds)
              (ghostel--linkify fragments url url))))))
    ;; Pass 2: file[:LINE[:COL]] references such as "src/main.rs:42:4".
    ;; Group 1 is the path, group 2 the tail; both always match.
    (when files
      (let ((full-regex (concat ghostel--file-detection-leading-anchor
                                "\\(" ghostel-file-detection-path-regex "\\)"
                                "\\(" ghostel--file-detection-tail "\\)"))
            (seen (make-hash-table :test 'equal))
            (offset 0))
        (while (string-match full-regex text offset)
          (setq offset (match-end 2))
          (let* ((beg (ghostel--wrap-offset-to-pos (match-beginning 1) chunks))
                 (mend (ghostel--wrap-offset-to-pos (match-end 2) chunks))
                 (path (match-string-no-properties 1 text))
                 (loc (match-string-no-properties 2 text))
                 (raw (concat path loc))
                 (fragments (ghostel--wrap-fragments beg mend)))
            ;; `//' starts a comment or the host half of a URL, not a file;
            ;; this alone keeps a URL's `//host/path' out of the file pass.
            ;; On Windows it names a share whose lookup can hang Emacs, and
            ;; so does `/\', as in the regex `/\r/g'.
            (unless (string-match-p "\\`/[/\\]" path)
              (if (ghostel--skip-match-p fragments raw active-bounds)
                  ;; Whatever is there stays; it must not count as stranded.
                  (push (cons beg mend) matched)
                (let* ((abs-path (expand-file-name path))
                       (cached (gethash abs-path seen 'unset))
                       (exists (if (eq cached 'unset)
                                   (puthash abs-path (file-exists-p abs-path) seen)
                                 cached)))
                  ;; A missing file leaves the range uncovered, so a stale
                  ;; link over it is dropped.
                  (when exists
                    (push (cons beg mend) matched)
                    (ghostel--linkify
                     fragments
                     (concat "fileref:" abs-path loc)
                     raw)))))))))
    (ghostel--drop-stranded-links
     begin end matched ghostel-enable-url-detection files)
    (cons begin end)))


;;; thing-at-point and ffap across soft-wrapped rows

(defun ghostel--wrap-pos-to-offset (pos chunks)
  "Return the string offset for buffer POS given CHUNKS.
Inverse of `ghostel--wrap-offset-to-pos'.  A POS on a wrap newline
maps to the offset of the next row's first character, since the
newline itself is not part of the joined string."
  (let ((i (1- (length chunks))))
    (while (and (> i 0) (> (cdr (aref chunks i)) pos))
      (setq i (1- i)))
    (let ((chunk (aref chunks i)))
      (+ (car chunk) (- pos (cdr chunk))))))

(defun ghostel--logical-line-at-point ()
  "Return (STRING . CHUNKS) for point's logical line, or nil if unwrapped.
STRING is the line's text with soft-wrap newlines removed and CHUNKS
maps its offsets back to buffer positions, as returned by
`ghostel--wrap-joined-region'.  Nil when no soft wrap is involved, so
callers can fall back to ordinary single-line behavior."
  (let ((bol (line-beginning-position))
        (eol (line-end-position)))
    (when (or (get-text-property eol 'ghostel-wrap)
              (and (> bol (point-min))
                   (get-text-property (1- bol) 'ghostel-wrap)))
      (let ((begin (ghostel--soft-wrap-line-beginning
                    (point) ghostel--soft-wrap-row-limit))
            (end (ghostel--soft-wrap-line-end
                  (point) ghostel--soft-wrap-row-limit)))
        (ghostel--wrap-joined-region begin end ghostel--soft-wrap-row-limit)))))

(defun ghostel--joined-token-at-point (chars)
  "Return the run of CHARS around point on the joined logical line, or nil.
CHARS is a `skip-chars' style set.  Nil when point's line has no soft
wrap or no such run touches point."
  (when-let* ((joined (ghostel--logical-line-at-point)))
    (let* ((text (car joined))
           (class (concat "[" chars "]"))
           (len (length text))
           (start (min (ghostel--wrap-pos-to-offset (point) (cdr joined)) len))
           (end start))
      (while (and (> start 0)
                  (string-match-p class (char-to-string (aref text (1- start)))))
        (setq start (1- start)))
      (while (and (< end len)
                  (string-match-p class (char-to-string (aref text end))))
        (setq end (1+ end)))
      (and (< start end) (substring text start end)))))

(defun ghostel--link-uri-at-point ()
  "Return the URI of the ghostel link at point, or nil.
The `keymap' check tells ghostel's own links from a foreign
`help-echo' some other source put in the buffer."
  (and (eq (get-text-property (point) 'keymap) ghostel-link-map)
       (ghostel--uri-at-pos (point))))

(defun ghostel--fileref-file-at-point ()
  "Return the absolute file name of the detected file link at point, or nil.
For `file-name-at-point-functions'."
  (let ((uri (ghostel--link-uri-at-point)))
    (and uri
         (string-match ghostel--fileref-regex uri)
         (match-string 1 uri))))

(defun ghostel--thing-at-point-filename ()
  "Return the file name at point, crossing soft-wrapped rows.
For `thing-at-point-provider-alist'.  On a detected file link the
name is the link's text without its `:LINE[:COL]' tail; elsewhere on
a wrapped line, the filename-character run around point."
  (let ((uri (ghostel--link-uri-at-point)))
    (if (and uri (string-prefix-p "fileref:" uri))
        (let ((raw (get-text-property (point) 'ghostel-link-text)))
          ;; OSC 8 spans have no link text; the detection regexes
          ;; guarantee a detected path holds no colon before the tail.
          (when raw
            (if (string-match "\\(?::[0-9]+\\)\\{1,2\\}\\'" raw)
                (substring raw 0 (match-beginning 0))
              raw)))
      (ghostel--joined-token-at-point thing-at-point-file-name-chars))))

(defun ghostel--thing-at-point-url ()
  "Return the URL at point, crossing soft-wrapped rows.
For `thing-at-point-provider-alist'.  On a URL link (OSC 8 or detected) this
is the link target; elsewhere on a wrapped line, the URL match around point."
  (let ((uri (ghostel--link-uri-at-point)))
    (cond
     ((and uri (not (string-prefix-p "fileref:" uri))) uri)
     (uri nil)                          ; file link: not a URL
     (t (when-let* ((joined (ghostel--logical-line-at-point)))
          (let* ((text (car joined))
                 (off (ghostel--wrap-pos-to-offset (point) (cdr joined)))
                 (start 0)
                 (found nil))
            (while (and (not found)
                        (string-match ghostel--url-regex text start)
                        (<= (match-beginning 0) off))
              (if (<= off (match-end 0))
                  (setq found (match-string 0 text))
                (setq start (match-end 0))))
            found))))))

(defun ghostel--link-bounds (pos)
  "Return (BEG . END) covering every fragment of the link at POS, or nil.
Fragments of a soft-wrapped link share a `ghostel-link-id' but never
cover the wrap newline between them, so the span is extended across
single newlines whose neighbor continues the same link."
  (let* ((echo (get-text-property pos 'help-echo))
         (id (get-text-property pos 'ghostel-link-id))
         (same (lambda (p)
                 (and (equal echo (get-text-property p 'help-echo))
                      (equal id (get-text-property p 'ghostel-link-id)))))
         (beg pos)
         (end pos))
    (when (stringp echo)
      (while (cond ((and (> beg (point-min)) (funcall same (1- beg)))
                    (setq beg (1- beg)))
                   ((and id (> beg (1+ (point-min)))
                         (get-text-property (1- beg) 'ghostel-wrap)
                         (funcall same (- beg 2)))
                    (setq beg (- beg 2)))))
      (while (cond ((and (< end (point-max)) (funcall same end))
                    (setq end (1+ end)))
                   ((and id (< (1+ end) (point-max))
                         (get-text-property end 'ghostel-wrap)
                         (funcall same (1+ end)))
                    (setq end (1+ end)))))
      (cons beg end))))

(defun ghostel--bounds-of-file-link-at-point ()
  "Bounds of the detected file link at point, or nil.
For `bounds-of-thing-at-point-provider-alist'."
  (and (ghostel--fileref-file-at-point)
       (ghostel--link-bounds (point))))

(defun ghostel--bounds-of-url-link-at-point ()
  "Bounds of the URL link at point, or nil.
For `bounds-of-thing-at-point-provider-alist'."
  (let ((uri (ghostel--link-uri-at-point)))
    (and uri
         (not (string-prefix-p "fileref:" uri))
         (ghostel--link-bounds (point)))))

(declare-function find-file-at-point "ffap")

(defun ghostel-find-file-at-point ()
  "Open the hyperlink at point, or fall back to `find-file-at-point'.
A detected file reference opens at its recorded line and column even
when the path is split across soft-wrapped rows, which plain `ffap'
resolves to only the fragment before the row break.
A detected file deleted since detection falls back as well."
  (interactive)
  (let* ((uri (ghostel--link-uri-at-point))
         (file (and uri
                    (string-match ghostel--fileref-regex uri)
                    (match-string 1 uri))))
    (if (and uri (or (not file) (file-exists-p file)))
        (ghostel--open-link uri)
      (require 'ffap)
      (call-interactively #'find-file-at-point))))

(defun ghostel--clear-plain-link-detection-bounds ()
  "Drop the queued detection bounds, releasing their markers."
  (when ghostel--plain-link-detection-begin
    (set-marker ghostel--plain-link-detection-begin nil))
  (when ghostel--plain-link-detection-end
    (set-marker ghostel--plain-link-detection-end nil))
  (setq ghostel--plain-link-detection-begin nil
        ghostel--plain-link-detection-end nil))

(defun ghostel--run-queued-plain-link-detection (buffer)
  "Scan one chunk of BUFFER's queued plain-text link detection range.
Takes `ghostel--link-detection-chunk' characters off the newest end of
the range, so what is on screen is linkified first and a backlog is
caught up on afterwards, then re-arms while anything is left."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq ghostel--plain-link-detection-timer nil)
      (let ((begin ghostel--plain-link-detection-begin)
            (end ghostel--plain-link-detection-end))
        (when (and begin end (<= (marker-position begin) (marker-position end)))
          (let* ((stop (marker-position end))
                 (start (max (marker-position begin)
                             (- stop ghostel--link-detection-chunk)))
                 ;; The scan widens to whole logical lines; resume from where
                 ;; it really started rather than rescanning that line.
                 (next (car (ghostel--detect-urls start stop))))
            (if (<= next (marker-position begin))
                (ghostel--clear-plain-link-detection-bounds)
              (set-marker end next)
              (setq ghostel--plain-link-detection-timer
                    (run-with-timer ghostel-plain-link-detection-delay nil
                                    #'ghostel--run-queued-plain-link-detection
                                    buffer)))))))))

(defun ghostel--flush-plain-link-detection ()
  "Drain the queued plain-text link detection to completion, now.
For a terminal at the end of its life: no later redraw will repaint
its text, so ticks still owed would never run, and the row the cursor
stopped on is output rather than a prompt to leave alone."
  (let ((ghostel--inhibit-active-line-skip t))
    (while ghostel--plain-link-detection-begin
      (when ghostel--plain-link-detection-timer
        (cancel-timer ghostel--plain-link-detection-timer)
        (setq ghostel--plain-link-detection-timer nil))
      (ghostel--run-queued-plain-link-detection (current-buffer)))))

(defun ghostel--queue-plain-link-detection (begin end)
  "Coalesce redraw-triggered plain-text link detection for BEGIN..END."
  (when (and begin end (<= begin end))
    (if ghostel--plain-link-detection-begin
        (when (< begin ghostel--plain-link-detection-begin)
          (set-marker ghostel--plain-link-detection-begin begin))
      (setq ghostel--plain-link-detection-begin (copy-marker begin)))
    (if ghostel--plain-link-detection-end
        (when (> end ghostel--plain-link-detection-end)
          (set-marker ghostel--plain-link-detection-end end))
      (setq ghostel--plain-link-detection-end (copy-marker end)))
    (unless ghostel--plain-link-detection-timer
      (if (<= ghostel-plain-link-detection-delay 0)
          (ghostel--run-queued-plain-link-detection (current-buffer))
        (setq ghostel--plain-link-detection-timer
              (run-with-timer ghostel-plain-link-detection-delay nil
                              #'ghostel--run-queued-plain-link-detection
                              (current-buffer)))))))


;;; Mode setup

(defun ghostel-links-setup ()
  "Wire the link integrations into the current ghostel buffer."
  (add-hook 'eldoc-documentation-functions #'ghostel--eldoc-link nil t)
  ;; Serve whole targets to thing-at-point (and through it embark,
  ;; `existing-filename', etc.) and to the find-file `M-n' default,
  ;; which otherwise see only the fragment of a soft-wrapped row.
  (setq-local thing-at-point-provider-alist
              (append '((filename . ghostel--thing-at-point-filename)
                        (existing-filename . ghostel--fileref-file-at-point)
                        (url . ghostel--thing-at-point-url))
                      thing-at-point-provider-alist))
  (when (boundp 'bounds-of-thing-at-point-provider-alist)
    (setq-local bounds-of-thing-at-point-provider-alist
                (append '((filename . ghostel--bounds-of-file-link-at-point)
                          (existing-filename . ghostel--bounds-of-file-link-at-point)
                          (url . ghostel--bounds-of-url-link-at-point))
                        bounds-of-thing-at-point-provider-alist)))
  (add-hook 'file-name-at-point-functions #'ghostel--fileref-file-at-point nil t))

(provide 'ghostel-links)
;;; ghostel-links.el ends here
