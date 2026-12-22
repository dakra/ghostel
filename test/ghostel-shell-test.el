;;; ghostel-shell-test.el --- Tests for ghostel: shell -*- lexical-binding: t; -*-

;;; Commentary:

;; Shell integration: bash/zsh/fish OSC 7, OSC 133 prompt detection, password
;; prompts, prompt navigation, imenu, command-finish/start hooks,
;; query-before-killing.

;;; Code:

(require 'ghostel-test-helpers)

(defmacro ghostel-test--with-cat-process (var &rest body)
  "Run BODY with a live dummy process bound to VAR.
The process is killed and the temp buffer destroyed on exit so the
query-before-killing tests don't leak processes between runs."
  (declare (indent 1))
  `(let* ((buf (generate-new-buffer " *ghostel-test-query-cat*"))
          (,var (ghostel-test--dummy-process "ghostel-test-query" buf)))
     (set-process-query-on-exit-flag ,var nil)
     (unwind-protect (progn ,@body)
       (when (process-live-p ,var)
         (delete-process ,var))
       (kill-buffer buf))))

(defun ghostel-test--insert-prompt (prefix &optional input)
  "Insert PREFIX + optional INPUT + newline with renderer properties.
`ghostel-prompt' is set on PREFIX, `ghostel-input' on INPUT (or
nothing if INPUT is nil — empty current prompt)."
  (let ((p-start (point)))
    (insert prefix)
    (put-text-property p-start (point) 'ghostel-prompt t)
    (when input
      (let ((i-start (point)))
        (insert input)
        (put-text-property i-start (point) 'ghostel-input t))))
  (insert "\n"))

(defun ghostel-test--insert-prompts-with-cwds (specs)
  "Insert prompts per SPECS and push cwds in chronological order.
Each SPEC is (PREFIX INPUT CWD).  Cwds are pushed in order so the
newest-first list aligns with the buffer-order regions."
  (dolist (spec specs)
    (pcase-let ((`(,prefix ,input ,cwd) spec))
      (ghostel-test--insert-prompt prefix input)
      (push cwd ghostel--imenu-cwds))))

(defun ghostel-test--rendered-terminal-text ()
  "Incrementally redraw the current ghostel terminal and return its text."
  (ghostel-test--redraw ghostel--term)
  (ghostel-test--terminal-text))

(ert-deftest ghostel-test-shell-integration ()
  "Test shell process command output and PTY echo."
  :tags '(native)
  (skip-unless (executable-find "zsh"))
  (ghostel-test--with-pty-matrix backend
				 (let* ((prompt "GHOSTEL_TEST_PROMPT>")
					(prompt-regexp (regexp-quote prompt))
					(process-environment
					 (append (list "TERM=xterm-256color" "COLUMNS=80" "LINES=24"
						       (concat "PROMPT=" prompt)
						       (concat "PS1=" prompt))
						 process-environment)))
				   (ghostel-test--with-exec-buffer (buf proc "/bin/zsh" '("-fi"))
								   ;; Wait for shell init.
								   (ghostel-test--wait-until
								    (lambda ()
								      (string-match-p prompt-regexp
										      (ghostel-test--rendered-terminal-text)))
								    proc 10)
								   (should (process-live-p proc))

								   ;; Run a command and wait until the shell has printed the next
								   ;; prompt.  Matching only the command output races with the shell
								   ;; becoming ready for the following interactive input.  The quoted
								   ;; empty string keeps the echoed command from containing the exact
								   ;; output token.
								   (ghostel--write-pty ghostel--term "print -r -- GHOSTEL_''TEST_OK\n")
								   (ghostel-test--wait-until
								    (lambda ()
								      (string-match-p
								       (concat "GHOSTEL_TEST_OK\\(?:.\\|\n\\)*" prompt-regexp)
								       (ghostel-test--rendered-terminal-text)))
								    proc 10)
								   (should (string-match-p "GHOSTEL_TEST_OK"
											   (ghostel-test--rendered-terminal-text)))))))

(ert-deftest ghostel-test-da-response ()
  "Test that the terminal responds to DA1 queries."
  :tags '(native)
  (let ((python (ghostel-test--python)))
    (ghostel-test--with-pty-matrix backend
								   (ghostel-test--with-exec-buffer
									(buf proc python
										 (list "-c"
											   ghostel-test--pty-reply-probe-script
											   (ghostel-test--fixture-directory)
											   "0.15"
											   (ghostel-test--hex-encode-string "\e[c")))
									(should (equal "1b5b3f36323b323263"
												   (ghostel-test--wait-for-pty-reply 0 proc 6)))))))

(ert-deftest ghostel-test-fish-backspace ()
  "Test backspace works with fish shell."
  :tags '(:fish native)
  (skip-unless (executable-find "fish"))
  (ghostel-test--with-pty-matrix backend
				 (let ((process-environment
					(append (list "TERM=xterm-256color"
						      "COLORTERM=truecolor"
						      "COLUMNS=80" "LINES=24")
						process-environment)))
				   (ghostel-test--with-exec-buffer
				    (buf proc "/bin/sh"
					 '("-c" "stty erase '^?' 2>/dev/null; exec fish --no-config --private"))
				    (should (process-live-p proc))

				    ;; Send a real command before testing line editing.  The initial
				    ;; output may be a terminal query or startup redraw; waiting for
				    ;; command output proves fish's reader is accepting input.  Private
				    ;; mode keeps history/autosuggestions from repainting `wxyz' after
				    ;; it has been backspaced to `wxy'.
				    (ghostel--write-pty ghostel--term
							"printf '%s%s\\n' GHOSTEL_FISH _READY\n")
				    (ghostel-test--wait-until
				     (lambda ()
				       (string-match-p "GHOSTEL_FISH_READY"
						       (ghostel-test--rendered-terminal-text)))
				     proc 10)

				    ;; Type "wxyz" then backspace.  The typed text must
				    ;; contain letters outside [0-9a-f]: fish's default
				    ;; prompt shows the checkout's VCS state, and on a
				    ;; detached HEAD (as in CI) that is the short commit
				    ;; sha, so a hex-only marker can appear verbatim in
				    ;; the prompt and never leave the screen.
				    (ghostel--write-pty ghostel--term "wxyz")
				    (ghostel-test--wait-until
				     (lambda ()
				       (string-match-p "wxyz" (ghostel-test--rendered-terminal-text)))
				     proc 5)
				    (should (string-match-p "wxyz" (ghostel-test--rendered-terminal-text)))

				    ;; Send backspace (\x7f) and verify it works.
				    (ghostel--write-pty ghostel--term "\x7f")
				    (ghostel-test--wait-until
				     (lambda ()
				       (let ((state (ghostel-test--rendered-terminal-text)))
					 (and (string-match-p "wxy" state)
					      (not (string-match-p "wxyz" state)))))
				     proc 5)
				    (let ((state (ghostel-test--rendered-terminal-text)))
				      (should (string-match-p "wxy" state))
				      (should-not (string-match-p "wxyz" state)))))))

(ert-deftest ghostel-test-fish-auto-inject-loads-integration ()
  "Fish auto-inject shim chains to ghostel.fish and cleans XDG_DATA_DIRS."
  :tags '(:fish)
  (skip-unless (executable-find "fish"))
  (let* ((ghostel-dir (or (ghostel--resource-root)
                          (file-name-directory
                           (or (locate-library "ghostel")
                               load-file-name
                               buffer-file-name))))
         (integ-dir (directory-file-name
                     (expand-file-name "etc/shell/bootstrap" ghostel-dir)))
         ;; Isolate from the dev's fish config: a user `function ssh' or
         ;; pre-defined ghostel-like helpers would otherwise satisfy the
         ;; assertions even if our shim didn't chain to etc/shell/ghostel.fish.
         ;; Pointing HOME and XDG_CONFIG_HOME at an empty temp dir skips
         ;; config.fish, conf.d/, and functions/ autoload without
         ;; disturbing XDG_DATA_DIRS (so vendor_conf.d still loads).
         (fish-home (make-temp-file "ghostel-test-fish-home-" t)))
    (unwind-protect
        (let* ((probe (concat
                       "functions -q __ghostel_osc7; and echo osc7=yes; or echo osc7=no\n"
                       "functions -q ghostel_cmd; and echo cmd=yes; or echo cmd=no\n"
                       "functions -q ssh; and echo ssh=yes; or echo ssh=no\n"
                       "functions -q ghostel ghostel_ssh ghostel_ssh_install; and echo helpers=yes; or echo helpers=no\n"
                       "echo xdg=$XDG_DATA_DIRS\n"))
               (process-environment
                (append (list (format "HOME=%s" fish-home)
                              (format "XDG_CONFIG_HOME=%s" fish-home)
                              (format "EMACS_GHOSTEL_PATH=%s" ghostel-dir)
                              "GHOSTEL_SSH_INSTALL_TERMINFO=1"
                              (format "XDG_DATA_DIRS=%s:/usr/local/share:/usr/share"
                                      integ-dir)
                              (format "GHOSTEL_SHELL_INTEGRATION_XDG_DIR=%s"
                                      integ-dir))
                        process-environment))
               ;; `call-process' inherits `default-directory' as the cwd.
               ;; Avoid a path with tildes — `~' would expand against the
               ;; overridden HOME above and point at a missing subdir.
               (default-directory fish-home)
               (output (with-temp-buffer
                         (call-process "fish" nil (current-buffer) nil
                                       "-i" "-c" probe)
                         (buffer-string))))
          ;; Shim must chain to etc/shell/ghostel.fish so the integration loads.
          (should (string-match-p "^osc7=yes$" output))
          (should (string-match-p "^cmd=yes$" output))
          ;; GHOSTEL_SSH_INSTALL_TERMINFO=1 must reach etc/shell/ghostel.fish so
          ;; the ssh install-and-cache wrapper is defined.
          (should (string-match-p "^ssh=yes$" output))
          (should (string-match-p "^helpers=yes$" output))
          ;; XDG cleanup must strip the injected integration dir without
          ;; leaking fish's internal `/fish'-suffixed form.
          (should (string-match "^xdg=\\(.*\\)$" output))
          (should-not (string-match-p (regexp-quote integ-dir)
                                      (match-string 1 output))))
      (delete-directory fish-home t))))

(ert-deftest ghostel-test-fish-osc133-handlers-track-native-marking ()
  "Fish OSC 133 handlers are defined exactly when native marking is off.

fish 4.0+ with the `mark-prompt' feature flag emits the markers
natively; ghostel handlers on top would double every A/C/D.  With
native marking off (fish < 4, or `no-mark-prompt' in fish_features)
the handlers must load.  The rest of the integration (OSC 7,
`ghostel_cmd') loads either way."
  :tags '(:fish)
  (skip-unless (executable-find "fish"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-fish (expand-file-name "etc/shell/ghostel.fish" root)))
    (skip-unless (file-exists-p shell-fish))
    (let ((probe
           (concat
            (format "source %s\n" shell-fish)
            "status test-feature mark-prompt 2>/dev/null;"
            " and echo native=on; or echo native=off\n"
            "functions -q __ghostel_mark_prompt_start; and echo markers=yes; or echo markers=no\n"
            "functions -q __ghostel_osc7; and echo osc7=yes; or echo osc7=no\n"
            "functions -q ghostel_cmd; and echo cmd=yes; or echo cmd=no\n")))
      ;; Default features: handlers iff fish does not mark natively.
      (let ((output (with-temp-buffer
                      (call-process "fish" nil (current-buffer) nil
                                    "--no-config" "-c" probe)
                      (buffer-string))))
        (should (string-match-p "^osc7=yes$" output))
        (should (string-match-p "^cmd=yes$" output))
        (should (string-match-p (if (string-match-p "^native=on$" output)
                                    "^markers=no$" "^markers=yes$")
                                output)))
      ;; Native marking disabled (unknown flags are ignored on fish
      ;; without it): the handlers must load.
      (let ((output (with-temp-buffer
                      (call-process "fish" nil (current-buffer) nil
                                    "--no-config" "--features" "no-mark-prompt"
                                    "-c" probe)
                      (buffer-string))))
        (should (string-match-p "^markers=yes$" output)))
      ;; Handler lifecycle, driven by emitted events: one D per
      ;; completed command, a synthetic D only for a C whose command
      ;; never reached fish_postexec (e.g. cancelled), no D on the
      ;; first or on idle prompts.
      (let* ((probe
              (concat
               (format "source %s\n" shell-fish)
               "emit fish_prompt\n"          ; A (no first-prompt D)
               "emit fish_preexec true\n"    ; C
               "emit fish_postexec true\n"   ; D;0
               "emit fish_prompt\n"          ; A (no duplicate D)
               "emit fish_prompt\n"          ; A (idle prompt: no D)
               "emit fish_preexec sleep\n"   ; C
               "emit fish_prompt\n"))        ; D (close cancelled C) + A
             (output (with-temp-buffer
                       (call-process "fish" nil (current-buffer) nil
                                     "--no-config" "--features"
                                     "no-mark-prompt" "-c" probe)
                       (buffer-string)))
             (markers nil)
             (start 0))
        (while (string-match "\e]133;\\([^\a\e]*\\)\a" output start)
          (push (match-string 1 output) markers)
          (setq start (match-end 0)))
        (should (equal (nreverse markers)
                       '("A" "C" "D;0" "A" "A" "C" "D" "A")))))))

(ert-deftest ghostel-test-nu-auto-inject-loads-integration ()
  "Nushell auto-inject shim chains to ghostel.nu and cleans XDG_DATA_DIRS.
The shim is vendor-autoloaded via XDG_DATA_DIRS; it locates ghostel.nu
with `path self' and sources it.  Driven with `nu --execute' because
nushell only runs vendor autoload for interactive sessions (plain `-c'
skips it), and `--execute' enters an interactive shell."
  :tags '(:nu)
  (skip-unless (executable-find "nu"))
  (let* ((ghostel-dir (or (ghostel--resource-root)
                          (file-name-directory
                           (or (locate-library "ghostel")
                               load-file-name
                               buffer-file-name))))
         (integ-dir (directory-file-name
                     (expand-file-name "etc/shell/bootstrap" ghostel-dir)))
         ;; Isolate from the dev's nushell config: point HOME and
         ;; XDG_CONFIG_HOME at an empty temp dir so a user `config.nu'
         ;; (which could pre-define ghostel_cmd/ssh) can't satisfy the
         ;; assertions.  XDG_DATA_DIRS still carries our bootstrap dir so
         ;; vendor autoload runs.
         (nu-home (make-temp-file "ghostel-test-nu-home-" t)))
    (unwind-protect
        (let* ((probe (concat
                       "let c = (scope commands | where name == \"ghostel_cmd\" | length)\n"
                       "print (\"cmd=\" + (if $c > 0 { \"yes\" } else { \"no\" }))\n"
                       "let s = (scope commands | where name == \"ssh\" | length)\n"
                       "print (\"sshw=\" + (if $s > 0 { \"yes\" } else { \"no\" }))\n"
                       "let h = (scope commands | where name in [\"ghostel\" \"ghostel ssh\" \"ghostel ssh-install\" \"ghostel_ssh_install\"] | length)\n"
                       "print (\"helpers=\" + (if $h == 4 { \"yes\" } else { \"no\" }))\n"
                       "print (\"xdg=\" + ($env.XDG_DATA_DIRS? | default \"NONE\"))\n"
                       "exit\n"))
               (process-environment
                (append (list (format "HOME=%s" nu-home)
                              (format "XDG_CONFIG_HOME=%s" nu-home)
                              (format "EMACS_GHOSTEL_PATH=%s" ghostel-dir)
                              "GHOSTEL_SSH_INSTALL_TERMINFO=1"
                              (format "XDG_DATA_DIRS=%s:/usr/local/share:/usr/share"
                                      integ-dir)
                              (format "GHOSTEL_SHELL_INTEGRATION_XDG_DIR=%s"
                                      integ-dir))
                        process-environment))
               (default-directory nu-home)
               (output (with-temp-buffer
                         (call-process "nu" nil (current-buffer) nil
                                       "--execute" probe)
                         (buffer-string))))
          ;; Shim must chain (via `path self') to etc/shell/ghostel.nu so
          ;; ghostel_cmd is defined.
          (should (string-match-p "^cmd=yes$" output))
          ;; ghostel.nu also defines the outbound `ssh' wrapper.
          (should (string-match-p "^sshw=yes$" output))
          (should (string-match-p "^helpers=yes$" output))
          ;; XDG cleanup must strip the injected bootstrap dir so
          ;; subprocesses don't re-autoload the shim.
          (should (string-match "^xdg=\\(.*\\)$" output))
          (should-not (string-match-p (regexp-quote integ-dir)
                                      (match-string 1 output))))
      (delete-directory nu-home t))))

(ert-deftest ghostel-test-nu-ghostel-cmd-emits-osc52 ()
  "Nushell `ghostel_cmd' emits an OSC 52 ;e payload with quoted args."
  :tags '(:nu)
  (skip-unless (executable-find "nu"))
  (let* ((ghostel-dir (or (ghostel--resource-root)
                          (file-name-directory
                           (or (locate-library "ghostel")
                               load-file-name
                               buffer-file-name))))
         (script (expand-file-name "etc/shell/ghostel.nu" ghostel-dir))
         (output (with-temp-buffer
                   (call-process "nu" nil (current-buffer) nil "-n" "-c"
                                 (format "source %s; ghostel_cmd \"a b\""
                                         (shell-quote-argument script)))
                   (buffer-string))))
    ;; ESC ] 52 ; e ; "a b" <space> ... ESC \
    (should (string-match-p "\e]52;e;\"a b\" " output))))

(ert-deftest ghostel-test-update-directory ()
  "Test OSC 7 directory tracking helper."
  (let* ((ghostel--last-directory nil)
         (dir (file-name-as-directory default-directory))
         (url-path (replace-regexp-in-string "\\\\" "/"
                                             (directory-file-name dir)))
         (file-url (concat "file://"
                           (if (string-match-p "\\`[[:alpha:]]:/" url-path)
                               "/"
                             "")
                           url-path))
         (default-directory default-directory)
         list-buffers-directory)
    (ghostel--update-directory dir)
    (should (equal dir default-directory))                 ; plain path
    (should (equal dir list-buffers-directory))            ; mirrored
    (ghostel--update-directory file-url)
    (should (equal dir default-directory))                 ; file URL
    (should (equal dir list-buffers-directory))            ; mirrored
    ;; Dedup: same path shouldn't re-trigger
    (let ((old ghostel--last-directory))
      (ghostel--update-directory file-url)
      (should (equal old ghostel--last-directory)))))       ; dedup

(ert-deftest ghostel-test-update-directory-kitty-scheme ()
  "OSC 7 kitty-shell-cwd:// reports carry the path verbatim.
`#', `?', and `%XX' stay literal."
  :tags '(posix)
  (let* ((host (system-name))
         (base (make-temp-file "ghostel-osc7-" t))
         (weird (expand-file-name "a#b?c%20d" base)))
    (unwind-protect
        (progn
          (make-directory weird)
          (let ((ghostel--last-directory nil)
                (default-directory temporary-file-directory)
                list-buffers-directory)
            (ghostel--update-directory
             (concat "kitty-shell-cwd://" host weird))
            (should (equal (file-name-as-directory weird)
                           default-directory)))
          ;; Scheme without a path is ignored.
          (let ((ghostel--last-directory nil)
                (default-directory temporary-file-directory)
                list-buffers-directory)
            (ghostel--update-directory (concat "kitty-shell-cwd://" host))
            (should (equal temporary-file-directory default-directory))))
      (delete-directory base t))))

(ert-deftest ghostel-test-update-directory-kitty-scheme-remote ()
  "A report from a foreign host builds a TRAMP path with `#' intact."
  (let ((ghostel-tramp-default-method "ssh"))
    (dolist (uri '("kitty-shell-cwd://otherhost.example.com/tmp/a b#c"
                   "file://otherhost.example.com/tmp/a b#c"))
      (let ((ghostel--last-directory nil)
            (default-directory temporary-file-directory)
            list-buffers-directory)
        (ghostel--update-directory uri)
        (should (equal "/ssh:otherhost.example.com:/tmp/a b#c/"
                       default-directory))))))

(ert-deftest ghostel-test-update-directory-file-url-decodes ()
  "OSC 7 file:// reports are percent-decoded, UTF-8 aware.
Unescaped ASCII input round-trips unchanged, raw `#' and `?' stay in
the path, `%0D' decodes to a carriage return, and when only the raw
`%XX' spelling names a directory the raw spelling wins."
  :tags '(posix)
  (let* ((host (system-name))
         (base (make-temp-file "ghostel-osc7-" t))
         (spaced (expand-file-name "a b" base))
         (unicode (expand-file-name "päth" base))
         (percent (expand-file-name "50%off" base))
         (rawonly (expand-file-name "e%20f" base))
         (hashed (expand-file-name "f#g?h" base))
         (creturn (expand-file-name "cr\rq" base)))
    (unwind-protect
        (progn
          (dolist (d (list spaced unicode percent rawonly hashed creturn))
            (make-directory d))
          (cl-flet ((track (uri)
                      (let ((ghostel--last-directory nil)
                            (default-directory temporary-file-directory)
                            list-buffers-directory)
                        (ghostel--update-directory uri)
                        default-directory)))
            (should (equal (file-name-as-directory spaced)
                           (track (concat "file://" host base "/a%20b"))))
            (should (equal (file-name-as-directory unicode)
                           (track (concat "file://" host base "/p%C3%A4th"))))
            (should (equal (file-name-as-directory percent)
                           (track (concat "file://" host base "/50%25off"))))
            (should (equal (file-name-as-directory spaced)
                           (track (concat "file://" host spaced))))
            ;; Only the literal "e%20f" exists — raw spelling wins.
            (should (equal (file-name-as-directory rawonly)
                           (track (concat "file://" host rawonly))))
            ;; Both "a b" and a literal "a%20b" exist — decoded wins.
            (make-directory (expand-file-name "a%20b" base))
            (should (equal (file-name-as-directory spaced)
                           (track (concat "file://" host base "/a%20b"))))
            ;; Raw `#'/`?' stay in the path.
            (should (equal (file-name-as-directory hashed)
                           (track (concat "file://" host hashed))))
            ;; %0D is a carriage return, not eol-converted to LF.
            (should (equal (file-name-as-directory creturn)
                           (track (concat "file://" host base "/cr%0Dq"))))))
      (delete-directory base t))))

(ert-deftest ghostel-test-local-host-p-preserves-match-data ()
  "`ghostel-local-host-p' keeps the caller's match data intact.
The glued-drive parse reads `match-string' after probing the host; a
dotted host reaches the `split-string' clause, which matches internally."
  (string-match "\\`\\(foo\\)\\(bar\\)\\'" "foobar")
  (ghostel-local-host-p "somehost.local")
  (should (equal "bar" (match-string 2 "foobar"))))

(ert-deftest ghostel-test-update-directory-windows-drive-glued-host ()
  "A drive glued onto the local authority tracks as the drive path.
No TRAMP host is fabricated from the glued spelling."
  ;; Bind `system-type' inside `cl-letf': installing the stub may
  ;; native-compile a trampoline, which must run on the real platform.
  (let ((ghostel--last-directory nil)
        (default-directory temporary-file-directory)
        list-buffers-directory)
    (cl-letf (((symbol-function 'file-directory-p)
               (lambda (f) (equal f "d:/repos/foo"))))
      (let ((system-type 'windows-nt))
        (ghostel--update-directory
         (concat "kitty-shell-cwd://" (system-name) "d:/repos/foo")))
      (should (equal "d:/repos/foo/" default-directory)))))

(ert-deftest ghostel-test-update-directory-authority-trailing-colon ()
  "A trailing-colon authority never rewrites a foreign host.
The empty-port colon is stripped; a local empty-port authority
stays local."
  (let ((ghostel-tramp-default-method "ssh"))
    (dolist (case '(("kitty-shell-cwd://otherhostd:/repos/foo"
                     . "/ssh:otherhostd:/repos/foo/")
                    ("file://otherhost:/home/user"
                     . "/ssh:otherhost:/home/user/")))
      (let ((ghostel--last-directory nil)
            (default-directory temporary-file-directory)
            list-buffers-directory)
        (ghostel--update-directory (car case))
        (should (equal (cdr case) default-directory))))
    (let ((base (make-temp-file "ghostel-osc7-" t)))
      (unwind-protect
          ;; A drive-lettered BASE would re-trigger the glue parse;
          ;; the empty-port form is only unambiguous for POSIX paths.
          (unless (string-match-p "\\`[[:alpha:]]:/" base)
            (let ((ghostel--last-directory nil)
                  (default-directory temporary-file-directory)
                  list-buffers-directory)
              (ghostel--update-directory
               (concat "file://" (system-name) ":" base))
              (should (equal (file-name-as-directory base)
                             default-directory))))
        (delete-directory base)))))

(ert-deftest ghostel-test-update-directory-windows-slash-drive ()
  "On Windows a slash-drive URL path (/d:/foo) resolves to d:/foo."
  (dolist (case '(("/d:/repos/foo" . "d:/repos/foo")
                  ("/c:\\repos\\foo" . "c:\\repos\\foo")))
    (let ((ghostel--last-directory nil)
          (default-directory temporary-file-directory)
          list-buffers-directory)
      (cl-letf (((symbol-function 'file-directory-p)
                 (lambda (f) (equal f (cdr case)))))
        (let ((system-type 'windows-nt))
          (ghostel--update-directory
           (concat "file://" (system-name) (car case))))
        (should (equal (file-name-as-directory (cdr case))
                       default-directory))))))

(ert-deftest ghostel-test-update-directory-windows-msys-path ()
  "On Windows the MSYS and Cygwin mount spellings resolve to the drive path.
A lookalike on the current drive must not shadow the translation."
  (dolist (case '(("/d/repos/foo" ("d:/repos/foo"))
                  ("/cygdrive/d/repos/foo" ("d:/repos/foo"))
                  ("/d/repos/foo" ("/d/repos/foo" "d:/repos/foo"))))
    (let ((ghostel--last-directory nil)
          (default-directory temporary-file-directory)
          list-buffers-directory)
      (cl-letf (((symbol-function 'file-directory-p)
                 (lambda (f) (member f (cadr case)))))
        (let ((system-type 'windows-nt))
          (ghostel--update-directory
           (concat "kitty-shell-cwd://" (system-name) (car case))))
        (should (equal "d:/repos/foo/" default-directory))))))

(ert-deftest ghostel-test-update-directory-windows-plain-path ()
  "Plain-path reports (OSC 9;9) get the same Windows normalization."
  (dolist (dir '("/d/repos/foo" "/d:/repos/foo"))
    (let ((ghostel--last-directory nil)
          (default-directory temporary-file-directory)
          list-buffers-directory)
      (cl-letf (((symbol-function 'file-directory-p)
                 (lambda (f) (equal f "d:/repos/foo"))))
        (let ((system-type 'windows-nt))
          (ghostel--update-directory dir))
        (should (equal "d:/repos/foo/" default-directory))))))

(ert-deftest ghostel-test-list-buffers-directory ()
  "Test that `ghostel-mode' exposes cwd via `list-buffers-directory'."
  (let ((default-directory (file-name-as-directory
                            (expand-file-name temporary-file-directory))))
    (with-temp-buffer
      (ghostel-mode)
      (should (equal list-buffers-directory default-directory)))))

(ert-deftest ghostel-test-compile-view-list-buffers-directory ()
  "Test that `ghostel-compile-view-mode' exposes cwd via `list-buffers-directory'."
  (let ((default-directory (file-name-as-directory
                            (expand-file-name temporary-file-directory))))
    (with-temp-buffer
      (ghostel-compile-view-mode)
      (should (equal list-buffers-directory default-directory)))))

(ert-deftest ghostel-test-bash-osc7-ignores-env-hostname ()
  "Bash OSC 7 must report gethostname(2), not $HOSTNAME (#276).

Toolbox/container runtimes export HOSTNAME with a value that
disagrees with the kernel hostname.  Emacs function `system-name'
reads gethostname(2); if bash's integration emits $HOSTNAME the
local-host comparison in `ghostel--update-directory' fails and
the buffer is misclassified as remote, switching on TRAMP."
  :tags '(native)
  (skip-unless (executable-find "bash"))
  ;; The test exercises the bash 4.4+ ${var@P} path.  On bash <4.4
  ;; (notably macOS /bin/bash 3.2) the integration deliberately falls
  ;; back to $HOSTNAME - pre-#276 behavior, no regression for those
  ;; users - so the assertion below would not hold and the test would
  ;; be testing the wrong invariant.
  (skip-unless (ghostel-test--bash-at-least-p 4 4))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let* ((fake "ghostel-test-fake-host-zzz")
           (process-environment
            (append (list (format "HOSTNAME=%s" fake)
                          "INSIDE_EMACS=ghostel")
                    process-environment))
           (probe (format "cd /; source %s; __ghostel_osc7"
                          shell-bash))
           (output (with-temp-buffer
                     (call-process "bash" nil (current-buffer) nil
                                   "--noprofile" "--norc" "-c" probe)
                     (buffer-string))))
      ;; Probe emits: \e]7;kitty-shell-cwd://HOST/\a
      (should (string-match "\e\\]7;kitty-shell-cwd://\\([^/]*\\)/" output))
      (let ((emitted (match-string 1 output)))
        ;; Polluted $HOSTNAME must not appear in the OSC 7 host.
        (should-not (equal emitted fake))
        ;; Whatever bash emits must pass the same locality check the elisp side
        ;; applies in `ghostel--update-directory'.  Asserting the predicate
        ;; (not strict equality with `system-name') is deliberate: on hosts
        ;; where (system-name) is an FQDN but \H is the short form (or vice
        ;; versa) the two strings differ, yet `ghostel-local-host-p' accepts
        ;; either via its split- on-`.' fallback - which is exactly the
        ;; production behavior we care about.
        (should (ghostel-local-host-p emitted))))))

(ert-deftest ghostel-test-bash-osc7-wins-race-vs-prompt-command ()
  "Bash `__ghostel_osc7' must fire last so it wins the OSC 7 race.

When a system/user rcfile registers a PROMPT_COMMAND that emits its
own OSC 7 (e.g. Fedora's /etc/profile.d/vte.sh emits one via
__vte_prompt_command using $HOSTNAME), libghostty stores whichever
OSC 7 fires last per prompt cycle.  If ours fires first, the
competing emitter overwrites our value and downstream classification
\(local vs TRAMP) is wrong - which is exactly the #276 follow-up bug.

The probe pre-registers a competing PROMPT_COMMAND that emits an OSC
7 with a bogus host, then sources ghostel.bash (which captures the
existing PROMPT_COMMAND), then manually invokes
`__ghostel_wrapped_prompt_command'.  The last OSC 7 in the captured
output must be ours, not the competing one."
  :tags '(native)
  (skip-unless (executable-find "bash"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let* ((probe
            (concat
             "PROMPT_COMMAND='printf \"\\e]7;file://competing-host/path\\a\"';"
             (format " source %s;" shell-bash)
             " __ghostel_wrapped_prompt_command"))
           (process-environment
            (append '("INSIDE_EMACS=ghostel") process-environment))
           (output (with-temp-buffer
                     (call-process "bash" nil (current-buffer) nil
                                   "--noprofile" "--norc" "-c" probe)
                     (buffer-string)))
           (osc7s nil)
           (start 0))
      (while (string-match "\e\\]7;\\([^\a]*\\)\a" output start)
        (push (match-string 1 output) osc7s)
        (setq start (match-end 0)))
      (setq osc7s (nreverse osc7s))
      ;; Sanity: both emitters fired - otherwise the race isn't exercised.
      (should (>= (length osc7s) 2))
      (should (cl-some (lambda (s) (string-match-p "competing-host" s))
                       osc7s))
      ;; The LAST OSC 7 must be ours, not the competing one - libghostty
      ;; stores whichever fires last per cycle.
      (should-not (string-match-p "competing-host" (car (last osc7s)))))))

(defun ghostel-shell-test--count-occurrences (needle s)
  "Count non-overlapping occurrences of NEEDLE in S."
  (let ((n 0) (start 0))
    (while (setq start (string-search needle s start))
      (setq n (1+ n) start (+ start (length needle))))
    n))

(defconst ghostel-shell-test--force-debug-probe
  " __ghostel_preexec_ps0=''; trap '__ghostel_debug_preexec' DEBUG;"
  "Probe fragment forcing the bash<4.4 shell-integration setup.
Installs what the version gate in ghostel.bash selects on old bash:
no PS0 hook, DEBUG-trap adapter.")

(defun ghostel-shell-test--interactive-bash (lines)
  "Feed LINES one at a time to an interactive bash on a PTY.
The first line must source ghostel.bash: each line is sent only
after the previous one's prompt cycle emitted its 133;A, so PS0
expansion is attributable per line.  An entry of the form
\(:raw . STRING) is sent verbatim - no newline, no prompt-cycle
wait - for keystrokes like a `bind -x' key.  A final `exit' is
appended (it adds one 133;C of its own, like any typed line).
Return all output.  ghostel.bash re-enables PTY echo, so typed
lines after the sourcing line are echoed into the output."
  (let* ((buf (generate-new-buffer " *ghostel-bash-interactive*"))
         (process-environment
          (append '("INSIDE_EMACS=ghostel" "TERM=dumb" "HISTFILE=/dev/null")
                  process-environment))
         (proc (make-process
                :name "ghostel-test-bash-interactive" :buffer buf
                :command '("bash" "--noprofile" "--norc" "-i")
                :connection-type 'pty))
         (cycles 0))
    (unwind-protect
        (progn
          (set-process-window-size proc 48 200)
          (dolist (line lines)
            (if (eq (car-safe line) :raw)
                (process-send-string proc (cdr line))
              (process-send-string proc (concat line "\n"))
              (setq cycles (1+ cycles))
              (ghostel-test--wait-for
               proc (lambda ()
                      (with-current-buffer buf
                        (>= (ghostel-shell-test--count-occurrences
                             "\e]133;A" (buffer-string))
                            cycles))))))
          (process-send-string proc "exit\n")
          (ghostel-test--wait-for
           proc (lambda () (not (process-live-p proc))) 10)
          ;; The exit is visible via `process-live-p' before the last
          ;; PTY chunk (echoed `exit' plus its PS0 output) reaches the
          ;; buffer; drain until the buffer stops growing.
          (let ((prev -1))
            (while (/= prev (buffer-size buf))
              (setq prev (buffer-size buf))
              (accept-process-output nil 0.1)))
          (with-current-buffer buf (buffer-string)))
      (when (process-live-p proc) (delete-process proc))
      (kill-buffer buf))))

(ert-deftest ghostel-test-bash-prompt-command-array-captured ()
  "Array PROMPT_COMMAND (systemd osc-context style) is captured whole.

systemd >= 258 ships /etc/profile.d/80-systemd-osc-context.sh, which
turns PROMPT_COMMAND into a bash-5.1+ array before ghostel.bash loads
\(issue #540).  Sourcing ghostel.bash must capture every element,
collapse PROMPT_COMMAND to the wrapper alone, and run the captured
hooks inside the wrapper with the user command's $? restored, before
emitting 133;A."
  :tags '(native)
  (skip-unless (executable-find "bash"))
  (skip-unless (ghostel-test--bash-at-least-p 5 1))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let* ((probe
            (concat
             ;; Simulate systemd's profile.d script: seed element 0,
             ;; append a hook that reports $? like
             ;; __systemd_osc_context_precmdline does.
             "fake_sd_hook() { printf '\\e]3008;end=x;status=%d\\a' \"$?\"; };"
             " PROMPT_COMMAND+=('');"
             " PROMPT_COMMAND+=(fake_sd_hook);"
             (format " source %s;" shell-bash)
             " declare -p PROMPT_COMMAND;"
             " PS1='$ '; PS2='> ';"
             ;; First cycle discarded: 133;D is skipped on the very
             ;; first prompt, so exit-status reporting needs a second
             ;; cycle.
             " __ghostel_wrapped_prompt_command >/dev/null;"
             " (exit 42); __ghostel_wrapped_prompt_command"))
           (process-environment
            (append '("INSIDE_EMACS=ghostel") process-environment))
           (output (with-temp-buffer
                     (call-process "bash" nil (current-buffer) nil
                                   "--noprofile" "--norc" "-c" probe)
                     (buffer-string))))
      ;; PROMPT_COMMAND collapsed to the wrapper alone - no leftover
      ;; array elements that would re-run outside the wrapper.
      (should (string-match-p
               "declare -- PROMPT_COMMAND=\"__ghostel_wrapped_prompt_command\""
               output))
      ;; The captured hook ran and saw the user command's exit status.
      (should (string-match "\e\\]3008;end=x;status=42\a" output))
      ;; 133;D reports the same status.
      (should (string-match-p "\e\\]133;D;42\a" output))
      ;; 133;A fires after the captured hook.
      (let ((hook-pos (string-match "\e\\]3008;end=x" output))
            (a-pos (string-match "\e\\]133;A" output)))
        (should (and hook-pos a-pos (> a-pos hook-pos)))
        ;; No stray 133;C after 133;A (the wrapper is the probe's last
        ;; command, so nothing legitimate emits C afterwards).
        (should-not (string-match-p "\e\\]133;C" (substring output a-pos)))))))

(ert-deftest ghostel-test-bash-prompt-command-array-sibling-hook-harmless ()
  "A PROMPT_COMMAND array sibling is harmless on the DEBUG-trap path.

When something appends to the bash-5.1+ PROMPT_COMMAND array after
ghostel.bash loaded (manual setup sourcing ghostel.bash before
profile.d, `direnv hook bash', ...), the sibling element executes at
top level each prompt cycle.  The bash<4.4 DEBUG-trap adapter
\(forced here on modern bash) must not treat it as a user command:
no 133;C after 133;A, no disarm, and PS1 keeps its 133;P/B wrap.
The element is compound (two commands joined by `;') because DEBUG
fires once per simple command - the guard must match each fragment,
not just whole elements."
  :tags '(native)
  (skip-unless (executable-find "bash"))
  (skip-unless (ghostel-test--bash-at-least-p 5 1))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let* ((probe
            (concat
             ;; The sibling hook checks PS1 from inside its function
             ;; body (the DEBUG trap does not fire there), so it sees
             ;; the state the prompt would be displayed with.
             "fake_sd_hook() { case $PS1 in"
             " *'133;P;k=i'*) printf SIBLINGWRAPPED;;"
             " *) printf SIBLINGUNWRAPPED;; esac;"
             " printf '\\e]3008;SD\\a'; };"
             " fake_hist_hook() { :; };"
             (format " source %s;" shell-bash)
             " PS1='$ '; PS2='> ';"
             ghostel-shell-test--force-debug-probe
             " PROMPT_COMMAND+=('fake_hist_hook; fake_sd_hook');"
             ;; Simulate one prompt cycle the way bash runs an array:
             ;; DEBUG fires once per simple command of each element.
             " __ghostel_wrapped_prompt_command;"
             " fake_hist_hook;"
             " fake_sd_hook;"
             ;; The guard must leave the cycle armed: the next user
             ;; command still emits its C.
             " : user-cmd-after-sibling"))
           (process-environment
            (append '("INSIDE_EMACS=ghostel") process-environment))
           (output (with-temp-buffer
                     (call-process "bash" nil (current-buffer) nil
                                   "--noprofile" "--norc" "-c" probe)
                     (buffer-string))))
      ;; The sibling saw the marked PS1 - the DEBUG trap didn't unwrap.
      (should (string-match-p "SIBLINGWRAPPED" output))
      (should-not (string-match-p "SIBLINGUNWRAPPED" output))
      ;; No 133;C between 133;A and the sibling's output; the guarded
      ;; cycle stays armed, so the trailing user command emits one C.
      (let ((a-pos (string-match "\e\\]133;A" output))
            (sd-pos (string-match "\e\\]3008;SD" output)))
        (should (and a-pos sd-pos))
        (should-not (string-match-p "\e\\]133;C"
                                    (substring output a-pos sd-pos)))
        (should (= 1 (ghostel-shell-test--count-occurrences
                      "\e]133;C" (substring output sd-pos))))))))

(ert-deftest ghostel-test-bash-no-osc133c-before-first-prompt ()
  "Startup commands on the sourcing line must not emit 133;C.

The C hook reaches PS0 only when the first prompt cycle installs it;
a startup C would have no matching D, leaving
`ghostel--command-running' stuck at an idle first prompt.  C must
still fire for the first line typed after the first prompt."
  :tags '(native)
  (skip-unless (executable-find "bash"))
  (skip-unless (ghostel-test--bash-at-least-p 4 4))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let* ((output (ghostel-shell-test--interactive-bash
                    (list (format "source %s; : startup-top-level-cmd"
                                  shell-bash)
                          ": simulated-user-cmd")))
           (a-pos (string-match "\e\\]133;A" output)))
      (should a-pos)
      ;; Nothing before the first prompt emits C.
      (should-not (string-match-p "\e\\]133;C" (substring output 0 a-pos)))
      ;; The first typed line after the first prompt emits C, and D
      ;; closes the cycle.
      (should (string-match-p "\e\\]133;C" (substring output a-pos)))
      (should (string-match-p "\e\\]133;D;0" (substring output a-pos))))))

(ert-deftest ghostel-test-bash-compound-line-single-osc133c ()
  "A compound input line emits exactly one 133;C.

PS0 is expanded once per accepted line, so `: a; : b' must not emit
a second C mid-line (a mid-line C re-runs
`ghostel-command-start-functions', resetting per-command state).
133;D carries each line's final status."
  :tags '(native)
  (skip-unless (executable-find "bash"))
  (skip-unless (ghostel-test--bash-at-least-p 4 4))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let ((output (ghostel-shell-test--interactive-bash
                   (list (format "source %s" shell-bash)
                         ": a; : b"
                         "echo \"l1\nl2\""
                         ": | cat; false"
                         "   "))))
      ;; One C per submitted command: the compound line, the
      ;; PS2-continued two-physical-line command, the pipeline, and
      ;; the helper's final `exit'.  The sourcing line and the
      ;; whitespace-only line emit none.
      (should (= 4 (ghostel-shell-test--count-occurrences
                    "\e]133;C" output)))
      ;; D after each line reports its final command's status.
      (should (string-match-p "\e\\]133;D;0" output))
      (should (string-match-p "\e\\]133;D;1" output)))))

(ert-deftest ghostel-test-bash-bind-x-emits-no-osc133c ()
  "A `bind -x' keystroke at the prompt emits no C on the PS0 path.

PS0 expands only when a complete command line is read, so a handler
key (fzf style) must not produce a C; the next real command still
emits its own.

Posix-only: `bind -x' needs readline line editing, which bash
disables on the pipe that stands in for a PTY on Windows."
  :tags '(native posix)
  (skip-unless (executable-find "bash"))
  (skip-unless (ghostel-test--bash-at-least-p 4 4))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let ((output (ghostel-shell-test--interactive-bash
                   (list (format "source %s" shell-bash)
                         "bind -x '\"\\C-t\": echo BOUND-RAN'"
                         (cons :raw "\C-t")
                         ": after"))))
      (should (string-match-p "BOUND-RAN" output))
      ;; bind line, ": after", and the helper's exit - not the keypress.
      (should (= 3 (ghostel-shell-test--count-occurrences
                    "\e]133;C" output))))))

(ert-deftest ghostel-test-bash-user-ps0-preserved ()
  "The PS0 C-hook install keeps user PS0 content across self-heals.

The hook is appended to an existing PS0, and the promptvars-off
self-heal strips only the previously installed hook variant, never
the user's text."
  :tags '(native)
  (skip-unless (executable-find "bash"))
  (skip-unless (ghostel-test--bash-at-least-p 4 4))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let* ((probe
            (concat
             (format "source %s;" shell-bash)
             " PS1='$ '; PS2='> ';"
             " PS0='USERPS0 ';"
             " __ghostel_wrapped_prompt_command >/dev/null;"
             " __ghostel_wrapped_prompt_command >/dev/null;"
             " shopt -u promptvars;"
             " __ghostel_wrapped_prompt_command >/dev/null;"
             " printf '<PS0>%s</PS0>' \"$PS0\""))
           (process-environment
            (append '("INSIDE_EMACS=ghostel") process-environment))
           (output (with-temp-buffer
                     (call-process "bash" nil (current-buffer) nil
                                   "--noprofile" "--norc" "-c" probe)
                     (buffer-string))))
      (should (string-match "<PS0>\\(\\(?:.\\|\\n\\)*\\)</PS0>" output))
      (let ((ps0 (match-string 1 output)))
        ;; User text intact, at the front, exactly once.
        (should (string-prefix-p "USERPS0 " ps0))
        (should (= 1 (ghostel-shell-test--count-occurrences "USERPS0" ps0)))
        ;; The literal C hook installed exactly once; the restore
        ;; funsub stripped by the promptvars-off self-heal.
        (should (= 1 (ghostel-shell-test--count-occurrences
                      "\\e]133;C\\a" ps0)))
        (should-not (string-search "__ghostel_restore_prompt" ps0))))))

(ert-deftest ghostel-test-bash-debug-trap-fallback-single-osc133c ()
  "The bash<4.4 DEBUG-trap adapter emits one C per prompt cycle.

Forced on modern bash by installing the configuration the version
gate selects on bash < 4.4.  DEBUG fires once per simple command, so
only the first command after arming may emit C; under functrace a
subshell command must emit none (its disarm cannot reach the parent
shell) while the next top-level command still emits its own."
  :tags '(native)
  (skip-unless (executable-find "bash"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let* ((probe
            (concat
             (format "source %s;" shell-bash)
             " PS1='$ '; PS2='> ';"
             ghostel-shell-test--force-debug-probe
             ;; functrace propagates DEBUG into subshells; enabled
             ;; while disarmed so it cannot consume a C itself.
             " builtin set -o functrace;"
             " __ghostel_wrapped_prompt_command;"
             ;; Armed: one C for the first simple command only.
             " : a; : b;"
             " __ghostel_wrapped_prompt_command;"
             ;; Re-armed; the subshell's commands must not emit C or
             ;; disarm (their disarm cannot reach the parent) ...
             " (: sub1; : sub2);"
             ;; ... so the next top-level command still emits its C.
             " : c"))
           (process-environment
            (append '("INSIDE_EMACS=ghostel") process-environment))
           (output (with-temp-buffer
                     (call-process "bash" nil (current-buffer) nil
                                   "--noprofile" "--norc" "-c" probe)
                     (buffer-string))))
      (should (= 2 (ghostel-shell-test--count-occurrences
                    "\e]133;C" output)))
      (let* ((a1 (string-match "\e\\]133;A" output))
             (d0 (and a1 (string-match "\e\\]133;D;0" output a1)))
             (a2 (and d0 (string-match "\e\\]133;A" output d0))))
        (should (and a1 d0 a2))
        ;; Nothing before the first prompt emits C.
        (should-not (string-match-p "\e\\]133;C" (substring output 0 a1)))
        ;; First cycle: `: a' emits the C, `: b''s status closes it.
        (should (= 1 (ghostel-shell-test--count-occurrences
                      "\e]133;C" (substring output a1 d0))))
        ;; Second cycle: only `: c' emits a C.
        (should (= 1 (ghostel-shell-test--count-occurrences
                      "\e]133;C" (substring output a2))))))))

(ert-deftest ghostel-test-zsh-osc7-wins-race-vs-precmd ()
  "Zsh `__ghostel_osc7' must run last among precmd_functions emitters.

A user/system rcfile may register a precmd_function that emits OSC 7
\(e.g. distro VTE-integration hooks).  Whichever runs last per cycle
is the cwd report Ghostel records.  Mirrors the bash race test."
  :tags '(native)
  (skip-unless (executable-find "zsh"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-zsh (expand-file-name "etc/shell/ghostel.zsh" root)))
    (skip-unless (file-exists-p shell-zsh))
    (let* ((probe
            (concat
             "_competing_osc7() { "
             "printf '\\e]7;file://competing-host/path\\a' "
             "}; "
             "precmd_functions=(_competing_osc7); "
             (format "source %s; " shell-zsh)
             "for f in $precmd_functions; do $f; done"))
           (process-environment
            (append '("INSIDE_EMACS=ghostel") process-environment))
           (output (with-temp-buffer
                     (call-process "zsh" nil (current-buffer) nil
                                   "-f" "-c" probe)
                     (buffer-string)))
           (osc7s nil)
           (start 0))
      (while (string-match "\e\\]7;\\([^\a]*\\)\a" output start)
        (push (match-string 1 output) osc7s)
        (setq start (match-end 0)))
      (setq osc7s (nreverse osc7s))
      ;; Sanity: both emitters fired - otherwise the race isn't exercised.
      (should (>= (length osc7s) 2))
      (should (cl-some (lambda (s) (string-match-p "competing-host" s))
                       osc7s))
      ;; The LAST OSC 7 must be ours.
      (should-not (string-match-p "competing-host" (car (last osc7s)))))))

(ert-deftest ghostel-test-zsh-osc7-uses-gethostname-not-fqdn ()
  "Zsh OSC 7 must report gethostname(2), not the canonicalized $HOST (#417).

zsh canonicalizes $HOST to the FQDN when a DNS search domain is set, which
disagrees with gethostname(2) (Emacs function `system-name').  The integration
must instead report the `hostname' command's value so the local-host comparison
in `ghostel--update-directory' succeeds and the buffer is not misclassified as
remote.  The probe pollutes $HOST with an FQDN (as zsh's canonicalization
would) and puts a fake `hostname' on PATH; the integration must emit the fake
`hostname' value, not the polluted $HOST.  Mirrors the bash sibling test
`ghostel-test-bash-osc7-ignores-env-hostname'."
  :tags '(native)
  (skip-unless (executable-find "zsh"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-zsh (expand-file-name "etc/shell/ghostel.zsh" root)))
    (skip-unless (file-exists-p shell-zsh))
    (let ((bindir (make-temp-file "ghostel-fakebin" t))
          (fake "ghostel-test-real-host")
          (fqdn "ghostel-test-real-host.example.com"))
      (unwind-protect
          (let ((script (expand-file-name "hostname" bindir)))
            (with-temp-file script
              (insert "#!/bin/sh\nprintf '%s\\n' " fake "\n"))
            (set-file-modes script #o755)
            (let* ((process-environment
                    (append (list (concat "PATH=" bindir ":" (getenv "PATH"))
                                  "INSIDE_EMACS=ghostel")
                            process-environment))
                   ;; Pollute $HOST with the FQDN, as zsh does when a DNS
                   ;; search domain is set — the integration must ignore it.
                   (probe (format "cd /; HOST=%s; source %s; __ghostel_osc7"
                                  fqdn shell-zsh))
                   (output (with-temp-buffer
                             (call-process "zsh" nil (current-buffer) nil
                                           "-f" "-c" probe)
                             (buffer-string))))
              ;; Probe emits: \e]7;kitty-shell-cwd://HOST/\a
              (should (string-match "\e\\]7;kitty-shell-cwd://\\([^/]*\\)/" output))
              (let ((emitted (match-string 1 output)))
                ;; Reports gethostname(2) (the fake `hostname'), …
                (should (equal emitted fake))
                ;; … not the canonicalized $HOST FQDN.
                (should-not (equal emitted fqdn)))))
        (delete-directory bindir t)))))

(ert-deftest ghostel-test-bash-osc7-weird-path-round-trip ()
  "A `#'/`%'/space path survives bash's OSC 7 into `default-directory'."
  :tags '(posix)
  (skip-unless (executable-find "bash"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-bash (expand-file-name "etc/shell/ghostel.bash" root)))
    (skip-unless (file-exists-p shell-bash))
    (let* ((base (make-temp-file "ghostel-osc7-" t))
           (dir (expand-file-name "a b#c%d" base)))
      (unwind-protect
          (progn
            (make-directory dir)
            (let ((output (with-temp-buffer
                            (call-process "bash" nil (current-buffer) nil
                                          "--noprofile" "--norc" "-c"
                                          (format "cd '%s'; source '%s'; __ghostel_osc7"
                                                  dir shell-bash))
                            (buffer-string))))
              (should (string-match "\e\\]7;\\([^\a]*\\)\a" output))
              (let ((ghostel--last-directory nil)
                    (default-directory temporary-file-directory)
                    list-buffers-directory)
                (ghostel--update-directory (match-string 1 output))
                (should (equal (file-name-as-directory dir)
                               default-directory)))))
        (delete-directory base t)))))

(ert-deftest ghostel-test-fish-osc7-percent-encodes-path ()
  "Fish OSC 7 percent-encodes $PWD so `#'/`%'/spaces survive the URI parse."
  :tags '(:fish posix)
  (skip-unless (executable-find "fish"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-fish (expand-file-name "etc/shell/ghostel.fish" root)))
    (skip-unless (file-exists-p shell-fish))
    (let* ((base (make-temp-file "ghostel-osc7-" t))
           (dir (expand-file-name "a b#c%d" base)))
      (unwind-protect
          (progn
            (make-directory dir)
            (let ((output (with-temp-buffer
                            (call-process "fish" nil (current-buffer) nil
                                          "--no-config" "-c"
                                          (format "cd '%s'; source '%s'; __ghostel_osc7"
                                                  dir shell-fish))
                            (buffer-string))))
              (should (string-match "\e\\]7;file://[^/]*\\(/[^\a]*\\)\a"
                                    output))
              (should (string-suffix-p "/a%20b%23c%25d"
                                       (match-string 1 output)))))
        (delete-directory base t)))))

(ert-deftest ghostel-test-zsh-line-init-fallback-no-fresh-line ()
  "Use 133;P (not 133;A) in the `zle-line-init' fallback emit.
When ghostel's PROMPT-wrap is bypassed (e.g. a theme like
powerlevel10k overrides PROMPT after our precmd), the
`zle-line-init' fallback in `etc/shell/ghostel.zsh' fires
post-prompt-draw to emit OSC 133 markers directly.  It must use
133;P, NOT 133;A — libghostty's fresh-line behavior on 133;A would
CR+LF the cursor onto a blank row below the prompt char (#230).

The test sources ghostel.zsh in a real zsh subprocess, removes the
PROMPT-wrap function from `precmd_functions' to simulate the wrap
being overwritten, sets a multi-line PROMPT, and verifies the
cursor lands at the end of the prompt char rather than one row
below it."
  :tags '(native)
  (skip-unless (executable-find "zsh"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-zsh (expand-file-name "etc/shell/ghostel.zsh" root)))
    (skip-unless (file-exists-p shell-zsh))
    (ghostel-test--with-pty-matrix backend
				   (ghostel-test--with-terminal-buffer (buf term 8 80 200)
								       (setq-local ghostel-detect-password-prompts nil)
								       (let ((proc (ghostel--spawn-pty "/bin/zsh" '("-fi") nil nil)))
									 ;; Wait for the initial default prompt to reach the terminal.
									 (ghostel-test--wait-until
									  (lambda ()
									    (not (string-empty-p (ghostel-test--rendered-terminal-text))))
									  proc 10)
									 ;; Source ghostel.zsh (registers precmd hooks + the
									 ;; zle-line-init widget).  Then strip the wrap function
									 ;; from `precmd_functions' so PROMPT is left untouched
									 ;; — this exercises the fallback path the same way
									 ;; powerlevel10k's `_p9k_precmd' override does in the
									 ;; wild.  Set a multi-line PROMPT so the regression is
									 ;; visible: cursor must land beside `final-> ', not on
									 ;; the row below it.
									 (ghostel--write-pty
									  ghostel--term
									  (concat
									   "source " (shell-quote-argument shell-zsh) "\n"
									   "precmd_functions=(${precmd_functions:#__ghostel_ensure_prompt_wrap})\n"
									   "PROMPT=$'top-line\\nfinal-> '\n"
									   "\n"))
									 ;; Poll the asserted state directly: redraw on each tick
									 ;; and stop once the cursor row starts with "final-> ".
									 ;; Earlier attempts raced on slow CI: byte-pattern waits
									 ;; matched the echoed PROMPT assignment before zsh had
									 ;; rendered the new prompt, and a `(point-min)' anchor
									 ;; mapped the viewport-row index onto the wrong buffer
									 ;; line once scrollback formed.  Anchor on
									 ;; `ghostel--viewport-start' so the row mapping survives
									 ;; scrollback.
									 (ghostel-test--wait-until
									  (lambda ()
									    (ghostel-test--redraw ghostel--term t)
									    (let ((pos ghostel--cursor-pos)
										  (vp-start (ghostel--viewport-start)))
									      (and pos vp-start
										   (save-excursion
										     (goto-char vp-start)
										     (forward-line (cdr pos))
										     (string-match-p
										      "^[[:blank:]]*final-> "
										      (buffer-substring-no-properties
										       (line-beginning-position)
										       (line-end-position)))))))
									  proc 15)
									 (let* ((pos ghostel--cursor-pos)
										(col (car pos))
										(row (cdr pos))
										(vp-start (ghostel--viewport-start)))
									   ;; Cursor is on the same row as `final-> ', not below it.
									   (should (>= col 8))
									   (save-excursion
									     (goto-char vp-start)
									     (forward-line row)
									     (should
									      (string-match-p
									       "^[[:blank:]]*final-> "
									       (buffer-substring-no-properties
										(line-beginning-position)
										(line-end-position)))))))))))
(ert-deftest ghostel-test-zsh-prompt-cells-tagged-with-self-reorder-theme ()
  "Tag prompt cells when a self-reordering theme overrides PROMPT.
Prompt themes that re-assert their position at the END of
`precmd_functions' on every run (powerlevel10k's `_p9k_precmd',
and similar) win the snapshot-iteration race and overwrite PROMPT
after `__ghostel_ensure_prompt_wrap' has wrapped it.  Net: rendered
PROMPT lacks our inline markers each cycle.

Mirroring ghostty's zsh integration, when our wrap detects it isn't
last in `precmd_functions' it self-reorders for next cycle AND
emits 133;A via `printf' once per cycle as a fallback.  That printf
fires BEFORE the theme overwrites PROMPT and BEFORE zsh draws it,
so libghostty's cursor enters `.prompt' state before any prompt
cell is written — and prompt cells get `ghostel-prompt' tagged even
though our PROMPT wrap didn't stick.

This test registers a fake-p10k precmd that self-reorders to end
and overrides PROMPT each cycle, runs a few prompt cycles, and
checks that the most recent prompt's `top-line' row carries the
`ghostel-prompt' text property."
  :tags '(native)
  (skip-unless (executable-find "zsh"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-zsh (expand-file-name "etc/shell/ghostel.zsh" root)))
    (skip-unless (file-exists-p shell-zsh))
    (ghostel-test--with-pty-matrix backend
				   (ghostel-test--with-terminal-buffer (buf term 8 80 200)
								       (setq-local ghostel-detect-password-prompts nil)
								       (let ((proc (ghostel--spawn-pty "/bin/zsh" '("-fi") nil nil)))
									 (ghostel-test--wait-until
									  (lambda ()
									    (not (string-empty-p (ghostel-test--rendered-terminal-text))))
									  proc 10)
									 ;; Source ghostel.zsh + register a fake p10k that both
									 ;; overrides PROMPT AND self-reorders to end each cycle
									 ;; (this is what `_p9k_precmd' does).  Then trigger several
									 ;; cycles and probe PROMPT.
									 (ghostel--write-pty
									  ghostel--term
									  (concat
									   "source " (shell-quote-argument shell-zsh) "\n"
									   "fake_theme() {\n"
									   "  PROMPT=$'top-line\\nfinal-> '\n"
									   "  precmd_functions=(${precmd_functions:#fake_theme})\n"
									   "  precmd_functions+=(fake_theme)\n"
									   "}\n"
									   "precmd_functions+=(fake_theme)\n"
									   ;; Trigger several prompt cycles so the rearrange settles.
									   ;; Cycle 1 has the bug; cycle 2+ should have the wrap
									   ;; inline in PROMPT.
									   "true\n"
									   "true\n"
									   "true\n"
									   ;; Print a sentinel after the last prompt cycle so the
									   ;; test can find a stable anchor in the rendered buffer to
									   ;; look back from.
									   "print -r -- 'PROBE_DONE'\n"))
									 (ghostel-test--wait-until
									  (lambda ()
									    (string-match-p "PROBE_DONE"
											    (ghostel-test--rendered-terminal-text)))
									  proc 15)
									 (sleep-for 0.2)
									 (ghostel-test--redraw ghostel--term t)
									 ;; After the rearrange settles, the WRAP fires INLINE with
									 ;; PROMPT expansion (cycle 2+) — so 133;A fires before the
									 ;; prompt content is drawn.  libghostty sets `.prompt'
									 ;; semantic on subsequent cells, and the renderer maps that
									 ;; to `ghostel-prompt' text property.  The most recent
									 ;; prompt's `top-line' row must carry that property.
									 ;;
									 ;; Without the rearrange the fallback fires AFTER the prompt
									 ;; is drawn, so prompt cells are written before the marker —
									 ;; they DON'T get tagged.
									 (save-excursion
									   (goto-char (point-max))
									   (should (search-backward "top-line" nil t))
									   (should (get-text-property (point) 'ghostel-prompt))))))))
(ert-deftest ghostel-test-pty-password-input-p-tracks-noecho ()
  "Password-mode probing tracks canonical no-echo state."
  :tags '(native)
  (skip-unless (file-executable-p "/bin/sh"))
  (ghostel-test--with-pty-matrix backend
				 (ghostel-test--with-exec-buffer
				  (buf proc "/bin/sh"
				       '("-c" "stty -echo; printf GHOSTEL_NOECHO_READY; sleep 5"))
				  (ghostel-test--wait-for-text "GHOSTEL_NOECHO_READY" proc 5)
				  (when (and (eq backend 'emacs-pty)
					     (not (process-tty-name ghostel--process)))
				    (ert-skip "Emacs PTY process has no tty name in this environment"))
				  (ghostel-test--wait-until
				   (lambda () (ghostel--pty-password-input-p ghostel--term))
				   proc 5))
				 (ghostel-test--with-exec-buffer
				  (buf proc "/bin/sh"
				       '("-c" "stty echo; printf GHOSTEL_ECHO_READY; sleep 5"))
				  (ghostel-test--wait-for-text "GHOSTEL_ECHO_READY" proc 5)
				  (should-not (ghostel--pty-password-input-p ghostel--term)))))

(ert-deftest ghostel-test-password-detect-regex-fallback ()
  "Regex fallback fires when heuristic returns nil and we're in a remote shell.
Feeds a `[sudo] password for ...:' prompt into the terminal, asserts
`ghostel--password-prompt-detected-p' returns non-nil with the heuristic
stubbed nil and `ghostel--remote-shell-p' stubbed t."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-regex*")))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (ghostel--write-vt ghostel--term "[sudo] password for alice: ")
          (let ((inhibit-read-only t))
            (ghostel--redraw ghostel--term t))
          (cl-letf (((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) nil))
                    ((symbol-function 'ghostel--remote-shell-p)
                     (lambda () t)))
            (should (eq (ghostel--password-prompt-detected-p) 'regex))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-detect-regex-no-false-positive ()
  "Cursor row that doesn't match the regex returns nil from the fallback."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-no-match*")))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (ghostel--write-vt ghostel--term "$ ls -la")
          (let ((inhibit-read-only t))
            (ghostel--redraw ghostel--term t))
          (cl-letf (((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) nil))
                    ((symbol-function 'ghostel--remote-shell-p)
                     (lambda () t)))
            (should-not (ghostel--password-prompt-detected-p))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-detect-remote-skips-pty-probe ()
  "Remote password detection must not inspect a nonexistent local pty."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-remote-skip-pty*")))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (ghostel--write-vt ghostel--term "Password: ")
          (let ((inhibit-read-only t))
            (ghostel--redraw ghostel--term t))
          (cl-letf (((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) (error "Local PTY probe should be skipped")))
                    ((symbol-function 'ghostel--remote-shell-p)
                     (lambda () t)))
            (should (eq (ghostel--password-prompt-detected-p) 'regex))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-detect-skips-regex-on-local ()
  "Regex fallback is suppressed when the heuristic returns nil locally.
Local pty with echo on (the common idle state) must not trigger the
regex fallback even when the cursor row happens to end in `Password:'.
This is the core fix for spurious `read-passwd' prompts: typing `echo
Password:' at a local shell prompt should be inert."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-skips*")))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          ;; A row that DOES match the regex.
          (ghostel--write-vt ghostel--term "[sudo] password for alice: ")
          (let ((inhibit-read-only t))
            (ghostel--redraw ghostel--term t))
          (cl-letf (((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) nil))
                    ((symbol-function 'ghostel--remote-shell-p)
                     (lambda () nil)))
            (should-not (ghostel--password-prompt-detected-p))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-detect-rejects-shell-typed-input ()
  "Cursor rows that look like a typed shell command are rejected.
The default regex (`comint-password-prompt-regexp') anchors structurally:
the password word must appear at the start of the row or after a curated
trigger word (`Enter', `[sudo]', `doas', etc.).  A row like
`daniel@host:~/work$ echo Password:' has neither anchor, so it does NOT
match — even though it ends in `Password:' — and a spurious
`read-passwd' prompt is avoided.  Stubs `ghostel--remote-shell-p' to t
so the regex arm is even reachable."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-shellctx*")))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (ghostel--write-vt ghostel--term
                             "daniel@host:~/work$ echo Password:")
          (let ((inhibit-read-only t))
            (ghostel--redraw ghostel--term t))
          (cl-letf (((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) nil))
                    ((symbol-function 'ghostel--remote-shell-p)
                     (lambda () t)))
            (should-not (ghostel--password-prompt-detected-p))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-detect-source-symbols ()
  "`ghostel--password-prompt-detected-p' reports which arm fired.
Returning a symbol (`zig', `tty' or `regex') instead of a bare t lets
diagnostic tooling (e.g. `ghostel-debug-start') record exactly which
detection arm misfired when investigating a spurious prompt."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-source*")))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (ghostel--write-vt ghostel--term "[sudo] password for alice: ")
          (let ((inhibit-read-only t))
            (ghostel--redraw ghostel--term t))
          (cl-letf (((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) t))
                    ((symbol-function 'process-live-p) (lambda (_proc) t)))
            (should (eq (ghostel--password-prompt-detected-p) 'zig)))
          (cl-letf (((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) nil))
                    ((symbol-function 'ghostel--remote-shell-p)
                     (lambda () t)))
            (should (eq (ghostel--password-prompt-detected-p) 'regex)))
          (setq ghostel--password-pid 42
                ghostel--password-tty "/dev/ttys999"
                ghostel--pty-out-function #'ignore)
          (cl-letf (((symbol-function 'ghostel--tty-password-input-p)
                     (lambda (_path) t))
                    ((symbol-function 'ghostel--process-tty)
                     (lambda (_pid) "/dev/ttys999")))
            (should (eq (ghostel--password-prompt-detected-p) 'tty))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-tty-password-input-p-reads-path ()
  "The tty probe reads another process's PTY, which a bridged terminal uses."
  :tags '(native)
  (skip-unless (file-executable-p "/bin/sh"))
  (should-not (ghostel--tty-password-input-p "/nonexistent/ghostel-tty"))
  (pcase-dolist (`(,mode . ,password) '(("-echo" . t) ("echo" . nil)))
    (let* ((output "")
           (proc (make-process
                  :name "ghostel-test-tty" :buffer nil :connection-type 'pty
                  :command (list "/bin/sh" "-c"
                                 (format "stty %s; printf READY; sleep 5" mode))
                  :filter (lambda (_proc string)
                            (setq output (concat output string)))))
           (buf nil))
      (unwind-protect
          (let ((tty (process-tty-name proc)))
            (unless tty
              (ert-skip "Emacs PTY process has no tty name in this environment"))
            (ghostel-test--wait-for
             proc (lambda () (string-search "READY" output)))
            (should (eq password (ghostel--tty-password-input-p tty)))
            (setq buf (ghostel-make-terminal " *ghostel-test-pwd-tty*"
                                             :size '(40 . 5) :send #'ignore))
            (with-current-buffer buf
              (setq-local ghostel-detect-password-prompts nil)
              (ghostel-set-password-pid (process-id proc))
              (should (equal tty ghostel--password-tty))
              (should (eq (and password 'tty)
                          (ghostel--password-prompt-detected-p)))
              ;; An ended terminal stops reading the tty.
              (ghostel-end-terminal)
              (should-not (ghostel--password-prompt-detected-p))))
        (delete-process proc)
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest ghostel-test-password-pid-tty-reused ()
  "The tty of an exited process is not read once another process gets it."
  :tags '(native)
  (skip-unless (file-executable-p "/bin/sh"))
  (let* ((output "")
         (filter (lambda (_proc string) (setq output (concat output string))))
         (old (make-process :name "ghostel-test-old" :buffer nil
                            :connection-type 'pty :filter filter
                            :command '("/bin/sh" "-c" "printf READY; read x")))
         (tty (process-tty-name old))
         new buf)
    (unwind-protect
        (progn
          (unless tty
            (ert-skip "Emacs PTY process has no tty name in this environment"))
          (ghostel-test--wait-for old (lambda () (string-search "READY" output)))
          (setq buf (ghostel-make-terminal " *ghostel-test-pwd-reused*"
                                           :size '(40 . 5) :send #'ignore))
          (with-current-buffer buf
            (setq-local ghostel-detect-password-prompts nil)
            (ghostel-set-password-pid (process-id old))
            (should (equal tty ghostel--password-tty)))
          (process-send-string old "\n")
          (ghostel-test--wait-until
           (lambda () (memq (process-status old) '(exit signal))) old 5)
          (setq output ""
                new (make-process
                     :name "ghostel-test-new" :buffer nil :connection-type 'pty
                     :filter filter
                     :command '("/bin/sh" "-c" "stty -echo; printf READY; sleep 5")))
          (unless (equal tty (process-tty-name new))
            (ert-skip "The new process got another tty"))
          (ghostel-test--wait-for new (lambda () (string-search "READY" output)))
          (should (ghostel--tty-password-input-p tty))
          (with-current-buffer buf
            (should-not (ghostel--password-prompt-detected-p))))
      (delete-process old)
      (when new (delete-process new))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-detect-tty-order ()
  "The tty is tried before the own PTY while the terminal is live, not the regex.
The pid is checked only once the tty looks like a prompt."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-tty-order*"))
        (tty-hit t)
        (holder "/dev/ttys999")
        (live t)
        probed)
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000)
                ghostel--term-rows 5
                ghostel--password-pid 42
                ghostel--password-tty "/dev/ttys999"
                ghostel--pty-out-function #'ignore)
          (cl-letf (((symbol-function 'ghostel--tty-password-input-p)
                     (lambda (path) (push path probed) tty-hit))
                    ((symbol-function 'ghostel--process-tty)
                     (lambda (pid) (push pid probed) holder))
                    ((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) (push 'own probed) t))
                    ((symbol-function 'process-live-p) (lambda (_proc) live))
                    ((symbol-function 'ghostel--remote-shell-p) #'ignore))
            (should (eq (ghostel--password-prompt-detected-p) 'tty))
            (should (equal '(42 "/dev/ttys999") probed))
            ;; A miss on the tty falls back to the own PTY.
            (setq probed nil tty-hit nil)
            (should (eq (ghostel--password-prompt-detected-p) 'zig))
            (should (equal '(own "/dev/ttys999") probed))
            ;; So does a tty the pid no longer holds.
            (setq probed nil tty-hit t holder nil)
            (should (eq (ghostel--password-prompt-detected-p) 'zig))
            (should (equal '(own 42 "/dev/ttys999") probed))
            ;; A remote shell is left to the regex; the row is empty.
            (setq probed nil holder "/dev/ttys999")
            (cl-letf (((symbol-function 'ghostel--remote-shell-p)
                       (lambda () t)))
              (should-not (ghostel--password-prompt-detected-p)))
            (should-not probed)
            ;; Without its other side or a live process no tty is read.
            (setq ghostel--pty-out-function nil
                  live nil)
            (should-not (ghostel--password-prompt-detected-p))
            (should-not probed)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-detect-tty-with-process ()
  "A live process, as behind `zmx attach', keeps the tty read."
  :tags '(native)
  (skip-unless (ghostel-test--posix-p))
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-tty-proc*"))
        (proc (make-process :name "ghostel-test-relay" :buffer nil
                            :command '("sleep" "5"))))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000)
                ghostel--term-rows 5
                ghostel--password-pid 42
                ghostel--password-tty "/dev/ttys999"
                ghostel--process proc)
          (cl-letf (((symbol-function 'ghostel--tty-password-input-p)
                     (lambda (_path) t))
                    ((symbol-function 'ghostel--process-tty)
                     (lambda (_pid) "/dev/ttys999"))
                    ((symbol-function 'ghostel--pty-password-input-p)
                     (lambda (_term) nil))
                    ((symbol-function 'ghostel--remote-shell-p) #'ignore))
            (should (eq (ghostel--password-prompt-detected-p) 'tty))
            (delete-process proc)
            (should-not (ghostel--password-prompt-detected-p))))
      (delete-process proc)
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-set-password-pid ()
  "`ghostel-set-password-pid' finds the pid's tty here and asks for a redraw."
  :tags '(native)
  (skip-unless (ghostel-test--posix-p))
  (let ((buf (generate-new-buffer " *ghostel-test-set-pwd-pid*"))
        (ghostel-detect-password-prompts t)
        (ttys '((1 . "ttys000") (2 . "/dev/pts/3")))
        dirs)
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (cl-letf (((symbol-function 'process-attributes)
                     (lambda (pid)
                       (push default-directory dirs)
                       (when-let* ((tty (alist-get pid ttys)))
                         `((ttname . ,tty)))))
                    ((symbol-function 'ghostel--tty-password-input-p)
                     (lambda (_path) t)))
            ;; A remote `default-directory' would look the pid up there.
            (let ((default-directory "/ssh:host:/"))
              (should (equal "/dev/pts/3" (ghostel-set-password-pid 2))))
            (should (equal "/dev/pts/3" ghostel--password-tty))
            ;; A process without a terminal yet.
            (should-not (ghostel-set-password-pid 3))
            (should (equal (list temporary-file-directory temporary-file-directory)
                           dirs))
            (setq ghostel--term (ghostel--new 5 80 1000)
                  ghostel--term-rows 5
                  ghostel--pty-out-function #'ignore)
            ;; A hidden buffer is checked once a window shows it.
            (ghostel-set-password-pid 1)
            (should (equal "/dev/ttys000" ghostel--password-tty))
            (should ghostel--pending-redraw)
            (should-not ghostel--password-mode-p)
            (set-window-buffer (selected-window) buf)
            (ghostel--redraw-now buf)
            (should ghostel--password-mode-p)
            (ghostel--cancel-password-confirm-timer)
            (should-not (ghostel-set-password-pid nil))
            (should-not (or ghostel--password-pid ghostel--password-tty))
            (should ghostel--redraw-timer)
            (ghostel--redraw-now buf)
            (should-not ghostel--password-mode-p)))
      (when (buffer-live-p buf)
        (with-current-buffer buf (ghostel--cancel-password-confirm-timer))
        (kill-buffer buf)))))

(ert-deftest ghostel-test-password-detect-ignores-exited-process ()
  "A terminal kept after its process exits detects no password prompt.
The next PTY gets the closed tty's name.  The probe still reads a PTY
opened by Emacs by that name, but no longer reads a native one."
  :tags '(native)
  (skip-unless (file-executable-p "/bin/sh"))
  (let (reused)
    (ghostel-test--with-pty-matrix backend
      (ghostel-test--with-exec-buffer (buf proc "/bin/sh" '("-c" "exit 0"))
        (ghostel-test--wait-until (lambda () (not (process-live-p proc))) nil 5)
        (let* ((output "")
               (new (make-process
                     :name "ghostel-test-new" :buffer nil :connection-type 'pty
                     :command '("/bin/sh" "-c" "stty -echo; printf READY; sleep 5")
                     :filter (lambda (_proc string)
                               (setq output (concat output string))))))
          (unwind-protect
              (progn
                (ghostel-test--wait-for
                 new (lambda () (string-search "READY" output)))
                (should-not (ghostel--password-prompt-detected-p))
                (let ((probe (ghostel--pty-password-input-p ghostel--term)))
                  (cond ((eq backend 'native-pty) (should-not probe))
                        ((equal (process-tty-name proc) (process-tty-name new))
                         (setq reused t)
                         (should probe)))))
            (delete-process new)))))
    (unless reused
      (ert-skip "The Emacs PTY's closed tty was not reused"))))

(ert-deftest ghostel-test-prompt-password-sends-via-subprocess ()
  "Send the source's return value to the subprocess with a CR.
Plain RET on a tty produces CR, so we send the password followed
by CR and clear state.  Regression check: must NOT send via
`ghostel--write-vt' (the local VT parser) — that path echoes
the password into the terminal buffer and never
reaches the real subprocess."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-dispatch*"))
        (sent nil)
        (vt-input nil))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (setq ghostel--process 'fake-proc)
          (setq ghostel--password-mode-p t)
          (let ((ghostel-password-prompt-functions
                 (list (lambda (_row) "hunter2"))))
            (cl-letf (((symbol-function 'processp) (lambda (_p) t))
                      ((symbol-function 'process-live-p) (lambda (_p) t))
                      ((symbol-function 'ghostel--write-pty)
                       (lambda (_term data) (push (copy-sequence data) sent)))
                      ((symbol-function 'ghostel--write-vt)
                       (lambda (_term data) (push data vt-input))))
              (ghostel--prompt-password)))
          (should (equal sent '("hunter2\r")))
          (should-not vt-input)
          (should-not ghostel--password-mode-p))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-prompt-password-clears-wire-copy ()
  "Clear the freshly allocated wire copy after the send.
The password+CR string is `clear-string'd so the secret doesn't sit
in the heap until the next GC.  Captures the actual reference — not
a copy — and asserts every byte is zero after
`ghostel--prompt-password' returns."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-clear*"))
        (wire-ref nil))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (setq ghostel--process 'fake-proc)
          (setq ghostel--password-mode-p t)
          (let ((ghostel-password-prompt-functions
                 (list (lambda (_row) "hunter2"))))
            (cl-letf (((symbol-function 'processp) (lambda (_p) t))
                      ((symbol-function 'process-live-p) (lambda (_p) t))
                      ((symbol-function 'ghostel--write-pty)
                       (lambda (_term data) (setq wire-ref data))))
              (ghostel--prompt-password)))
          (should wire-ref)
          (should (= 8 (length wire-ref)))               ; "hunter2\r" length
          (should (cl-every #'zerop (string-to-list wire-ref))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-prompt-password-tries-sources-in-order ()
  "First source returning non-nil wins; later sources don't run.
Sources returning nil are skipped so a chain like \"auth-source first,
read-passwd as fallback\" works without each handler reimplementing
the fallback logic."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-chain*"))
        (sent nil)
        (chain nil))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (setq ghostel--process 'fake-proc)
          (setq ghostel--password-mode-p t)
          (let ((ghostel-password-prompt-functions
                 (list (lambda (_row) (push 'first chain) nil)
                       (lambda (_row) (push 'second chain) "from-second")
                       (lambda (_row) (push 'third chain) "should-not-run"))))
            (cl-letf (((symbol-function 'processp) (lambda (_p) t))
                      ((symbol-function 'process-live-p) (lambda (_p) t))
                      ((symbol-function 'ghostel--write-pty)
                       (lambda (_term data) (push (copy-sequence data) sent))))
              (ghostel--prompt-password)))
          (should (equal sent '("from-second\r")))
          (should (equal chain '(second first))))  ; reversed push order
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-prompt-password-resets-state-on-quit ()
  "Reset state when all sources return nil or a source quits.
The indicator clears and the cursor-suppression arms — same as
a successful submission."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-quit*"))
        (sent nil))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (setq ghostel--process 'fake-proc)
          (setq ghostel--password-mode-p t)
          (ghostel-test--redraw ghostel--term)
          (let ((ghostel-password-prompt-functions
                 (list (lambda (_row) nil) (lambda (_row) nil))))
            (cl-letf (((symbol-function 'ghostel--write-pty)
                       (lambda (_term data) (push (copy-sequence data) sent))))
              (ghostel--prompt-password)))
          (should-not sent)
          (should-not ghostel--password-mode-p)
          (should ghostel--password-handled-cursor))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-detect-password-prompt-fires-once-per-edge ()
  "Hook fires on rising edge only; falling edge clears state.
`ghostel-password-prompt-debounce' is set to 0 so the confirm timer
fires on the next event-loop tick — the test is about edge logic,
not the debounce window itself (covered separately)."
  :tags '(native)
  (let* ((buf (generate-new-buffer " *ghostel-test-pwd-edge*"))
         (calls 0)
         (now nil))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (ghostel-test--redraw ghostel--term)
          (let ((ghostel-password-prompt-functions
                 (list (lambda (_row) (cl-incf calls) nil)))
                (ghostel-password-prompt-debounce 0))
            (cl-letf (((symbol-function 'ghostel--password-prompt-detected-p)
                       (lambda () now)))
              (setq now t)
              (ghostel--detect-password-prompt)
              (should ghostel--password-mode-p)
              (sleep-for 0.05)
              (should (= 1 calls))
              ;; Re-detect while indicator already on → no extra fire.
              (ghostel--detect-password-prompt)
              (sleep-for 0.05)
              (should (= 1 calls))
              ;; Falling edge clears state.
              (setq now nil)
              (ghostel--detect-password-prompt)
              (should-not ghostel--password-mode-p)
              (sleep-for 0.05)
              (should (= 1 calls)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-detect-suppresses-while-on-handled-row ()
  "Suppress re-fire while the cursor stays on the just-handled row.
Regression: sudo (and friends) hold the tty in canonical+!echo for
tens of milliseconds after read() returns; the next PTY chunk would
otherwise look like a fresh rising edge and pop a second
`read-passwd' minibuffer.  Debounce is set to 0 so the confirm
timer fires on the next event-loop tick — this test is about the
handled-row suppression, not the debounce window."
  :tags '(native)
  (let* ((buf (generate-new-buffer " *ghostel-test-pwd-suppress*"))
         (calls 0))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (let ((ghostel-password-prompt-functions
                 (list (lambda (_row) (cl-incf calls) nil)))
                (ghostel-password-prompt-debounce 0))
            (cl-letf (((symbol-function 'ghostel--password-prompt-detected-p)
                       (lambda () t))
                      (ghostel--cursor-pos '(0 . 2)))
              ;; Initial rising edge fires once.
              (ghostel--detect-password-prompt)
              (sleep-for 0.05)
              (should (= 1 calls))
              ;; Simulate the handler returning on the same row.
              (setq ghostel--password-mode-p nil
                    ghostel--password-handled-cursor '(0 . 2))
              ;; Detector ticks while echo is still off and cursor unchanged
              ;; → must NOT fire again.
              (ghostel--detect-password-prompt)
              (ghostel--detect-password-prompt)
              (sleep-for 0.05)
              (should (= 1 calls))
              (should-not ghostel--password-mode-p))
            ;; Cursor moves to a new row (sudo's `Sorry, try again.' or
            ;; the next program's prompt).  Detector must re-fire.
            (cl-letf (((symbol-function 'ghostel--password-prompt-detected-p)
                       (lambda () t))
                      (ghostel--cursor-pos '(0 . 4)))
              (ghostel--detect-password-prompt)
              (sleep-for 0.05)
              (should (= 2 calls)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-debounce-defers-source-call ()
  "Rising edge schedules a confirm timer; source is NOT called synchronously.
The source runs only when the timer callback fires and the heuristic
is re-confirmed (mirrors ghostty's ~200 ms termios polling cadence)."
  :tags '(native)
  (let* ((buf (generate-new-buffer " *ghostel-test-pwd-debounce-defer*"))
         (calls 0)
         scheduled)
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (ghostel-test--redraw ghostel--term)
          (let ((ghostel-password-prompt-functions
                 (list (lambda (_row) (cl-incf calls) "x")))
                (ghostel-password-prompt-debounce 0.1))
            ;; Capture the timer instead of sleeping for it; the contract here is
            ;; that detection arms the debounce but does not run sources inline.
            (cl-letf (((symbol-function 'ghostel--password-prompt-detected-p)
                       (lambda () t))
                      ((symbol-function 'ghostel--write-pty)
                       (lambda (_term _data) nil))
                      ((symbol-function 'run-at-time)
                       (lambda (time repeat function &rest args)
                         (should (equal time ghostel-password-prompt-debounce))
                         (should-not repeat)
                         (setq scheduled (list function args)))))
              (ghostel--detect-password-prompt)
              (should ghostel--password-mode-p)
              (should scheduled)
              (should (eq ghostel--password-confirm-timer scheduled))
              (should (= 0 calls))
              ;; Now run the captured callback to prove the deferred path still
              ;; re-checks the heuristic and calls the source exactly once.
              (apply (car scheduled) (cadr scheduled))
              (should (= 1 calls))
              (should-not ghostel--password-confirm-timer))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-password-debounce-cancels-on-sub-debounce-flicker ()
  "Sub-debounce flicker cancels the confirm timer; source is never called.
This is the false-positive defense that mirrors ghostty's natural
undersampling — a canonical+!echo flip shorter than the debounce
window never reaches the user."
  :tags '(native)
  (let* ((buf (generate-new-buffer " *ghostel-test-pwd-debounce-flicker*"))
         (calls 0)
         (now t))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (setq ghostel--term (ghostel--new 5 80 1000))
          (setq ghostel--term-rows 5)
          (ghostel-test--redraw ghostel--term)
          (let ((ghostel-password-prompt-functions
                 (list (lambda (_row) (cl-incf calls) "x")))
                (ghostel-password-prompt-debounce 0.5))
            (cl-letf (((symbol-function 'ghostel--password-prompt-detected-p)
                       (lambda () now)))
              (ghostel--detect-password-prompt)
              (should ghostel--password-confirm-timer)
              (should ghostel--password-mode-p)
              ;; Falling edge before timer fires.
              (setq now nil)
              (ghostel--detect-password-prompt)
              (should-not ghostel--password-confirm-timer)
              (should-not ghostel--password-mode-p)
              (sleep-for 0.6)
              (should (= 0 calls)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ghostel-test-cancel-password-prompt-depth-gate ()
  "`ghostel--cancel-password-prompt' aborts only when depth is outer+1.
Other depths (no minibuffer, equal to outer, or deeper) are no-ops
so unrelated minibuffers (e.g. `M-x' the user opened before the
rising edge) survive.  The minibuffer-identity gate is satisfied
by stubbing `active-minibuffer-window' + `window-buffer' to return
the same buffer we set as `ghostel--password-prompt-mb-buffer'."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-cancel-gate*"))
        (mb-buf (generate-new-buffer " *ghostel-test-pwd-mb*"))
        (aborted 0)
        (depth 0))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (cl-letf (((symbol-function 'minibuffer-depth) (lambda () depth))
                    ((symbol-function 'active-minibuffer-window)
                     (lambda () 'fake-window))
                    ((symbol-function 'window-buffer)
                     (lambda (_w) mb-buf))
                    ((symbol-function 'abort-recursive-edit)
                     (lambda () (cl-incf aborted))))
            (setq ghostel--password-prompt-mb-buffer mb-buf)
            ;; Flag off → no abort regardless of depth.
            (setq ghostel--password-prompt-active nil
                  ghostel--password-prompt-outer-depth 0
                  depth 1)
            (ghostel--cancel-password-prompt)
            (should (= 0 aborted))
            ;; Flag on, depth == outer (prompt not yet opened) → no abort.
            (setq ghostel--password-prompt-active t
                  ghostel--password-prompt-outer-depth 1
                  depth 1)
            (ghostel--cancel-password-prompt)
            (should (= 0 aborted))
            ;; Flag on, depth == outer+1 → our minibuffer is innermost; abort.
            (setq depth 2)
            (ghostel--cancel-password-prompt)
            (should (= 1 aborted))
            ;; Flag on, depth > outer+1 (something stacked on top) → no abort.
            (setq depth 3)
            (ghostel--cancel-password-prompt)
            (should (= 1 aborted))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (buffer-live-p mb-buf) (kill-buffer mb-buf)))))

(ert-deftest ghostel-test-cancel-password-prompt-mb-identity-gate ()
  "Identity gate blocks abort when the active minibuffer isn't ours.
Stub setup: depth=1, outer=0 (so depth gate passes).  The cancel
fires only when `(window-buffer (active-minibuffer-window))' equals
`ghostel--password-prompt-mb-buffer' — i.e. the active minibuffer
is the one our setup hook captured.  Covers two failure modes:
  - Captured nil (our chain ran but never opened a minibuffer);
  - Active minibuffer is some other buffer (cross-buffer race or
    nested minibuffer that pushed us off the innermost slot)."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-mb-gate*"))
        (our-mb (generate-new-buffer " *ghostel-test-pwd-our-mb*"))
        (other-mb (generate-new-buffer " *ghostel-test-pwd-other-mb*"))
        (aborted 0)
        (active-mb-buf nil))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (cl-letf (((symbol-function 'minibuffer-depth) (lambda () 1))
                    ((symbol-function 'active-minibuffer-window)
                     (lambda () (and active-mb-buf 'fake-window)))
                    ((symbol-function 'window-buffer)
                     (lambda (_w) active-mb-buf))
                    ((symbol-function 'abort-recursive-edit)
                     (lambda () (cl-incf aborted))))
            (setq ghostel--password-prompt-active t
                  ghostel--password-prompt-outer-depth 0)
            ;; Captured nil → never abort.
            (setq ghostel--password-prompt-mb-buffer nil
                  active-mb-buf our-mb)
            (ghostel--cancel-password-prompt)
            (should (= 0 aborted))
            ;; Captured but active minibuffer is a different buffer → no abort.
            (setq ghostel--password-prompt-mb-buffer our-mb
                  active-mb-buf other-mb)
            (ghostel--cancel-password-prompt)
            (should (= 0 aborted))
            ;; Captured matches active minibuffer → abort.
            (setq active-mb-buf our-mb)
            (ghostel--cancel-password-prompt)
            (should (= 1 aborted))
            ;; No active minibuffer at all → no abort.
            (setq active-mb-buf nil)
            (ghostel--cancel-password-prompt)
            (should (= 1 aborted))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (buffer-live-p our-mb) (kill-buffer our-mb))
      (when (buffer-live-p other-mb) (kill-buffer other-mb)))))

(ert-deftest ghostel-test-prompt-password-mb-buffer-capture ()
  "Setup hook in `ghostel--prompt-password' captures the right minibuffer.
The lambda installed by `minibuffer-with-setup-hook' must set
`ghostel--password-prompt-mb-buffer' only when the minibuffer was
entered from the origin buffer's window — an unrelated minibuffer
opened concurrently (cross-buffer race) must not poison the
capture.  Drives `minibuffer-setup-hook' directly from a stubbed
source so the hook fires under controlled conditions without
involving a real `read-passwd' call, and snapshots
`ghostel--password-prompt-mb-buffer' before the unwind clears it."
  :tags '(native)
  (let ((origin (generate-new-buffer " *ghostel-test-pwd-capture-origin*"))
        (mb (generate-new-buffer " *ghostel-test-pwd-capture-mb*"))
        (other (generate-new-buffer " *ghostel-test-pwd-capture-other*"))
        (snapshot 'sentinel))
    (unwind-protect
        (with-current-buffer origin
          (ghostel-mode)
          (setq ghostel--process 'fake-proc)
          (cl-letf (((symbol-function 'processp) (lambda (_p) t))
                    ((symbol-function 'process-live-p) (lambda (_p) t))
                    ((symbol-function 'ghostel--write-pty) (lambda (_term _data) nil)))
            ;; Case 1: minibuffer entered from ORIGIN → capture.
            (let ((ghostel-password-prompt-functions
                   (list (lambda (_row)
                           (with-current-buffer mb
                             (cl-letf (((symbol-function 'minibuffer-selected-window)
                                        (lambda () 'fake-win))
                                       ((symbol-function 'window-buffer)
                                        (lambda (_w) origin)))
                               (run-hooks 'minibuffer-setup-hook)))
                           (setq snapshot ghostel--password-prompt-mb-buffer)
                           "x"))))
              (ghostel--prompt-password))
            (should (eq snapshot mb))
            ;; Case 2: minibuffer entered from a different buffer → no capture.
            (setq snapshot 'sentinel)
            (let ((ghostel-password-prompt-functions
                   (list (lambda (_row)
                           (with-current-buffer mb
                             (cl-letf (((symbol-function 'minibuffer-selected-window)
                                        (lambda () 'fake-win))
                                       ((symbol-function 'window-buffer)
                                        (lambda (_w) other)))
                               (run-hooks 'minibuffer-setup-hook)))
                           (setq snapshot ghostel--password-prompt-mb-buffer)
                           "x"))))
              (ghostel--prompt-password))
            (should-not snapshot)))
      (when (buffer-live-p origin) (kill-buffer origin))
      (when (buffer-live-p mb) (kill-buffer mb))
      (when (buffer-live-p other) (kill-buffer other)))))

(ert-deftest ghostel-test-password-detect-aborts-on-falling-edge ()
  "Falling edge with prompt active and right depth calls `abort-recursive-edit'.
Routes through `ghostel--cancel-password-prompt' from the falling-edge
branch of `ghostel--detect-password-prompt'.  Identity gate is
satisfied by setting `ghostel--password-prompt-mb-buffer' and
stubbing `active-minibuffer-window' / `window-buffer' to return it."
  :tags '(native)
  (let ((buf (generate-new-buffer " *ghostel-test-pwd-falling-abort*"))
        (mb-buf (generate-new-buffer " *ghostel-test-pwd-falling-mb*"))
        (aborted 0))
    (unwind-protect
        (with-current-buffer buf
          (ghostel-mode)
          (cl-letf (((symbol-function 'ghostel--password-prompt-detected-p)
                     (lambda () nil))
                    ((symbol-function 'minibuffer-depth) (lambda () 1))
                    ((symbol-function 'active-minibuffer-window)
                     (lambda () 'fake-window))
                    ((symbol-function 'window-buffer)
                     (lambda (_w) mb-buf))
                    ((symbol-function 'abort-recursive-edit)
                     (lambda () (cl-incf aborted))))
            (setq ghostel--password-prompt-active t
                  ghostel--password-prompt-outer-depth 0
                  ghostel--password-prompt-mb-buffer mb-buf)
            (ghostel--detect-password-prompt)
            (should (= 1 aborted))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (buffer-live-p mb-buf) (kill-buffer mb-buf)))))

(ert-deftest ghostel-test-query-before-killing-auto-prompts-while-command-runs ()
  "`auto' asks before killing a live buffer while a command is running."
  (ghostel-test--with-cat-process
   proc
   (with-current-buffer (process-buffer proc)
     (let ((ghostel--process proc)
           (ghostel-query-before-killing 'auto)
           (ghostel--command-running t)
           asked)
       (cl-letf (((symbol-function 'yes-or-no-p)
                  (lambda (prompt) (setq asked prompt) nil)))
         (should-not (ghostel--kill-buffer-query))
         (should (string-match-p "has a running process" asked)))))))

(ert-deftest ghostel-test-query-before-killing-auto-allows-at-prompt ()
  "`auto' does not ask before killing a live buffer at a prompt."
  (ghostel-test--with-cat-process
   proc
   (with-current-buffer (process-buffer proc)
     (let ((ghostel--process proc)
           (ghostel-query-before-killing 'auto)
           (ghostel--command-running nil))
       (cl-letf (((symbol-function 'yes-or-no-p)
                  (lambda (_) (ert-fail "unexpected prompt"))))
         (should (ghostel--kill-buffer-query)))))))

(ert-deftest ghostel-test-query-before-killing-nil-is-noop ()
  "When set to nil, killing a live buffer is allowed without asking."
  (ghostel-test--with-cat-process
   proc
   (with-current-buffer (process-buffer proc)
     (let ((ghostel--process proc)
           (ghostel-query-before-killing nil)
           (ghostel--command-running t))
       (cl-letf (((symbol-function 'yes-or-no-p)
                  (lambda (_) (ert-fail "unexpected prompt"))))
         (should (ghostel--kill-buffer-query)))))))

(ert-deftest ghostel-test-query-before-killing-t-always-prompts ()
  "When set to t, killing a live buffer asks even at a prompt."
  (ghostel-test--with-cat-process
   proc
   (with-current-buffer (process-buffer proc)
     (let ((ghostel--process proc)
           (ghostel-query-before-killing t)
           (ghostel--command-running nil)
           asked)
       (cl-letf (((symbol-function 'yes-or-no-p)
                  (lambda (prompt) (setq asked prompt) t)))
         (should (ghostel--kill-buffer-query))
         (should (string-match-p "has a running process" asked)))))))

(ert-deftest ghostel-test-query-before-killing-handles-dead-process ()
  "Dead processes may be killed without asking."
  (ghostel-test--with-cat-process
   proc
   (with-current-buffer (process-buffer proc)
     (delete-process proc)
     (let ((ghostel--process proc)
           (ghostel-query-before-killing 'auto)
           (ghostel--command-running t))
       (cl-letf (((symbol-function 'yes-or-no-p)
                  (lambda (_) (ert-fail "unexpected prompt"))))
         (should (ghostel--kill-buffer-query)))))))

(ert-deftest ghostel-test-query-before-exit-names-only-running-buffers ()
  "The exit query, run outside ghostel, names only buffers with a running command."
  (ghostel-test--with-cat-process
   running
   (ghostel-test--with-cat-process
    idle
    (dolist (proc (list running idle))
      (with-current-buffer (process-buffer proc)
        (setq major-mode 'ghostel-mode
              ghostel--process proc
              ghostel--command-running (eq proc running))))
    (let ((ghostel-query-before-killing 'auto)
          asked)
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (prompt) (setq asked prompt) nil)))
        (with-temp-buffer
          (should-not (ghostel--kill-emacs-query))
          (should (string-search (buffer-name (process-buffer running)) asked))
          (should-not (string-search (buffer-name (process-buffer idle)) asked))))))))

(ert-deftest ghostel-test-query-before-exit-silent-at-prompt ()
  "Exiting Emacs does not ask when every ghostel buffer sits at a prompt."
  (ghostel-test--with-cat-process
   proc
   (with-current-buffer (process-buffer proc)
     (setq major-mode 'ghostel-mode
           ghostel--process proc))
   (let ((ghostel-query-before-killing 'auto))
     (cl-letf (((symbol-function 'yes-or-no-p)
                (lambda (_) (ert-fail "unexpected prompt"))))
       (should (ghostel--kill-emacs-query))))))

(ert-deftest ghostel-test-osc133-prompt-clears-command-running ()
  "A prompt marker ends a command that never reported completion."
  (with-temp-buffer
    (setq ghostel--command-running t)
    (ghostel--osc133-marker "A" nil)
    (should-not ghostel--command-running)))

(ert-deftest ghostel-test-query-before-exit-hook-installed ()
  "The exit query is registered on `kill-emacs-query-functions'."
  (should (memq #'ghostel--kill-emacs-query kill-emacs-query-functions)))

(ert-deftest ghostel-test-prompt-navigation ()
  "Test next/previous prompt navigation.
Mirrors the renderer's two-property layout: `ghostel-prompt' on the
prefix only, `ghostel-input' on the user-typed command."
  (with-temp-buffer
    (ghostel-test--insert-prompt "$ " "cmd1")
    (insert "output1\n")
    ;; Multi-word command: navigation must land on the first word,
    ;; not the last (the old skip-chars logic skipped the last word
    ;; backward and incorrectly treated it as the input start).
    (ghostel-test--insert-prompt "$ " "echo bb cc")
    (insert "bb cc\n")
    ;; Single-char trailing arg: the old `(forward-char 2)` jumped
    ;; past the input's last char AND the newline, landing on the
    ;; OUTPUT line below.  Must land on `e' of `echo'.
    (ghostel-test--insert-prompt "$ " "echo b")
    (insert "b\n")
    ;; Empty current prompt — no `ghostel-input' after the prefix.
    (ghostel-test--insert-prompt "$ ")

    ;; Forward navigation from beginning of buffer.
    (goto-char (point-min))
    (ghostel--navigate-next-prompt 1)
    (should (looking-at "echo bb cc"))         ; multi-word: lands on first word

    (ghostel--navigate-next-prompt 1)
    (should (looking-at "echo b$"))            ; single-char arg: stays on input line

    (ghostel--navigate-next-prompt 1)
    (should (eolp))                            ; empty prompt: cursor right after `$ '

    ;; Backward navigation from end of buffer.
    (goto-char (point-max))
    (ghostel--navigate-previous-prompt 1)
    (should (eolp))                            ; previous from EoB → empty current prompt

    (ghostel--navigate-previous-prompt 1)
    (should (looking-at "echo b$"))            ; single-char arg

    (ghostel--navigate-previous-prompt 1)
    (should (looking-at "echo bb cc"))         ; multi-word

    (ghostel--navigate-previous-prompt 1)
    (should (looking-at "cmd1"))               ; first prompt

    ;; From inside a prompt, previous should skip to the prior prompt.
    (goto-char (point-min))
    (ghostel--navigate-next-prompt 2)          ; on `echo b' input
    (forward-char 2)                           ; inside the input
    (ghostel--navigate-previous-prompt 1)
    (should (looking-at "echo bb cc"))))

(ert-deftest ghostel-test-prompt-navigation-discontinuous-prefix ()
  "Logical prompts cross continuation rows, not arbitrary newlines."
  (with-temp-buffer
    (insert (propertize "info" 'ghostel-prompt t) "\n"
            (propertize "\n" 'ghostel-prompt-continuation t)
            (propertize "> " 'ghostel-prompt t)
            (propertize "echo a" 'ghostel-input t)
            (propertize "\n" 'ghostel-prompt-continuation t)
            (propertize "$ " 'ghostel-prompt t) "\n"
            (propertize "$ " 'ghostel-prompt t) "\n")
    (should (equal (ghostel--imenu--collect-prompt-regions)
                   '((1 . 9) (16 . 18) (19 . 21))))
    (should (equal (mapcar #'car (ghostel--imenu-create-index)) '("echo a")))
    (goto-char (point-min))
    (ghostel--prompt-input-start)
    (should (looking-at "echo a"))
    (ghostel--navigate-next-prompt 2)
    (should (= (point) 21))
    (ghostel--navigate-previous-prompt 2)
    (should (looking-at "echo a"))
    ;; A point in the last prefix row still belongs to the first prompt.
    (goto-char 7)
    (ghostel--navigate-next-prompt 1)
    (should (= (point) 18))))

(ert-deftest ghostel-test-prompt-navigation-multiline-prompt ()
  "Navigation and imenu treat a two-line prompt as one prompt."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (buf term 12 30 100)
    (let ((prompt "\e]133;A\a~/src main\r\n> \e]133;B\a"))
      (ghostel--write-vt
       term (concat prompt "echo a\r\n\e]133;C\aa\r\n\e]133;D;0\a"
                    prompt "\r\n"
                    prompt "echo b\r\n\e]133;C\ab\r\n\e]133;D;0\a"
                    prompt)))
    (ghostel-test--redraw term t)
    (goto-char (point-max))
    (ghostel--navigate-previous-prompt 1)
    (should (looking-back "^> " (line-beginning-position)))
    (ghostel--navigate-previous-prompt 1)
    (should (looking-at "echo b$"))
    (ghostel--navigate-previous-prompt 1)
    (should (looking-back "^> " (line-beginning-position)))
    (should (eolp))
    (ghostel--navigate-previous-prompt 1)
    (should (looking-at "echo a$"))
    (ghostel--navigate-next-prompt 2)
    (should (looking-at "echo b$"))
    (let ((index (ghostel--imenu-create-index)))
      (should (equal (mapcar #'car index) '("echo a" "echo b")))
      (should (= (cdar index) (point-min))))))

(ert-deftest ghostel-test-prompt-navigation-wrapped-prompt ()
  "A soft-wrapped prompt is one prompt."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (buf term 12 30 100)
    (let ((prompt "\e]133;A\a/a/very/long/directory/name/that/wraps > \e]133;B\a"))
      (ghostel--write-vt
       term (concat prompt "echo a\r\n\e]133;C\aa\r\n\e]133;D;0\a" prompt)))
    (ghostel-test--redraw term t)
    (should (= (length (ghostel--imenu--collect-prompt-regions)) 2))
    (goto-char (point-max))
    (ghostel--navigate-previous-prompt 2)
    (should (looking-at "echo a$"))))

(ert-deftest ghostel-test-prompt-navigation-input-only-continuation ()
  "Input-only rows after a newline or exact-width prompt remain navigable."
  :tags '(native)
  (dolist (prefix (list "info\r\n" "info\r\n\r\n" (make-string 30 ?x)))
    (ghostel-test--with-terminal-buffer (buf term 20 30 100)
      (let ((prompt (concat "\e]133;A\a" prefix "\e]133;B\a")))
        (ghostel--write-vt
         term (concat prompt "echo a\r\n\e]133;C\aa\r\n\e]133;D;0\a"
                      prompt "\r\n"
                      prompt "echo b\r\n\e]133;C\ab\r\n\e]133;D;0\a"
                      prompt)))
      (ghostel-test--redraw term)
      (should (= (length (ghostel--imenu--collect-prompt-regions)) 4))
      (goto-char (point-max))
      (ghostel--navigate-previous-prompt 1)
      (should (eolp))
      (ghostel--navigate-previous-prompt 1)
      (should (looking-at "echo b$"))
      (ghostel--navigate-previous-prompt 1)
      (should (eolp))
      (ghostel--navigate-previous-prompt 1)
      (should (looking-at "echo a$"))
      (ghostel--navigate-next-prompt 2)
      (should (looking-at "echo b$"))
      (let ((index (ghostel--imenu-create-index))
            (ghostel--input-mode 'copy))
        (should (equal (mapcar #'car index) '("echo a" "echo b")))
        (dolist (entry index)
          (ghostel--imenu-goto (car entry) (cdr entry))
          (should (looking-at (regexp-quote (car entry)))))))))

(ert-deftest ghostel-test-prompt-region-survives-reflow ()
  "A prompt line that wraps after a resize stays in its prompt's region."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (buf term 12 30 100)
    (let ((prompt "\e]133;A\a~/a/long/directory/name\r\n> \e]133;B\a"))
      (ghostel--write-vt
       term (concat prompt "echo a\r\n\e]133;C\aa\r\n\e]133;D;0\a"
                    prompt "cat\r\n\e]133;C\a")))
    (ghostel--set-size term 12 15)
    (ghostel-test--redraw term t)
    (should (= (length (ghostel--imenu--collect-prompt-regions)) 2))))

(ert-deftest ghostel-test-prompt-redraw-after-resize-leaves-no-stale-row ()
  "A wrapped prompt the shell redraws after a resize appears once."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (buf term 12 30 100)
    (let ((prompt "\e]133;A\a~/a/long/directory/name\r\n> \e]133;B\a"))
      (ghostel--write-vt term prompt)
      (ghostel--set-size term 12 15)
      (ghostel-test--redraw term t)
      ;; The shell moves up by the rows its prompt had before the resize.
      (ghostel--write-vt term (concat "\e[A\r\e[J" prompt)))
    (ghostel-test--redraw term t)
    (should (equal (string-trim-right
                    (buffer-substring-no-properties (point-min) (point-max)))
                   "~/a/long/direct\nory/name\n>"))
    (should (= (length (ghostel--imenu--collect-prompt-regions)) 1))))

(ert-deftest ghostel-test-prompt-region-follows-row-below ()
  "Prompt bounds follow incrementally rendered changes to a later row."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (buf term 12 30 100)
    (ghostel--write-vt term "\e]133;A\a~/src main\r\n")
    (ghostel-test--redraw term)
    (ghostel--write-vt term "> \e]133;B\a")
    (ghostel-test--redraw term)
    (should (equal (ghostel--imenu--collect-prompt-regions) '((1 . 14))))
    (goto-char (point-min))
    (ghostel--prompt-input-start)
    (should (looking-back "^> " (line-beginning-position)))
    (should (eolp))
    (ghostel--write-vt term "\r\e[2K\e]133;C\aout")
    (ghostel-test--redraw term)
    (should (equal (ghostel--imenu--collect-prompt-regions) '((1 . 11))))
    (goto-char (point-min))
    (ghostel--prompt-input-start)
    (should (looking-back "^~/src main" (line-beginning-position)))
    (should (eolp))))

(ert-deftest ghostel-test-prompt-navigation-blank-continuation-row ()
  "Navigation and imenu handle blank rows inside a multiline prompt."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (buf term 12 30 100)
    (ghostel--write-vt term "\e]133;A\ainfo\r\n\r\n> \e]133;B\aecho a")
    (ghostel-test--redraw term)
    (should (equal (ghostel--imenu--collect-prompt-regions) '((1 . 9))))
    (should (equal (mapcar #'car (ghostel--imenu-create-index)) '("echo a")))
    (goto-char (point-min))
    (ghostel--prompt-input-start)
    (should (looking-at "echo a"))))

(ert-deftest ghostel-test-prompt-navigation-empty-prompts-stay-separate ()
  "Consecutive empty single-line prompts are separate prompts."
  :tags '(native)
  (ghostel-test--with-terminal-buffer (buf term 12 30 100)
    (let ((prompt "\e]133;A\a$ \e]133;B\a"))
      (ghostel--write-vt term (concat prompt "\r\n" prompt "\r\n" prompt)))
    (ghostel-test--redraw term t)
    (should (= (length (ghostel--imenu--collect-prompt-regions)) 3))))

(ert-deftest ghostel-test-zsh-prompt-navigation-multiline-theme ()
  "Navigation lands on the input line of a theme's two-line zsh prompt.
The theme sets PROMPT last in every precmd, as powerlevel10k does."
  :tags '(native)
  (skip-unless (executable-find "zsh"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-zsh (expand-file-name "etc/shell/ghostel.zsh" root)))
    (skip-unless (file-exists-p shell-zsh))
    (ghostel-test--with-pty-matrix backend
      (ghostel-test--with-terminal-buffer (buf term 20 80 200)
        (setq-local ghostel-detect-password-prompts nil)
        (let ((proc (ghostel--spawn-pty "/bin/zsh" '("-fi") nil nil)))
          (ghostel-test--wait-until
           (lambda ()
             (not (string-empty-p (ghostel-test--rendered-terminal-text))))
           proc 10)
          (ghostel--write-pty
           ghostel--term
           (concat
            "source " (shell-quote-argument shell-zsh) "\n"
            "fake_theme() {\n"
            "  PROMPT=$'top-line\\nfinal-> '\n"
            "  precmd_functions=(${precmd_functions:#fake_theme})\n"
            "  precmd_functions+=(fake_theme)\n"
            "}\n"
            "precmd_functions+=(fake_theme)\n"
            "true\n"
            "echo one\n"
            "echo two\n"))
          (ghostel-test--wait-until
           (lambda ()
             (string-match-p "^two\ntop-line\nfinal-> *\n*\\'"
                             (ghostel-test--rendered-terminal-text)))
           proc 15)
          (goto-char (point-max))
          (ghostel--navigate-previous-prompt 1)
          (should (looking-back "^final-> " (line-beginning-position)))
          (ghostel--navigate-previous-prompt 1)
          (should (looking-at "echo two"))
          (ghostel--navigate-previous-prompt 1)
          (should (looking-at "echo one")))))))

(ert-deftest ghostel-test-zsh-prompt-survives-reset-prompt ()
  "A zsh prompt redrawn by `zle reset-prompt' is still a prompt.
The theme sets PROMPT last in every precmd, as powerlevel10k does, and
a hook reports a PROMPT that carries marks."
  :tags '(native)
  (skip-unless (executable-find "zsh"))
  (let* ((root (or (ghostel--resource-root)
                   (file-name-directory (locate-library "ghostel"))))
         (shell-zsh (expand-file-name "etc/shell/ghostel.zsh" root)))
    (skip-unless (file-exists-p shell-zsh))
    (ghostel-test--with-pty-matrix backend
      (ghostel-test--with-terminal-buffer (buf term 20 80 200)
        (setq-local ghostel-detect-password-prompts nil)
        (let ((proc (ghostel--spawn-pty "/bin/zsh" '("-fi") nil nil)))
          (ghostel-test--wait-until
           (lambda ()
             (not (string-empty-p (ghostel-test--rendered-terminal-text))))
           proc 10)
          (ghostel--write-pty
           ghostel--term
           (concat
            "source " (shell-quote-argument shell-zsh) "\n"
            "fake_theme() {\n"
            "  PROMPT=$'top-line\\nfinal-> '\n"
            "  precmd_functions=(${precmd_functions:#fake_theme})\n"
            "  precmd_functions+=(fake_theme)\n"
            "}\n"
            "precmd_functions+=(fake_theme)\n"
            "redraw() { zle reset-prompt }\n"
            "zle -N redraw\n"
            "bindkey '^X^R' redraw\n"
            "leak_check() { [[ $PROMPT == *133* ]] && print LEAK''ED }\n"
            "preexec_functions+=(leak_check)\n"
            "precmd_functions+=(leak_check)\n"
            "true\n"
            "\n"
            "echo one\C-x\C-r\n"
            "echo two\C-x\C-r\n"
            "\C-x\C-r"))
          (ghostel-test--wait-until
           (lambda ()
             (string-match-p "^two\ntop-line\nfinal-> *\n*\\'"
                             (ghostel-test--rendered-terminal-text)))
           proc 15)
          (should-not (string-match-p
                       "LEAKED" (ghostel-test--rendered-terminal-text)))
          (goto-char (point-max))
          (ghostel--navigate-previous-prompt 1)
          (should (looking-back "^final-> " (line-beginning-position)))
          (ghostel--navigate-previous-prompt 1)
          (should (looking-at "echo two"))
          (ghostel--navigate-previous-prompt 1)
          (should (looking-at "echo one")))))))

(ert-deftest ghostel-test-imenu-empty-buffer ()
  "Empty buffer yields an empty imenu index."
  (with-temp-buffer
    (should (null (ghostel--imenu-create-index)))))

(ert-deftest ghostel-test-imenu-single-prompt ()
  "Single prompt+command produces one entry; label = command (no cwd stamped)."
  (with-temp-buffer
    (ghostel-test--insert-prompt "$ " "make build")
    (let ((index (ghostel--imenu-create-index)))
      (should (equal 1 (length index)))
      (should (equal "make build" (caar index)))
      (should (= 1 (cdar index))))))             ; pos at point-min

(ert-deftest ghostel-test-imenu-skips-empty-commands ()
  "Prompts with no typed command are skipped."
  (with-temp-buffer
    (ghostel-test--insert-prompt "$ ")            ; empty
    (ghostel-test--insert-prompt "$ " "ls")
    (ghostel-test--insert-prompt "$ ")            ; empty
    (let ((index (ghostel--imenu-create-index)))
      (should (equal 1 (length index)))
      (should (equal "ls" (caar index))))))

(ert-deftest ghostel-test-imenu-cwd-attribution ()
  "Each entry's label uses its OWN recorded cwd, not the buffer's current one."
  (with-temp-buffer
    (ghostel-test--insert-prompts-with-cwds
     '(("$ " "make" "/foo/")
       ("$ " "test" "/bar/")))
    (let* ((index (ghostel--imenu-create-index))
           (labels (mapcar #'car index)))
      (should (equal 2 (length index)))
      ;; abbreviate-file-name on /foo/ yields "/foo" after directory-file-name.
      (should (string-match-p "\\`/foo  make\\'" (nth 0 labels)))
      (should (string-match-p "\\`/bar  test\\'" (nth 1 labels))))))

(ert-deftest ghostel-test-imenu-multi-line-command ()
  "Label uses only the first line of a multi-line command."
  (with-temp-buffer
    (ghostel-test--insert-prompt "$ " "echo a\nbb\ncc")
    (let ((index (ghostel--imenu-create-index)))
      (should (equal 1 (length index)))
      (should (equal "echo a" (caar index))))))

(ert-deftest ghostel-test-imenu-truncates-long-command ()
  "Labels longer than 80 columns are truncated."
  (with-temp-buffer
    (ghostel-test--insert-prompt "$ " (make-string 200 ?x))
    (let* ((index (ghostel--imenu-create-index))
           (label (caar index)))
      (should (<= (string-width label) 80)))))

(ert-deftest ghostel-test-imenu-stamp-cwd-hook ()
  "Stamping at OSC 133 \\='C\\=' records the current cwd against the prompt."
  (with-temp-buffer
    (ghostel-test--insert-prompt "$ " "make")
    (let ((default-directory "/tmp/work/"))
      (ghostel--imenu-stamp-cwd (current-buffer)))
    (let* ((index (ghostel--imenu-create-index))
           (label (caar index)))
      (should (equal 1 (length index)))
      (should (string-match-p "\\`/tmp/work  make\\'" label)))))

(ert-deftest ghostel-test-imenu-survives-buffer-rebuild ()
  "Cwd attribution survives an `eraseBuffer'-style rebuild (resize/force-full).
Prompts are rebuilt at new buffer positions but in the same order;
the chronological cwds list must re-align without loss."
  (with-temp-buffer
    (ghostel-test--insert-prompts-with-cwds
     '(("$ " "make" "/foo/")
       ("$ " "test" "/bar/")))
    ;; Simulate `eraseBuffer' wiping everything, then the renderer
    ;; rebuilding the same prompts at fresh buffer positions (e.g. with
    ;; an extra padding line after a row reflow).
    (erase-buffer)
    (insert "\n")                                ; reflow padding
    (ghostel-test--insert-prompt "$ " "make")
    (ghostel-test--insert-prompt "$ " "test")
    (let* ((index (ghostel--imenu-create-index))
           (labels (mapcar #'car index)))
      (should (equal 2 (length index)))
      (should (string-match-p "\\`/foo  make\\'" (nth 0 labels)))
      (should (string-match-p "\\`/bar  test\\'" (nth 1 labels))))))

(ert-deftest ghostel-test-imenu-eviction-drops-oldest-cwds ()
  "When prompts are evicted from the top, the oldest cwds are dropped.
Otherwise the surviving prompts would be mis-attributed to the
evicted prompts' cwds."
  (with-temp-buffer
    (ghostel-test--insert-prompts-with-cwds
     '(("$ " "old1" "/evicted1/")
       ("$ " "old2" "/evicted2/")
       ("$ " "live" "/live/")))
    ;; Evict the two oldest prompts (rows 1 and 2).
    (goto-char (point-min))
    (forward-line 2)
    (delete-region (point-min) (point))
    (let* ((index (ghostel--imenu-create-index))
           (labels (mapcar #'car index)))
      (should (equal 1 (length index)))
      (should (string-match-p "\\`/live  live\\'" (car labels)))
      ;; The cwds list must be trimmed to match.
      (should (equal 1 (length ghostel--imenu-cwds)))
      (should (equal "/live/" (car ghostel--imenu-cwds))))))

(ert-deftest ghostel-test-imenu-active-prompt-no-cwd-yet ()
  "An active prompt (no \\='C\\=' fired yet) gets no cwd; older prompts unaffected."
  (with-temp-buffer
    (ghostel-test--insert-prompts-with-cwds
     '(("$ " "make" "/foo/")))
    (ghostel-test--insert-prompt "$ ")            ; active prompt, empty input
    ;; Push a typed in-progress command without firing C yet.
    (let* ((index (ghostel--imenu-create-index))
           (labels (mapcar #'car index)))
      (should (equal 1 (length index)))           ; active prompt has empty cmd, skipped
      (should (string-match-p "\\`/foo  make\\'" (car labels))))))

(ert-deftest ghostel-test-imenu-goto-lands-at-input-start ()
  "Goto lands point past the prompt prefix, on the typed command.
Mirrors `ghostel-next-prompt': the index entry points at the
prompt-prefix start (column 0), but goto must advance past the
prefix so point sits where the user would type."
  (with-temp-buffer
    (ghostel-test--insert-prompt "$ " "make build")
    (setq-local ghostel--input-mode 'emacs)
    (ghostel--imenu-goto "make build" 1)
    ;; "$ " is 2 chars; point should land at the start of "make build" (pos 3).
    (should (= (point) 3))
    (should (looking-at "make build"))))

(ert-deftest ghostel-test-imenu-goto-switches-to-readonly-mode ()
  "Selecting an imenu entry from semi-char mode enters the configured mode.
Without the switch, the renderer would yank point back to the
live cursor on the next redraw and the jump would be invisible."
  (let ((entered nil)
        (ghostel-prompt-navigation-input-mode 'copy))
    (with-temp-buffer
      (ghostel-test--insert-prompt "$ " "make")
      (setq-local ghostel--input-mode 'semi-char)
      (cl-letf (((symbol-function 'ghostel--enter-readonly-input-mode)
                 (lambda (spec) (setq entered spec)
                   (setq ghostel--input-mode 'copy))))
        (ghostel--imenu-goto "make" 1))
      (should (eq entered 'copy)))))

(ert-deftest ghostel-test-imenu-goto-preserves-line-mode ()
  "Line mode is preserved across an imenu jump.
Mode is not switched to Emacs; `set-window-start' pins the
window to the target's line so the next redraw's anchored
predicate (`ghostel.el' line 5520) sees the window as
scrolled-back."
  (let ((entered nil))
    (with-temp-buffer
      (ghostel-test--insert-prompt "$ " "make")
      (setq-local ghostel--input-mode 'line)
      (cl-letf (((symbol-function 'ghostel--enter-readonly-input-mode)
                 (lambda (_spec) (setq entered t))))
        (ghostel--imenu-goto "make" 1))
      (should-not entered)
      (should (eq ghostel--input-mode 'line)))))

(ert-deftest ghostel-test-imenu-goto-skips-mode-switch-in-emacs ()
  "When already in Emacs mode, goto does not switch modes."
  (let ((entered nil))
    (with-temp-buffer
      (ghostel-test--insert-prompt "$ " "make")
      (setq-local ghostel--input-mode 'emacs)
      (cl-letf (((symbol-function 'ghostel--enter-readonly-input-mode)
                 (lambda (_spec) (setq entered t))))
        (ghostel--imenu-goto "make" 1))
      (should-not entered))))

(ert-deftest ghostel-test-imenu-goto-skips-mode-switch-in-copy ()
  "When already in copy mode, goto does not switch modes."
  (let ((entered nil))
    (with-temp-buffer
      (ghostel-test--insert-prompt "$ " "make")
      (setq-local ghostel--input-mode 'copy)
      (cl-letf (((symbol-function 'ghostel--enter-readonly-input-mode)
                 (lambda (_spec) (setq entered t))))
        (ghostel--imenu-goto "make" 1))
      (should-not entered))))

(ert-deftest ghostel-test-input-start-point-osc133-on-cursor-row ()
  "When `ghostel-prompt' covers the cursor row's prefix, use its end.
This is the canonical bash-with-shell-integration path: `$ '
carries `ghostel-prompt', cursor sits right after it (or after
input already typed at the prompt)."
  (let ((buf (generate-new-buffer " *ghostel-test-line-osc133*")))
    (unwind-protect
        (with-current-buffer buf
          (insert (propertize "$ " 'ghostel-prompt t))
          (insert "ls -la")
          (setq ghostel--term 'fake)
          (setq ghostel--term-rows 1)
          (let ((ghostel--cursor-char-pos 8))
            ;; Prompt prefix ends at position 3 (after "$ ").
            (should (= (ghostel-input-start-point) 3))))
      (kill-buffer buf))))


(ert-deftest ghostel-test-regex-prompt-end-rejects-late-stray-char ()
  "A stray `%' deep in command output is not treated as a prompt.
The 60-column bound in `ghostel-prompt-regexp' stops the prefix from
reaching the `%' in a `100%' progress line (here past column 60)."
  (with-temp-buffer
    (insert "[44/48] Removing docker-ce-cli-1:29.5.3-1.fc43.x86_64     100% | done")
    (goto-char (point-min))
    (should-not (ghostel--regex-prompt-end (point)))))

(ert-deftest ghostel-test-regex-prompt-end-keeps-short-prompt ()
  "A normal `$ ' prompt within the column bound is still detected."
  (with-temp-buffer
    (insert "$ ls -la")
    (goto-char (point-min))
    ;; Prompt prefix `$ ' ends at position 3.
    (should (= (ghostel--regex-prompt-end (point)) 3))))

(ert-deftest ghostel-test-regex-prompt-end-nbsp-padding ()
  "A prompt padded with a no-break space is detected past the padding.
Claude Code emits `>' followed by U+00A0 instead of a plain space."
  (with-temp-buffer
    (insert ">\u00a0help me")
    (goto-char (point-min))
    ;; Prompt prefix `>' + NBSP ends at position 3.
    (should (= (ghostel--regex-prompt-end (point)) 3))))

(ert-deftest ghostel-test-beginning-of-input-lookahead-skips-output-line ()
  "On an output line above a real prompt, `C-a' goes to BOL.
The line has no `ghostel-prompt' property and starts with a stray `>',
but a real OSC 133 prompt sits below, so the regex fallback is
suppressed in favour of `beginning-of-line'."
  (with-temp-buffer
    (let ((out-bol (point)))
      (insert "> some diff line\n")
      (insert (propertize "$ " 'ghostel-prompt t))
      (insert "ls")
      (setq ghostel--prompt-positions '((1 . nil)))
      ;; Point on the output line, after the `>'.
      (goto-char (+ out-bol 5))
      (ghostel-beginning-of-input-or-line)
      (should (= (point) out-bol)))))

(ert-deftest ghostel-test-beginning-of-input-repl-prompt-still-works ()
  "A `>>> ' REPL prompt with no OSC 133 prompt below still gets `C-a'.
The directional look-ahead must not suppress the regex on the live
prompt line (no `ghostel-prompt' property exists after point)."
  (with-temp-buffer
    (insert ">>> print(1)")
    (setq ghostel--prompt-positions nil)
    (goto-char (point-max))
    (ghostel-beginning-of-input-or-line)
    ;; `>>> ' ends at position 5.
    (should (= (point) 5))))


(ert-deftest ghostel-test-local-host-p ()
  "Test local hostname detection."
  (should (ghostel-local-host-p nil))
  (should (ghostel-local-host-p ""))
  (should (ghostel-local-host-p "localhost"))
  (should (ghostel-local-host-p (system-name)))
  (should (ghostel-local-host-p (car (split-string (system-name) "\\."))))
  ;; mDNS drift: gethostname(2) may report NAME.local while
  ;; `system-name' holds NAME.
  (should (ghostel-local-host-p
           (concat (car (split-string (system-name) "\\.")) ".local")))
  (should (ghostel-local-host-p
           (upcase (concat (car (split-string (system-name) "\\.")) ".local"))))
  (should-not (ghostel-local-host-p "ghostel-other-machine.local"))
  (should-not (ghostel-local-host-p
               (concat (car (split-string (system-name) "\\.")) ".example.com")))
  (should-not (ghostel-local-host-p "remote-server.example.com")))

(defun ghostel-test--remote-home (root)
  "Create a temp HOME with ROOT's etc/shell and etc/terminfo pushed into it.
Mirrors what `ghostel_ssh' leaves under ~/.local/share/ghostel."
  (let* ((home (make-temp-file "ghostel-test-remote-" t))
         (dir (expand-file-name ".local/share/ghostel/etc" home)))
    (make-directory dir t)
    (copy-directory (expand-file-name "etc/shell" root)
                    (expand-file-name "shell" dir))
    (copy-directory (expand-file-name "etc/terminfo" root)
                    (expand-file-name "terminfo" dir))
    home))

(defun ghostel-test--run-remote-script (home script shell &rest args)
  "Run SCRIPT from HOME's pushed etc/shell/remote with SHELL as login shell.
Returns (EXIT-CODE OUTPUT)."
  (let ((process-environment
         (append (list (format "HOME=%s" home)
                       (format "SHELL=%s" shell)
                       "XDG_CONFIG_HOME" "XDG_DATA_HOME" "ENV" "ZDOTDIR" "HISTFILE")
                 process-environment))
        (default-directory home))
    (with-temp-buffer
      (list (apply #'call-process "sh" nil t nil
                   (expand-file-name
                    (concat ".local/share/ghostel/etc/shell/remote/" script) home)
                   args)
            (buffer-string)))))

(ert-deftest ghostel-test-remote-install-script ()
  "`etc/shell/remote/install.sh' installs terminfo and hooks the shell with --hook."
  (let ((home (ghostel-test--remote-home (ghostel--resource-root))))
    (unwind-protect
        (cl-flet ((run (shell &rest args)
                    (apply #'ghostel-test--run-remote-script home "install.sh" shell args))
                  (file-text (name)
                    (with-temp-buffer
                      (insert-file-contents (expand-file-name name home))
                      (buffer-string))))
          ;; Without --hook (ghostel ssh): terminfo only, no rc file.
          (should (zerop (car (run "/bin/bash"))))
          (should (file-exists-p (expand-file-name ".terminfo/x/xterm-ghostty" home)))
          (should (file-exists-p (expand-file-name ".terminfo/78/xterm-ghostty" home)))
          (should-not (file-exists-p (expand-file-name ".bashrc" home)))
          ;; bash: an earlier marked block is replaced, the rest of the
          ;; file kept, also when run twice.
          (with-temp-file (expand-file-name ".bashrc" home)
            (insert "export X=1\n# >>> ghostel >>>\nold hook\n# <<< ghostel <<<\n"))
          (should (zerop (car (run "/bin/bash" "--hook"))))
          (should (zerop (car (run "/bin/bash" "--hook"))))
          (let ((rc (file-text ".bashrc")))
            (should (= 2 (length (split-string rc "# >>> ghostel >>>"))))
            (should (string-prefix-p "export X=1\n" rc))
            (should-not (string-match-p "old hook" rc))
            (should (string-match-p
                     "source ~/.local/share/ghostel/etc/shell/ghostel.bash" rc))
            (should (string-match-p "\"$TERM\" = 'xterm-rex'" rc)))
          (should (zerop (car (run "/bin/zsh" "--hook"))))
          (let ((rc (file-text ".zshrc")))
            (should (string-match-p
                     "source ~/.local/share/ghostel/etc/shell/ghostel.zsh" rc))
            (should (string-match-p "\"$TERM\" = 'xterm-rex'" rc)))
          ;; fish and nushell use drop-in files instead of an rc edit.
          (should (zerop (car (run "/usr/bin/fish" "--hook"))))
          (let ((conf (file-text ".config/fish/conf.d/ghostel.fish")))
            (should (string-match-p "etc/shell/ghostel.fish" conf))
            (should (string-match-p "test \"$TERM\" = 'xterm-rex'" conf)))
          ;; The nushell drop-in path is platform-specific (asked from
          ;; `nu' when installed), so take it from the script's report.
          (let ((res (run "/usr/bin/nu" "--hook")))
            (should (zerop (car res)))
            (should (string-match "^ghostel: wrote \\(.*/vendor/autoload/ghostel.nu\\)$"
                                  (cadr res)))
            (should (string-match-p "etc/shell/ghostel.nu"
                                    (file-text (match-string 1 (cadr res))))))
          ;; Unsupported login shell: files stay installed, non-zero exit.
          (let ((res (run "/bin/tcsh" "--hook")))
            (should (= 1 (car res)))
            (should (string-match-p "unsupported login shell" (cadr res)))))
      (delete-directory home t))))

(ert-deftest ghostel-test-shell-scripts-find-own-install ()
  "A script sets EMACS_GHOSTEL_PATH to its own install when it names none.
That covers a script sourced through a symlink.  A copy outside an
install's etc/shell leaves the variable as it was."
  (let* ((root (directory-file-name (file-truename (ghostel--resource-root))))
         (home (ghostel-test--remote-home root))
         (pushed (directory-file-name
                  (file-truename (expand-file-name ".local/share/ghostel" home))))
         (flat (expand-file-name "flat" home)))
    (unwind-protect
        (cl-flet ((sourced (program args script &optional value)
                    (let ((process-environment
                           (cons (if value
                                     (concat "EMACS_GHOSTEL_PATH=" value)
                                   "EMACS_GHOSTEL_PATH")
                                 process-environment)))
                      (with-temp-buffer
                        (apply #'call-process program nil t nil
                               (append args
                                       (list "-c" (format "source %s; echo \"[$EMACS_GHOSTEL_PATH]\""
                                                          (shell-quote-argument script)))))
                        (goto-char (point-max))
                        (and (re-search-backward "^\\[\\(.*\\)\\]$" nil t)
                             (match-string 1)))))
                  (script (dir ext)
                    (expand-file-name (concat "etc/shell/ghostel." ext) dir)))
          (make-directory flat)
          (dolist (spec '(("bash" ("--noprofile" "--norc") "bash")
                          ("zsh" ("-f") "zsh")
                          ("fish" ("--no-config") "fish")))
            (pcase-let ((`(,program ,args ,ext) spec))
              (when (executable-find program)
                (should (equal root (sourced program args (script root ext))))
                (should (equal pushed (sourced program args (script pushed ext))))
                ;; A value naming no install is replaced, a valid one kept.
                (should (equal root (sourced program args (script root ext) "/nonexistent")))
                (should (equal pushed (sourced program args (script root ext) pushed)))
                (let ((link (expand-file-name (concat "link." ext) flat)))
                  (make-symbolic-link (script root ext) link t)
                  (should (equal root (sourced program args link))))
                (let ((copy (expand-file-name (concat "ghostel." ext) flat)))
                  (copy-file (script root ext) copy t)
                  (should (equal "" (sourced program args copy))))))))
      (delete-directory home t))))

(ert-deftest ghostel-test-ssh-push-follows-symlinks ()
  "`ghostel ssh' pushes the files behind a tree of symlinks.
Package managers such as straight and elpaca build such trees."
  (skip-unless (executable-find "bash"))
  (let* ((root (ghostel--resource-root))
         (dir (make-temp-file "ghostel-test-push-" t))
         (tree (expand-file-name "tree" dir))
         (home (expand-file-name "home" dir))
         (bin (expand-file-name "bin" dir))
         (ssh (expand-file-name "ssh" bin)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "etc" tree) t)
          (make-directory home)
          (make-directory bin)
          (dolist (sub '("shell" "terminfo"))
            (make-symbolic-link (expand-file-name (concat "etc/" sub) root)
                                (expand-file-name (concat "etc/" sub) tree)))
          ;; A fake ssh that runs the remote command locally under HOME.
          (with-temp-file ssh
            (insert "#!/bin/sh\nfor a; do last=$a; done\nHOME=$FAKE_HOME exec sh -c \"$last\"\n"))
          (set-file-modes ssh #o755)
          (let* ((process-environment
                  (append (list (concat "EMACS_GHOSTEL_PATH=" tree)
                                (concat "FAKE_HOME=" home)
                                (concat "PATH=" bin path-separator (getenv "PATH")))
                          process-environment))
                 (hashes (with-temp-buffer
                           (call-process
                            "bash" nil t nil "--noprofile" "--norc" "-c"
                            (format "source %s; __ghostel_ssh_push '' host >/dev/null; __ghostel_ssh_hash; printf '' | cksum | awk '{print $1}'"
                                    (shell-quote-argument
                                     (expand-file-name "etc/shell/ghostel.bash" tree))))
                           (split-string (buffer-string) "\n" t)))
                 (bash (expand-file-name
                        ".local/share/ghostel/etc/shell/ghostel.bash" home)))
            (should (file-regular-p bash))
            (should-not (file-symlink-p bash))
            (should (file-exists-p (expand-file-name ".terminfo/x/xterm-ghostty" home)))
            ;; The hash covers the files behind the links.
            (should (= 2 (length hashes)))
            (should-not (equal (car hashes) (cadr hashes)))))
      (delete-directory dir t))))

(ert-deftest ghostel-test-remote-login-script ()
  "`etc/shell/remote/login.sh' execs the login shell with the local bootstrap env."
  (let* ((home (ghostel-test--remote-home (ghostel--resource-root)))
         (fake (expand-file-name "fakeshell" home))
         (root (expand-file-name ".local/share/ghostel" home)))
    (unwind-protect
        (cl-flet ((run (name)
                    ;; A fake login shell that reports its argv and env.
                    (let ((exe (expand-file-name name fake)))
                      (with-temp-file exe
                        (insert "#!/bin/sh\necho \"argv: $*\"\nenv\n"))
                      (set-file-modes exe #o755)
                      (cadr (ghostel-test--run-remote-script home "login.sh" exe)))))
          (make-directory fake t)
          (let ((out (run "bash")))
            (should (string-match-p "^argv: --posix -l$" out))
            (should (string-match-p (concat "^ENV=" root "/etc/shell/bootstrap/bash/inject.bash$") out))
            (should (string-match-p "^GHOSTEL_BASH_INJECT=1$" out))
            (should (string-match-p (concat "^EMACS_GHOSTEL_PATH=" root "$") out)))
          (let ((out (run "zsh")))
            (should (string-match-p "^argv: -l$" out))
            (should (string-match-p (concat "^ZDOTDIR=" root "/etc/shell/bootstrap/zsh$") out)))
          (let ((out (run "fish")))
            (should (string-match-p (concat "^XDG_DATA_DIRS=" root "/etc/shell/bootstrap:") out))
            (should (string-match-p "^GHOSTEL_SHELL_INTEGRATION_XDG_DIR=" out)))
          (let ((out (run "nu")))
            (should (string-match-p (concat "^XDG_DATA_DIRS=" root "/etc/shell/bootstrap:") out)))
          ;; Unknown shell: plain login, no injection env.
          (let ((out (run "tcsh")))
            (should (string-match-p "^argv: -l$" out))
            (should-not (string-match-p "^GHOSTEL_\\|^ENV=\\|^ZDOTDIR=" out))))
      (delete-directory home t))))

(provide 'ghostel-shell-test)
;;; ghostel-shell-test.el ends here
