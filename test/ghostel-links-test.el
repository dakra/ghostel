;;; ghostel-links-test.el --- Tests for ghostel: links -*- lexical-binding: t; -*-

;;; Commentary:

;; Hyperlink behavior across sources: renderer-backed OSC 8 links,
;; plain-text URL/file detection, opening links, and link navigation.

;;; Code:

(require 'ghostel-test-helpers)

;;; OSC 8 hyperlinks

(ert-deftest ghostel-test-osc8-renders-uri-help-echo ()
  "OSC8 links set `help-echo' directly to the URI string."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (_buf term 5 80 1000)
                                      (let ((inhibit-read-only t))
                                        (ghostel--write-vt term "\e]8;;https://example.com\e\\link text\e]8;;\e\\")
                                        (ghostel--redraw term t)
                                        (goto-char (point-min))
                                        (let* ((end (search-forward "link text" nil t))
                                               (link-pos (- end (length "link text"))))
                                          (should end)
                                          (should (equal "https://example.com"
                                                         (get-text-property link-pos 'help-echo)))
                                          (should (keymapp (get-text-property link-pos 'keymap)))))))

(ert-deftest ghostel-test-osc8-invalid-utf8-uri-renders ()
  "A URI cut mid-character still renders; the bad byte becomes a raw-byte char."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (_buf term 5 80 1000)
    (let ((inhibit-read-only t))
      (ghostel--write-vt term (concat "\e]8;;file:///tmp/"
                                      (encode-coding-string "中文" 'utf-8)
                                      "\346\e\\link\e]8;;\e\\"))
      (ghostel--redraw term t)
      (goto-char (point-min))
      (should (search-forward "link" nil t))
      (should (equal (concat "file:///tmp/中文" (string #x3fffe6))
                     (get-text-property (1- (point)) 'help-echo))))))

(ert-deftest ghostel-test-osc8-no-help-echo-outside-link ()
  "Non-link cells do not carry an OSC8 `help-echo' URI."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (_buf term 5 80 1000)
                                      (let ((inhibit-read-only t))
                                        (ghostel--write-vt term "plain text")
                                        (ghostel--redraw term t)
                                        (goto-char (point-min))
                                        (should (null (get-text-property (point) 'help-echo))))))

(ert-deftest ghostel-test-osc8-shared-id-emits-link-id-property ()
  "OSC 8 chunks sharing `id=foo' carry equal `ghostel-link-id' text properties.
Distinct ids and implicit (no-id) links each get unique values, so elisp
`equal' can dedupe only the matching chunks."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (_buf term 5 80 1000)
                                      (let ((inhibit-read-only t))
                                        (ghostel--write-vt
                                         term
                                         (concat
                                          "\e]8;id=A;https://shared.example\e\\foo\e]8;;\e\\ "
                                          "\e]8;id=B;https://other.example\e\\bar\e]8;;\e\\ "
                                          "\e]8;id=A;https://shared.example\e\\baz\e]8;;\e\\ "
                                          "\e]8;;https://implicit.example\e\\qux\e]8;;\e\\ "
                                          "\e]8;;https://implicit.example\e\\zot\e]8;;\e\\"))
                                        (ghostel--redraw term t)
                                        (goto-char (point-min))
                                        (let ((foo (progn (search-forward "foo") (- (point) 3)))
                                              (bar (progn (search-forward "bar") (- (point) 3)))
                                              (baz (progn (search-forward "baz") (- (point) 3)))
                                              (qux (progn (search-forward "qux") (- (point) 3)))
                                              (zot (progn (search-forward "zot") (- (point) 3))))
                                          ;; Same explicit id → equal property value.
                                          (should (equal "A" (get-text-property foo 'ghostel-link-id)))
                                          (should (equal "A" (get-text-property baz 'ghostel-link-id)))
                                          (should (equal "B" (get-text-property bar 'ghostel-link-id)))
                                          ;; Implicit links are integers; two separate OSC 8 sequences
                                          ;; without `id=' get distinct counters (ghostty bumps the
                                          ;; implicit counter on every startHyperlink), so they never
                                          ;; equal each other and dedupe never kicks in for them.
                                          (should (integerp (get-text-property qux 'ghostel-link-id)))
                                          (should (integerp (get-text-property zot 'ghostel-link-id)))
                                          (should-not (equal (get-text-property qux 'ghostel-link-id)
                                                             (get-text-property zot 'ghostel-link-id)))))))

(ert-deftest ghostel-test-osc8-shared-id-navigation-dedupes ()
  "`ghostel-next/previous-hyperlink' stop once per OSC 8 id (issue #125).
Feeds the scenario from the issue: a single logical URL emitted as two
OSC 8 chunks with `id=wrap', separated by intervening text on a new
row.  Navigation should land on the link only once, not on each chunk."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (_buf term 5 80 1000)
                                      (let ((inhibit-read-only t))
                                        (ghostel--write-vt
                                         term
                                         (concat
                                          "\e]8;id=wrap;https://wrapped.example\e\\http://exa\e]8;;\e\\\r\n"
                                          "│ middle text │\r\n"
                                          "\e]8;id=wrap;https://wrapped.example\e\\mple.com\e]8;;\e\\\r\n"
                                          "\e]8;id=other;https://other.example\e\\next\e]8;;\e\\"))
                                        (ghostel--redraw term t)
                                        (goto-char (point-min))
                                        (let ((chunk1 (progn (search-forward "http://exa") (- (point) 10)))
                                              (chunk2 (progn (search-forward "mple.com") (- (point) 8)))
                                              (other (progn (search-forward "next") (- (point) 4))))
                                          ;; Same id on both chunks.
                                          (should (equal "wrap" (get-text-property chunk1 'ghostel-link-id)))
                                          (should (equal "wrap" (get-text-property chunk2 'ghostel-link-id)))
                                          (should (equal "other" (get-text-property other 'ghostel-link-id)))
                                          ;; From inside chunk1, forward skips chunk2 (same id), lands on `next'.
                                          (should (equal other (ghostel--find-next-link chunk1)))
                                          ;; From inside chunk2, forward also lands on `next' (no skip,
                                          ;; since `other' has a different id).
                                          (should (equal other (ghostel--find-next-link chunk2)))
                                          ;; From inside chunk2, backward skips chunk1 (same id), no link left.
                                          (should (null (ghostel--find-previous-link chunk2)))
                                          ;; From inside `next', backward walks back over chunk2 (same id)
                                          ;; and lands on chunk1, the URL's first chunk.
                                          (should (equal chunk1 (ghostel--find-previous-link other)))))))

(ert-deftest ghostel-test-osc8-help-echo-two-links ()
  "OSC8 links store the correct URI string on each `help-echo'."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (_buf term 5 80 1000)
                                      (let ((inhibit-read-only t))
                                        (ghostel--write-vt
                                         term
                                         (concat "\e]8;;https://first.example\e\\first\e]8;;\e\\"
                                                 " and "
                                                 "\e]8;;https://second.example\e\\second\e]8;;\e\\"))
                                        (ghostel--redraw term t)
                                        (goto-char (point-min))
                                        (let* ((first-end (search-forward "first" nil t))
                                               (first-pos (- first-end (length "first")))
                                               (second-end (search-forward "second" nil t))
                                               (second-pos (- second-end (length "second"))))
                                          (should first-end)
                                          (should second-end)
                                          (should (equal "https://first.example"
                                                         (get-text-property first-pos 'help-echo)))
                                          (should (equal "https://second.example"
                                                         (get-text-property second-pos 'help-echo)))))))


;;; Hyperlinks and URL rendering

(ert-deftest ghostel-test-hyperlinks ()
  "Test hyperlink keymap and helpers."
  :tags '(native)
  (should (keymapp ghostel-link-map))                      ; ghostel-link-map is a keymap
  (should (lookup-key ghostel-link-map [mouse-1]))         ; mouse-1 bound in link map
  (should (lookup-key ghostel-link-map [mouse-2]))         ; mouse-2 bound in link map
  ;; RET is intentionally NOT bound in the text-property link map: a
  ;; binding there outranks the local map and hijacks RET away from the
  ;; PTY when a typed substring is misdetected as a link.  The
  ;; RET-follows-link affordance lives in the read-only and line-mode
  ;; maps so it works in copy, Emacs, and line modes without
  ;; intercepting RET in semi-char/char.
  (should (null (lookup-key ghostel-link-map (kbd "RET"))))
  (should (eq #'ghostel-open-link-at-point
              (lookup-key ghostel-readonly-mode-map (kbd "RET"))))
  (should (eq #'ghostel-open-link-at-point
              (lookup-key ghostel-readonly-mode-map (kbd "<return>"))))
  (should (eq #'ghostel-line-mode-send-or-open-link
              (lookup-key ghostel-line-mode-map (kbd "RET"))))
  (should (eq #'ghostel-line-mode-send-or-open-link
              (lookup-key ghostel-line-mode-map (kbd "<return>"))))
  (should (commandp #'ghostel-open-link-at-point))         ; open-link-at-point is interactive
  (should (null (ghostel--open-link nil)))                 ; open-link returns nil for empty
  (should (null (ghostel--open-link 42))))

(ert-deftest ghostel-test-open-file-uri ()
  "File URIs open in another window, locally or over TRAMP."
  (let ((ghostel-tramp-default-method "ssh")
        opened)
    (cl-letf (((symbol-function 'find-file-other-window)
               (lambda (file) (setq opened file))))
      (pcase-dolist (`(,system-type ,default-directory ,url ,expected)
                     `((gnu/linux "/tmp/" "file:///tmp/caf%C3%A9.txt"
                                  "/tmp/caf\u00e9.txt")
                       (gnu/linux "/tmp/" ,(concat "file://" (system-name) "/tmp/x")
                                  "/tmp/x")
                       (gnu/linux "/tmp/" "file:///tmp/a%0Ab#c" "/tmp/a\nb#c")
                       (gnu/linux "/tmp/" "file:///tmp/a%00b" nil)
                       (gnu/linux "/tmp/" "file:///C:/x.txt" "/C:/x.txt")
                       (gnu/linux "/tmp/" "file://Remote/tmp/x" "/ssh:remote:/tmp/x")
                       (gnu/linux "/ssh:user@remote:/home/" "file://remote/tmp/x"
                                  "/ssh:user@remote:/tmp/x")
                       ;; No host, or localhost, is the terminal's host.
                       (gnu/linux "/ssh:user@remote:/home/" "file:///tmp/x#L3"
                                  "/ssh:user@remote:/tmp/x")
                       (gnu/linux "/ssh:user@remote:/home/" "file://localhost/tmp/x"
                                  "/ssh:user@remote:/tmp/x")
                       (gnu/linux "/ssh:user@remote:/home/"
                                  ,(concat "file://" (system-name) "/tmp/x") "/tmp/x")
                       (windows-nt "/ssh:user@remote:/home/" "file:///tmp/x"
                                   "/ssh:user@remote:/tmp/x")
                       (windows-nt "/tmp/" "file:///C:/a%20b.txt" "C:/a b.txt")
                       (windows-nt "/tmp/" "file://localhost/d:\\x.txt"
                                   "d:\\x.txt")))
        (setq opened nil)
        (ghostel--open-link url)
        (should (equal opened expected))))))

(ert-deftest ghostel-test-open-file-uri-fragment ()
  "A file URI's line fragment sets point, and a line range the region."
  (let (opened)
    (cl-letf (((symbol-function 'find-file-other-window)
               (lambda (file) (setq opened file))))
      ;; URL, opened file, point (line . column), marked range end or nil.
      (pcase-dolist (`(,url ,file ,pos ,mark-line)
                     '(("file:///nonexistent/x.el" "/nonexistent/x.el" (1 . 0) nil)
                       ("file:///tmp/x.el#L3" "/tmp/x.el" (3 . 0) nil)
                       ("file:///tmp/x.el#3" "/tmp/x.el" (3 . 0) nil)
                       ("file:///tmp/x.el#L3C4" "/tmp/x.el" (3 . 3) nil)
                       ("file:///tmp/x.el#L2-L4" "/tmp/x.el" (2 . 0) 5)
                       ("file:///tmp/x.el#2-4" "/tmp/x.el" (2 . 0) 5)
                       ("file:///tmp/x.el#L4-L2" "/tmp/x.el" (2 . 0) 5)
                       ("file:///tmp/x.el#L3-L3" "/tmp/x.el" (3 . 0) 4)
                       ("file:///tmp/x.el#L2C3-L4" "/tmp/x.el" (2 . 2) 5)
                       ("file:///tmp/x.el#L2C3-L4C5" "/tmp/x.el" (2 . 2) 5)
                       ("file:///tmp/%23x.el#L2" "/tmp/#x.el" (2 . 0) nil)
                       ("file:///tmp/#x.el#" "/tmp/#x.el#" (1 . 0) nil)
                       ("file:///tmp/x.el#Lfoo" "/tmp/x.el#Lfoo" (1 . 0) nil)))
        (with-temp-buffer
          (insert "line1\nline2\nline3\nline4\nline5\nline6\n")
          (goto-char (point-min))
          (setq opened nil)
          (ghostel--open-link url)
          (should (equal opened file))
          (should (equal (cons (line-number-at-pos) (current-column)) pos))
          (if mark-line
              (progn (should mark-active)
                     (should (equal (line-number-at-pos (mark)) mark-line))
                     (should (save-excursion (goto-char (mark)) (bolp))))
            (should-not mark-active))))
      ;; A later jump into the same buffer drops the previous range.
      (with-temp-buffer
        (insert "line1\nline2\nline3\nline4\nline5\nline6\n")
        (let ((transient-mark-mode t))
          (ghostel--open-link "file:///tmp/x.el#L2-L4")
          (should mark-active)
          (ghostel--open-link "file:///tmp/x.el#L6")
          (should (equal (line-number-at-pos) 6))
          (should-not mark-active))))))

(ert-deftest ghostel-test-open-schemeless-file-target ()
  "Bare OSC 8 targets resolve against the terminal directory."
  (let ((default-directory (file-name-as-directory
                            (make-temp-file "ghostel-link-dir-" t)))
        opened col-arg)
    (unwind-protect
        (let ((file (expand-file-name "report café.md")))
          (write-region "report" nil file nil 'silent)
          (cl-letf (((symbol-function 'find-file-other-window)
                     (lambda (path) (setq opened path)))
                    ((symbol-function 'move-to-column)
                     (lambda (c &optional _force) (setq col-arg c))))
            (dolist (target (list "report café.md" "./report%20caf%C3%A9.md" file))
              (setq opened nil)
              (ghostel--open-link target)
              (should (equal opened file)))
            ;; The opener is stubbed, so :3:7 moves point in this buffer.
            (with-temp-buffer
              (insert "1\n2\n3\n4\n")
              (setq opened nil col-arg nil)
              (ghostel--open-link "report%20caf%C3%A9.md:3:7")
              (should (equal opened file))
              (should (equal (line-number-at-pos) 3))
              (should (equal col-arg 6)))
            ;; NAME:LINE with no directory part is not a URI scheme.
            (write-region "plain" nil (expand-file-name "plain.md") nil 'silent)
            (setq opened nil)
            (ghostel--open-link "plain.md:2")
            (should (equal opened (expand-file-name "plain.md")))
            (dolist (target '("missing.md" "report%00.md"))
              (setq opened nil)
              (ghostel--open-link target)
              (should-not opened))))
      (delete-directory default-directory t))))

(ert-deftest ghostel-test-open-schemeless-file-fragment ()
  "A raw line fragment takes precedence; an encoded hash stays literal."
  (let* ((default-directory (file-name-as-directory
                             (make-temp-file "ghostel-link-dir-" t)))
         (file (expand-file-name "report #draft.md"))
         (literal (concat file "#L4"))
         opened)
    (unwind-protect
        (progn
          (write-region "" nil file nil 'silent)
          (write-region "" nil literal nil 'silent)
          (cl-letf (((symbol-function 'find-file-other-window)
                     (lambda (path) (setq opened path))))
            (dolist (case `(("report%20%23draft.md#L3" ,file (3 . 0) nil)
                            ("report%20%23draft.md#3" ,file (3 . 0) nil)
                            ("report%20%23draft.md#L2C3-L4" ,file (2 . 2) 5)
                            ("report%20%23draft.md#L4" ,file (4 . 0) nil)
                            ("report%20%23draft.md%23L4" ,literal (1 . 0) nil)
                            ("report%20%23draft.md%23L3" nil (1 . 0) nil)
                            ("missing.md#L3" nil (1 . 0) nil)))
              (pcase-let ((`(,target ,path ,pos ,mark-line) case))
                (with-temp-buffer
                  (insert "line1\nline2\nline3\nline4\nline5\n")
                  (goto-char (point-min))
                  (setq opened nil)
                  (ghostel--open-link target)
                  (should (equal opened path))
                  (should (equal (cons (line-number-at-pos) (current-column)) pos))
                  (should (equal (and mark-active (line-number-at-pos (mark)))
                                 mark-line)))))))
      (delete-directory default-directory t))))

(ert-deftest ghostel-test-open-schemeless-colon-suffix ()
  "A raw colon suffix takes precedence; an encoded colon stays literal."
  :tags '(posix)
  (let* ((default-directory (file-name-as-directory
                             (make-temp-file "ghostel-link-dir-" t)))
         (file (expand-file-name "report.md"))
         (literal (concat file ":2"))
         opened)
    (unwind-protect
        (progn
          (write-region "" nil file nil 'silent)
          (write-region "" nil literal nil 'silent)
          (cl-letf (((symbol-function 'find-file-other-window)
                     (lambda (path) (setq opened path))))
            (with-temp-buffer
              (insert "line1\nline2\nline3\n")
              (goto-char (point-min))
              (ghostel--open-link "report.md:2")
              (should (equal opened file))
              (should (= (line-number-at-pos) 2))
              (goto-char (point-min))
              (ghostel--open-link "report.md%3A2")
              (should (equal opened literal))
              (should (= (line-number-at-pos) 1)))))
      (delete-directory default-directory t))))

(ert-deftest ghostel-test-open-bare-path-remote ()
  "An absolute bare path stays on the terminal's remote host."
  (let ((default-directory "/ssh:user@remote:/home/")
        opened)
    (cl-letf (((symbol-function 'find-file-other-window)
               (lambda (path) (setq opened path)))
              ((symbol-function 'file-exists-p) (lambda (_) t)))
      (ghostel--open-link "/tmp/x.md")
      (should (equal opened "/ssh:user@remote:/tmp/x.md"))
      (ghostel--open-link "notes.md")
      (should (equal opened "/ssh:user@remote:/home/notes.md")))))

(ert-deftest ghostel-test-open-link-scheme-browse-url ()
  "Any URI scheme, not only `scheme://', goes to `browse-url'."
  (let ((urls '("mailto:user@example.com" "custom+scheme:report"
                "https://example.com/" "HTTPS://example.com/#L23"))
        browsed)
    (cl-letf (((symbol-function 'browse-url)
               (lambda (url &rest _) (push url browsed))))
      (mapc #'ghostel--open-link urls)
      (should (equal (reverse browsed) urls)))))

(ert-deftest ghostel-test-uri-at-pos-returns-string-help-echo ()
  "`ghostel--uri-at-pos' returns a string `help-echo'."
  (with-temp-buffer
    (insert "click here")
    (put-text-property 1 11 'help-echo "https://static.example.com")
    (goto-char 5)
    (should (equal "https://static.example.com"
                   (ghostel--uri-at-pos (point))))))

(ert-deftest ghostel-test-uri-at-pos-ignores-non-string-help-echo ()
  "`ghostel--uri-at-pos' ignores non-string `help-echo' values."
  (with-temp-buffer
    (insert "click here")
    (put-text-property 1 11 'help-echo #'ignore)
    (goto-char 5)
    (should (null (ghostel--uri-at-pos (point))))))

;;; Eldoc

(defun ghostel-test--eldoc-link-at-point ()
  "Call `ghostel--eldoc-link' at point; return what it reported, or nil."
  (let (reported)
    (ghostel--eldoc-link (lambda (doc &rest _) (setq reported doc)))
    reported))

(ert-deftest ghostel-test-eldoc-link-reports-uri ()
  "`ghostel--eldoc-link' reports the URI on a ghostel link span."
  (with-temp-buffer
    (insert "click here")
    (put-text-property 1 11 'help-echo "https://example.com")
    (put-text-property 1 11 'keymap ghostel-link-map)
    (goto-char 5)
    (should (equal "https://example.com"
                   (ghostel-test--eldoc-link-at-point)))))

(ert-deftest ghostel-test-eldoc-link-prettifies-fileref ()
  "`ghostel--eldoc-link' strips the internal `fileref:' scheme."
  (with-temp-buffer
    (insert "src/main.rs:42:4")
    (put-text-property 1 17 'help-echo "fileref:/tmp/src/main.rs:42:4")
    (put-text-property 1 17 'keymap ghostel-link-map)
    (goto-char 5)
    (should (equal "/tmp/src/main.rs:42:4"
                   (ghostel-test--eldoc-link-at-point)))))

(ert-deftest ghostel-test-eldoc-link-nil-off-link ()
  "`ghostel--eldoc-link' reports nothing on plain text."
  (with-temp-buffer
    (insert "plain text")
    (goto-char 5)
    (should (null (ghostel-test--eldoc-link-at-point)))))

(ert-deftest ghostel-test-eldoc-link-nav-commands-registered ()
  "Link navigation commands trigger eldoc directly.
Eldoc only fires after commands in `eldoc-message-commands'; without
registration the URI would only show after a subsequent motion command."
  (should (intern-soft "ghostel-next-hyperlink" eldoc-message-commands))
  (should (intern-soft "ghostel-previous-hyperlink" eldoc-message-commands)))

(ert-deftest ghostel-test-eldoc-link-ignores-foreign-help-echo ()
  "`ghostel--eldoc-link' skips `help-echo' spans lacking `ghostel-link-map'.
E.g. `compilation-mode' error loci in `ghostel-compile-view-mode'."
  (with-temp-buffer
    (insert "main.c:3:1: error")
    (put-text-property 1 12 'help-echo "mouse-2: visit the source location")
    (goto-char 5)
    (should (null (ghostel-test--eldoc-link-at-point)))))

(ert-deftest ghostel-test-url-detection ()
  "Test automatic URL detection in plain text."
  ;; Test buffers add a trailing newline so point lands on an empty line
  ;; below the test content; the cursor-row skip in `ghostel--detect-urls'
  ;; then leaves the test content untouched.
  ;; Basic URL detection
  (with-temp-buffer
    (insert "Visit https://example.com for info\n")
    (let ((ghostel-enable-url-detection t))
      (ghostel--detect-urls))
    (should (equal "https://example.com"                   ; url help-echo
                   (get-text-property 7 'help-echo)))
    (should (get-text-property 7 'mouse-face))             ; url mouse-face
    (should (get-text-property 7 'keymap)))                ; url keymap
  ;; Disabled detection
  (with-temp-buffer
    (insert "Visit https://example.com for info\n")
    (let ((ghostel-enable-url-detection nil))
      (ghostel--detect-urls))
    (should (null (get-text-property 7 'help-echo))))      ; url detection disabled
  ;; Skips existing links.
  (with-temp-buffer
    (insert "Visit https://other.com for info\n")
    (put-text-property 7 26 'help-echo "https://osc8.example")
    (let ((ghostel-enable-url-detection t))
      (ghostel--detect-urls))
    (should (equal "https://osc8.example"                 ; existing link not overwritten
                   (get-text-property 7 'help-echo))))
  ;; URL not ending in punctuation
  (with-temp-buffer
    (insert "See https://example.com/path.\n")
    (let ((ghostel-enable-url-detection t))
      (ghostel--detect-urls))
    (should (equal "https://example.com/path"              ; url strips trailing dot
                   (get-text-property 5 'help-echo))))
  ;; A balanced paren group stays; an unbalanced `)' does not.
  (pcase-dolist (`(,text . ,url)
                 '(("https://w.org/Rust_(language) x" . "https://w.org/Rust_(language)")
                   ("https://x.org/a(b)c." . "https://x.org/a(b)c")
                   ("(see https://x.org/a)" . "https://x.org/a")
                   ("[t](https://x.org/a_(b))" . "https://x.org/a_(b)")
                   ("https://x.org/a)b" . "https://x.org/a")))
    (with-temp-buffer
      (insert text "\n")
      (let ((ghostel-enable-url-detection t))
        (ghostel--detect-urls))
      (should (equal url (get-text-property (1+ (string-search "https" text))
                                            'help-echo)))))
  ;; A path ending a sentence is matched without the trailing mark.
  (let ((test-file (locate-library "ghostel")))
    (dolist (mark '("." "," ";" "!" "?"))
      (with-temp-buffer
        (insert (format "Written to %s%s\n" test-file mark))
        (let ((ghostel-enable-url-detection t))
          (ghostel--detect-urls))
        (should (equal (concat "fileref:" test-file)
                       (get-text-property 12 'help-echo))))))
  ;; File:line detection with an existing relative path.
  (let* ((test-file (locate-library "ghostel"))
         (display-file (concat "./" (file-name-nondirectory test-file))))
    (with-temp-buffer
      (let ((default-directory (file-name-directory test-file)))
        (insert (format "Error at %s:42 bad\n" display-file))
        (let ((ghostel-enable-url-detection t))
          (ghostel--detect-urls))
        (let ((he (get-text-property 10 'help-echo)))
          (should (and he (string-prefix-p "fileref:" he))) ; file:line help-echo set
          (should (and he (string-suffix-p ":42" he))))))   ; file:line contains line number
    ;; File:line for non-existent file produces no link
    (with-temp-buffer
      (insert "Error at /no/such/file.el:10 bad\n")
      (let ((ghostel-enable-url-detection t))
        (ghostel--detect-urls))
      (should (null (get-text-property 10 'help-echo))))   ; nonexistent file: no help-echo
    ;; File detection disabled
    (with-temp-buffer
      (let ((default-directory (file-name-directory test-file)))
        (insert (format "Error at %s:42 bad\n" display-file))
        (let ((ghostel-enable-url-detection t)
              (ghostel-enable-file-detection nil))
          (ghostel--detect-urls))
        (should (null (get-text-property 10 'help-echo))))) ; file detection disabled
    ;; ghostel--open-link dispatches fileref:
    (let ((opened nil))
      (cl-letf (((symbol-function 'find-file-other-window)
                 (lambda (f) (setq opened f))))
        (ghostel--open-link (format "fileref:%s:10" test-file)))
      (should (equal test-file opened)))                   ; fileref opens correct file
    ;; Helper: find the first fileref help-echo anywhere in the buffer.
    (cl-flet ((find-fileref ()
                (save-excursion
                  (let ((pos (point-min)) found)
                    (while (and (not found) pos (< pos (point-max)))
                      (let ((he (get-text-property pos 'help-echo)))
                        (when (and he (string-prefix-p "fileref:" he))
                          (setq found he)))
                      (setq pos (next-single-property-change
                                 pos 'help-echo nil (point-max))))
                    found))))
      ;; Bare relative path (Rust/Go/TS compiler output)
      (let ((dir (file-name-directory test-file))
            (rel "ghostel.el"))
        ;; Nonexistent bare relative path: no link
        (with-temp-buffer
          (setq default-directory dir)
          (insert (format "   --> wrapped/%s:43\n" rel))
          (let ((ghostel-enable-url-detection t))
            (ghostel--detect-urls))
          (should (null (find-fileref))))           ; nonexistent bare path skipped
        ;; Existing bare relative path: linkified with line AND column preserved
        (with-temp-buffer
          (setq default-directory (file-name-directory (directory-file-name dir)))
          (insert (format "  --> %s/%s:43:4\n"
                          (file-name-nondirectory (directory-file-name dir))
                          rel))
          (let ((ghostel-enable-url-detection t))
            (ghostel--detect-urls))
          (let ((he (find-fileref)))
            (should (and he (string-prefix-p "fileref:" he)))
            (should (and he (string-suffix-p ":43:4" he)))))) ; col preserved
      ;; Path embedded in punctuation (Python traceback style) must match
      (with-temp-buffer
        (insert (format "  at foo (%s:10:5)\n" test-file))
        (let ((ghostel-enable-url-detection t))
          (ghostel--detect-urls))
        (let ((he (find-fileref)))
          (should (and he (string-prefix-p "fileref:" he)))   ; paren-wrapped path matched
          (should (and he (string-suffix-p ":10:5" he)))
          ;; Trailing `)' must NOT be absorbed into the path
          (should (and he (not (string-suffix-p ")" he))))))
      ;; Wrapper chars (backtick, paren, bracket, brace, quotes) around a
      ;; path-only reference must not bleed into the match.
      (dolist (wrap '(("`" . "`") ("(" . ")") ("[" . "]") ("{" . "}")
                      ("'" . "'") ("\"" . "\"")))
        (with-temp-buffer
          (insert (format "see %s%s%s here\n" (car wrap) test-file (cdr wrap)))
          (let ((ghostel-enable-url-detection t))
            (ghostel--detect-urls))
          (let ((he (find-fileref)))
            (should (and he (string-prefix-p "fileref:" he)))
            (should (and he (string-suffix-p test-file he)))    ; no wrapper tail
            (should (and he (not (string-suffix-p (cdr wrap) he)))))))
      ;; Tilde-prefixed paths are detected and linkified.
      (let* ((tilde-path "~/.emacs.d/init.el:42")
             (tilde-file (expand-file-name ".emacs.d/init.el" (expand-file-name "~"))))
        ;; Existing tilde path is linkified.
        (with-temp-buffer
          (insert (format "Error at %s bad\n" tilde-path))
          (cl-letf (((symbol-function 'file-exists-p)
                     (lambda (f) (equal f tilde-file))))
            (let ((ghostel-enable-url-detection t))
              (ghostel--detect-urls))
            (let ((he (find-fileref)))
              (should (and he (string-prefix-p "fileref:" he)))
              (should (and he (string-suffix-p ":42" he)))))))
      ;; Bare filename without a slash must NOT match (avoids FS stat storms)
      (with-temp-buffer
        (setq default-directory (file-name-directory test-file))
        (insert "main.go:12:5: undefined: foo\n")
        (let ((ghostel-enable-url-detection t))
          (ghostel--detect-urls))
        (should (null (find-fileref))))            ; bare filename skipped
      ;; TRAMP `default-directory' disables file detection entirely — otherwise
      ;; every candidate would trigger a remote stat per redraw.
      (with-temp-buffer
        (setq default-directory "/ssh:example.com:/tmp/")
        (insert (format "see %s here\n" test-file))
        (let ((ghostel-enable-url-detection t))
          (ghostel--detect-urls))
        (should (null (find-fileref))))            ; TRAMP → detection skipped
      ;; Custom path regex can opt into broader matching (bare filenames)
      (with-temp-buffer
        (setq default-directory (file-name-directory test-file))
        (insert "ghostel.el:42 here\n")
        (let ((ghostel-enable-url-detection t)
              (ghostel-file-detection-path-regex
               "[[:alnum:]_.][^ \t\n\r:\"<>]*"))
          (ghostel--detect-urls))
        (should (find-fileref)))                   ; custom path regex opts in
      ;; Path-only reference (no `:line' suffix): /absolute and ./relative
      ;; both linkify when the file exists.
      (with-temp-buffer
        (insert (format "see %s here\n" test-file))
        (let ((ghostel-enable-url-detection t))
          (ghostel--detect-urls))
        (let ((he (find-fileref)))
          (should (and he (string-prefix-p "fileref:" he)))
          (should (and he (not (string-match-p ":[0-9]+\\'" he)))))) ; no line
      ;; Path-only reference for a nonexistent file is not linkified.
      (with-temp-buffer
        (insert "see /no/such/path/exists here\n")
        (let ((ghostel-enable-url-detection t))
          (ghostel--detect-urls))
        (should (null (find-fileref))))
      ;; ghostel--open-link with :line:col positions the cursor
      (let ((opened nil) (col-arg nil))
        (cl-letf (((symbol-function 'find-file-other-window)
                   (lambda (f) (setq opened f)))
                  ((symbol-function 'move-to-column)
                   (lambda (c &optional _force) (setq col-arg c))))
          (ghostel--open-link (format "fileref:%s:10:7" test-file)))
        (should (equal test-file opened))
        (should (equal 6 col-arg)))                  ; :col 7 → column 6 (0-indexed)
      ;; ghostel--open-link with path-only fileref opens the file without
      ;; moving point past `point-min'.
      (let ((opened nil) (moved nil))
        (cl-letf (((symbol-function 'find-file-other-window)
                   (lambda (f) (setq opened f)))
                  ((symbol-function 'forward-line)
                   (lambda (&rest _) (setq moved t))))
          (ghostel--open-link (format "fileref:%s" test-file)))
        (should (equal test-file opened))
        (should (null moved))))))

(ert-deftest ghostel-test-detect-urls-skips-active-input ()
  "Link detection rules around prompts and user input (issue #199).
- `ghostel-prompt' (shell-generated decoration): never linkified.
- The cursor's line (active typing): not linkified — in tty Emacs RET
  on a linkified cell hijacks the keystroke, and the cursor-row skip
  works for both OSC 133 shells and markerless REPLs (Gemini CLI etc).
- Other lines (historical typed commands, output): linkified, so users
  can follow paths in past commands and program output."
  :tags '(native)
  (let* ((test-file (locate-library "ghostel"))
         (display-file (concat "./" (file-name-nondirectory test-file))))
    ;; History line → both file ref and URL linkified.  Active line
    ;; (cursor's line) → both skipped, regardless of whether the cells
    ;; carry `ghostel-input' or not.
    (with-temp-buffer
      (let ((default-directory (file-name-directory test-file)))
        (insert (format "$ ls %s https://hist.example\n" display-file)) ; line 1: history
        (insert (format "$ cat %s https://live.example" display-file))  ; line 2: active
        (put-text-property (point-min) (point-max) 'ghostel-input t)
        (goto-char (point-max))                                       ; cursor on line 2
        (let ((ghostel-enable-url-detection t)
              (ghostel-enable-file-detection t))
          (ghostel--detect-urls))
        (goto-char (point-min))
        (search-forward display-file nil t)
        (let ((he (get-text-property (match-beginning 0) 'help-echo)))
          (should (and he (string-prefix-p "fileref:" he)))) ; history file → linked
        (search-forward "https://hist.example")
        (should (equal "https://hist.example"
                       (get-text-property (match-beginning 0) 'help-echo))) ; history URL → linked
        (search-forward display-file nil t)
        (should (null (get-text-property (match-beginning 0) 'help-echo))) ; active file → skipped
        (search-forward "https://live.example")
        (should (null (get-text-property (match-beginning 0) 'help-echo))))) ; active URL → skipped
    ;; Cursor-row skip is unconditional: a URL on the cursor's line is
    ;; not linkified even when no `ghostel-input' marker covers it.  This
    ;; is what protects RET in REPLs like Gemini CLI or raw shells that
    ;; emit no OSC 133 sequences.  No trailing newline — cursor stays on
    ;; the typed line.
    (with-temp-buffer
      (insert "out https://before.example mid https://typed.example tail")
      (goto-char (point-max))                                           ; cursor on line 1
      (let ((ghostel-enable-url-detection t)
            (ghostel-enable-file-detection nil))
        (ghostel--detect-urls))
      (goto-char (point-min))
      (search-forward "https://before.example")
      (should (null (get-text-property (match-beginning 0) 'help-echo))) ; cursor row → skipped
      (search-forward "https://typed.example")
      (should (null (get-text-property (match-beginning 0) 'help-echo)))) ; cursor row → skipped
    ;; No OSC 133 markers at all (e.g. Gemini CLI prompt or a raw shell):
    ;; output on previous lines is still linkified, only the cursor row
    ;; is protected.
    (with-temp-buffer
      (insert "history https://past.example\n") ; line 1: previous output
      (insert "> https://typed.example tail")   ; line 2: REPL prompt with cursor
      (goto-char (point-max))                   ; cursor on line 2
      (let ((ghostel-enable-url-detection t)
            (ghostel-enable-file-detection nil))
        (ghostel--detect-urls))
      (goto-char (point-min))
      (search-forward "https://past.example")
      (should (equal "https://past.example"
                     (get-text-property (match-beginning 0) 'help-echo))) ; history → linked
      (search-forward "https://typed.example")
      (should (null (get-text-property (match-beginning 0) 'help-echo)))) ; cursor row → skipped
    ;; `ghostel-prompt' (prompt prefix) is never linkified — neither on
    ;; the active line nor in scrollback.  Path appears in the prompt's
    ;; cwd display; output below is plain text and stays linkifiable.
    (with-temp-buffer
      (let ((default-directory (file-name-directory test-file)))
        (insert (format "%s λ ls\n" display-file))        ; line 1: prompt prefix
        (insert (format "%s\n" display-file))             ; line 2: output
        (insert (format "%s λ " display-file))            ; line 3: live prompt
        ;; Prompt rows carry `ghostel-prompt' on the prefix; output does not.
        (save-excursion
          (goto-char (point-min))
          (let ((eol (line-end-position)))
            (put-text-property (point-min) eol 'ghostel-prompt t))
          (forward-line 2)
          (put-text-property (point) (point-max) 'ghostel-prompt t))
        (goto-char (point-max))
        (let ((ghostel-enable-url-detection nil)
              (ghostel-enable-file-detection t))
          (ghostel--detect-urls))
        (goto-char (point-min))
        (search-forward display-file nil t)               ; line 1: prompt prefix
        (should (null (get-text-property (match-beginning 0) 'help-echo)))
        (search-forward display-file nil t)               ; line 2: output
        (should (get-text-property (match-beginning 0) 'help-echo))
        (search-forward display-file nil t)               ; line 3: live prompt prefix
        (should (null (get-text-property (match-beginning 0) 'help-echo)))))))

(ert-deftest ghostel-test-delayed-redraw-defers-plain-link-detection ()
  "Redraw-triggered plain-text link detection should run after redraw."
  (let ((buf (generate-new-buffer " *ghostel-test-delayed-link*")))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (let ((ghostel--term t)
                (ghostel--input-mode 'emacs)
                (ghostel-enable-url-detection t)
                (ghostel-enable-file-detection nil)
                (ghostel-detect-password-prompts nil)
                (scheduled-count 0)
                timer-delay timer-repeat timer-fn timer-args)
            ;; FIXME: `ghostel--redraw' is stubbed because `ghostel--term'
            ;; here is the placeholder symbol `t', not a real native handle,
            ;; so the real renderer would crash.  The test still observes the
            ;; intended side effect (link-detection timer scheduling) via the
            ;; `run-with-timer' mock below.  A cleaner rewrite would require
            ;; spinning up a real terminal fixture.
            (cl-letf (((symbol-function 'run-with-timer)
                       (lambda (delay repeat fn &rest args)
                         (setq scheduled-count (1+ scheduled-count)
                               timer-delay delay
                               timer-repeat repeat
                               timer-fn fn
                               timer-args args)
                         'ghostel-test-link-timer))
                      ((symbol-function 'ghostel--redraw)
                       (lambda (&rest _)
                         ;; What the real renderer publishes: the buffer
                         ;; range it just rewrote.
                         (setq ghostel--repainted-region
                               (cons (point-min) (point-max)))
                         t))
                      ((symbol-function 'ghostel--window-anchored-p) #'ignore))
              (set-window-buffer (selected-window) buf)
              (let ((inhibit-read-only t))
                (insert "see https://example.com here\n"))
              (ghostel--redraw-now buf)
              (goto-char (point-min))
              (let* ((url "https://example.com")
                     (url-end (search-forward url nil t))
                     (url-beg (- url-end (length url))))
                (should url-end)
                (should (null (get-text-property url-beg 'help-echo)))
                (should (= scheduled-count 1))
                (should (numberp timer-delay))
                (should (> timer-delay 0))
                (should (null timer-repeat))
                (should timer-fn)
                ;; Move point off the URL line so the cursor-row skip in
                ;; `ghostel--detect-urls' doesn't mask the URL when the
                ;; queued detection runs.
                (goto-char (point-max))
                (apply timer-fn timer-args)
                (should (equal url
                               (get-text-property url-beg 'help-echo)))))))
      (kill-buffer buf))))

(ert-deftest ghostel-test-delayed-redraw-coalesces-plain-link-detection ()
  "Multiple redraws before the timer fires should share one detection pass."
  (let ((buf (generate-new-buffer " *ghostel-test-coalesced-link*")))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (let ((ghostel--term t)
                (ghostel--input-mode 'emacs)
                (ghostel-enable-url-detection t)
                (ghostel-enable-file-detection nil)
                (ghostel-detect-password-prompts nil)
                (scheduled-count 0)
                timer-repeat timer-fn timer-args)
            (cl-letf (((symbol-function 'run-with-timer)
                       (lambda (_delay repeat fn &rest args)
                         (setq scheduled-count (1+ scheduled-count)
                               timer-repeat repeat
                               timer-fn fn
                               timer-args args)
                         'ghostel-test-link-timer))
                      ((symbol-function 'ghostel--redraw)
                       (lambda (&rest _)
                         (setq ghostel--repainted-region
                               (cons (point-min) (point-max)))
                         t))
                      ((symbol-function 'ghostel--window-anchored-p) #'ignore))
              (set-window-buffer (selected-window) buf)
              (let ((inhibit-read-only t))
                (insert "first https://first.example\n"))
              (ghostel--redraw-now buf)
              (let ((inhibit-read-only t))
                (goto-char (point-max))
                (insert "second https://second.example\n"))
              (ghostel--redraw-now buf)
              (goto-char (point-min))
              (let* ((first-url "https://first.example")
                     (first-end (search-forward first-url nil t))
                     (first-beg (- first-end (length first-url)))
                     (second-url "https://second.example")
                     (second-end (search-forward second-url nil t))
                     (second-beg (- second-end (length second-url))))
                (should first-end)
                (should second-end)
                (should (null (get-text-property first-beg 'help-echo)))
                (should (null (get-text-property second-beg 'help-echo)))
                (should (= scheduled-count 1))
                (should (null timer-repeat))
                (should timer-fn)
                ;; Move point off the URL lines so the cursor-row skip in
                ;; `ghostel--detect-urls' doesn't mask either URL when the
                ;; queued detection runs.
                (goto-char (point-max))
                (apply timer-fn timer-args)
                (should (equal first-url
                               (get-text-property first-beg 'help-echo)))
                (should (equal second-url
                               (get-text-property second-beg 'help-echo)))))))
      (kill-buffer buf))))

(ert-deftest ghostel-test-detect-urls-allows-read-only-buffers ()
  "Plain-text link detection should still work silently in read-only buffers."
  (with-temp-buffer
    (let* ((url "https://example.com")
           (hook-ran nil))
      (insert "see " url " here\n")
      (put-text-property 5 (+ 5 (length url))
                         'modification-hooks
                         (list (lambda (&rest _)
                                 (setq hook-ran t)
                                 (barf-if-buffer-read-only))))
      (setq buffer-read-only t)
      (let ((ghostel-enable-url-detection t)
            (ghostel-enable-file-detection nil)
            (ghostel-plain-link-detection-delay 0))
        (should (eq 'ok
                    (ignore-errors
                      (ghostel--queue-plain-link-detection (point-min) (point-max))
                      'ok)))
        (should-not hook-ran)
        (should (equal url (get-text-property 5 'help-echo))))))
  (let* ((root (ghostel--resource-root))
         (test-file (file-relative-name
                     (expand-file-name "lisp/ghostel.el" root)
                     root)))
    (with-temp-buffer
      (let ((default-directory root))
        (insert (format "see %s:1 for details\n" test-file))
        (setq buffer-read-only t)
        (let ((ghostel-enable-url-detection nil)
              (ghostel-enable-file-detection t))
          (should (eq 'ok
                      (ignore-errors
                        (ghostel--detect-urls)
                        'ok)))
          (should (string-prefix-p
                   "fileref:"
                   (get-text-property 5 'help-echo))))))))

(ert-deftest ghostel-test-zero-delay-runs-plain-link-detection-synchronously ()
  "With delay set to 0, plain-link detection runs without scheduling a timer."
  (let ((buf (generate-new-buffer " *ghostel-test-zero-delay-link*")))
    (unwind-protect
        (with-current-buffer buf
          (let ((ghostel-enable-url-detection t)
                (ghostel-enable-file-detection nil)
                (ghostel-plain-link-detection-delay 0)
                (timer-scheduled nil)
                (inhibit-read-only t))
            (cl-letf (((symbol-function 'run-with-timer)
                       (lambda (&rest _)
                         (setq timer-scheduled t)
                         'ghostel-test-zero-delay-timer)))
              (insert "see https://example.com here\n")
              (ghostel--queue-plain-link-detection (point-min) (point-max))
              (should-not timer-scheduled)
              (should-not ghostel--plain-link-detection-timer)
              (goto-char (point-min))
              (let* ((url "https://example.com")
                     (url-end (search-forward url nil t))
                     (url-beg (- url-end (length url))))
                (should url-end)
                (should (equal url
                               (get-text-property url-beg 'help-echo)))))))
      (kill-buffer buf))))

(ert-deftest ghostel-test-sentinel-keeps-plain-link-detection-draining ()
  "Process exit must not drop a partly drained link scan.
A program that floods and then exits leaves a backlog that nothing
will ever repaint, so the remaining ticks have to run."
  (let ((buf (generate-new-buffer " *ghostel-test-sentinel-links*")))
    (unwind-protect
        (let ((proc (make-pipe-process :name "ghostel-test-sentinel-links"
                                       :buffer buf
                                       :noquery t)))
          (with-current-buffer buf
            (setq ghostel-kill-buffer-on-exit nil
                  ghostel--plain-link-detection-timer
                  (run-with-timer 60 nil #'ignore))
            (insert "backlog\n")
            (ghostel--queue-plain-link-detection (point-min) (point-max))
            (cl-letf (((symbol-function 'ghostel--kill-native-process) #'ignore))
              (ghostel--sentinel proc "finished\n"))
            (should ghostel--plain-link-detection-timer)
            (should ghostel--plain-link-detection-begin)
            (should ghostel--plain-link-detection-end))
          (when (process-live-p proc)
            (delete-process proc)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when ghostel--plain-link-detection-timer
            (cancel-timer ghostel--plain-link-detection-timer)))
        (kill-buffer buf)))))

(ert-deftest ghostel-test-hyperlink-navigation ()
  "Test `ghostel-next-hyperlink' / `ghostel-previous-hyperlink' search."
  :tags '(native)
  ;; Buffer layout (1-indexed positions):
  ;;   "AAA [LINK1] BBB [LINK2] CCC"
  ;;    123 4      5 6 7      8 9...
  (cl-flet ((setup ()
              (let ((buf (generate-new-buffer " *hyperlink-nav-test*")))
                (with-current-buffer buf
                  (insert "AAA ")                    ; 1..4
                  (let ((l1 (point)))                ; 5
                    (insert "LINK1")                 ; 5..9
                    (put-text-property l1 (point) 'help-echo "https://one"))
                  (insert " BBB ")                   ; 10..14
                  (let ((l2 (point)))                ; 15
                    (insert "LINK2")                 ; 15..19
                    (put-text-property l2 (point) 'help-echo "https://two"))
                  (insert " CCC"))                   ; 20..23
                buf)))
    ;; Forward from before any link lands on first link.
    (let ((buf (setup)))
      (unwind-protect
          (with-current-buffer buf
            (should (equal 5 (ghostel--find-next-link (point-min))))
            (should (equal 5 (ghostel--find-next-link 2)))
            ;; From inside link1, skip to link2.
            (should (equal 15 (ghostel--find-next-link 5)))
            (should (equal 15 (ghostel--find-next-link 7)))
            ;; From inside link2, nothing after.
            (should (null (ghostel--find-next-link 15)))
            (should (null (ghostel--find-next-link 17)))
            (should (null (ghostel--find-next-link (point-max)))))
        (kill-buffer buf)))
    ;; Backward.
    (let ((buf (setup)))
      (unwind-protect
          (with-current-buffer buf
            (should (equal 15 (ghostel--find-previous-link (point-max))))
            (should (equal 15 (ghostel--find-previous-link 22)))
            ;; From inside link2, find link1.
            (should (equal 5 (ghostel--find-previous-link 15)))
            (should (equal 5 (ghostel--find-previous-link 17)))
            ;; From inside link1, nothing before.
            (should (null (ghostel--find-previous-link 5)))
            (should (null (ghostel--find-previous-link 7)))
            (should (null (ghostel--find-previous-link (point-min)))))
        (kill-buffer buf)))
    ;; Empty buffer: no links at all.
    (with-temp-buffer
      (should (null (ghostel--find-next-link (point-min))))
      (should (null (ghostel--find-previous-link (point-max)))))
    ;; Buffer with no links but some text.
    (with-temp-buffer
      (insert "just some text with no links")
      (should (null (ghostel--find-next-link (point-min))))
      (should (null (ghostel--find-previous-link (point-max)))))
    ;; Commands are interactive.
    (should (commandp #'ghostel-next-hyperlink))
    (should (commandp #'ghostel-previous-hyperlink))))

(ert-deftest ghostel-test-hyperlink-navigation-skips-shared-id ()
  "Multiple help-echo runs sharing `ghostel-link-id' navigate as one logical link.
Reproduces the wrapped-OSC8-in-a-box case from issue #125 at the elisp
helper layer (no native module needed).  Layout puts two same-id runs
back-to-back (no different-id link between them) so the dedup loop has
to step past more than one run before landing on a different id."
  ;; Buffer (1-indexed):
  ;;   "AAA A1 BBB A2 CCC other DDD"
  ;;        ^5..6  ^12..13  ^19..23
  ;; A1 and A2 carry id "shared"; `other' carries id "other".
  (let ((buf (generate-new-buffer " *hyperlink-shared-id*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "AAA ")                ; 1..4
          (let ((p (point)))             ; 5
            (insert "A1")                ; 5..6
            (put-text-property p (point) 'help-echo "https://shared")
            (put-text-property p (point) 'ghostel-link-id "shared"))
          (insert " BBB ")               ; 7..11
          (let ((p (point)))             ; 12
            (insert "A2")                ; 12..13
            (put-text-property p (point) 'help-echo "https://shared")
            (put-text-property p (point) 'ghostel-link-id "shared"))
          (insert " CCC ")               ; 14..18
          (let ((p (point)))             ; 19
            (insert "other")             ; 19..23
            (put-text-property p (point) 'help-echo "https://other")
            (put-text-property p (point) 'ghostel-link-id "other"))
          (insert " DDD")                ; 24..27

          ;; Forward from inside A1: dedup skips A2 (shared id) and lands
          ;; on `other'.
          (should (equal 19 (ghostel--find-next-link 5)))
          ;; Forward from inside A2 also dedupes; lands on `other'.
          (should (equal 19 (ghostel--find-next-link 12)))
          ;; Outside any link, skip-id is nil → no dedup, lands on A1.
          (should (equal 5 (ghostel--find-next-link (point-min))))
          ;; Between A1 and A2 (no link), skip-id is nil → lands on A2.
          (should (equal 12 (ghostel--find-next-link 8)))
          ;; Forward from inside `other' has nothing left.
          (should (null (ghostel--find-next-link 19)))

          ;; Backward from inside A2: must step PAST A1 (shared id) → nil.
          (should (null (ghostel--find-previous-link 12)))
          ;; Backward from inside `other': lands on A1 (the URL's first chunk,
          ;; not A2 the last chunk) by walking back over same-id runs.
          (should (equal 5 (ghostel--find-previous-link 19)))
          ;; Outside any link, skip-id is nil → lands on the last link.
          (should (equal 19 (ghostel--find-previous-link (point-max)))))
      (kill-buffer buf))))

(ert-deftest ghostel-test-hyperlink-navigation-previous-lands-at-url-start ()
  "`ghostel--find-previous-link' lands at the URL's first chunk, not its last.
For a wrapped OSC 8 URL emitted as two chunks sharing `ghostel-link-id',
backward navigation from below the URL should skip the second chunk and
land on the start of the first chunk."
  ;; Buffer:
  ;;   "AAA U1 BBB U2 CCC DDD"
  ;;        ^5..6 ^12..13
  ;; U1 and U2 carry id "wrapped"; nothing else carries a link-id.
  (let ((buf (generate-new-buffer " *hyperlink-url-start*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "AAA ")                ; 1..4
          (let ((p (point)))             ; 5
            (insert "U1")
            (put-text-property p (point) 'help-echo "https://wrapped")
            (put-text-property p (point) 'ghostel-link-id "wrapped"))
          (insert " BBB ")
          (let ((p (point)))             ; 12
            (insert "U2")
            (put-text-property p (point) 'help-echo "https://wrapped")
            (put-text-property p (point) 'ghostel-link-id "wrapped"))
          (insert " CCC DDD")
          ;; From past the URL, backward lands on U1 (not U2).
          (should (equal 5 (ghostel--find-previous-link (point-max))))
          ;; Forward still lands on U1 naturally (URL start).
          (should (equal 5 (ghostel--find-next-link (point-min)))))
      (kill-buffer buf))))

(ert-deftest ghostel-test-hyperlink-navigation-shared-id-no-link-id-property ()
  "Runs without `ghostel-link-id' (auto-detected URL, fileref) are never deduped.
The dedup must only kick in when both ends carry a non-nil link id."
  (with-temp-buffer
    (insert "AAA URL1 BBB URL2 CCC")
    ;; Plain-text URL detection sets only help-echo, no link-id.
    (put-text-property 5 9 'help-echo "https://one")
    (put-text-property 14 18 'help-echo "https://two")
    ;; From inside URL1, URL2 is still found (no skip).
    (should (equal 14 (ghostel--find-next-link 5)))
    (should (equal 5 (ghostel--find-previous-link 14)))))

(ert-deftest ghostel-test-hyperlink-navigation-wrap ()
  "Test that `ghostel--goto-hyperlink' wraps and errors cleanly."
  :tags '(native)
  ;; Wrap: from past the last link, next jumps back to first.
  (with-temp-buffer
    (insert "AAA LINK1 BBB LINK2 CCC")
    (put-text-property 5 10 'help-echo "https://one")
    (put-text-property 15 20 'help-echo "https://two")
    (goto-char (point-max))
    ;; No link after point — wraps to link1.
    (let ((inhibit-message t))
      (ghostel--goto-hyperlink 'next))
    (should (equal 5 (point)))
    ;; At point-min, going backward wraps to the last link.
    (goto-char (point-min))
    (let ((inhibit-message t))
      (ghostel--goto-hyperlink 'previous))
    (should (equal 15 (point))))
  ;; No links at all → user-error.
  (with-temp-buffer
    (insert "no links here at all")
    (should-error (ghostel--goto-hyperlink 'next) :type 'user-error)
    (should-error (ghostel--goto-hyperlink 'previous) :type 'user-error)))

(ert-deftest ghostel-test-scrollback-preserves-url-properties ()
  "Verify delayed plain-link properties survive scrollback promotion.
When libghostty pushes a row into scrollback, the redraw promotes the
existing buffer text instead of fetching a fresh copy from libghostty,
so any text properties the row earned while it was the viewport stay
attached."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-sb-url*")))
    (unwind-protect
        (with-current-buffer buf
          (set-window-buffer (selected-window) (current-buffer))
          (ghostel-mode)
          (let* ((term (ghostel--new 5 80 1000))
                 (ghostel--term term)
                 (ghostel--term-rows 5)
                 (ghostel-plain-link-detection-delay 0)
                 (inhibit-read-only t)
                 (ghostel-enable-url-detection t)
                 (ghostel-enable-file-detection nil))
            ;; Write a row with a URL while it's in the viewport.
            (ghostel--write-vt term "see https://example.com here\r\n")
            ;; Run the supported redraw path; zero delay keeps the deferred
            ;; post-processing deterministic while still exercising it.
            (ghostel--redraw-now buf)
            ;; Sanity: delayed plain-link detection applied a help-echo while
            ;; the row is visible.
            (goto-char (point-min))
            (let ((url-pos (search-forward "https://example.com" nil t)))
              (should url-pos)
              (should (equal "https://example.com"
                             (get-text-property (- url-pos 19) 'help-echo))))
            ;; Now scroll the URL row off the active screen.
            (dotimes (_ 6) (ghostel--write-vt term "filler\r\n"))
            (ghostel--redraw-now buf)
            ;; The URL row now lives in the scrollback region of the buffer.
            (goto-char (point-min))
            (let ((url-pos (search-forward "https://example.com" nil t)))
              (should url-pos)
              ;; The clickable text properties survived the scroll because
              ;; promotion preserved the buffer text instead of re-fetching
              ;; from libghostty.
              (should (equal "https://example.com"
                             (get-text-property (- url-pos 19) 'help-echo))))))
      (kill-buffer buf))))


;;; Soft-wrapped links

(defun ghostel-test--wrap-split (text column)
  "Insert TEXT into the current buffer, wrapped at COLUMN like the terminal.
The break is a real newline carrying `ghostel-wrap', matching what
the renderer commits for a row the terminal wrapped."
  (insert (substring text 0 column))
  (insert (propertize "\n" 'ghostel-wrap t))
  (insert (substring text column)))

(defun ghostel-test--link-runs ()
  "Return a list of (TEXT URI ID) for every `help-echo' run in the buffer."
  (save-excursion
    (let ((pos (point-min))
          runs)
      (while (setq pos (text-property-not-all pos (point-max) 'help-echo nil))
        (let ((end (or (next-single-property-change pos 'help-echo)
                       (point-max))))
          (push (list (buffer-substring-no-properties pos end)
                      (get-text-property pos 'help-echo)
                      (get-text-property pos 'ghostel-link-id))
                runs)
          (setq pos end)))
      (nreverse runs))))

(ert-deftest ghostel-test-detect-file-across-soft-wrap ()
  "A path the terminal split across rows is detected as one link.
Both rows carry the whole `fileref:' URI and a shared
`ghostel-link-id', and the wrap newline itself stays unmarked."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (with-temp-buffer
      (insert "see ")
      (ghostel-test--wrap-split (concat file ":42") 20)
      (insert " end\n")
      (ghostel--detect-urls)
      (let ((runs (ghostel-test--link-runs)))
        (should (= 2 (length runs)))                        ; one run per row
        (should (equal (list (concat "fileref:" file ":42")
                             (concat "fileref:" file ":42"))
                       (mapcar #'cadr runs)))               ; whole URI on both
        (should (equal (nth 2 (car runs)) (nth 2 (cadr runs)))) ; shared id
        (should (nth 2 (car runs))))                        ; and it is set
      ;; The row break must stay clickable-free, or copying the link would
      ;; drag the newline in.
      (let ((wrap (text-property-not-all (point-min) (point-max)
                                         'ghostel-wrap nil)))
        (should wrap)
        (should-not (get-text-property wrap 'help-echo))))))

(ert-deftest ghostel-test-detect-url-across-soft-wrap ()
  "A URL split across rows is detected as one link."
  (with-temp-buffer
    (insert "go ")
    (ghostel-test--wrap-split "https://example.com/very/long/path" 22)
    (insert " end\n")
    (let ((ghostel-enable-url-detection t))
      (ghostel--detect-urls))
    (let ((runs (ghostel-test--link-runs)))
      (should (= 2 (length runs)))
      (should (equal '("https://example.com/very/long/path"
                       "https://example.com/very/long/path")
                     (mapcar #'cadr runs)))
      (should (equal (nth 2 (car runs)) (nth 2 (cadr runs)))))))

(ert-deftest ghostel-test-detect-ignores-hard-newline ()
  "A path broken by a real newline is not joined.
Only `ghostel-wrap' newlines come from terminal wrapping; a
newline the program printed separates two unrelated lines."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (with-temp-buffer
      (insert "see " (substring file 0 20) "\n" (substring file 20) ":42 end\n")
      (ghostel--detect-urls)
      (should-not (seq-find (lambda (run) (equal (cadr run)
                                                 (concat "fileref:" file ":42")))
                            (ghostel-test--link-runs))))))

(ert-deftest ghostel-test-soft-wrapped-link-navigates-as-one ()
  "Link navigation treats the rows of a wrapped link as a single link.
`ghostel--find-next-link' skips the continuation row via the shared
`ghostel-link-id', and separate occurrences keep separate ids so the
second one is still reachable."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (with-temp-buffer
      (insert "one ")
      (ghostel-test--wrap-split (concat file ":1") 20)
      (insert " x\ntwo ")
      (ghostel-test--wrap-split (concat file ":2") 20)
      (insert " y\n")
      (ghostel--detect-urls)
      (let* ((first (ghostel--find-next-link (point-min)))
             (second (and first (ghostel--find-next-link first))))
        (should first)
        (should second)
        ;; Two links, not four: each pair of rows counts once.
        (should-not (ghostel--find-next-link second))
        (should-not (equal (get-text-property first 'ghostel-link-id)
                           (get-text-property second 'ghostel-link-id)))))))

(ert-deftest ghostel-test-detect-skips-wrapped-cursor-line ()
  "The whole line being typed is skipped, not just the cursor's row.
A long command line occupies several rows; the path sits on the
first one while the cursor is still on the last, and none of it may
be linkified while the user is editing it."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (with-temp-buffer
      ;; Path complete on row 1, cursor down on row 2.
      (insert "echo " file ":42 ")
      (insert (propertize "\n" 'ghostel-wrap t))
      (insert "still typing")
      (let ((ghostel--cursor-char-pos (point-max)))
        (ghostel--detect-urls))
      (should-not (text-property-not-all (point-min) (point-max)
                                         'help-echo nil)))))

(ert-deftest ghostel-test-detect-extends-region-to-logical-line ()
  "Scanning from a continuation row still sees the whole link.
The live scan starts at the viewport's first row, which can be the
middle of a line the terminal wrapped."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (with-temp-buffer
      (insert "see ")
      (ghostel-test--wrap-split (concat file ":42") 20)
      (insert " end\n")
      (goto-char (point-max))
      (let ((row2 (save-excursion (goto-char (point-min))
                                  (forward-line 1)
                                  (point))))
        ;; Region starts mid-link, as `ghostel--viewport-start' can.
        (ghostel--detect-urls row2 (point-max))
        (let ((runs (ghostel-test--link-runs)))
          (should (= 2 (length runs)))
          (should (equal (list (concat "fileref:" file ":42"))
                         (seq-uniq (mapcar #'cadr runs)))))
        ;; And symmetrically when the region ends mid-link.
        (let ((inhibit-read-only t))
          (remove-text-properties (point-min) (point-max)
                                  '(help-echo nil mouse-face nil keymap nil
                                              ghostel-link-id nil
                                              ghostel-link-text nil)))
        (ghostel--detect-urls (point-min) (1- row2))
        (let ((runs (ghostel-test--link-runs)))
          (should (= 2 (length runs)))
          (should (equal (list (concat "fileref:" file ":42"))
                         (seq-uniq (mapcar #'cadr runs)))))))))

(ert-deftest ghostel-test-detect-file-across-three-rows ()
  "A link spanning more than two rows is still one link.
Every row carries the whole URI and they share one id, so the
offset mapping is exercised with several chunks."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file))
         (target (concat file ":42"))
         (third (/ (length target) 3)))
    (with-temp-buffer
      (insert "see " (substring target 0 third))
      (insert (propertize "\n" 'ghostel-wrap t))
      (insert (substring target third (* 2 third)))
      (insert (propertize "\n" 'ghostel-wrap t))
      (insert (substring target (* 2 third)) " end\n")
      (ghostel--detect-urls)
      (let ((runs (ghostel-test--link-runs)))
        (should (= 3 (length runs)))
        (should (seq-every-p (lambda (run)
                               (equal (cadr run) (concat "fileref:" target)))
                             runs))
        (should (= 1 (length (seq-uniq (mapcar (lambda (run) (nth 2 run))
                                               runs)))))))))

(ert-deftest ghostel-test-detect-bounds-huge-joined-line ()
  "Joining stops before a line grows into a regexp stack overflow.
A megabyte of unbroken output — a minified blob, base64 — is one
logical line; joining all of it would hand the URL pattern a match
candidate hundreds of thousands of characters long."
  (with-temp-buffer
    (insert "https://example.com/")
    (dotimes (_ 4000)
      (insert (make-string 80 ?x))
      (insert (propertize "\n" 'ghostel-wrap t)))
    (let ((ghostel-enable-url-detection t))
      ;; The failure mode is a signal, not a wrong result.
      (should (progn (ghostel--detect-urls) t))
      ;; Joining restarts at the row limit, so the rows past it are scanned
      ;; on their own instead of being swallowed into one link.
      (should-not (get-text-property (- (point-max) 2) 'help-echo)))))

(defmacro ghostel-test--with-link-fixture (spec &rest body)
  "Run BODY with DIR bound to a temp directory holding a one-line FILE.
SPEC is (DIR FILE).  `default-directory' is the temp directory, so a
detected path resolves there and nothing depends on where this
checkout happens to live."
  (declare (indent 1))
  (pcase-let ((`(,dir ,file) spec))
    `(let* ((,dir (file-name-as-directory (make-temp-file "ghostel-link-" t)))
            (,file (expand-file-name "a.el" ,dir))
            (default-directory ,dir))
       (unwind-protect
           (progn (with-temp-file ,file (insert "x\n"))
                  ,@body)
         (delete-directory ,dir t)))))

(ert-deftest ghostel-test-detect-refreshes-partly-repainted-link ()
  "A link whose target changed is re-evaluated, not left as it was.
The renderer rewrites only the rows that changed, so the rows of a
wrapped link that did not change would otherwise keep pointing at
text they no longer hold — here the line number shrinks from 912 to
9 when the continuation row loses its digits."
  (ghostel-test--with-link-fixture (dir file)
    (with-temp-buffer
      (insert "see " file ":9")
      (insert (propertize "\n" 'ghostel-wrap t))
      (insert "12 rest\n")
      (goto-char (point-max))
      (ghostel--detect-urls)
      (should (equal (concat "fileref:" file ":912")
                     (get-text-property 5 'help-echo)))
      (save-excursion
        (goto-char (point-min))
        (forward-line 1)
        (delete-region (point) (line-end-position))
        (insert " rest"))
      (goto-char (point-max))
      (ghostel--detect-urls)
      (should (equal (concat "fileref:" file ":9")
                     (get-text-property 5 'help-echo))))))

(ert-deftest ghostel-test-detect-drops-stranded-link ()
  "A link no match covers any more is removed, not left behind.
Repainting the continuation row can leave the first row of a wrapped
link pointing at a path that is no longer on screen."
  (ghostel-test--with-link-fixture (dir file)
    (with-temp-buffer
      (insert "see " (substring file 0 (- (length file) 3)))
      (insert (propertize "\n" 'ghostel-wrap t))
      (insert (substring file (- (length file) 3)) ":9 rest\n")
      (goto-char (point-max))
      (ghostel--detect-urls)
      (should (equal (concat "fileref:" file ":9")
                     (get-text-property 5 'help-echo)))
      (save-excursion
        (goto-char (point-min))
        (forward-line 1)
        (delete-region (point) (line-end-position))
        (insert "hello world"))
      (goto-char (point-max))
      (ghostel--detect-urls)
      (should-not (get-text-property 5 'help-echo))
      (should-not (get-text-property 5 'keymap))
      (should-not (get-text-property 5 'mouse-face))
      (should-not (get-text-property 5 'ghostel-link-id))
      (should-not (get-text-property 5 'ghostel-link-text)))))

(ert-deftest ghostel-test-detect-keeps-link-across-directory-change ()
  "Output already linkified keeps its target when the shell changes directory.
Directory tracking moves `default-directory' as the user `cd's, but a
line printed earlier still refers to where it was printed — and a
same-named file in the new directory must not silently take over."
  (ghostel-test--with-link-fixture (dir _file)
    (let ((from (expand-file-name "from/src/" dir))
          (to (expand-file-name "to/src/" dir)))
      (make-directory from t)
      (make-directory to t)
      (with-temp-file (expand-file-name "main.rs" from) (insert "x\n"))
      (with-temp-file (expand-file-name "main.rs" to) (insert "y\n"))
      (with-temp-buffer
        (insert "error at src/main.rs:42 boom\n")
        (goto-char (point-max))
        (let ((default-directory (expand-file-name "from/" dir)))
          (ghostel--detect-urls))
        (let ((target (concat "fileref:" (expand-file-name "main.rs" from)
                              ":42")))
          (should (equal target (get-text-property 10 'help-echo)))
          (let ((default-directory (expand-file-name "to/" dir)))
            (ghostel--detect-urls))
          (should (equal target (get-text-property 10 'help-echo))))))))

(ert-deftest ghostel-test-detect-keeps-unscanned-links ()
  "A scan with one pattern switched off leaves the other's links alone.
Clearing links no match covers must not mistake `not scanned for'
for `no longer there'."
  (ghostel-test--with-link-fixture (dir file)
    (with-temp-buffer
      (insert "go https://example.com/x end\n")
      (goto-char (point-max))
      (ghostel--detect-urls)
      (should (equal "https://example.com/x" (get-text-property 4 'help-echo)))
      (let ((ghostel-enable-url-detection nil))
        (ghostel--detect-urls))
      (should (equal "https://example.com/x" (get-text-property 4 'help-echo))))
    (with-temp-buffer
      (insert "see " file ":9 end\n")
      (goto-char (point-max))
      (ghostel--detect-urls)
      (should (equal (concat "fileref:" file ":9")
                     (get-text-property 5 'help-echo)))
      (let ((ghostel-enable-file-detection nil))
        (ghostel--detect-urls))
      (should (equal (concat "fileref:" file ":9")
                     (get-text-property 5 'help-echo))))))

(ert-deftest ghostel-test-detect-url-wins-over-path-inside-it ()
  "A URL keeps its link even when its own text looks like a path.
`http://tmp/x' contains `//tmp/x', which the file pattern matches and
which may name a real file — the URL must not be replaced by it, and
the file must not be stat'ed on every scan."
  (ghostel-test--with-link-fixture (dir _file)
    (let* ((url (concat "http:/" dir "a.el")))
      ;; The URL's path half is exactly the fixture file, which exists.
      (with-temp-buffer
        (insert "get " url " done\n")
        (goto-char (point-max))
        (let ((stats 0))
          (cl-letf* ((real (symbol-function 'file-exists-p))
                     ((symbol-function 'file-exists-p)
                      (lambda (f) (setq stats (1+ stats)) (funcall real f))))
            (dotimes (_ 3) (ghostel--detect-urls)))
          (should (equal url (get-text-property 5 'help-echo)))
          ;; One run, not a URL prefix followed by a fileref.
          (should (= 1 (length (ghostel-test--link-runs))))
          (should (zerop stats)))
        ;; Still protected once URL detection is switched off, so toggling
        ;; the option cannot turn an existing URL link into a file link.
        ;; Assert past `http:', where a file match would start.
        (let ((ghostel-enable-url-detection nil))
          (ghostel--detect-urls))
        (should (equal url (get-text-property 12 'help-echo)))
        (should (= 1 (length (ghostel-test--link-runs))))))))

(ert-deftest ghostel-test-detect-links-path-inside-url-as-file ()
  "A file named inside a URL links to the file; the rest keeps the URL.
The host, scheme and closing paren still carry the whole URL, so a
click there opens it in full."
  (ghostel-test--with-link-fixture (dir file)
    (with-temp-buffer
      (insert " https://example.com/upload(" file ") end\n")
      (goto-char (point-max))
      (ghostel--detect-urls)
      (let ((url (concat "https://example.com/upload(" file ")")))
        (should (equal url (get-text-property 10 'help-echo)))
        (should (equal (concat "fileref:" file)
                       (get-text-property (+ 2 (length "https://example.com/upload("))
                                          'help-echo)))
        (should (equal url (get-text-property (+ 1 (length url)) 'help-echo))))
      (ignore dir))))

(ert-deftest ghostel-test-detect-skips-double-slash-paths ()
  "A `//' candidate is a comment or URL half, never checked or linked.
On Windows it would name a network share and block on its host.
A single leading slash and relative paths still link."
  (ghostel-test--with-link-fixture (dir file)
    (with-temp-buffer
      (insert "npm warn `//registry.example.com/api/` // " file "\n")
      (goto-char (point-max))
      (let ((checked nil))
        (cl-letf* ((exists (symbol-function 'file-exists-p))
                   ((symbol-function 'file-exists-p)
                    (lambda (f) (push f checked) (funcall exists f))))
          (ghostel--detect-urls))
        (should-not (seq-find (lambda (f) (string-prefix-p "//" f)) checked)))
      (should (equal (list (concat "fileref:" file))
                     (mapcar #'cadr (ghostel-test--link-runs))))
      (ignore dir))))

(ert-deftest ghostel-test-detect-skips-slash-backslash-paths ()
  "A `/\\' candidate, as in the regex `/\\r/g', is never checked or linked.
On Windows it expands to a `//' network share."
  (ghostel-test--with-link-fixture (dir file)
    (with-temp-buffer
      (insert "s.replace(/\\r/g, '') x = /\\d+/.test(y) " file "\n")
      (goto-char (point-max))
      (let ((checked nil))
        (cl-letf* ((exists (symbol-function 'file-exists-p))
                   ((symbol-function 'file-exists-p)
                    (lambda (f) (push f checked) (funcall exists f))))
          (ghostel--detect-urls))
        (should-not (seq-find (lambda (f) (string-match-p "\\`/[/\\]" f))
                              checked)))
      (should (equal (list (concat "fileref:" file))
                     (mapcar #'cadr (ghostel-test--link-runs))))
      (ignore dir))))

(ert-deftest ghostel-test-detect-replaces-stale-url-link-in-one-scan ()
  "A leftover URL link over what is now a path becomes the path link.
One scan is enough: the file pass must not treat a URL link no URL
match covers as a URL that still owns the text."
  (ghostel-test--with-link-fixture (dir file)
    (with-temp-buffer
      (insert "x " file ":9 end\n")
      (goto-char (point-max))
      ;; Simulate the leftover an earlier scan would have attached.
      (let ((beg 3)
            (end (+ 3 (length file))))
        (put-text-property beg end 'help-echo "http://old.example")
        (put-text-property beg end 'ghostel-link-text "http://old.example")
        (put-text-property beg end 'ghostel-link-id
                           (cons 'ghostel-detected 99)))
      (ghostel--detect-urls)
      (should (equal (concat "fileref:" file ":9")
                     (get-text-property 3 'help-echo)))
      (ignore dir))))

(ert-deftest ghostel-test-detect-keeps-osc8-links-when-sweeping ()
  "Clearing stranded links never touches a link ghostel did not detect."
  (with-temp-buffer
    (insert "plain text here\n")
    (put-text-property 1 6 'help-echo "https://osc8.example")
    (put-text-property 1 6 'ghostel-link-id "A")
    (goto-char (point-max))
    (ghostel--detect-urls)
    (should (equal "https://osc8.example" (get-text-property 1 'help-echo)))
    (should (equal "A" (get-text-property 1 'ghostel-link-id)))))

(ert-deftest ghostel-test-detect-keeps-link-across-repeated-scans ()
  "Rescanning unchanged output leaves its links exactly as they are."
  (ghostel-test--with-link-fixture (dir file)
    (with-temp-buffer
      (insert "see " file ":9 end\n")
      (goto-char (point-max))
      (ghostel--detect-urls)
      (let ((id (get-text-property 5 'ghostel-link-id)))
        (dotimes (_ 5) (ghostel--detect-urls))
        (should (equal (concat "fileref:" file ":9")
                       (get-text-property 5 'help-echo)))
        ;; A fresh id every pass would mean the link is rewritten each time.
        (should (equal id (get-text-property 5 'ghostel-link-id)))))))

(ert-deftest ghostel-test-detect-leaves-foreign-link-alone ()
  "An OSC 8 span overlapping a detected match keeps its own target.
Checked wherever the span falls: over the start of the match, inside
the first row, and on the continuation row."
  (ghostel-test--with-link-fixture (dir file)
    (dolist (spot '(start middle continuation))
      (with-temp-buffer
        (insert "see " (substring file 0 12))
        (insert (propertize "\n" 'ghostel-wrap t))
        (insert (substring file 12) ":9 end\n")
        (let ((row2 (save-excursion (goto-char (point-min))
                                    (forward-line 1)
                                    (point))))
          (pcase spot
            ('start (put-text-property 5 12 'help-echo "https://osc8.example"))
            ('middle (put-text-property 8 14 'help-echo "https://osc8.example"))
            ('continuation (put-text-property row2 (+ row2 3)
                                              'help-echo "https://osc8.example")))
          (goto-char (point-max))
          (ghostel--detect-urls)
          ;; The foreign span is untouched and the match is left alone.
          (should (equal "https://osc8.example"
                         (get-text-property
                          (pcase spot ('start 5) ('middle 8) ('continuation row2))
                          'help-echo)))
          (should-not (equal (concat "fileref:" file ":9")
                             (get-text-property 5 'help-echo))))))))

(ert-deftest ghostel-test-soft-wrapped-link-survives-unwrap ()
  "Rows linkified live merge into one run once the rows are joined.
`ghostel-compile' joins soft-wrapped rows when a run finishes; the
link must not end up with a gap where the row break was."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (with-temp-buffer
      (insert "err ")
      (ghostel-test--wrap-split (concat file ":42") 20)
      (insert " boom\n")
      (ghostel--detect-urls)
      (should (= 2 (length (ghostel-test--link-runs))))
      (ghostel-compile--unwrap-soft-wraps)
      (let ((runs (ghostel-test--link-runs)))
        (should (= 1 (length runs)))
        (should (equal (concat file ":42") (car (car runs))))
        ;; Clickable end to end, including where the break used to be.
        (let ((start (text-property-not-all (point-min) (point-max)
                                            'help-echo nil)))
          (dotimes (i (length (concat file ":42")))
            (should (get-text-property (+ start i) 'keymap))
            (should (get-text-property (+ start i) 'mouse-face))))))))

(ert-deftest ghostel-test-detect-file-across-soft-wrap-native ()
  "The renderer's own wrap newlines make a long path detectable.
Drives a narrow terminal so libghostty wraps the path itself,
rather than relying on a hand-built `ghostel-wrap' newline."
  :tags '(native)
  ;; Half the line, so the path spans several rows however deep this
  ;; checkout sits.
  (let* ((file (locate-library "ghostel"))
         (line (concat "see " file ":42 end"))
         (cols (/ (length line) 2)))
    (ghostel-test--with-terminal-buffer (_buf term 10 cols 1000)
      (let* ((default-directory (file-name-directory file))
             (inhibit-read-only t))
        (ghostel--write-vt term (concat line "\r\n"))
        (ghostel--redraw term t)
        (ghostel--detect-urls)
        (let ((runs (ghostel-test--link-runs)))
          (should (> (length runs) 1))  ; the renderer split the path
          (should (seq-every-p (lambda (run)
                                 (equal (cadr run)
                                        (concat "fileref:" file ":42")))
                               runs))
          (should (= 1 (length (seq-uniq (mapcar (lambda (run) (nth 2 run))
                                                 runs))))))))))

(ert-deftest ghostel-test-detect-file-survives-reflow-native ()
  "A link keeps working after a resize reflows the terminal.
Narrowing the terminal re-splits a path that fitted on one row,
which used to drop the link entirely."
  :tags '(native)
  ;; Both widths follow the path: it has to fit on one row before the
  ;; resize and need several after, wherever this checkout sits.
  (let* ((file (locate-library "ghostel"))
         (wide (+ (length file) 10))
         (narrow (/ (length file) 2)))
    (ghostel-test--with-terminal-buffer (_buf term 10 wide 1000)
      (let* ((default-directory (file-name-directory file))
             (uri (concat "fileref:" file ":42"))
             (inhibit-read-only t))
        (ghostel--write-vt term (concat file ":42\r\n"))
        (ghostel--redraw term t)
        (ghostel--detect-urls)
        (should (= 1 (length (ghostel-test--link-runs)))) ; one row before
        (should (equal (list uri)
                       (seq-uniq (mapcar #'cadr (ghostel-test--link-runs)))))
        ;; Reflow: the same output now needs several rows.
        (ghostel--set-size term 10 narrow)
        (ghostel--redraw term t)
        (ghostel--detect-urls)
        (let ((runs (ghostel-test--link-runs)))
          (should (> (length runs) 1))
          (should (equal (list uri) (seq-uniq (mapcar #'cadr runs))))
          ;; The rows must still form one link, not several.
          (should (= 1 (length (seq-uniq (mapcar (lambda (run) (nth 2 run))
                                                 runs))))))))))


;;; thing-at-point and ffap across soft-wrapped rows

(defmacro ghostel-test--with-thingatpt-buffer (&rest body)
  "Run BODY in a `ghostel-mode' temp buffer with renderer-owned inserts.
The mode registers the providers `thing-at-point' consults; `insert'
and `ghostel-test--wrap-split' work despite the read-only default."
  (declare (indent 0) (debug t))
  `(with-temp-buffer
     (ghostel-mode)
     (ghostel-test--with-rendered-output
       ,@body)))

(ert-deftest ghostel-test-thingatpt-filename-across-soft-wrap ()
  "`thing-at-point' returns the whole path from either fragment.
`filename' drops the `:LINE' tail so `existing-filename' (which
expands and stats it) works; both fragments answer alike."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (ghostel-test--with-thingatpt-buffer
      (insert "see ")
      (ghostel-test--wrap-split (concat file ":42") 20)
      (insert " end\n")
      (ghostel--detect-urls)
      (dolist (pos (list 10                            ; first fragment
                         (+ 10 (- (length file) 15)))) ; second fragment
        (goto-char pos)
        (should (equal file (thing-at-point 'filename)))
        (should (equal file (thing-at-point 'existing-filename)))))))

(ert-deftest ghostel-test-thingatpt-filename-unwrapped-link-drops-tail ()
  "On an unwrapped detected link, `filename' still drops the tail."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (ghostel-test--with-thingatpt-buffer
      (insert "see " file ":42:7 end\n")
      (ghostel--detect-urls)
      (goto-char 10)
      (should (equal file (thing-at-point 'filename))))))

(ert-deftest ghostel-test-thingatpt-filename-fallback-without-link ()
  "A wrapped path that names no file still yields the joined token.
Detection attaches no link (the file does not exist), so the
provider extracts the filename-character run from the joined line."
  (ghostel-test--with-thingatpt-buffer
    (insert "see ")
    (ghostel-test--wrap-split "/no/such/dir/deeply/nested/file.rb:4" 20)
    (insert " end\n")
    (ghostel--detect-urls)
    ;; Both fragments: the second exercises the offset map past the wrap.
    (dolist (pos '(10 30))
      (goto-char pos)
      (should (equal "/no/such/dir/deeply/nested/file.rb:4"
                     (thing-at-point 'filename))))))

(ert-deftest ghostel-test-thingatpt-url-across-soft-wrap ()
  "`thing-at-point' returns the whole URL from either fragment."
  (ghostel-test--with-thingatpt-buffer
    (insert "go ")
    (ghostel-test--wrap-split "https://example.com/very/long/path" 22)
    (insert " end\n")
    (let ((ghostel-enable-url-detection t))
      (ghostel--detect-urls))
    (dolist (pos '(6 30))
      (goto-char pos)
      (should (equal "https://example.com/very/long/path"
                     (thing-at-point 'url))))))

(ert-deftest ghostel-test-thingatpt-url-fallback-without-link ()
  "A wrapped URL yields the whole match even with detection off.
Covers the active prompt line, which detection skips, and users who
disable `ghostel-enable-url-detection'."
  (ghostel-test--with-thingatpt-buffer
    (insert "go ")
    (ghostel-test--wrap-split "https://example.com/very/long/path" 22)
    (insert " end\n")
    (goto-char 6)
    (should (equal "https://example.com/very/long/path"
                   (thing-at-point 'url)))))

(ert-deftest ghostel-test-thingatpt-url-of-osc8-link-is-target ()
  "On an OSC 8 link, `thing-at-point' returns the target, not the text."
  (ghostel-test--with-thingatpt-buffer
    (insert "click here\n")
    (add-text-properties 7 11 (list 'help-echo "https://example.com"
                                    'keymap ghostel-link-map
                                    'ghostel-link-id "osc8"))
    (goto-char 8)
    (should (equal "https://example.com" (thing-at-point 'url)))
    (should-not (thing-at-point 'existing-filename))))

(ert-deftest ghostel-test-thingatpt-bounds-span-the-wrap ()
  "`bounds-of-thing-at-point' covers every fragment of a wrapped link."
  (skip-unless (boundp 'bounds-of-thing-at-point-provider-alist))
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (ghostel-test--with-thingatpt-buffer
      (insert "see ")
      (ghostel-test--wrap-split (concat file ":42") 20)
      (insert " end\n")
      (ghostel--detect-urls)
      (goto-char 10)
      (let ((bounds (bounds-of-thing-at-point 'filename)))
        (should bounds)
        ;; Text plus the one wrap newline between the fragments.
        (should (= (+ (length (concat file ":42")) 1)
                   (- (cdr bounds) (car bounds))))
        (should (= (car bounds) 5))))))

(ert-deftest ghostel-test-file-name-at-point-hook ()
  "`file-name-at-point-functions' yields the absolute detected file.
This feeds `M-n' in `find-file' prompts and `context-menu-ffap'."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file)))
    (ghostel-test--with-thingatpt-buffer
      (insert "see ")
      (ghostel-test--wrap-split (concat file ":42") 20)
      (insert " end\n")
      (ghostel--detect-urls)
      (goto-char 10)
      (should (equal file (run-hook-with-args-until-success
                           'file-name-at-point-functions)))
      ;; Off the link the ghostel hook member declines.
      (goto-char (point-max))
      (should-not (ghostel--fileref-file-at-point)))))

(ert-deftest ghostel-test-find-file-at-point-opens-wrapped-link ()
  "`ghostel-find-file-at-point' opens the detected link at its line.
Off a link it falls back to `find-file-at-point'."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file))
         (opened nil)
         (fallback nil))
    (require 'ffap)
    (ghostel-test--with-thingatpt-buffer
      (insert "see ")
      (ghostel-test--wrap-split (concat file ":42") 20)
      (insert " end\n")
      (ghostel--detect-urls)
      (cl-letf (((symbol-function 'find-file-other-window)
                 (lambda (f) (setq opened f)))
                ((symbol-function 'find-file-at-point)
                 (lambda (&optional _) (interactive) (setq fallback t))))
        (goto-char 10)
        (ghostel-find-file-at-point)
        (should (equal file opened))
        (should-not fallback)
        (goto-char (point-max))
        (ghostel-find-file-at-point)
        (should fallback)
        ;; A detected file deleted since detection also falls back.
        (setq opened nil fallback nil)
        (goto-char 10)
        (cl-letf (((symbol-function 'file-exists-p) (lambda (_) nil)))
          (ghostel-find-file-at-point))
        (should fallback)
        (should-not opened)))))


;;; Link detection coverage

(defvar ghostel-test--link-timers nil
  "Captured (FN . ARGS) of every pending plain-link detection tick.")

(defvar ghostel-test--link-regions nil
  "The (BEGIN . END) each drained detection tick asked for, newest first.")

(defmacro ghostel-test--with-link-timers (&rest body)
  "Run BODY with plain-link detection timers captured, not scheduled.
BODY queues detection; `ghostel-test--drain-link-detection' then runs
the queue to completion.

Every tick is kept, not just the newest: a customize `:set' handler
redraws each ghostel buffer in the session, so more than one can queue
inside one BODY.  The stub hands back a real but already cancelled
timer for the same reason — the value lands in those buffers' timer
slots, where `cancel-timer' later runs on it."
  (declare (indent 0))
  `(let ((ghostel-test--link-timers nil)
         (ghostel-test--link-regions nil)
         (ghostel-test--real-run-with-timer
          (symbol-function 'run-with-timer))
         (ghostel-test--real-detect-urls
          (symbol-function 'ghostel--detect-urls)))
     (cl-letf (((symbol-function 'run-with-timer)
                (lambda (_delay _repeat fn &rest args)
                  (push (cons fn args) ghostel-test--link-timers)
                  (let ((timer (funcall ghostel-test--real-run-with-timer
                                        3600 nil #'ignore)))
                    (cancel-timer timer)
                    timer)))
               ((symbol-function 'ghostel--detect-urls)
                (lambda (&optional begin end)
                  (push (cons begin end) ghostel-test--link-regions)
                  (funcall ghostel-test--real-detect-urls begin end))))
       ,@body)))

(defun ghostel-test--drain-link-detection ()
  "Run captured plain-link detection ticks until none are pending.
Return the (BEGIN . END) each tick asked for, oldest first."
  (let ((ticks 0))
    (while (and ghostel-test--link-timers (< ticks 500))
      (let ((call (pop ghostel-test--link-timers)))
        (setq ticks (1+ ticks))
        (apply (car call) (cdr call))))
    ;; A drain that never empties would otherwise hang the suite.
    (should (< ticks 500)))
  (setq ghostel-test--link-regions (nreverse ghostel-test--link-regions)))

(ert-deftest ghostel-test-soft-wrap-row-limit-is-per-logical-line ()
  "`ghostel--soft-wrap-row-limit' bounds rows joined into one logical line.
Counting a whole scan region's wraps cumulatively instead stopped
joining at every LIMIT-th wrapped line in the region, losing that
line's path."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file))
         (lines (+ ghostel--soft-wrap-row-limit 10)))
    (with-temp-buffer
      (dotimes (i lines)
        (insert (format "%3d see " i))
        (ghostel-test--wrap-split (concat file ":42") 20)
        (insert " end\n"))
      (let ((ghostel-enable-url-detection nil)
            (ghostel-enable-file-detection t))
        (ghostel--detect-urls))
      ;; Two runs per line: the path is split across its two rows.
      (should (= (* 2 lines) (length (ghostel-test--link-runs)))))))

(ert-deftest ghostel-test-plain-link-detection-drains-in-chunks ()
  "The queued scan covers its whole range across bounded ticks."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file))
         (lines 40))
    (with-temp-buffer
      (dotimes (i lines)
        (insert (format "line %d see %s:42 end\n" i file)))
      (goto-char (point-max))
      (let ((ghostel-enable-url-detection nil)
            (ghostel-enable-file-detection t)
            (ghostel-plain-link-detection-delay 0.1)
            (ghostel--link-detection-chunk 200)
            regions)
        (ghostel-test--with-link-timers
          (ghostel--queue-plain-link-detection (point-min) (point-max))
          (setq regions (ghostel-test--drain-link-detection)))
        (should (> (length regions) 3))
        ;; Newest end first: tick 1 covers the tail, not the whole range.
        (should (= (cdr (car regions)) (point-max)))
        (should (> (car (car regions)) (point-min)))
        ;; Each tick resumes where the previous one started, walking down
        ;; to the queued begin with no row left between two ticks.
        (cl-loop for (this next) on regions
                 while next
                 do (should (<= (cdr next) (car this)))
                    (should (< (car next) (car this))))
        (should (= (ghostel--soft-wrap-line-beginning
                    (car (car (last regions)))
                    ghostel--soft-wrap-row-limit)
                   (point-min)))
        (should (= lines (length (ghostel-test--link-runs))))
        ;; And the queue released its bounds once drained.
        (should-not ghostel--plain-link-detection-begin)
        (should-not ghostel--plain-link-detection-end)))))

(ert-deftest ghostel-test-plain-link-detection-bounds-survive-eviction ()
  "Queued bounds follow the scrollback eviction that deletes buffer text.
The renderer evicts whole pages off the front of the buffer between
the redraw that queued a scan and the tick that runs it; plain
positions queued before the deletion point at unrelated text after it."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file))
         (evicted-lines 20))
    (with-temp-buffer
      (dotimes (_ evicted-lines) (insert "evicted\n"))
      (let ((link-line (point)))
        (insert (format "see %s:42 end\n" file))
        (insert "tail\n")
        (goto-char (point-max))
        (let ((ghostel-enable-url-detection nil)
              (ghostel-enable-file-detection t)
              (ghostel-plain-link-detection-delay 0.1))
          (ghostel-test--with-link-timers
            (ghostel--queue-plain-link-detection link-line (point-max))
            ;; What `evictScrollback' does before the tick fires.
            (delete-region (point-min) (- link-line 1))
            (ghostel-test--drain-link-detection)))
        (goto-char (point-min))
        (should (search-forward (substring file 0 20) nil t))
        (should (string-prefix-p
                 "fileref:"
                 (get-text-property (match-beginning 0) 'help-echo)))))))

(ert-deftest ghostel-test-plain-link-detection-zero-delay-rearms-via-timer ()
  "A zero delay re-arms the drain through a timer instead of recursing."
  (let* ((file (locate-library "ghostel"))
         (default-directory (file-name-directory file))
         (lines 20))
    (with-temp-buffer
      (dotimes (i lines)
        (insert (format "line %d see %s:42 end\n" i file)))
      (goto-char (point-max))
      (let ((ghostel-enable-url-detection nil)
            (ghostel-enable-file-detection t)
            (ghostel-plain-link-detection-delay 0)
            (ghostel--link-detection-chunk 100)
            (depth 0)
            (max-depth 0)
            regions)
        (ghostel-test--with-link-timers
          (let ((real (symbol-function 'ghostel--detect-urls)))
            (cl-letf (((symbol-function 'ghostel--detect-urls)
                       (lambda (&optional begin end)
                         (setq depth (1+ depth)
                               max-depth (max max-depth depth))
                         (prog1 (funcall real begin end)
                           (setq depth (1- depth))))))
              (ghostel--queue-plain-link-detection (point-min) (point-max))
              ;; The synchronous first tick must not have run the backlog.
              (should ghostel-test--link-timers)
              (setq regions (ghostel-test--drain-link-detection)))))
        (should (> (length regions) 3))
        (should (= 1 max-depth))
        (should (= lines (length (ghostel-test--link-runs))))))))

(ert-deftest ghostel-test-renderer-publishes-repainted-region ()
  "The renderer publishes the buffer range it rewrote."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (_buf term 5 80 1000)
    (let ((inhibit-read-only t))
      (ghostel--write-vt term "one\r\ntwo\r\nthree\r\n")
      (setq ghostel--repainted-region nil)
      (ghostel--redraw term)
      (let ((region ghostel--repainted-region))
        (should (consp region))
        (goto-char (point-min))
        (should (search-forward "one" nil t))
        (should (<= (car region) (match-beginning 0)))
        (should (search-forward "three" nil t))
        (should (>= (cdr region) (match-end 0))))
      ;; A redraw that repaints a couple of rows publishes less than the
      ;; whole viewport, not the `point-max'-minus-term-rows guess.
      (setq ghostel--repainted-region nil)
      (ghostel--write-vt term "four\r\n")
      (ghostel--redraw term)
      (let ((region ghostel--repainted-region))
        (should (consp region))
        (should (< (- (cdr region) (car region))
                   (- (point-max) (point-min))))
        (goto-char (point-min))
        (should (search-forward "four" nil t))
        (should (<= (car region) (match-beginning 0)))
        (should (>= (cdr region) (match-end 0))))
      ;; Nothing written, nothing dirty: the previous region is cleared
      ;; rather than left behind for a later redraw to consume as its own.
      (should ghostel--repainted-region)
      (ghostel--redraw term)
      (should-not ghostel--repainted-region))))

(ert-deftest ghostel-test-flood-linkifies-rows-pushed-past-the-viewport ()
  "Wrapped paths a flood pushed past the viewport still linkify.
One write materializes far more rows than the terminal has, so the
scan region can no longer be guessed from the live viewport."
  :tags '(native)
  (ghostel-test--with-long-path-file file
    (let* ((uri (concat "fileref:" file ":42"))
           (occurrences 30)
           ;; Narrower than the path but wider than half of it, so an
           ;; occurrence takes exactly two rows however long the name the
           ;; temp directory contributed is.
           (cols (- (length file) 10)))
      (ghostel-test--with-terminal-buffer (_buf term 5 cols 2000)
        (let ((inhibit-read-only t)
              (default-directory (file-name-directory file))
              (ghostel-enable-url-detection nil)
              (ghostel-enable-file-detection t)
              (ghostel-plain-link-detection-delay 0.1)
              (ghostel--input-mode 'emacs))
          ;; Too long for one row, short enough for two.
          (should (> (+ (length file) 3) cols))
          (should (<= (+ (length file) 3) (* 2 cols)))
          (dotimes (i (* occurrences 10))
            (ghostel--write-vt term
                               (if (zerop (% i 10))
                                   (format "%s:42\r\n" file)
                                 (format "filler %d\r\n" i))))
          (setq ghostel--repainted-region nil)
          (ghostel--redraw term)
          (ghostel-test--with-link-timers
            (ghostel--schedule-link-detection)
            (ghostel-test--drain-link-detection))
          (let ((runs (seq-filter (lambda (run) (equal uri (cadr run)))
                                  (ghostel-test--link-runs))))
            ;; Two rows per occurrence, each carrying the whole target.
            (should (= (* 2 occurrences) (length runs))))
          ;; And every one of them is reachable by hyperlink navigation.
          (goto-char (point-max))
          (let ((ids nil))
            (dotimes (_ occurrences)
              (ghostel-previous-hyperlink)
              (push (get-text-property (point) 'ghostel-link-id) ids))
            (should (= occurrences (length (seq-uniq ids))))))))))

(ert-deftest ghostel-test-bold-config-change-keeps-detected-links ()
  "Changing a bold setting must not leave the buffer without links.
Its `:set' rebuilds every ghostel buffer from libghostty, and
re-inserting the rows drops the properties detection attached."
  :tags '(native)
  (ghostel-test--with-long-path-file file
    (let ((saved ghostel-bold-color))
      (ghostel-test--with-terminal-buffer (_buf term 5 40 100000)
        (unwind-protect
            (let ((inhibit-read-only t)
                  (inhibit-modification-hooks t)
                  (default-directory (file-name-directory file))
                  (ghostel-enable-url-detection nil)
                  (ghostel-enable-file-detection t)
                  (ghostel-plain-link-detection-delay 0.1))
              (dotimes (i 40)
                (ghostel--write-vt term (if (zerop (% i 10))
                                            (format "%s:42\r\n" file)
                                          (format "filler %d\r\n" i))))
              (ghostel--redraw term)
              (ghostel-test--with-link-timers
                (ghostel--schedule-link-detection)
                (ghostel-test--drain-link-detection))
              (let ((before (length (ghostel-test--link-runs))))
                (should (> before 0))
                (ghostel-test--with-link-timers
                  (customize-set-variable 'ghostel-bold-color 'bright)
                  (ghostel-test--drain-link-detection))
                (should (= before (length (ghostel-test--link-runs))))))
          (customize-set-variable 'ghostel-bold-color saved))))))

(ert-deftest ghostel-test-pending-wrap-path-links-once-completed ()
  "A path that exactly fills a row links up once its next row arrives.
The row's wrap flag is only set when the terminal prints past the
last column, which happens in a later write than the one that filled
the row."
  :tags '(native)
  (ghostel-test--with-long-path-file file
    (let* ((text (concat file ":42"))
           (uri (concat "fileref:" file ":42"))
           (cols 40))
      (ghostel-test--with-terminal-buffer (_buf term 5 cols 1000)
        (let ((inhibit-read-only t)
              (default-directory (file-name-directory file))
              (ghostel-enable-url-detection nil)
              (ghostel-enable-file-detection t)
              (ghostel-plain-link-detection-delay 0.1))
          (should (> (length text) cols))
          ;; Row filled exactly: pending wrap, row flag not set yet.
          (ghostel--write-vt term (substring text 0 cols))
          (ghostel--redraw term)
          (ghostel--write-vt term (concat (substring text cols) "\r\ndone\r\n"))
          (setq ghostel--repainted-region nil)
          (ghostel--redraw term)
          (ghostel-test--with-link-timers
            (ghostel--schedule-link-detection)
            (ghostel-test--drain-link-detection))
          (let* ((runs (seq-filter (lambda (run) (equal uri (cadr run)))
                                   (ghostel-test--link-runs)))
                 (ids (seq-uniq (mapcar (lambda (run) (nth 2 run)) runs))))
            ;; Split across rows, but joined into a single link.
            (should (> (length runs) 1))
            (should (= 1 (length ids)))))))))

(provide 'ghostel-links-test)
;;; ghostel-links-test.el ends here
