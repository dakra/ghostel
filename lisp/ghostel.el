;;; ghostel.el --- Terminal emulator powered by libghostty -*- lexical-binding: t; -*-

;; Copyright (c) 2026 Daniel Kraus <daniel@kraus.my>

;; Author: Daniel Kraus <daniel@kraus.my>
;; URL: https://github.com/dakra/ghostel
;; Version: 0.70.0
;; Keywords: terminals
;; Package-Requires: ((emacs "28.1") (compat "30.1.0.1"))
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is NOT part of GNU Emacs.

;;; License:

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <http://www.gnu.org/licenses/>.

;;; Commentary:

;; Ghostel is an Emacs terminal emulator powered by libghostty-vt, the
;; terminal emulation library extracted from the Ghostty project.  A
;; native Zig dynamic module handles VT parsing, terminal state, rendering,
;; and (for local buffers) PTY I/O, while this Elisp layer manages keymaps,
;; buffers, user-facing commands, and remote process integration.
;;
;; Usage:
;;
;;   M-x ghostel               Open a new terminal
;;   M-x ghostel-project       Open a terminal in the current project root
;;   M-x ghostel-other         Switch to next terminal or create one
;;   M-x ghostel-next / ghostel-previous
;;                             Cycle through all ghostel buffers
;;   M-x ghostel-list-buffers  Pick a ghostel buffer to switch to
;;   M-x ghostel-project-next / ghostel-project-previous /
;;       ghostel-project-list-buffers
;;                             Same, scoped to the current project
;;   M-x ghostel-status-next   Switch to the next terminal needing attention
;;
;; Key bindings in the terminal buffer:
;;
;;   Most keys are sent directly to the shell.  Keys in
;;   `ghostel-keymap-exceptions' (C-c, C-x, M-x, etc.) pass through
;;   to Emacs.  Terminal control and navigation use a C-c prefix:
;;
;;   C-c C-c   Interrupt          C-c C-z   Suspend
;;   C-c C-d   EOF                C-c C-\   Quit
;;   C-c C-t   Copy mode          C-c C-y   Paste
;;   C-c M-l   Clear scrollback   C-q       Send next key literally
;;   C-c M-w   Copy scrollback    C-y / M-y Yank / yank-pop
;;   C-c C-n / C-c C-p            Next/previous hyperlink
;;   C-c M-n / C-c M-p            Next/previous prompt (OSC 133)
;;
;; Copy mode (C-c C-t) freezes the display and enables standard Emacs
;; navigation.  Set mark with C-SPC, select text, then M-w to copy.
;;
;; Shell integration:
;;
;;   Directory tracking (OSC 7), prompt navigation (OSC 133), and the
;;   `ghostel_cmd' helper are auto-injected for bash, zsh, and fish —
;;   no shell rc changes needed.  Controlled by `ghostel-shell-integration'
;;   (default t); set it to nil to source etc/shell/ghostel.{bash,zsh,fish}
;;   manually instead.
;;
;; Native module:
;;
;;   A pre-built binary is downloaded automatically on first use.
;;   To build from source instead (requires Zig 0.17.x), run
;;   zig build --prefix . from the project root, or M-x ghostel-module-compile.
;;   M-x ghostel-download-module re-fetches the pre-built binary.
;;
;; See also: evil-ghostel.el (evil-mode integration), ghostel-compile.el
;; (TTY-backed M-x compile replacement), ghostel-eshell.el (eshell
;; visual-command integration).  TRAMP paths as `default-directory'
;; spawn remote shells; see README.md for details.

;;; Code:

(require 'ansi-color)
(require 'cl-lib)
(require 'comint)
(require 'compat)
(require 'dnd)
(require 'format-spec)
(require 'shell)
(require 'text-property-search)
(require 'tramp)
(require 'url-parse)
(require 'face-remap)
(require 'ghostel-faces)
(require 'ghostel-kitty)
(require 'ghostel-line-mode)
(require 'ghostel-links)
(require 'ghostel-module-install)
(require 'ghostel-shell)
(require 'ghostel-status)


;;; Customization

(defgroup ghostel nil
  "Terminal emulator powered by libghostty."
  :group 'terminals
  :prefix "ghostel-")

(defcustom ghostel-shell
  (or (default-value 'explicit-shell-file-name)
      ;; Read past any buffer-local `process-environment' (e.g. envrc, buffer-env)
      (let ((process-environment (default-value 'process-environment)))
        (or (getenv "ESHELL") (getenv "SHELL")))
      shell-file-name)
  "Shell program to run in the terminal.

Either a string (just the executable path) or a list whose first
element is the executable path and whose remaining elements are
arguments passed to that executable.  For example:

  (setq ghostel-shell \\='(\"/bin/zsh\" \"--login\"))

For bash, list long options (e.g. `--rcfile') before single-character
ones (e.g. `-i'); bash rejects long options that follow short ones.

On macOS, ghostel additionally wraps the shell via `login(1)' by
default so the shell starts as a login shell (matching Apple's
Terminal.app and Ghostty), which sources `~/.zprofile' /
`~/.bash_profile' as users expect.  See `ghostel-macos-login-shell'."
  :type '(choice (string :tag "Executable path")
                 (repeat :tag "Executable + arguments" string)))

(defcustom ghostel-term "xterm-ghostty"
  "Value of the TERM environment variable for ghostel processes.

The default \"xterm-ghostty\" advertises ghostel's capability set via
the bundled terminfo entry: synchronized output (DEC 2026), Kitty
keyboard protocol, true color, colored underlines, focus reporting,
and more.  Apps that key off these capabilities — Claude Code, modern
TUIs, neovim, tmux — will use their fast paths.  Notably,
synchronized output eliminates choppy partial-redraw effects when
Claude Code or similar TUIs repaint over a large scrollback.

OSC 52 clipboard is supported (`ghostel-enable-osc52', off by
default) but intentionally NOT advertised in the bundled terminfo,
to avoid silent yank drops when the option is disabled.

Set to \"xterm-256color\" to fall back to a generic terminal.  When
`ghostel-term' is not \"xterm-ghostty\", the bundled terminfo and
`TERM_PROGRAM=ghostty' are not advertised and XTVERSION queries are
answered as \"libghostty\", so nothing claims to be Ghostty.  This is
also the right setting if outbound `ssh' from a ghostel buffer trips
up on remote hosts that lack the xterm-ghostty terminfo entry."
  :type '(choice (const :tag "Ghostty (recommended)" "xterm-ghostty")
                 (const :tag "Generic xterm-256color" "xterm-256color")
                 (string :tag "Other")))

(defcustom ghostel-environment nil
  "Extra environment variables for ghostel shell processes.

A list of \"KEY=VALUE\" strings, prepended to `process-environment'
before spawning the shell.  A bare \"KEY\" (no `=') unsets the variable.

For local spawns, entries here take precedence over ghostel's own
variables (TERM, INSIDE_EMACS, PWD, EMACS_GHOSTEL_PATH,
shell-integration vars), so a user who sets TERM here wins — which
will also disable ghostel's shell integration if the chosen TERM
breaks its assumptions.

Also honored via `dir-locals.el' for per-project overrides.

TRAMP caveats:
- Entries with `=' are propagated to the remote shell.
- TERM/TERMINFO/TERM_PROGRAM/TERM_PROGRAM_VERSION/COLORTERM here
  are ignored for remote spawns and overridden unconditionally by
  the per-spawn `/bin/sh -c' wrapper after `infocmp'-probing the
  remote for `xterm-ghostty' terminfo.  TRAMP's
  `tramp-local-environment-variable-p' filter strips env entries
  that match the local default top-level `process-environment',
  so pushing TERM via env was unreliable; the wrapper exports
  these from inside the remote shell instead, where the filter
  doesn't reach.  Customize `ghostel-term' (locally, or per-host
  via dir-locals or `connection-local-set-profile-variables') to
  change what gets advertised; on a customized branch the wrapper
  exports `TERM=$ghostel-term' only — no `TERM_PROGRAM*' ghostty
  advertisement.  Every other entry in this list still propagates.
- INSIDE_EMACS is rewritten by TRAMP via `tramp-inside-emacs',
  which appends `,tramp:VER' to whatever value is in scope.  For
  ghostel that means the remote shell sees `ghostel,tramp:VER'
  rather than the bare `ghostel' set locally — the leading
  `ghostel' segment is preserved.
- Bare \"KEY\" unset works for TRAMP-sh methods (`ssh', `sudo', ...)
  which emit `unset KEY' in the remote wrapper, but is dropped by
  the generic handler used by `adb' and `sshfs'.

Example: \\='(\"LANG=en_US.UTF-8\" \"CC=clang\")"
  :type '(repeat string))

(defcustom ghostel-use-native-pty t
  "Whether local ghostel buffers use the native PTY implementation.
When non-nil, local terminal processes are spawned and read by the
native module.  Remote TRAMP buffers always use Emacs process
machinery so TRAMP file handlers can run the remote shell."
  :type 'boolean)

(defun ghostel--safe-environment-p (value)
  "Return non-nil if VALUE is a valid `ghostel-environment' list.
Used to gate dir-locals application — only a list of strings is
accepted without prompting."
  (and (listp value)
       (seq-every-p #'stringp value)))

(put 'ghostel-environment 'safe-local-variable #'ghostel--safe-environment-p)

(defcustom ghostel-ssh-install-terminfo 'auto
  "Install xterm-ghostty terminfo on remote hosts as needed.
Affects both `M-x ghostel' from a TRAMP `default-directory' (push
over the existing TRAMP connection) and outbound `ssh' from a
local ghostel buffer, which the shell integration then shadows with
`ghostel_ssh' (pushes scripts and terminfo on first contact, cached
in `~/.cache/ghostel/ssh-terminfo-cache').  `ghostel_ssh' itself is
always available regardless of this setting.

Values: `auto' (default; enabled when
`ghostel-tramp-shell-integration' is non-nil), t, nil.  Always
disabled when `ghostel-term' is not \"xterm-ghostty\".  See the
README for the full design and per-call escape hatch."
  :type '(choice
          (const :tag "Auto (follow `ghostel-tramp-shell-integration')" auto)
          (const :tag "Always" t)
          (const :tag "Never" nil)))

(defcustom ghostel-max-scrollback (* 5 1024 1024)  ; 5MB
  "Maximum scrollback size in bytes.
5 MB holds roughly 7000 rows on a typical 80-column terminal.

The full scrollback is materialized into the Emacs buffer so that
`isearch', `consult-line', and other buffer-based commands work
across history.  Each materialized row also lives in the Emacs
buffer with text properties for color/style/links, so the
practical Emacs heap cost is roughly equal to the libghostty
allocation, and large values noticeably slow down sustained
high-throughput output (e.g. `cat huge.log')."
  :type 'integer)

(defcustom ghostel-cell-pixel-scale 'auto
  "Integer pixel multiplier for cell reporting and image rendering.

Used when answering XTWINOPS queries (CSI 14/16 t) and when telling
libghostty's kitty graphics protocol the cell dimensions.  Image
tools — timg, yazi, tmux passthrough — query the terminal for cell
pixel size to compute placement dimensions; if the value reported is
smaller than what the standalone Ghostty terminal would report, they
either fall back to half-block rendering (timg) or fill more cells
than expected with upscaled, blocky output (yazi).

`auto' uses `frame-scale-factor', rounded up to a positive integer.
Emacs reports this scale on NS and PGTK frames; other display backends
return 1.  For example, a detected factor of 1.5 selects multiplier 2
for both reported cell sizes and image pixels.

An explicit positive integer overrides automatic detection for both
reporting and rendering.  Use 2 to force HiDPI images when Emacs
reports a scale of 1, or 1 to disable HiDPI scaling.  Fractional
overrides are rejected.  Images still occupy the same terminal cells."
  :type '(choice (const :tag "Use frame backing scale" auto)
                 (integer :tag "Explicit multiplier")))

(defcustom ghostel-glyph-scale-floor 0.0
  "Minimum scale for glyphs whose font metrics don't fit the cell.
0.0 (default) preserves strict grid alignment.  1.0 disables
shrinking entirely so CJK and other fallback glyphs render at
natural size, potentially making rows slightly taller and cells slightly wider."
  :type '(float 0.0 1.0)
  :local t)

(defcustom ghostel-line-spacing 0
  "Additional vertical space below each terminal row.
An integer is extra pixels; a float is a fraction of the default line height.
Applied buffer-locally as `line-spacing'.  The cons form of `line-spacing' is
not supported.  Non-zero values leave gaps in everything that tiles vertically:
box-drawing borders, block characters and kitty graphics image rows."
  :type '(choice (integer :tag "Extra pixels below each line")
                 (float :tag "Fraction of default line height"))
  :initialize #'custom-initialize-default
  :set (lambda (sym val)
         (set-default sym val)
         (dolist (buf (ghostel-buffer-list))
           (with-current-buffer buf
             (ghostel--apply-line-spacing)
             (dolist (window (get-buffer-window-list buf nil t))
               (ghostel--adjust-size window t))))))

(defcustom ghostel-timer-delay 0.033
  "Delay in seconds before redrawing after output (roughly 30fps).
When `ghostel-adaptive-fps' is non-nil, this serves as the base
delay between frames during sustained output."
  :type 'number)

(defcustom ghostel-inhibit-redraw-functions nil
  "Abnormal hook run before a ghostel buffer redraw.
Each function is called with the buffer as its sole argument, with
that buffer current.  If any function returns non-nil, the redraw
is deferred and rescheduled.  Errors are demoted and treated as nil.
Add-on features can use this to keep core ghostel from rewriting the
buffer during transient states such as Emacs Lisp input-method
composition."
  :type 'hook)

(defcustom ghostel-inhibit-input-forwarding-functions nil
  "Abnormal hook to veto forwarding a foreign buffer edit to the PTY.
Each function is called with no arguments, the ghostel buffer
current.  A non-nil return leaves the edit alone.  Add-on features
use this to protect their own buffer insertions, e.g. `ghostel-ime'
during an Emacs Lisp input-method composition."
  :type 'hook)

(defcustom ghostel-inhibit-anchor-functions nil
  "Abnormal hook to veto per-window anchoring after a redraw.
Each function is called with (WINDOW FORCE), WINDOW's buffer current.
A non-nil return skips anchoring WINDOW for this redraw - neither the
viewport nor point moves - letting point roam off the live cursor while
the buffer stays in a follow-capable input mode (e.g. evil normal-state
motion over an animated terminal).  A return of `keep-point' anchors
the viewport and leaves only point alone.  Honor FORCE (deliberate
paste/yank and mode-switch anchors) by returning nil when it is set."
  :type 'hook)

(defcustom ghostel-readonly-enter-hook nil
  "Hook run after entering copy or Emacs mode."
  :type 'hook)

(defcustom ghostel-readonly-change-hook nil
  "Hook run after `buffer-read-only' changes in a ghostel buffer.
Fires when a terminal starts or ends, and on input-mode switches."
  :type 'hook)

(defcustom ghostel-adaptive-fps t
  "Use adaptive frame rate for terminal redraw.
When non-nil, use a shorter initial delay for responsive interactive
feedback and stop the timer entirely when idle.  When nil, use the
fixed `ghostel-timer-delay' unconditionally."
  :type 'boolean)

(defcustom ghostel-immediate-redraw-interval 0.05
  "Maximum seconds since last keystroke for immediate redraw.
Output arriving within this interval of a `ghostel--send-string'
call is considered interactive echo and redrawn immediately."
  :type 'number)

(defcustom ghostel-buffer-name "*ghostel*"
  "Default buffer name for ghostel terminals."
  :type 'string)

;; Declared before the referent `ghostel-buffer-name-function' per the
;; byte-compiler: the alias should precede the variable it points at.
(define-obsolete-variable-alias 'ghostel-set-title-function
  'ghostel-buffer-name-function "0.32.0")

(defcustom ghostel-buffer-name-function nil
  "Function returning the ghostel buffer name, or nil to leave it unchanged.
Called in the ghostel buffer with one argument, the terminal TITLE (the
OSC 2 string; nil when the terminal has no title), on a title change, a
`cd' \(OSC 7) and by `ghostel-update-buffer-name'.  A title clear (empty
OSC 0/2) reverts a title-derived name to the buffer's original name.
Read `default-directory' for the current directory.
Renames the buffer to the returned string, declining after a manual rename.
The mode line shows the title independently of this variable;
see `ghostel-buffer-identification-format'."
  :type '(choice (const :tag "Disabled" nil)
                 (function-item :tag "By title — *ghostel: TITLE*"
                                ghostel-buffer-name-by-title)
                 (function-item :tag "By directory — *ghostel: DIR*"
                                ghostel-buffer-name-by-directory)
                 (function :tag "Custom function")))

(defcustom ghostel-buffer-identification-format "%b (%.30t)"
  "Format for `mode-line-buffer-identification' in ghostel buffers.
A `format-spec' string with these specs:
  %b  buffer name (stays live across renames)
  %t  terminal title (OSC 0/2)
  %d  abbreviated `default-directory'
`format-spec' width and truncation modifiers apply to %t and %d (the
default caps the title at 30 columns) but are ignored on %b.
When the format references %t and the terminal has no title,
only the buffer name is shown.
Set to nil to leave `mode-line-buffer-identification' alone."
  :type '(choice (const :tag "Leave the mode line alone" nil)
                 (string :tag "Format string")))

(defcustom ghostel-annotation-title-width 30
  "Column cap for the title in the buffer pickers' completion annotations.
nil annotates with the full title."
  :type '(choice (natnum :tag "Columns") (const :tag "Full title" nil)))

(defcustom ghostel-kill-buffer-on-exit t
  "Kill the buffer when the terminal process exits."
  :type 'boolean)

(defcustom ghostel-query-before-killing 'auto
  "Confirm before killing a live ghostel buffer or on `save-buffers-kill-emacs'.

t      Always query while the terminal process is alive.
nil    Never query.
auto   Query while `ghostel-command-running-p' reports something other than
       the shell in the foreground (a command, nested shell, or ssh client).
       A program run directly (`ghostel-exec', `ghostel-compile')
       is the baseline itself, so only its own children count;
       remote (TRAMP) commands and Windows need OSC 133 shell integration."
  :type '(choice (const :tag "Always" t)
                 (const :tag "Never" nil)
                 (const :tag "While a command is running" auto)))

(defcustom ghostel-exit-functions nil
  "Hook run when the terminal process exits.
Each function is called with two arguments: buffer and the exit event string.
On the native PTY a child killed by signal S exits with code 128+S."
  :type 'hook)

(defcustom ghostel-foreground-change-functions nil
  "Hook run when the PTY's foreground process group changes.
Each function is called with three arguments: the buffer, the new
foreground process-group id, and that process's name (the `comm' field of
`process-attributes', nil if it vanished first).  The name is OS-truncated, and
interpreter-run scripts report the interpreter \(e.g. \"node\"), not the script.

Sampled after each redraw while this hook is non-nil, so a launch can
fire twice: once for the forked command still under the shell's name,
again once `exec' has replaced it.  A program that produces no output
may only ever appear under the shell's name, and remote (TRAMP)
sessions only ever show the local client.

Errors are demoted to messages via `with-demoted-errors'."
  :type 'hook)

(defcustom ghostel-pre-spawn-hook nil
  "Hook run just before spawning a new terminal process.
Each function is called with no arguments in the buffer that will
host the new process.  `process-environment' is dynamically bound
to the env that will be passed to the child, so hook functions can
inject or override entries with `setenv' and the spawned process
inherits them.

Use this hook for one-time pre-spawn setup; see `ghostel-environment'
for static env entries that don't depend on runtime state."
  :type 'hook)

(defcustom ghostel-eval-cmds '(("find-file" find-file)
                               ("find-file-other-window" find-file-other-window)
                               ("dired" dired)
                               ("dired-other-window" dired-other-window)
                               ("message" message))
  "Whitelisted Emacs functions callable from the terminal via OSC 52;e.
Each entry is (NAME FUNCTION) where NAME is the string sent from
the shell and FUNCTION is the Elisp function to invoke.
All arguments are passed as strings."
  :type '(repeat (list (string :tag "Name") (function :tag "Function"))))

(defcustom ghostel-enable-osc52 nil
  "Allow terminal applications to set the clipboard via OSC 52.
When non-nil, programs running in the terminal can copy text to the
Emacs kill ring and system clipboard using OSC 52 escape sequences.
This is useful for remote SSH sessions where the application cannot
access the local clipboard directly.

Disabled by default for security: a malicious escape sequence in
command output could silently overwrite your clipboard."
  :type 'boolean)

(defcustom ghostel-password-prompt-regex comint-password-prompt-regexp
  "Regex matched against the cursor row to detect a password prompt.
Used instead of the libghostty heuristic (canonical mode + echo off via
`ghostel--pty-password-input-p') when `ghostel--remote-shell-p' indicates a
remote shell, whose echo state isn't reflected on the local pty."
  :type 'regexp)

(defcustom ghostel-password-prompt-functions
  '(ghostel--default-password-source)
  "Sources tried in order to obtain a password when one is needed.
Each function is called with one argument — ROW, the trimmed text
of the cursor's row at the moment the prompt was detected, or
nil when the row text isn't available.  Called inside the ghostel
buffer when `ghostel--password-mode-p' transitions from nil to t.
Should return a string (the password) or nil to defer to the next
function.  The first non-nil return wins; ghostel sends that
string + carriage return to the subprocess and clears the wire
copy.  Beware: returning an empty string \"\" is treated as a
hit (sudo will see it as a wrong password and re-prompt) — guard
your sources to return nil on miss; never default a miss to \"\".

The default `ghostel--default-password-source' reads with
`read-passwd' and so always returns (unless the user
`keyboard-quit's, which propagates).

To plug in `auth-source' (or keepass, pass, etc) prepend a function that
returns the looked-up secret on hit, nil on miss; the default acts as
the fallback.  `default-directory' carries the TRAMP remote host when
ghostel was spawned through TRAMP, so the same handler works for `sudo'
on the local box and on a remote one:

  (defun my-ghostel-auth-source (row)
    (when (and row (string-match-p \"^[[]sudo[]:]\" row))
      (auth-source-pick-first-password
       :host (or (file-remote-p default-directory \\='host)
                 (system-name))
       :port \"sudo\")))

  (add-hook \\='ghostel-password-prompt-functions #\\='my-ghostel-auth-source)"
  :type 'hook)

(defcustom ghostel-detect-password-prompts t
  "Whether ghostel watches for password prompts and pops `read-passwd'.
When non-nil (the default), the libghostty heuristic and cursor-row
regex run after each redraw and `read-passwd' is invoked on a rising
edge.  See `ghostel--detect-password-prompt'."
  :type 'boolean)

(defcustom ghostel-password-prompt-debounce 0.2
  "Seconds to wait after a rising edge before opening `read-passwd'.
When the canonical+!echo heuristic first fires, ghostel waits this
long and re-checks before invoking `ghostel-password-prompt-functions'.
Sub-debounce flips (e.g. shell quirks that flap echo briefly) never
reach the user - matching ghostty's natural 200 ms termios polling
cadence.  Set to 0 to open the prompt immediately."
  :type 'number)

(defcustom ghostel-tramp-default-method nil
  "TRAMP method for constructing remote paths from OSC 7 directory reports.
When directory tracking (OSC 7) reports a hostname that does not match
the local machine and `default-directory' has no existing remote prefix,
this method is used to build the TRAMP path (e.g. \"/ssh:host:/path\").
When nil, use the method TRAMP picks for the host, from
`tramp-default-method-alist' or else `tramp-default-method'."
  :type '(choice (const :tag "Use TRAMP's default for the host" nil)
                 string))

(defcustom ghostel-keymap-exceptions
  '("C-c" "C-x" "C-u" "C-h" "M-x" "M-:" "C-\\")
  "Key sequences that should not be sent to the terminal.
These keys pass through to Emacs instead."
  :type '(repeat string)
  :initialize #'custom-initialize-default
  :set (lambda (sym newval)
         (set-default sym newval)
         (ghostel--rebuild-semi-char-keymap)))

(defcustom ghostel-tty-escape-delay 0.01
  "Seconds to wait before treating a bare TTY ESC byte as the escape key.
When nil, the translation is disabled and a lone ESC stays a meta prefix;
useful on high-latency connections where a split escape sequence
could otherwise misdecode."
  :type '(choice (const :tag "Disabled" nil) number))

(defcustom ghostel-ignore-cursor-change nil
  "When non-nil, ignore terminal requests to change cursor shape or visibility.
Useful when editor-owned cursor behavior should take precedence over
terminal-driven cursor changes.  Copy mode restores `cursor-type' to its
default value."
  :type 'boolean)

;; Forward declaration for the `ghostel-readonly-fast-exit' :set function.
(defvar ghostel--input-mode)

(defvar-local ghostel--readonly-fast-exit nil
  "Per-visit value of `ghostel-readonly-fast-exit' in copy or Emacs mode.")

(defcustom ghostel-readonly-fast-exit t
  "When non-nil, copy and Emacs modes exit on `q', `C-g', or any self-insert key.
The triggering character is forwarded to the terminal.

When nil, exit only via an explicit input-mode switch
\(`ghostel-semi-char-mode', `ghostel-char-mode', etc.).  Standard
self-inserting keys still hit the read-only barrier and produce
the usual \"Buffer is read-only\" signal.

A prefix argument to `ghostel-copy-mode' or `ghostel-emacs-mode'
overrides this per visit."
  :type 'boolean
  :initialize #'custom-initialize-default
  :set (lambda (sym newval)
         (set-default sym newval)
         (dolist (buf (ghostel-buffer-list))
           (with-current-buffer buf
             (when (memq ghostel--input-mode '(copy emacs))
               (setq ghostel--readonly-fast-exit newval)
               (use-local-map (ghostel--readonly-keymap)))))))

(defcustom ghostel-readonly-fake-cursor t
  "When non-nil, draw a hint cursor at the live terminal position.
Active in copy and Emacs modes whenever point is somewhere other than
the live terminal cursor - the hint shows where new output will land.

The hint's shape follows `cursor-in-non-selected-windows':
hollow and box render as their respective faces; nil hides the
hint; t derives the shape from the saved `cursor-type' (box
variants render as hollow); bar and hbar fall back to hollow.
Customize the faces `ghostel-fake-cursor' and
`ghostel-fake-cursor-box' to tune the appearance."
  :type 'boolean)

(defcustom ghostel-window-padding-balance 'top
  "Where a GUI window's fractional-row leftover pixels go.
`top' keeps them below the last row, `center' (or t) splits them top
and bottom (like ghostty's `window-padding-balance'),
`bottom' moves them all above the first row."
  :type '(choice (const :tag "Top (default)" top)
                 (const :tag "Center" center)
                 (const :tag "Bottom" bottom)))

(defcustom ghostel-initial-input-mode 'semi-char
  "Input mode a freshly started `ghostel' terminal begins in.
One of `semi-char' (default), `char', or `line'.  `line' engages once
the shell prints its prompt: a detected prompt, or the cursor past
column 0 on the main screen.  Has no effect on `ghostel-exec'."
  :type '(choice (const :tag "Semi-char (default)" semi-char)
                 (const :tag "Char mode" char)
                 (const :tag "Line mode" line)))

(defcustom ghostel-readonly-default-mode 'copy
  "Which read-only mode gestures and commands enter by default.

- `copy' (default): `ghostel-copy-mode'.
  Pauses redraws - the buffer is stable while you look around.
- `emacs': `ghostel-emacs-mode'.  Terminal output keeps streaming.

Followed by `ghostel-readonly-enter', hyperlink navigation and every trigger
option left at its `default' setting: `ghostel-mouse-drag-input-mode',
`ghostel-mark-activation-input-mode', `ghostel-point-leave-input-mode',
`ghostel-prompt-navigation-input-mode'.
Set one of those to override this choice for that trigger only."
  :type '(choice (const :tag "Copy mode (frozen)" copy)
                 (const :tag "Emacs mode (live)"  emacs)))

(defcustom ghostel-mouse-drag-input-mode 'default
  "Input mode to switch to after a left-button mouse click or selection.

- `default': enter `ghostel-readonly-default-mode' (initially copy).
- `copy': enter `ghostel-copy-mode'.  Pauses redraws -
  the selection is stable and the buffer is read-only.
- `emacs': enter `ghostel-emacs-mode'.  Terminal output keeps
  streaming; the buffer is read-only.  Pick this when you do not
  want the terminal to pause for a selection.
- nil: stay in semi-char.  `M-w' is not bound here.

With `emacs' and nil, output repainting the selected rows deactivates it.

Has no effect when terminal mouse input consumes the event, or
when the buffer is not in semi-char-mode when the gesture
completes.  Copy, Emacs, and line modes keep normal Emacs mouse
behavior even if terminal mouse tracking is active.
A click that focuses the window or its frame never switches mode."
  :type '(choice (const :tag "Follow ghostel-readonly-default-mode" default)
                 (const :tag "Copy mode"     copy)
                 (const :tag "Emacs mode"    emacs)
                 (const :tag "Do not switch" nil)))

(defcustom ghostel-mark-activation-input-mode 'default
  "Input mode to switch to when the mark becomes active in semi-char mode.
Triggered by any command that activates the region, e.g. `set-mark-command',
expand-region variants, `mark-whole-buffer', `exchange-point-and-mark'.
`default' follows `ghostel-readonly-default-mode'; nil disables the switch.

Mouse selection is governed separately by `ghostel-mouse-drag-input-mode'."
  :type '(choice (const :tag "Follow ghostel-readonly-default-mode" default)
                 (const :tag "Copy mode"     copy)
                 (const :tag "Emacs mode"    emacs)
                 (const :tag "Do not switch" nil)))

(defcustom ghostel-point-leave-input-mode 'default
  "Input mode to switch to when point leaves the live input point in semi-char.
Triggered by any command that moves point off the terminal cursor without a
mouse click or region activation.  Something like `isearch', `consult-line',
`avy', `goto-line', wheel scrolling, etc.
`default' follows `ghostel-readonly-default-mode'; nil disables the switch.

See also `ghostel-mouse-drag-input-mode', `ghostel-mark-activation-input-mode'."
  :type '(choice (const :tag "Follow ghostel-readonly-default-mode" default)
                 (const :tag "Copy mode"     copy)
                 (const :tag "Emacs mode"    emacs)
                 (const :tag "Do not switch" nil)))

(defcustom ghostel-prompt-navigation-input-mode 'default
  "Input mode prompt navigation switches to before jumping.
Applies to `ghostel-next-prompt', `ghostel-previous-prompt', and imenu
jumps to a prompt.  `default' follows `ghostel-readonly-default-mode';
`copy' freezes the terminal while you browse, `emacs' keeps output streaming."
  :type '(choice (const :tag "Follow ghostel-readonly-default-mode" default)
                 (const :tag "Copy mode"     copy)
                 (const :tag "Emacs mode"    emacs)
                 (const :tag "Do not switch" nil)))

(defcustom ghostel-word-boundary-string " \t\"'`|:;,()[]{}<>$│"
  "Characters that terminate words in ghostel buffers.

Mirrors Ghostty's `selection-word-chars' default.  Characters not listed
here are word constituents, so double-click selects whole hostnames
\(`api.example.com') and paths (`~/src/foo/bar.txt').

The value is realized into `ghostel-mode-syntax-table', which drives mouse
word selection and word-based motion/search.
Use `setopt' or `customize-set-variable' so the table is rebuilt."
  :type 'string
  :initialize #'custom-initialize-default
  :set (lambda (sym newval)
         (set-default sym newval)
         (when (boundp 'ghostel-mode-syntax-table)
           (ghostel--rebuild-mode-syntax-table))))

(defvar ghostel-mode-syntax-table (make-syntax-table)
  "Syntax table for `ghostel-mode'.")

(defun ghostel--realize-word-boundaries (table boundary-string)
  "Realize BOUNDARY-STRING into syntax TABLE, mutating it in place.

Printable ASCII starts as word syntax and non-ASCII as inherited from
TABLE's parent; configured boundaries become plain punctuation.
Keeping boundaries as `.' (not paren/string syntax) prevents double-click
selection from invoking `forward-sexp'.  Whitespace keeps whitespace syntax."
  (set-char-table-range table (cons 128 (max-char)) nil)
  (modify-syntax-entry '(?! . ?~) "w" table)
  (dolist (ch (string-to-list boundary-string))
    (unless (memq ch '(?\s ?\t ?\n ?\r ?\f ?\v))
      (modify-syntax-entry ch "." table))))

(defun ghostel--rebuild-mode-syntax-table ()
  "Realize `ghostel-word-boundary-string' into `ghostel-mode-syntax-table'.

Mutates the table in place, so live ghostel buffers keep their
buffer-local syntax-table reference and see customization changes."
  (ghostel--realize-word-boundaries ghostel-mode-syntax-table
                                    ghostel-word-boundary-string))

(ghostel--rebuild-mode-syntax-table)

(defcustom ghostel-scroll-on-input t
  "Automatically scroll to the bottom when typing in the terminal.
When non-nil, any character typed while the viewport is scrolled
into the scrollback will first jump to the bottom of the terminal
before sending the input."
  :type 'boolean)

(defcustom ghostel-prompt-regexp
  "^[^#$%>λ❯→➜\n]\\{0,60\\}[#$%>λ❯→➜]+[ \u00a0]*"
  "Regexp matching a prompt prefix at the beginning of a line.
Consulted as a fallback by `ghostel-input-start-point' and
`ghostel-beginning-of-input-or-line' when the row has no
`ghostel-prompt' text property (i.e. no OSC 133 shell integration).

The default recognizes:
- Standard shell prompts: `$ ', `# ', `% ', `> '
- Python and similar REPLs: `>>> '
- Themed prompts: `λ ', `❯ ' (Starship/Pure/Powerlevel10k),
  `➜ ' (oh-my-zsh robbyrussell), `→ '
- Prompts padded with a no-break space (U+00A0) instead of a
  plain space, e.g. Claude Code's `> '

The negated character class `[^#$%>λ❯→➜\\n]\\{0,60\\}' forces the match to
stop at the *first* prompt character on the line, so command lines echoed into
scrollback (e.g. `$ echo $foo') are detected by their leading prompt prefix
rather than a `$' deeper in the line.  The `\\{0,60\\}' bound caps that prefix
at 60 columns: a prompt character only counts near the start of a line, so
a stray `%'/`#' deep in command output (e.g. the `%' in a `100%' progress line)
is treated as output, not a prompt.

Trade-off: any line that *starts* with one of these characters is
treated as a prompt line.  Diff output (`> excluded'), markdown
headings (`# Heading'), and lines like `5 > 3' will yield false
positives for column-aware motions.  OSC 133 integration is the
robust fix - see the README's shell-integration section.

Customize this variable to add or replace prompt characters for
prompts the default doesn't catch (e.g., `▶ ', `» ', `🦀 ').  Set
to nil to disable the regex fallback entirely (OSC 133 only)."
  :type '(choice (const :tag "Disable" nil)
                 (regexp :tag "Regexp")))


;; Declare native module functions for the byte compiler

(declare-function ghostel--encode-key "ghostel-module")
(declare-function ghostel--encode-paste "ghostel-module" (term data))
(declare-function ghostel--focus-event "ghostel-module")
(declare-function ghostel--mode-enabled "ghostel-module")
(declare-function ghostel--alt-screen-p "ghostel-module")
(declare-function ghostel--copy-all-text "ghostel-module")
(declare-function ghostel--module-version "ghostel-module")
(declare-function ghostel--mouse-event "ghostel-module")
(declare-function ghostel--mouse-tracking-p "ghostel-module")
(declare-function ghostel--new "ghostel-module")
(declare-function ghostel--redraw "ghostel-module"
                  (term &optional full force-sync))
(declare-function ghostel--restore-snapshot "ghostel-module" (term data))
(declare-function ghostel--stream-open "ghostel-module"
                  (term pipe address port resource host protocol hello
                        timeout keepalive snapshot resume tls))
(declare-function ghostel--stream-close "ghostel-module" (term))
(declare-function ghostel--stream-take "ghostel-module" (term))
(declare-function ghostel--stream-data "ghostel-module" (term))
(declare-function ghostel--stream-accept "ghostel-module" (term marker))
(declare-function ghostel--stream-continue "ghostel-module" (term))
(declare-function ghostel--stream-restore "ghostel-module" (term))
(declare-function ghostel--stream-received "ghostel-module" (term))
(declare-function ghostel--stream-probe "ghostel-module" (term))
(declare-function ghostel--set-bold-config "ghostel-module")
(declare-function ghostel--set-default-colors "ghostel-module")
(declare-function ghostel--set-palette "ghostel-module")
(declare-function ghostel--set-size "ghostel-module"
                  (term rows cols &optional cell-w cell-h pixel-scale))
(declare-function ghostel--write-vt "ghostel-module")
(declare-function ghostel--write-pty "ghostel-module")
(declare-function ghostel--pty-password-input-p "ghostel-module" (term))
(declare-function ghostel--tty-password-input-p "ghostel-module" (path))
(declare-function ghostel--pty-foreground-pgid "ghostel-module" (term))
(declare-function ghostel--spawn-native-process "ghostel-module" (term command pipe))
(declare-function ghostel--kill-native-process "ghostel-module" (term))
(declare-function ghostel--terminate-native-child "ghostel-module" (child))
(declare-function ghostel--native-child-pid "ghostel-module" (child))


;; Emacs 29+; registration is `fboundp'-gated in `ghostel-mode'.
(declare-function yank-media-handler "yank-media" (types handler))
(defvar yank-media-preferred-types)     ; Emacs 31+

;; Explicit autoloads: plain `load-path' installs have no autoloads file.
(autoload 'ghostel-bookmark-make-record "ghostel-bookmark")
(autoload 'ghostel-bookmark-handler "ghostel-bookmark")
(autoload 'ghostel--bookmark-handler "ghostel-bookmark")
(autoload 'ghostel-desktop-save-buffer "ghostel-desktop")
(autoload 'ghostel-desktop-restore-buffer "ghostel-desktop")

;; Restore desktop-saved terminals; loads ghostel-desktop.el lazily on use.
(add-to-list 'desktop-buffer-mode-handlers
             '(ghostel-mode . ghostel-desktop-restore-buffer))


;;; Native module loading

;; Download, compilation, version-checking, and the module-directory /
;; auto-install customs live in `ghostel-module-install' (required above).
;; Load the native module now so the rest of this file (declare-function,
;; feature consumers) sees it.  Failure is non-fatal at load time.
(ghostel--load-module)


;;; Internal variables

(defvar-local ghostel--term nil
  "Handle to the native terminal instance.")

(defvar-local ghostel--term-rows nil
  "Committed row count of the native terminal.
Used for viewport/scrollback arithmetic.  Updated by the native
renderer when the terminal is created or a resize is committed.")

(defvar-local ghostel--term-cols nil
  "Committed column count of the native terminal.
Updated by the native renderer when the terminal is created or a
resize is committed.")

(defvar-local ghostel--given-size nil
  "The (COLS . ROWS) last given to the native terminal.
`ghostel--term-rows' and `ghostel--term-cols' follow when a redraw
commits it.")

(defvar-local ghostel--repair-pending nil
  "Non-nil after a foreign edit removed rendered text.
The next redraw is full and realigns point to the terminal cursor.")

(defcustom ghostel-bold-color nil
  "Configure how bold text is colored.

If nil (default), bold text is left the color it would have without
the bold attribute, and a foreground on `ghostel-bold' still applies.

If `bright', bold text uses the bright version of the current
foreground color (ANSI colors 0-7 map to 8-15).

If a string (hex color like \"#RRGGBB\"), bold text with the default
foreground color uses this specific color.  Bold text with a palette
color (0-7) will use the bright version (8-15).

Matches Ghostty 1.2.0's `bold-color' configuration."
  :type '(choice (const :tag "None" nil)
                 (const :tag "Bright" bright)
                 (string :tag "Fixed color (#RRGGBB)"
                         :match (lambda (_widget val)
                                  (and (stringp val)
                                       (string-match-p
                                        "\\`#[0-9A-Fa-f]\\{6\\}\\'" val)))))
  :group 'ghostel
  :initialize #'custom-initialize-default
  :set (lambda (sym val)
         (set-default sym val)
         (dolist (buf (ghostel-buffer-list))
           (with-current-buffer buf
             (when ghostel--term
               (ghostel--apply-bold-config ghostel--term)
               (setq ghostel--repair-pending t)
               (ghostel--redraw-now buf t)
               (ghostel--apply-cursor-style))))))

(defvar-local ghostel--cursor-pos nil
  "The terminal cursor as (COL . ROW) in viewport-relative coordinates.")

(defvar-local ghostel--cursor-blinking nil
  "Non-nil when the terminal requests a blinking cursor.
Published by the renderer alongside `ghostel--cursor-style' and read by
`ghostel--apply-cursor-style'.")

(defvar-local ghostel--cursor-blink-timer nil
  "Repeating timer blinking the terminal cursor, or nil when steady.")

(defvar-local ghostel--cursor-blink-window nil
  "Window whose cursor the blink timer last toggled.
Tracked so the cursor can be restored there even after this buffer
stops being displayed in it; `internal-show-cursor' sets a
per-window flag, so a window left in the blink's \"off\" phase would
otherwise hide its cursor for whatever buffer it shows next.")

(defvar-local ghostel--cursor-char-pos nil
  "The position of the terminal cursor in the buffer.")

(defvar-local ghostel--cursor-style nil
  "The terminal cursor visual style from the most recent render.
Values match libghostty's cursor style enum: 0=bar, 1=block,
2=underline, 3=hollow-block, or nil for hidden.")

(defvar-local ghostel--repainted-region nil
  "Buffer range the last redraw rewrote, as a (MIN . MAX) cons, or nil.
Published by the renderer, which inserts every character of terminal
output.  Every redraw that renders sets it: nil when it painted
nothing, so the value never outlives the redraw that produced it.")

(defvar-local ghostel--input-mode 'semi-char
  "Current input mode.
One of `semi-char', `char', `copy', `emacs', or `line'.  See
`ghostel-semi-char-mode', `ghostel-char-mode', `ghostel-copy-mode',
`ghostel-emacs-mode', and `ghostel-line-mode'.")

(defvar-local ghostel--process nil
  "Lifecycle process object for the terminal.
This is the shell process when Emacs owns the PTY, or the event pipe
process that stands in for the native child when Ghostel owns the PTY.")

(defvar-local ghostel--pid nil
  "Operating-system process id for the terminal child process.
For remote Emacs-owned processes this is whatever `process-id' returns;
local code should not assume it is signalable unless the process is local.")

(defvar-local ghostel--last-foreground nil
  "Foreground (PGID . COMM) pair at the last redraw sample.")

(defvar-local ghostel--shell-comm nil
  "The shell's comm, as last sampled by `ghostel--notify-foreground-change'.")

(defvar-local ghostel--shell-forked nil
  "Non-nil when the spawn wrapper forked the shell instead of execing it.")

(defvar-local ghostel--shell-pgid-cache nil
  "Adopted shell process-group id; see `ghostel--shell-pgid'.")

(defvar-local ghostel--redraw-timer nil
  "Timer for delayed redraw.")

(defvar-local ghostel--pending-redraw nil
  "Non-nil when redraw is needed when buffer is displayed again.")

(defvar-local ghostel--force-next-redraw nil
  "When non-nil, redraw regardless of synchronized output mode.")

(defvar-local ghostel--last-send-time nil
  "Time of the last `ghostel--send-string' call, for immediate-redraw detection.")

(defvar-local ghostel--last-directory nil
  "Last known working directory from OSC 7, used for dedup.")

(defvar-local ghostel-title nil
  "Current terminal title, or nil.
The root program status record's title when it has one, else the
title reported by OSC 0/2.")

(defvar-local ghostel--osc-title nil
  "Title reported by OSC 0/2, or nil.")

(defvar-local ghostel--managed-buffer-name nil
  "Last buffer name managed by Ghostel title tracking.
Nil means title tracking has not claimed the buffer yet.  Clearing this
variable re-enables automatic renaming for the next title update.")

(defvar-local ghostel--initial-name nil
  "Buffer name at creation time; the revert target when a title clears.")

(defvar-local ghostel-identity nil
  "Structured identity of this ghostel buffer, as an alist.
`kind' (mandatory) says what created the buffer: `term', `compile',
`exec', `eshell', or a third-party symbol.  Scope keys like
`project-root' or the plain-terminal `name' attach it to a context
and may be combined; `command' records an exec'd (PROGRAM . ARGS);
`instance' (an integer) marks a reusable slot.
Slot reuse compares whole identities, so cosmetic keys must stay off slots;
scoped listings match subsets with `ghostel-identity-match-p'.")
(put 'ghostel-identity 'permanent-local t)

(defvar-local ghostel--scroll-intercept-active nil
  "Non-nil when ghostel's scroll-event intercept is active.
Used as the activation key in `emulation-mode-map-alists'.")

(defvar-local ghostel--top-pad-overlay nil
  "Empty overlay at `point-min' whose `before-string' pads above the first row.
See `ghostel-window-padding-balance'.")

(defvar-local ghostel--top-pad 0
  "Pixels `ghostel--top-pad-overlay' currently adds above the first row.")


;;; Internal helpers

(defun ghostel--ensure-ghostel-buffer ()
  "Signal a `user-error' unless the current buffer is a ghostel buffer."
  (unless (derived-mode-p 'ghostel-mode)
    (user-error "Must be called from a ghostel buffer")))

(defun ghostel--run-hook-safely (hook &rest args)
  "Run HOOK with ARGS, isolating errors per handler.
Each handler is wrapped in `with-demoted-errors' so a raising
handler logs and the remaining hooks still run.  As with the rest
of Emacs, `with-demoted-errors' re-signals when `debug-on-error'
is non-nil so the debugger fires for hook authors who want it."
  (run-hook-wrapped
   hook
   (lambda (fn)
     (with-demoted-errors "ghostel: error in hook: %S"
       (apply fn args))
     nil)))


;;; Scroll intercept via emulation-mode-map-alists
;;
;; We need highest-priority interception of wheel events so that terminal
;; mouse tracking (vim, htop, etc.) receives scroll events.  When mouse
;; tracking is off, we fall through to whatever scroll package the user
;; has configured (ultra-scroll, pixel-scroll-precision-mode, etc.).

(defun ghostel--event-window (event)
  "Return EVENT's window.
`posn-window' returns a frame for positions outside any window;
use that frame's selected window."
  (let ((win (posn-window (event-start event))))
    (if (framep win) (frame-selected-window win) win)))

(defun ghostel--scroll-intercept-up (event)
  "Intercept wheel-up EVENT for terminal mouse tracking.
If the terminal is tracking mouse events, forward as button 4.
Otherwise, re-dispatch EVENT through the normal event loop so the
user's scroll package handles it."
  (interactive "e")
  ;; Wheel events on an unselected window are dispatched with
  ;; `current-buffer' set to the selected window's buffer.  Run the
  ;; intercept in the event's own buffer so buffer-local state
  ;; (`ghostel--term', `ghostel--scroll-intercept-active', the
  ;; `pre-command-hook' re-enable) lands in the ghostel buffer.
  (with-current-buffer (window-buffer (ghostel--event-window event))
    (unless (ghostel--forward-scroll-event event 4)
      (ghostel--redispatch-scroll-event event))))

(defun ghostel--scroll-intercept-down (event)
  "Intercept wheel-down EVENT for terminal mouse tracking.
If the terminal is tracking mouse events, forward as button 5.
Otherwise, re-dispatch EVENT through the normal event loop so the
user's scroll package handles it."
  (interactive "e")
  (with-current-buffer (window-buffer (ghostel--event-window event))
    (unless (ghostel--forward-scroll-event event 5)
      (ghostel--redispatch-scroll-event event))))

(defvar ghostel--scroll-pending)

(defun ghostel--redispatch-scroll-event (event)
  "Re-dispatch scroll EVENT through the event loop without our intercept.
Temporarily disables the emulation-map intercept and pushes the event
back as unread input.  The next key-lookup therefore skips our map and
finds the user's scroll handler.  A `pre-command-hook' re-enables the
intercept before that handler runs, so subsequent events are intercepted
again."
  (setq ghostel--scroll-intercept-active nil
        ghostel--scroll-pending 0.0)
  (push event unread-command-events)
  ;; pre-command-hook fires *after* key lookup but *before* the command,
  ;; so the re-dispatched event is looked up with our intercept disabled
  ;; and the intercept is back on before the next event after that.
  (add-hook 'pre-command-hook #'ghostel--reenable-scroll-intercept nil t))

(defun ghostel--reenable-scroll-intercept ()
  "Re-enable the scroll-event intercept after a re-dispatched event."
  (setq ghostel--scroll-intercept-active t)
  (remove-hook 'pre-command-hook #'ghostel--reenable-scroll-intercept t))

(defvar-keymap ghostel--scroll-intercept-map
  :doc "Keymap for `emulation-mode-map-alists' to intercept scroll events.
Active only in ghostel buffers where `ghostel--scroll-intercept-active'
is non-nil."
  "<mouse-4>"    #'ghostel--scroll-intercept-up
  "<mouse-5>"    #'ghostel--scroll-intercept-down
  "<wheel-up>"   #'ghostel--scroll-intercept-up
  "<wheel-down>" #'ghostel--scroll-intercept-down)

(defvar-keymap ghostel--dnd-area-map
  :doc "Keymap for drops on a terminal window's decorations.
Mode-line `local-map' text properties shadow the buffer's local map,
so these bindings must live in an emulation map."
  "<mode-line> <drag-n-drop>"    #'ghostel--drop
  "<header-line> <drag-n-drop>"  #'ghostel--drop
  "<left-fringe> <drag-n-drop>"  #'ghostel--drop
  "<right-fringe> <drag-n-drop>" #'ghostel--drop)

(defvar ghostel--emulation-alist
  `((ghostel--scroll-intercept-active . ,ghostel--scroll-intercept-map)
    (ghostel--term . ,ghostel--dnd-area-map))
  "Alist for `emulation-mode-map-alists'.")

(unless (memq 'ghostel--emulation-alist emulation-mode-map-alists)
  (push 'ghostel--emulation-alist emulation-mode-map-alists))


;;; Input mode predicates

(defsubst ghostel--terminal-input-mode-p ()
  "Non-nil when user input should be forwarded to the terminal.
True in semi-char and char modes."
  (memq ghostel--input-mode '(semi-char char)))

(defsubst ghostel--terminal-live-p ()
  "Non-nil when live output is propagated into the Emacs buffer.
False only in copy mode, which freezes the terminal entirely.
Line mode keeps redrawing — the snapshot/restore path in
`ghostel--redraw-now' preserves the user's in-progress input
across the rewrite."
  (not (eq ghostel--input-mode 'copy)))

(defsubst ghostel--terminal-frozen-p ()
  "Non-nil when the terminal is frozen (copy mode)."
  (eq ghostel--input-mode 'copy))

(defun ghostel-alt-screen-p ()
  "Return non-nil when the terminal is on its alternate screen.
True while a fullscreen TUI (vim, less, htop, …) runs, regardless of
which DEC mode (47, 1047, or 1049) it used to get there."
  (and ghostel--term (ghostel--alt-screen-p ghostel--term)))


;;; Keymap

(defun ghostel--define-terminal-keys (map &optional no-exceptions)
  "Populate MAP with terminal key-sending bindings.
When NO-EXCEPTIONS is non-nil, also bind the keys in
`ghostel-keymap-exceptions' (used by char mode)."
  ;; Self-insert characters
  (define-key map [remap self-insert-command] #'ghostel--self-insert)
  ;; Special keys — routed through the ghostty key encoder which
  ;; respects terminal modes and handles all modifier combinations.
  ;; Use angle-bracket forms so modifier prefixes compose correctly.
  ;; Skip keys in `ghostel-keymap-exceptions' unless NO-EXCEPTIONS is
  ;; non-nil (char mode binds everything).
  (dolist (key '("<return>" "<tab>" "<backspace>" "<escape>"
                 "<up>" "<down>" "<right>" "<left>"
                 "<home>" "<end>" "<prior>" "<next>"
                 "<deletechar>" "<insert>"
                 "<f1>" "<f2>" "<f3>" "<f4>" "<f5>" "<f6>"
                 "<f7>" "<f8>" "<f9>" "<f10>" "<f11>" "<f12>"))
    (when (or no-exceptions (not (member key ghostel-keymap-exceptions)))
      (define-key map (kbd key) #'ghostel--send-event))
    (dolist (mod '("S-" "C-" "M-" "C-S-" "M-S-" "C-M-"))
      (let ((key-str (concat mod key)))
        (when (or no-exceptions
                  (not (member key-str ghostel-keymap-exceptions)))
          (ignore-errors
            (define-key map (kbd key-str) #'ghostel--send-event))))))
  ;; Bare aliases for unmodified keys (RET=\r, TAB=\t, DEL=\x7f)
  (define-key map (kbd "RET") #'ghostel--send-event)
  (define-key map (kbd "TAB") #'ghostel--send-event)
  (define-key map (kbd "DEL") #'ghostel--send-event)
  ;; Emacs reports S-TAB as <backtab>
  (define-key map (kbd "<backtab>") #'ghostel--send-event)
  ;; Control keys - bind all C-<letter> to go through the key encoder
  ;; (C0 byte in legacy mode, CSI-u when kitty mode is active).
  ;; C-i = TAB and C-m = RET are equivalent to <tab>/<return> (bound above).
  ;; C-y is reserved for ghostel-yank in semi-char mode.
  ;; C-g is bound separately via `ghostel--rebuild-semi-char-keymap'.
  (let ((skip (if no-exceptions '(?i ?m ?g) '(?i ?m ?y ?g))))
    (dolist (c (number-sequence ?a ?z))
      (let ((key-str (format "C-%c" c)))
        (unless (or (memq c skip)
                    (and (not no-exceptions)
                         (member key-str ghostel-keymap-exceptions)))
          (define-key map (kbd key-str) #'ghostel--send-event)))))
  ;; Meta keys - bind M-<printable ASCII> so the full set reaches the terminal.
  ;; Skip ?\[ and ?O: those are escape-sequence prefixes (CSI / SS3)
  ;; used by Emacs input decoding for arrow/function keys in TTY mode.
  (dolist (c (number-sequence ?! ?~))
    (unless (memq c '(?\[ ?O))
      (let ((key-str (format "M-%c" c)))
        (when (or no-exceptions
                  (not (member key-str ghostel-keymap-exceptions)))
          (ignore-errors
            (define-key map (kbd key-str) #'ghostel--send-event))))))
  ;; M-SPC: `(format "M-%c" ?\s)' yields "M- ", which `kbd' rejects.
  (let ((key-str "M-SPC"))
    (when (or no-exceptions
              (not (member key-str ghostel-keymap-exceptions)))
      (define-key map (kbd key-str) #'ghostel--send-event)))
  ;; TTY double-tap ESC: a second ESC byte within
  ;; `ghostel-tty-escape-delay' passes the lone-ESC filter raw as [27 27].
  ;; Send it as alt+escape (GUI M-<escape> parity) rather than pending
  ;; on the global `ESC ESC ESC' prefix.
  (let ((key-str "ESC ESC"))
    (when (or no-exceptions
              (not (member key-str ghostel-keymap-exceptions)))
      (define-key map (kbd key-str) #'ghostel--send-event)))
  ;; C-M-<letter>, plus C-] / C-/ and their C-M- forms.
  ;; The non-letter keys the encoder maps to a control byte.
  (dolist (key-str (append
                    (mapcar (lambda (c) (format "C-M-%c" c))
                            (number-sequence ?a ?z))
                    '("C-]" "C-/" "C-M-]" "C-M-/")))
    (when (or no-exceptions
              (not (member key-str ghostel-keymap-exceptions)))
      (define-key map (kbd key-str) #'ghostel--send-event)))
  ;; M-DEL: TTY Emacs delivers Alt-Backspace as ESC + 0x7f, which
  ;; resolves to ?\M-\d.  The `M-<backspace>' form above only covers
  ;; the `[M-backspace]' symbol path; without this binding, TTY
  ;; Alt-Backspace falls through to global `backward-kill-word'.
  (define-key map (kbd "M-DEL") #'ghostel--send-event)
  ;; Ctrl+Space is NUL. A TTY delivers it as `C-@'.  GUI Emacs as the distinct
  ;; event `C-SPC', which only char mode captures.  In semi-char `C-SPC' falls
  ;; through to the global map so mark commands run there.
  (define-key map (kbd "C-@") #'ghostel--send-event)
  ;; Char mode extras: also bind non-letter exception keys so nothing
  ;; gets stolen by Emacs while a TUI app runs.
  (when no-exceptions
    (define-key map (kbd "C-SPC") #'ghostel--send-event)
    (define-key map (kbd "C-\\") #'ghostel--send-event)
    (define-key map (kbd "M-:") #'ghostel--send-event)))

(defvar-keymap ghostel-mode-map
  :doc "Base keymap for `ghostel-mode'.
Contains the \\`C-c' prefix commands available in every input mode.
Input modes (`ghostel-semi-char-mode-map', `ghostel-char-mode-map',
`ghostel-readonly-mode-map', `ghostel-readonly-fast-exit-mode-map',
`ghostel-line-mode-map') inherit or extend this map."
  ;; Clipboard media keys — useful in any mode.
  "<XF86Paste>"      #'ghostel-yank
  "<XF86Copy>"       #'kill-ring-save
  ;; Bracketed paste from the host terminal (TTY Emacs): forward the
  ;; paste payload to the subprocess instead of letting the default
  ;; `xterm-paste' insert it into the (renderer-owned) buffer.
  "<xterm-paste>"    #'ghostel-xterm-paste
  ;; Terminal control via C-c prefix
  "C-c C-c"          #'ghostel-send-C-c
  "C-c C-z"          #'ghostel-send-C-z
  "C-c C-\\"         #'ghostel-send-C-backslash
  "C-c C-d"          #'ghostel-send-C-d
  "C-c C-t"          #'ghostel-copy-mode
  "C-c M-w"          #'ghostel-copy-all
  "C-c C-y"          #'ghostel-paste
  "C-c M-l"          #'ghostel-clear-scrollback
  "C-c C-q"          #'ghostel-send-next-key
  ;; Hyperlink navigation (OSC 8, auto-detected URLs, file:line refs)
  "C-c C-n"          #'ghostel-next-hyperlink
  "C-c C-p"          #'ghostel-previous-hyperlink
  ;; Prompt navigation (OSC 133) — `ghostel-next-prompt' and
  ;; `ghostel-previous-prompt' switch to the read-only mode picked by
  ;; `ghostel-prompt-navigation-input-mode' before jumping.
  "C-c M-n"          #'ghostel-next-prompt
  "C-c M-p"          #'ghostel-previous-prompt
  ;; Input mode switching (eat.el conventions)
  "C-c C-e"          #'ghostel-emacs-mode
  "C-c C-j"          #'ghostel-semi-char-mode
  "C-c M-d"          #'ghostel-char-mode
  "C-c C-l"          #'ghostel-line-mode
  ;; `buffer-read-only' is owned by the input-mode machinery; C-x C-q
  ;; enters the configured read-only mode instead of raw `read-only-mode'
  "<remap> <read-only-mode>" #'ghostel-readonly-enter
  ;; ffap extracts its string from raw buffer text, so a path split by a
  ;; soft-wrapped row resolves to the fragment before the break
  "<remap> <find-file-at-point>" #'ghostel-find-file-at-point
  ;; Mouse click events
  "<down-mouse-1>"   #'ghostel-mouse-press-or-copy-mode
  "<mouse-1>"        #'ghostel-mouse-release-or-set-point
  "<drag-mouse-1>"   #'ghostel-mouse-drag-or-set-region
  "<down-mouse-2>"   #'ghostel-mouse-down-2-or-noop
  "<mouse-2>"        #'ghostel-mouse-paste-primary-or-release
  "<down-mouse-3>"   #'ghostel--mouse-press
  "<mouse-3>"        #'ghostel--mouse-release
  "<drag-mouse-2>"   #'ghostel--mouse-drag
  "<drag-mouse-3>"   #'ghostel--mouse-drag
  ;; Drag and drop
  "<drag-n-drop>"    #'ghostel--drop)

;; `ghostel-line-mode-map' is defined in ghostel-line-mode.el
;; (required above); wire its parent here now that
;; `ghostel-mode-map' is defined.  A load-time `:parent' in the
;; sub-file would couple load order to a core value the `require'
;; can't guarantee is bound yet.
(set-keymap-parent ghostel-line-mode-map ghostel-mode-map)

(defvar-keymap ghostel-prompt-repeat-map
  :doc "Repeat map for `ghostel-next-prompt' / `ghostel-previous-prompt'.
Active after either command when `repeat-mode' is enabled, so a
bare \\`n'/\\`p' or \\`M-n'/\\`M-p' keeps navigating."
  :repeat t
  "n"   #'ghostel-next-prompt
  "p"   #'ghostel-previous-prompt
  "M-n" #'ghostel-next-prompt
  "M-p" #'ghostel-previous-prompt)

(defvar-keymap ghostel-semi-char-mode-map
  :doc "Keymap for semi-char mode (the default input mode).
Most keys are sent to the terminal.  Keys in
`ghostel-keymap-exceptions' pass through to Emacs.  Inherits the
\\`C-c' prefix from `ghostel-mode-map'.

Populated by `ghostel--rebuild-semi-char-keymap'.")

(defun ghostel--rebuild-semi-char-keymap ()
  "Rebuild `ghostel-semi-char-mode-map' from `ghostel-keymap-exceptions'.
Mutates the existing keymap object in place so any buffer-local
reference to it picks up the new bindings."
  (let ((fresh (make-sparse-keymap)))
    (set-keymap-parent fresh ghostel-mode-map)
    (ghostel--define-terminal-keys fresh)
    ;; Yank bindings layer on top of the helper's defaults so the
    ;; kill ring wins over `ghostel--send-event' for `M-y',
    ;; `S-<insert>', etc.
    (define-keymap :keymap fresh
      "C-y"            #'ghostel-yank
      "S-<insert>"     #'ghostel-yank
      "<remap> <yank>" #'ghostel-yank
      "M-y"            #'ghostel-yank-pop)
    ;; C-q quotes the next key to the terminal (`quoted-insert' mnemonic).
    ;; Listing "C-q" in the exceptions lets it fall through to Emacs instead.
    (unless (member "C-q" ghostel-keymap-exceptions)
      (define-key fresh (kbd "C-q") #'ghostel-send-next-key))
    (setcdr ghostel-semi-char-mode-map (cdr fresh)))
  ;; C-g honors the exception list: bound to nil (unbound) when excepted.
  (define-key ghostel-mode-map (kbd "C-g")
              (unless (member "C-g" ghostel-keymap-exceptions)
                #'ghostel-send-C-g)))

(ghostel--rebuild-semi-char-keymap)

;; No parent — char mode captures everything, including C-c.
(defvar-keymap ghostel-char-mode-map
  :doc "Keymap for char mode.
All keys are sent to the terminal.
\\<ghostel-char-mode-map>Only \\[ghostel-semi-char-mode] exits
back to semi-char mode.")
(ghostel--define-terminal-keys ghostel-char-mode-map 'no-exceptions)
;; Explicit bindings layered on top of the helper's defaults.
(define-keymap :keymap ghostel-char-mode-map
  ;; Bind `ghostel-send-C-g' so quit-flag and the mark get cleared.
  "C-g"              #'ghostel-send-C-g
  ;; Mouse click/drag for terminal mouse tracking (no parent to
  ;; inherit from; scroll wheel is handled by the emulation alist).
  "<down-mouse-1>"   #'ghostel--mouse-press
  "<mouse-1>"        #'ghostel--mouse-release
  "<down-mouse-2>"   #'ghostel--mouse-press
  "<mouse-2>"        #'ghostel--mouse-release
  "<down-mouse-3>"   #'ghostel--mouse-press
  "<mouse-3>"        #'ghostel--mouse-release
  "<drag-mouse-1>"   #'ghostel--mouse-drag
  "<drag-mouse-2>"   #'ghostel--mouse-drag
  "<drag-mouse-3>"   #'ghostel--mouse-drag
  ;; Drag and drop (no parent to fall back on)
  "<drag-n-drop>"    #'ghostel--drop
  ;; Sole escape hatch: exit char mode.  Graphical Emacs sends
  ;; M-RET as the `<M-return>' symbol, terminal Emacs as the
  ;; `\M-\r' character, and C-M-m is a synonym; bind all three
  ;; so the user doesn't need to care which their setup uses.
  "M-RET"            #'ghostel-semi-char-mode
  "M-<return>"       #'ghostel-semi-char-mode
  "C-M-m"            #'ghostel-semi-char-mode)

(defvar-keymap ghostel-readonly-mode-map
  :doc "Keymap shared by `ghostel-copy-mode' and `ghostel-emacs-mode'.
The buffer is read-only in both modes; the only difference between
them is whether live terminal output keeps streaming (Emacs mode)
or is paused (copy mode).  Self-insert, RET, TAB, DEL and friends
are NOT bound here — Emacs's standard `text-read-only' barrier
keeps stray keystrokes from reaching the shell.  Pasting via
\\[ghostel-yank] is allowed as an explicit input action; it
forwards via bracketed paste and snaps point back to the live
cursor.

When `ghostel-readonly-fast-exit' is non-nil, the additional
bindings in `ghostel-readonly-fast-exit-mode-map' are layered on
top so that \\`q', \\`C-g', or any self-insert key exits."
  :parent ghostel-mode-map
  "C-a"            #'ghostel-beginning-of-input-or-line
  "C-y"            #'ghostel-yank
  "<remap> <yank>" #'ghostel-yank
  "M-w"            #'ghostel-readonly-copy
  "C-w"            #'ghostel-readonly-copy
  "M->"            #'ghostel-readonly-end-of-buffer
  "C-e"            #'ghostel-readonly-end-of-line
  "RET"            #'ghostel-open-link-at-point
  "<return>"       #'ghostel-open-link-at-point
  ;; Toggle symmetry with the parent map's `ghostel-readonly-enter'.
  "<remap> <read-only-mode>" #'ghostel-readonly-exit)

(defvar-keymap ghostel-readonly-fast-exit-mode-map
  :doc "Keymap layered on `ghostel-readonly-mode-map' when fast exit is on.
See `ghostel-readonly-fast-exit'."
  :parent ghostel-readonly-mode-map
  ;; Normal letter keys exit and send the key to the terminal.
  "<remap> <self-insert-command>" #'ghostel-readonly-exit-and-send
  ;; RET / <return> follow self-insert: open link at point if there
  ;; is one, otherwise exit and send a CR to the terminal.  Without
  ;; fast-exit, the parent map's `ghostel-open-link-at-point' wins.
  "RET"                           #'ghostel-readonly-RET-or-exit-and-send
  "<return>"                      #'ghostel-readonly-RET-or-exit-and-send
  "C-c M-l"                       #'ghostel-readonly-exit-and-clear
  "q"                             #'ghostel-readonly-exit
  "C-g"                           #'ghostel-readonly-exit)

;; Char mode must override minor-mode keymaps.  Without this, a user
;; config that binds, say, \\`C-c' as a prefix in a global minor mode
;; steals the key before it reaches `ghostel-char-mode-map'.  Pushing
;; an entry into `emulation-mode-map-alists' moves char mode's
;; keymap ahead of `minor-mode-map-alist' in the lookup order, so a
;; direct binding in `ghostel-char-mode-map' wins against any
;; minor-mode prefix.

(defvar-local ghostel--char-mode-override-active nil
  "Non-nil in buffers where char mode is active.
Drives the `emulation-mode-map-alists' entry that makes
`ghostel-char-mode-map' override minor-mode keymaps.")

(defvar ghostel--char-mode-override-alist
  `((ghostel--char-mode-override-active
     . ,(make-composed-keymap nil ghostel-char-mode-map)))
  "Alist entry registered in `emulation-mode-map-alists' for char mode.
A child map, so `ghostel-menu' is not also active via the local map.")

(add-to-list 'emulation-mode-map-alists 'ghostel--char-mode-override-alist)

(easy-menu-define ghostel-menu
  (list ghostel-mode-map (cdar ghostel--char-mode-override-alist))
  "Menu for `ghostel-mode'."
  '("Ghostel"
    ("Input Mode"
     ["Semi-char" ghostel-semi-char-mode
      :style radio :selected (eq ghostel--input-mode 'semi-char)
      :help "Send most keys to the terminal, keep Emacs prefixes"]
     ["Char" ghostel-char-mode
      :style radio :selected (eq ghostel--input-mode 'char)
      :help "Send every key to the terminal"]
     ["Line" ghostel-line-mode
      :style radio :selected (eq ghostel--input-mode 'line)
      :help "Edit a line in Emacs, send it on RET"]
     ["Copy" ghostel-copy-mode
      :style radio :selected (eq ghostel--input-mode 'copy)
      :help "Read-only; move point and copy freely"]
     ["Emacs" ghostel-emacs-mode
      :style radio :selected (eq ghostel--input-mode 'emacs)
      :help "Read-only with plain Emacs keybindings"])
    ("Signals"
     ["Interrupt (C-c)" ghostel-send-C-c]
     ["Suspend (C-z)" ghostel-send-C-z]
     ["Quit (C-\\)" ghostel-send-C-backslash]
     ["End of File (C-d)" ghostel-send-C-d]
     "--"
     ["Send Next Key Literally" ghostel-send-next-key])
    ("Navigate"
     ["Next Prompt" ghostel-next-prompt]
     ["Previous Prompt" ghostel-previous-prompt]
     "--"
     ["Next Link" ghostel-next-hyperlink]
     ["Previous Link" ghostel-previous-hyperlink]
     ["Open Link at Point" ghostel-open-link-at-point]
     ["Find File at Point" ghostel-find-file-at-point])
    "--"
    ["Paste" ghostel-paste]
    ["Copy All" ghostel-copy-all]
    ["Clear Screen" ghostel-clear]
    ["Clear Scrollback" ghostel-clear-scrollback]
    "--"
    ["New Terminal" ghostel-new]
    ["New Project Terminal" ghostel-project-new]
    ["Next Terminal" ghostel-next]
    ["Previous Terminal" ghostel-previous]
    ["List Terminals" ghostel-list-buffers]
    ["Next Needing Attention" ghostel-status-next]
    "--"
    ["Sync Theme" ghostel-sync-theme]
    ["Force Redraw" ghostel-force-redraw]
    ("Debug"
     ["Debug Info" ghostel-debug-info
      :help "Collect environment details for a bug report"]
     ["Debug Keypress" ghostel-debug-keypress])
    ["Customize" (customize-group 'ghostel)]))


;;; Bridged terminals

;; A bridged terminal has no process.  A client, such as one of a terminal
;; multiplexer, writes it the output of a terminal elsewhere and receives
;; what is typed into it.

(defvar-local ghostel--pty-out-function nil
  "The SEND function of `ghostel-make-terminal', nil without one.
Replaces `ghostel--process' in terminals whose I/O is bridged elsewhere.")

(defvar-local ghostel--resize-function nil
  "The RESIZE function of `ghostel-make-terminal', nil without one.")

(defvar-local ghostel--send-files-function nil
  "The SEND-FILES function of `ghostel-make-terminal', nil without one.")

(defconst ghostel--ended-reset
  "\e[?2026l\e[?1000l\e[?1002l\e[?1003l\e[?1004l"
  "Output for a terminal whose program or client is gone.
It ends a mode 2026 frame, so that it is drawn, and the mouse and focus
reports, so that the wheel and clicks scroll and select.")

(cl-defun ghostel-make-terminal (buffer-or-name
                                 &key size send resize send-files)
  "Make a terminal without a process and return its buffer.
BUFFER-OR-NAME is a buffer to turn into one, or the name of a new buffer,
made unique.  A buffer is emptied, and a terminal it has is replaced.
SIZE is (COLS . ROWS); by default the terminal fits the buffer's window,
or the selected window, and later only `ghostel-set-size' resizes it.
Write its output with `ghostel-write-output'.

The other keywords are the client's functions, called in the buffer
until `ghostel-end-terminal':
SEND with outbound bytes, typed input and replies, as one unibyte
string; its errors are ignored.  A paste is one call and must arrive
without a pause, as zsh ends a paste at a gap longer than KEYTIMEOUT.
Without SEND the buffer is read-only.
RESIZE with the size (COLS . ROWS) fitting the buffer's windows, also
when unchanged.
SEND-FILES with the local files dropped on or pasted into the terminal,
instead of pasting their quoted names.  A drop may call it once per file.

Signal an error when the native module is not loaded.  Nothing is asked
and nothing installed here, so a process filter can call this."
  (unless (fboundp 'ghostel--new)
    (error "Ghostel: the native module is not loaded"))
  (with-current-buffer
      (if (bufferp buffer-or-name)
          (ghostel--init-buffer buffer-or-name (cdr size) (car size) t)
        (ghostel--create buffer-or-name nil (cdr size) (car size) t))
    (setq ghostel--pty-out-function send
          ghostel--resize-function resize
          ghostel--send-files-function send-files)
    (ghostel--sync-read-only)
    (current-buffer)))

(defun ghostel-end-terminal ()
  "End this bridged terminal, whose other side is gone.
Its client's functions are called no more and input typed in line mode
is dropped.  The buffer stays as a read-only snapshot, with mouse and
focus reports off, until `ghostel-make-terminal'."
  (ghostel-close-stream)
  (when (eq ghostel--input-mode 'line)
    (ghostel--leave-input-mode t))
  (setq ghostel--pty-out-function nil
        ghostel--resize-function nil
        ghostel--send-files-function nil)
  (ghostel-status--drop-running)
  (ghostel-write-output ghostel--ended-reset)
  (ghostel--sync-read-only))

(defun ghostel-write-output (bytes &optional no-reply)
  "Write BYTES, output of this terminal's program, to the terminal.
BYTES is a unibyte string.  The terminal's replies to it go where typed
input goes; with NO-REPLY non-nil they are dropped, for a client whose
other side answers the program's queries.  The buffer shows the output
with its next redraw."
  (when ghostel--term
    ;; Native callbacks dispatched while parsing (OSC 52;e for one) may
    ;; select another buffer.
    (save-current-buffer
      (let ((ghostel--pty-out-function
             (if no-reply #'ignore ghostel--pty-out-function)))
        (ghostel--write-vt ghostel--term bytes)))
    (ghostel--invalidate)))

(defun ghostel-set-size (size)
  "Give this terminal SIZE, a cons (COLS . ROWS).
For a bridged terminal sized elsewhere, as by a multiplexer's server;
the size its windows ask for goes to its RESIZE function.

Output written after this is read at the new size.  For that the buffer
is redrawn now, also in copy mode.  Line mode is the exception while no
window shows the buffer or its redraw is held back: a render then would
lose the typed input, so the size takes effect with the next redraw and
output until then is read at the old size."
  (when ghostel--term
    (let ((buffer (current-buffer))
          (same-size (equal size (ghostel-terminal-size))))
      ;; An unchanged size still passes on the cell size in pixels.
      (ghostel--set-size-with-cell-dims ghostel--term (cdr size) (car size))
      (cond
       (same-size (ghostel--invalidate))
       ((eq ghostel--input-mode 'line)
        (ghostel--redraw-now buffer t))
       ((ghostel--get-render-window buffer)
        (ghostel--commit-frame buffer))
       (t
        (ghostel--commit-frame buffer)
        ;; That render had no window to measure glyphs in.
        (setq ghostel--repair-pending t
              ghostel--pending-redraw t))))))

(defun ghostel-terminal-size ()
  "Return this terminal's size as (COLS . ROWS), or nil without a terminal.
It is the size last given to the terminal, also while that waits for a
redraw to take effect."
  (or ghostel--given-size
      (and ghostel--term-cols ghostel--term-rows
           (cons ghostel--term-cols ghostel--term-rows))))

(defun ghostel-restore-snapshot (data)
  "Replace this terminal's state with the libghostty snapshot DATA.
DATA is a unibyte string in the format of ghostel's libghostty version.
Call this before the terminal has seen any output."
  (ghostel--after-restore
   (let ((inhibit-read-only t)
         (inhibit-modification-hooks t))
     (ghostel--restore-snapshot ghostel--term data))))

(defun ghostel--after-restore (title)
  "Bring the buffer up to date with a snapshot restored into its terminal.
TITLE is the title the snapshot has, the empty string for none."
  ;; The snapshot's size stays; this reapplies the cell size in pixels.
  (ghostel--set-size-with-cell-dims ghostel--term
                                    ghostel--term-rows ghostel--term-cols)
  (ghostel--apply-palette ghostel--term)
  (ghostel--apply-bold-config ghostel--term)
  (setq ghostel--force-next-redraw t)
  ;; This calls the user's `ghostel-buffer-name-function'.
  (with-demoted-errors "ghostel: error setting the title: %S"
    (ghostel--set-title title))
  (ghostel--invalidate))

;; A stream is the output of a bridged terminal that the native module
;; reads itself, from a WebSocket connection, on a thread of its own.

(defvar-local ghostel--stream-pipe nil
  "The pipe that wakes Emacs for this terminal's stream connection.
Its `ghostel--stream-handler' is the HANDLER of `ghostel-open-stream'.
Nil without an open connection.")

(defvar ghostel--stream-dispatching nil
  "The buffers whose stream events are being evaluated.")

(defvar ghostel--stream-ca-file nil
  "A PEM file of the roots a TLS stream reads in place of the system's.
On Windows a chain to one of the system's roots is accepted as well.")

(cl-defun ghostel-open-stream (endpoint resource protocol hello handler
                                        &key host (timeout 10) keepalive
                                        snapshot resume)
  "Open a WebSocket connection and stream it into this bridged terminal.
Return at once; a failure to connect arrives as a `closed' event.  A
connection of the terminal that is still open is closed first, without
an event.

ENDPOINT is the path of a Unix socket, or (tcp NAME PORT) with NAME a
host name or a numeric address.  (tls NAME PORT) is the same over TLS:
the server's certificate must be valid for NAME and chain to one of the
system's root certificates.  That check is incomplete, see the manual,
so use it only in a network that authenticates its hosts.  RESOURCE is
the request target, PROTOCOL the WebSocket subprotocol to ask for.  HELLO
is a unibyte string, sent as one binary message once the WebSocket is
open.

HOST is the Host header; by default NAME:PORT of ENDPOINT with an IPv6
address in brackets, NAME alone for TLS on port 443, and localhost for a
Unix socket.  TIMEOUT, in seconds, limits connecting, the handshakes and
the server's first message together, and the wait for anything to arrive
after a ping.  After KEEPALIVE seconds without receiving anything the
stream sends a ping; nil sends none.

SNAPSHOT non-nil means that a new stream starts with a libghostty
snapshot, for a terminal that has seen no output.  RESUME non-nil
continues the stream of the terminal's previous connection, with its
marker and its count of bytes, and ignores SNAPSHOT.

HANDLER is called in the terminal's buffer with an event and its data:
`open' and the server's first message, a unibyte string.  The stream
  reads nothing more until `ghostel-stream-accept'.
`snapshot' and nil, when the stream's snapshot is restored into the
  terminal.  The stream goes on when HANDLER returns.
`message' and the bytes between the stream's marker and the ST after
  it, a unibyte string, when the output before them is parsed.  The
  stream goes on when HANDLER returns.
`closed' and the reason, when the connection ended otherwise than by
  `ghostel-close-stream': (connect TEXT), also for a failed TLS
  handshake, (handshake TEXT) for a refused WebSocket, (timeout),
  (close STATUS TEXT) for the server's close frame with STATUS nil if
  it has none, (eof), (error TEXT) for a failed read or write, or
  (invalid TEXT) for a server that broke the WebSocket protocol, a
  first message or a snapshot record that is too long, and a snapshot
  that was refused.  A stream closed as invalid cannot be resumed.
Events arrive in the order of the stream, also when HANDLER waits for
process output.  While the stream waits for HANDLER or to be accepted
it reads nothing, and answers no ping.

The terminal's replies to the output are dropped.  Signal an error for
a terminal with a process and for a module without streams."
  (unless (fboundp 'ghostel--stream-open)
    (error "Ghostel: the native module has no streams"))
  (unless (and ghostel--term (not ghostel--process))
    (error "Ghostel: a stream needs a terminal without a process"))
  (cl-check-type resource string)
  (cl-check-type protocol string)
  (cl-check-type hello string)
  (cl-check-type handler function)
  (cl-check-type host (or null string))
  (cl-check-type timeout number)
  (cl-check-type keepalive (or null number))
  (pcase-let ((`(,address ,port ,default-host ,tls)
               (pcase endpoint
                 ((pred stringp)
                  (list (expand-file-name endpoint) nil "localhost" nil))
                 (`(,(and (or 'tcp 'tls) kind) ,(and (pred stringp) name)
                    ,(and (pred integerp) port))
                  (let ((tls (eq kind 'tls))
                        (name-part (if (string-search ":" name)
                                       (format "[%s]" name)
                                     name)))
                    (list name port
                          (if (and tls (= port 443))
                              name-part
                            (format "%s:%d" name-part port))
                          tls)))
                 (_ (error "Ghostel: unsupported stream endpoint %S"
                           endpoint)))))
    (ghostel-close-stream)
    (let ((pipe (make-pipe-process :name "ghostel-stream"
                                   :buffer (current-buffer)
                                   :coding 'binary
                                   :filter #'ghostel--stream-filter
                                   :sentinel #'ignore
                                   :noquery t)))
      (process-put pipe 'ghostel--stream-handler handler)
      (unwind-protect
          (progn
            (ghostel--stream-open
             ghostel--term pipe address port resource (or host default-host)
             protocol hello (round (* 1000 timeout))
             (and keepalive (round (* 1000 keepalive))) snapshot resume
             (and tls (if ghostel--stream-ca-file
                          (expand-file-name ghostel--stream-ca-file)
                        t)))
            (setq ghostel--stream-pipe pipe))
        (unless ghostel--stream-pipe
          (delete-process pipe)
          (ghostel--stream-close ghostel--term)))
      (add-hook 'kill-buffer-hook #'ghostel--stream-kill-buffer nil t)
      nil)))

(defun ghostel-stream-accept (&optional marker)
  "Let this terminal's stream go on after its `open' event.
MARKER is a unibyte string that introduces a message in the output, and
the empty string for none.  Nil keeps the stream's marker, which a new
stream has none of."
  (when ghostel--stream-pipe
    (ghostel--stream-accept ghostel--term marker)))

(defun ghostel-stream-received ()
  "Return the number of bytes this terminal's stream has taken.
It counts from the stream's beginning over all its connections: the
snapshot, the output, the messages and what is held back of a message
that is cut, but not the server's first message of a connection."
  (ghostel--stream-received ghostel--term))

(defun ghostel-stream-probe ()
  "Send a ping on this terminal's stream connection now.
The connection ends with (timeout) unless something arrives within its
TIMEOUT.  Do nothing without an open connection, while a ping is
unanswered and while the stream waits for its handler or to be accepted."
  (when ghostel--stream-pipe
    (ghostel--stream-probe ghostel--term)))

(defun ghostel-close-stream ()
  "Close this terminal's stream connection, if it has one.
The stream then feeds the terminal no more and its handler is not called
again.  Its state stays, for `ghostel-stream-received' and a later
`ghostel-open-stream' with RESUME."
  (when-let* ((pipe ghostel--stream-pipe))
    (setq ghostel--stream-pipe nil)
    (unwind-protect
        ;; The effects of the output that the connection has parsed, and
        ;; a redraw for that output.
        (when ghostel--term
          (ghostel--events-filter
           pipe (decode-coding-string
                 (or (ghostel--stream-close ghostel--term) "") 'utf-8-unix)))
      (delete-process pipe))))

(defun ghostel--stream-kill-buffer ()
  "Close the stream of this buffer, which is being killed."
  (when ghostel--stream-pipe
    ;; The connection's effects are of no use to it.
    (set-process-buffer ghostel--stream-pipe nil)
    (ghostel-close-stream)))

(defun ghostel--stream-filter (pipe _output)
  "Evaluate the forms that the stream connection of PIPE has queued.
A call from within that evaluation leaves them to it, which keeps the
stream's order when a handler waits for process output."
  (let ((buffer (process-buffer pipe)))
    (when (and (buffer-live-p buffer)
               (not (memq buffer ghostel--stream-dispatching)))
      (let ((ghostel--stream-dispatching
             (cons buffer ghostel--stream-dispatching))
            forms)
        (with-current-buffer buffer
          ;; A handler that kills the buffer leaves another one current.
          (while (and (buffer-live-p buffer)
                      ghostel--stream-pipe
                      (setq forms (ghostel--stream-take ghostel--term)))
            (ghostel--events-filter ghostel--stream-pipe
                                    (decode-coding-string forms 'utf-8-unix)))))
      ;; A redraw may wait for process output.  A call from within that
      ;; wait finds nothing left to this one, so it must not be turned away.
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (ghostel--invalidate))))))

(defun ghostel--stream-event (event &rest data)
  "Hand EVENT of this terminal's stream connection, with DATA, to its handler.
The connection queues this call; see `ghostel-open-stream'."
  (when-let* ((pipe ghostel--stream-pipe)
              (handler (process-get pipe 'ghostel--stream-handler))
              (term ghostel--term))
    (pcase event
      ("open" (funcall handler 'open (ghostel--stream-data term)))
      ("message"
       (unwind-protect
           (funcall handler 'message (ghostel--stream-data term))
         (ghostel--stream-continue term)))
      ("snapshot"
       (condition-case result
           (let ((inhibit-read-only t)
                 (inhibit-modification-hooks t))
             (ghostel--stream-restore term))
         (error
          (ghostel-close-stream)
          (funcall handler 'closed
                   (list 'invalid (error-message-string result))))
         (:success
          (unwind-protect
              (progn
                (ghostel--after-restore result)
                (funcall handler 'snapshot nil))
            (ghostel--stream-continue term)))))
      ("closed"
       (ghostel-close-stream)
       (funcall handler 'closed (cons (intern (car data)) (cdr data)))))))


;;; Key sending

(defun ghostel-send-next-key ()
  "Read the next key event and send it to the terminal.
This is an escape hatch for sending keys that are normally
intercepted by Emacs (e.g., interrupt or prefix keys).
Uses `read-event' so that prefix keys return immediately instead
of waiting for a continuation keystroke.  The event goes through
the terminal's key encoder, so a child that enabled the kitty
keyboard protocol receives the protocol-correct sequence."
  (interactive)
  (let* ((event (read-event "Send key: "))
         (spec (ghostel--event-key-spec event)))
    (ghostel--on-user-input)
    (cond
     (spec
      (ghostel--send-encoded (car spec) (cdr spec)))
     ;; Non-ASCII character without modifier bits — send as UTF-8
     ((and (integerp event) (< event #x400000))
      (ghostel--send-string (encode-coding-string (string event) 'utf-8)))
     (t (message "ghostel: unrecognized key %S" event)))))

(defun ghostel--pty-out (data)
  "Send outbound DATA bytes from a terminal without a native PTY."
  (if ghostel--pty-out-function
      (funcall ghostel--pty-out-function data)
    (process-send-string ghostel--process data)))

(defun ghostel--send-string (string)
  "Send STRING as raw bytes to the terminal's PTY.
Records the send time for immediate-redraw detection."
  (setq ghostel--last-send-time (current-time))
  (ghostel--write-pty ghostel--term string))

(define-obsolete-function-alias 'ghostel--send-key
  #'ghostel--send-string "0.16.0")

(defun ghostel--send-encoded (key-name mods &optional utf8)
  "Encode KEY-NAME with MODS via the terminal's key encoder and send.
KEY-NAME is a string like \"a\", \"return\", \"up\".
MODS is a string like \"ctrl\", \"shift,ctrl\", or \"\".
UTF8 is optional text generated by the key.
Falls back to raw escape sequences if the encoder doesn't produce output."
  (when ghostel--term
    (if (ghostel--encode-key ghostel--term key-name mods utf8)
        (setq ghostel--last-send-time (current-time))
      (let ((seq (ghostel--raw-key-sequence key-name mods)))
        (when seq (ghostel--send-string seq))))))

(defun ghostel--raw-key-sequence (key-name mods)
  "Build a raw escape sequence for KEY-NAME with MODS.
Returns the sequence string, or nil for unknown keys."
  (let ((mod-num (ghostel--modifier-number mods)))
    (cond
     ;; Ctrl + a single ASCII char with a C0 control code.  Both a-z and
     ;; the @ A-Z [ \ ] ^ _ range fold to (char & #x1f): ctrl-a=1,
     ;; ctrl-z=26, ctrl-^=#x1e, ctrl-_=#x1f (readline / zle undo).
     ;; Meta additionally prefixes the C0 byte with ESC.
     ((and (= (length key-name) 1)
           (let ((c (aref key-name 0)))
             (or (and (<= ?a c) (<= c ?z))
                 (and (<= ?@ c) (<= c ?_))))
           (> (logand mod-num 4) 0))        ; ctrl bit
      (let ((c0 (string (logand (aref key-name 0) #x1f))))
        (if (> (logand mod-num 2) 0)        ; alt/meta bit
            (concat "\e" c0)
          c0)))
     ;; Meta + printable ASCII → ESC + char (legacy alt encoding)
     ((and (= (length key-name) 1)
           (let ((c (aref key-name 0)))
             (and (>= c 32) (<= c 126)))
           (> (logand mod-num 2) 0))        ; alt/meta bit
      (format "\e%c" (aref key-name 0)))
     ;; Simple special keys (CSI u encoding for modified variants)
     ((string= key-name "backspace") (if (> mod-num 0) (format "\e[127;%du" (1+ mod-num)) "\x7f"))
     ((string= key-name "return")    (if (> mod-num 0) (format "\e[13;%du" (1+ mod-num)) "\r"))
     ((string= key-name "tab")       (if (> mod-num 0) (format "\e[9;%du" (1+ mod-num)) "\t"))
     ((string= key-name "escape")    (if (> mod-num 0) (format "\e[27;%du" (1+ mod-num)) "\e"))
     ((string= key-name "space")     (if (> mod-num 0) (format "\e[32;%du" (1+ mod-num)) " "))
     ;; Cursor keys
     ((string= key-name "up")    (ghostel--csi-letter "A" mod-num))
     ((string= key-name "down")  (ghostel--csi-letter "B" mod-num))
     ((string= key-name "right") (ghostel--csi-letter "C" mod-num))
     ((string= key-name "left")  (ghostel--csi-letter "D" mod-num))
     ((string= key-name "home")  (ghostel--csi-letter "H" mod-num))
     ((string= key-name "end")   (ghostel--csi-letter "F" mod-num))
     ;; Tilde keys
     ((string= key-name "insert") (ghostel--csi-tilde 2 mod-num))
     ((string= key-name "delete") (ghostel--csi-tilde 3 mod-num))
     ((string= key-name "prior")  (ghostel--csi-tilde 5 mod-num))
     ((string= key-name "next")   (ghostel--csi-tilde 6 mod-num))
     ;; Function keys (F1-F4 use SS3, F5-F12 use tilde)
     ((string= key-name "f1")  (if (> mod-num 0) (format "\e[1;%dP" (1+ mod-num)) "\eOP"))
     ((string= key-name "f2")  (if (> mod-num 0) (format "\e[1;%dQ" (1+ mod-num)) "\eOQ"))
     ((string= key-name "f3")  (if (> mod-num 0) (format "\e[1;%dR" (1+ mod-num)) "\eOR"))
     ((string= key-name "f4")  (if (> mod-num 0) (format "\e[1;%dS" (1+ mod-num)) "\eOS"))
     ((string= key-name "f5")  (ghostel--csi-tilde 15 mod-num))
     ((string= key-name "f6")  (ghostel--csi-tilde 17 mod-num))
     ((string= key-name "f7")  (ghostel--csi-tilde 18 mod-num))
     ((string= key-name "f8")  (ghostel--csi-tilde 19 mod-num))
     ((string= key-name "f9")  (ghostel--csi-tilde 20 mod-num))
     ((string= key-name "f10") (ghostel--csi-tilde 21 mod-num))
     ((string= key-name "f11") (ghostel--csi-tilde 23 mod-num))
     ((string= key-name "f12") (ghostel--csi-tilde 24 mod-num))
     (t nil))))

(defun ghostel--modifier-number (mods)
  "Convert MODS string to a bitmask: shift=1, alt=2, ctrl=4."
  (let ((n 0))
    (when (string-match-p "shift" mods) (setq n (logior n 1)))
    (when (string-match-p "alt\\|meta" mods) (setq n (logior n 2)))
    (when (string-match-p "ctrl\\|control" mods) (setq n (logior n 4)))
    n))

(defun ghostel--csi-letter (letter mod-num)
  "Format CSI cursor-key sequence for LETTER with MOD-NUM modifier."
  (if (> mod-num 0)
      (format "\e[1;%d%s" (1+ mod-num) letter)
    (format "\e[%s" letter)))

(defun ghostel--csi-tilde (param mod-num)
  "Format CSI tilde sequence for PARAM with MOD-NUM modifier."
  (if (> mod-num 0)
      (format "\e[%d;%d~" param (1+ mod-num))
    (format "\e[%d~" param)))

(defun ghostel--on-user-input ()
  "Handle common state before explicit user input reaches the terminal."
  (deactivate-mark)
  (when ghostel-status-auto-acknowledge
    (ghostel-status-acknowledge))
  (when (and ghostel--readonly-fast-exit
             (memq ghostel--input-mode '(copy emacs)))
    (ghostel-readonly-exit))
  (when (and ghostel-scroll-on-input ghostel--term)
    (ghostel--anchor-window nil t)))

(defun ghostel--self-insert ()
  "Send the last typed character to the terminal."
  (interactive)
  (ghostel--on-user-input)
  (let* ((keys (this-command-keys))
         (char (aref keys (1- (length keys))))
         (str (if (and (characterp char) (< char 128))
                  (string char)
                (encode-coding-string (string char) 'utf-8))))
    (ghostel--send-string str)))

(defun ghostel--event-key-spec (event &optional meta)
  "Decode EVENT into a (KEY-NAME . MOD-STRING) cons for the key encoder.
Non-nil META adds the meta modifier unless EVENT already carries it.
Returns nil when EVENT has no encoder representation."
  (let* ((base (event-basic-type event))
         (mods (event-modifiers event))
         (mods (if (and meta (not (memq 'meta mods)))
                   (cons 'meta mods)
                 mods))
         ;; Raw C0 bytes for RET/TAB/ESC are ambiguous with C-m/C-i/C-[
         ;; and Emacs decodes them as ctrl+letter.  Treat them as the
         ;; functional key and drop the artifact ctrl modifier so Enter
         ;; encodes as CR, not as a fixterms CSI-u sequence.
         (c0-key (and (memq event '(?\r ?\t ?\e))
                      (cdr (assq event '((?\r . "return")
                                         (?\t . "tab")
                                         (?\e . "escape"))))))
         (mods (if c0-key (remq 'control mods) mods))
         (key-name (cond
                    (c0-key c0-key)
                    ;; backtab is Emacs's name for S-TAB
                    ((eq base 'backtab) "tab")
                    ;; Terminal mode sends ASCII 127 for the backspace key
                    ((and (integerp base) (= base 127)) "backspace")
                    ;; Integer base (character key).  Uppercase chords
                    ;; arrive as lowercase base + shift; restore the case
                    ;; so the encoder emits the shifted character.
                    ((integerp base)
                     (and (< base 128)
                          (string (if (and (memq 'shift mods)
                                           (<= ?a base ?z))
                                      (upcase base)
                                    base))))
                    ((eq base 'deletechar) "delete")
                    ;; Normal function key symbol
                    ((and base (symbolp base)) (symbol-name base))
                    ;; Modified return/tab/backspace/escape: event-basic-type
                    ;; returns nil but modifiers are extracted correctly.
                    ;; Strip modifier prefixes from the symbol name.
                    ((and (null base) (symbolp event))
                     (replace-regexp-in-string
                      "\\`\\(?:[CMSHs]-\\)*" "" (symbol-name event)))
                    (t nil)))
         ;; backtab needs shift added back since it's baked into the name
         (mods (if (eq base 'backtab) (cons 'shift mods) mods))
         (mod-str (mapconcat
                   #'identity
                   (delq nil
                         (mapcar (lambda (m)
                                   (pcase m
                                     ('shift "shift") ('control "ctrl")
                                     ('meta "meta") ('alt "alt")
                                     ('hyper "hyper") ('super "super")))
                                 mods))
                   ",")))
    (when key-name (cons key-name mod-str))))

(defun ghostel--send-event ()
  "Send the current key event to the terminal via the key encoder.
Routes `last-command-event' through the ghostty key encoder, which
respects terminal modes (application cursor keys, Kitty keyboard
protocol, etc.).

In TTY Emacs, `M-<key>' arrives as two events (ESC then <key>) via
`esc-map'; `last-command-event' is just <key> and has no meta bit.
Detect that case via `this-command-keys-vector' and re-inject meta."
  (interactive)
  (ghostel--on-user-input)
  (let* ((keys (this-command-keys-vector))
         (via-esc (and (> (length keys) 1) (eq (aref keys 0) 27)))
         (spec (ghostel--event-key-spec last-command-event via-esc)))
    (when spec
      (ghostel--send-encoded (car spec) (cdr spec)))))


;;; Programmatic insert forwarding

(defvar-local ghostel--inhibit-insert-forwarding nil
  "Non-nil disables insert forwarding (e.g. compilation-style runs).
Also suppresses automatic input-mode switching (point-leave, mark-activation).")

(defsubst ghostel--insert-forwarding-live-p ()
  "Non-nil in a terminal-input mode with a live process and forwarding on."
  (and (not ghostel--inhibit-insert-forwarding)
       (ghostel--terminal-input-mode-p)
       ghostel--term
       (or ghostel--pty-out-function
           (process-live-p ghostel--process))))

(defun ghostel--forward-inserts-p ()
  "Non-nil when foreign buffer edits should be intercepted."
  (and (ghostel--insert-forwarding-live-p)
       ;; Quail's preedit; its commit arrives as key events.
       (not (or (bound-and-true-p quail-translating)
                (bound-and-true-p quail-converting)))
       (not (run-hook-with-args-until-success
             'ghostel-inhibit-input-forwarding-functions))))

(defun ghostel--forward-inserts-after-change (beg end old-len)
  "Forward a foreign insertion BEG..END to the PTY and remove it from the buffer.
Text containing a line break is sent as a bracketed paste.  An edit that removed
renderer-owned text (OLD-LEN non-zero) is repaired by a full redraw after the
current command; insertions made meanwhile are dropped with it."
  (when (ghostel--forward-inserts-p)
    (cond
     ((> old-len 0) (ghostel--schedule-repair))
     (ghostel--repair-pending nil)
     ((> end beg)
      (let ((text (buffer-substring-no-properties beg end)))
        (delete-region beg end)
        (ghostel--on-user-input)
        (if (string-match-p "[\n\r]" text)
            (ghostel--paste-text text)
          (ghostel--send-string (encode-coding-string text 'utf-8))))))))

(defun ghostel--schedule-repair ()
  "Repair foreign-deleted rendered text after the current command.
Deferred so a looping deletion command can finish;
`ghostel--pending-redraw' covers a deletion made outside a command."
  (setq ghostel--repair-pending t
        ghostel--pending-redraw t)
  (add-hook 'post-command-hook #'ghostel--repair-after-command nil t))

(defun ghostel--repair-after-command ()
  "One-shot `post-command-hook' member: redraw after a foreign deletion."
  (remove-hook 'post-command-hook #'ghostel--repair-after-command t)
  (when ghostel--repair-pending
    (ghostel--redraw-now (current-buffer) t)))

(defun ghostel--sync-read-only ()
  "Set `buffer-read-only' from the terminal state.
Nil while foreign edits are intercepted (live terminal-input modes, see
`ghostel--forward-inserts-after-change') or user-editable (line mode);
t restores the read-only barrier for copy/Emacs modes,
dead terminals and compile-style buffers.  Runs
`ghostel-readonly-change-hook' when the value changes."
  (let ((ro (not (or (ghostel--insert-forwarding-live-p)
                     (eq ghostel--input-mode 'line)))))
    (unless (eq ro buffer-read-only)
      (setq buffer-read-only ro)
      (ghostel--run-hook-safely 'ghostel-readonly-change-hook))))


;;; Public input API

(defun ghostel-send-string (string &optional raw)
  "Send STRING to the terminal process in the current ghostel buffer.
Signals a `user-error' when called outside a ghostel buffer.  STRING
is passed through unchanged, including any embedded control
characters; callers are responsible for UTF-8 encoding if needed.
With RAW non-nil STRING does not count as typed: the mark, the input
mode and the scroll position of the windows stay as they are."
  (ghostel--ensure-ghostel-buffer)
  (if raw
      (ghostel--write-pty ghostel--term string)
    (ghostel--on-user-input)
    (ghostel--send-string string)))

(defun ghostel-send-key (key-name &optional mods)
  "Send KEY-NAME with optional MODS to the terminal's key encoder.
KEY-NAME is a string like \"a\", \"return\", or \"up\".  MODS is a
comma-separated modifier string like \"ctrl\" or \"shift,ctrl\", or
nil for no modifiers.  The encoder respects the terminal's current
mode (application cursor keys, Kitty keyboard protocol, etc.).

Signals a `user-error' when called outside a ghostel buffer."
  (ghostel--ensure-ghostel-buffer)
  (ghostel--on-user-input)
  (ghostel--send-encoded key-name (or mods "")))

(defun ghostel-paste-string (string)
  "Send STRING to the terminal using bracketed paste.
Signals a `user-error' when called outside a ghostel buffer.

Unlike `ghostel-send-string', this wraps STRING in bracketed paste
markers (ESC [200~ / ESC [201~) when the terminal supports bracketed
paste mode (mode 2004), so the shell treats the input as an atomic
paste rather than character-by-character typed keystrokes."
  (ghostel--ensure-ghostel-buffer)
  (ghostel--on-user-input)
  (ghostel--paste-text string))


;;; Terminal control commands (C-c prefix)

(defun ghostel-send-C-c ()
  "Send interrupt signal to the terminal.
Sends the raw byte so the tty line discipline raises SIGINT even
when the foreground program has kitty keyboard mode active."
  (interactive)
  (ghostel--on-user-input)
  (ghostel--send-string "\x03"))

(defun ghostel-send-C-z ()
  "Send suspend signal to the terminal.
Sends the raw byte so the tty line discipline raises SIGTSTP even
when the foreground program has kitty keyboard mode active."
  (interactive)
  (ghostel--on-user-input)
  (ghostel--send-string "\x1a"))

(defun ghostel-send-C-backslash ()
  "Send C-\\ (quit) to the terminal."
  (interactive)
  (ghostel--on-user-input)
  (ghostel--send-string "\x1c"))

(defun ghostel-send-C-d ()
  "Send EOF to the terminal.
Sends the raw byte so the tty line discipline sees EOF even when
the foreground program has kitty keyboard mode active."
  (interactive)
  (ghostel--on-user-input)
  (ghostel--send-string "\x04"))

(defun ghostel-send-C-g ()
  "Send \\`C-g' to the terminal.
Clears `quit-flag' which Emacs sets when \\`C-g' is pressed with
`inhibit-quit' non-nil, and deactivates the mark so the region
overlay clears the way \\`keyboard-quit' would in other buffers."
  (interactive)
  (setq quit-flag nil)
  (deactivate-mark)
  (ghostel--send-encoded "g" "ctrl"))


;;; Paste / yank

(defvar-local ghostel--yank-index 0
  "Current kill ring index for `ghostel-yank-pop'.")

(defun ghostel--decode-paste-bytes (text)
  "Return TEXT as valid Unicode for `ghostel--encode-paste'.
Re-decode raw byte runs as UTF-8 and replace anything still outside
the Unicode range with U+FFFD."
  (if (string-match-p "[^\x0-\x10ffff]" text)
      (let ((repaired (decode-coding-string
                       (if (multibyte-string-p text)
                           (encode-coding-string text 'utf-8)
                         text)
                       'utf-8)))
        (replace-regexp-in-string "[^\x0-\x10ffff]" (string #xFFFD) repaired))
    text))

(defun ghostel--paste-text (text)
  "Send TEXT to the terminal using the terminal paste encoder."
  (when text
    (ghostel--encode-paste ghostel--term (ghostel--decode-paste-bytes text))))

(defun ghostel-paste ()
  "Paste text from the Emacs kill ring into the terminal.
Uses bracketed paste mode so that shells can distinguish
pasted text from typed input."
  (interactive)
  (ghostel--on-user-input)
  (ghostel--paste-text (current-kill 0)))

(defun ghostel-yank ()
  "Yank the most recent kill into the terminal.
Use `ghostel-yank-pop' afterwards to cycle through older kills."
  (interactive)
  (setq ghostel--yank-index 0)
  (ghostel--on-user-input)
  (ghostel--paste-text (current-kill 0))
  (setq this-command 'ghostel-yank))

(defun ghostel-yank-pop ()
  "Replace the just-yanked text with the next kill ring entry.
After `ghostel-yank' or `ghostel-yank-pop', cycles through the
kill ring by erasing the previous paste and inserting the next entry.
Otherwise, browses `kill-ring' with `read-from-kill-ring' and
pastes the selected entry into the terminal."
  (interactive)
  (if (memq last-command '(ghostel-yank ghostel-yank-pop))
      (let* ((prev-text (current-kill ghostel--yank-index t))
             (prev-len (length prev-text)))
        (setq ghostel--yank-index (1+ ghostel--yank-index))
        (ghostel--on-user-input)
        ;; Erase previous paste: send backspaces
        (ghostel--write-pty ghostel--term
                            (make-string prev-len ?\x7f))
        ;; Paste the next entry
        (ghostel--paste-text (current-kill ghostel--yank-index t))
        (setq this-command 'ghostel-yank-pop))
    ;; No preceding yank: browse kill ring and paste selection
    (let ((text (read-from-kill-ring "Paste from kill ring: ")))
      (unless (string-empty-p text)
        (ghostel--on-user-input)
        (ghostel--paste-text text)))))

(defun ghostel-xterm-paste (event)
  "Forward an xterm-paste EVENT to the terminal via bracketed paste.
The default `xterm-paste' command inserts into the current buffer,
which is wrong for ghostel: the terminal renderer owns the buffer
and wipes the inserted text on the next redraw, so the shell
never sees it.  This handler extracts the pasted text from EVENT
and pushes it to the subprocess through `ghostel--paste-text'
instead.  When `xterm-store-paste-on-kill-ring' is non-nil (the
stock default), the text is also pushed onto the kill ring for
parity with `xterm-paste'."
  (interactive "e")
  (unless (eq (car-safe event) 'xterm-paste)
    (error "This command must be bound to an xterm-paste event"))
  (when-let* ((text (nth 1 event)))
    (ghostel--on-user-input)
    (when (bound-and-true-p xterm-store-paste-on-kill-ring)
      (kill-new text))
    (ghostel--paste-text text)))


;;; Drag and drop

(defun ghostel--dnd-send-files (files)
  "Send FILES, dropped on or pasted into the terminal, to its program.
`ghostel--send-files-function' receives them when set.  Otherwise their
names are pasted, quoted for the terminal's shell and followed by a space."
  (if ghostel--send-files-function
      (progn (ghostel--on-user-input)
             (funcall ghostel--send-files-function files))
    (let ((shell (ghostel--quoting-shell)))
      (ghostel-paste-string
       (concat (mapconcat (lambda (file) (ghostel-quote-file-name file shell))
                          files " ")
               " ")))))

(defun ghostel--dnd-handle-file (uri action)
  "Send the local file named by URI with `ghostel--dnd-send-files'.
Handles `dnd-protocol-alist' file drops on the ports that dispatch
drops through `special-event-map' (X11, pgtk).  A non-local URI is
ignored with a message; a drop into a terminal with neither a live
process nor `ghostel--send-files-function' opens the file with ACTION."
  (let* ((local (if (string-match-p "\\`file://[^/]" uri)
                    (dnd-get-local-file-uri uri)
                  uri))
         (file (and local (dnd-get-local-file-name local))))
    (cond ((null file)
           (message "ghostel: ignoring dropped %s (not a local file)" uri))
          ((or ghostel--send-files-function (process-live-p ghostel--process))
           (ghostel--dnd-send-files (list file)))
          (t (dnd-open-local-file local action))))
  'private)

(defun ghostel--yank-media-data (mimetype data)
  "Write clipboard DATA of MIMETYPE to a temp file and send it.
`ghostel--send-files-function' gets a file on this machine.  Otherwise the
file is created in the temp directory of the host the shell runs on, and
the shell receives its shell-quoted path followed by a space."
  (unless (or ghostel--send-files-function (process-live-p ghostel--process))
    (user-error "Terminal has no live process"))
  (let* ((ext (pcase (cadr (split-string (symbol-name mimetype) "/"))
                ("svg+xml" "svg")
                (subtype subtype)))
         (temp (let ((coding-system-for-write 'binary))
                 (make-temp-file
                  (expand-file-name "ghostel-clipboard-"
                                    (if ghostel--send-files-function
                                        temporary-file-directory
                                      (temporary-file-directory)))
                  nil (concat "." ext) data))))
    (ghostel--dnd-send-files
     (list (or (file-remote-p temp 'localname) temp)))))

(defun ghostel--drop (event)
  "Handle a drag-and-drop EVENT into the terminal.
File drops go through `ghostel--dnd-send-files', text drops paste as-is,
into the terminal shown in the event's window."
  (interactive "e")
  ;; On macOS (NS port) the event structure is:
  ;;   (drag-n-drop POSN (TYPE OPERATIONS . OBJECTS))
  ;; where (nth 2 event) carries the drop data, not the position.
  ;; Not `event-start': its posn-at-point fallback would invent a
  ;; selected-window position for a posn-less synthetic event.
  (let ((arg (nth 2 event))
        (window (posn-window (nth 1 event))))
    (when (and arg (not (eq arg 'lambda)))
      (let ((type (car arg))
            (objects (cddr arg)))
        ;; Drop events arrive with the selected window's buffer current.
        (with-current-buffer (if (windowp window)
                                 (window-buffer window)
                               (current-buffer))
          (if (eq type 'file)
              (ghostel--dnd-send-files objects)
            (ghostel-paste-string (mapconcat #'identity objects "\n"))))))))


;;; Scrollback / clearing

(defun ghostel-clear-scrollback ()
  "Clear the screen and scrollback buffer."
  (interactive)
  (when ghostel--term
    ;; CSI H = home, CSI 2 J = erase screen, CSI 3 J = erase scrollback.
    (ghostel--write-vt ghostel--term "\e[H\e[2J\e[3J")
    (setq ghostel--force-next-redraw t)
    (ghostel--invalidate)
    ;; Send form-feed to the shell so it redraws its prompt.
    (ghostel--write-pty ghostel--term "\f")))

(defun ghostel-clear ()
  "Clear the visible screen, preserving scrollback history."
  (interactive)
  (when ghostel--term
    (ghostel--write-vt ghostel--term "\e[H\e[22J")
    (setq ghostel--force-next-redraw t)
    (ghostel--invalidate)
    ;; Send form-feed to the shell so it redraws its prompt.
    (ghostel--write-pty ghostel--term "\f")))


;;; Mouse input

(defvar ghostel--mouse-press-was-selected nil
  "Non-nil if the last left-press hit an already-selected window.
Nil also when the press is the click that focused the frame.  Read
at release to tell a focus click from an interaction click.")

(defvar-local ghostel--mouse-drag-button nil
  "Button number of a forwarded press whose release is still due.
Nil when there is none.")

(defvar-local ghostel--mouse-drag-last-cell nil
  "Last (ROW . COL) forwarded as a motion event during a drag.
Used by `ghostel--mouse-drag-motion' to suppress duplicate motion
events for the same cell: libghostty is not given a `last_cell' to
deduplicate against, so without this every `mouse-movement' event
\(many per cell) would re-encode and spam the PTY.")

(defvar ghostel--mouse-drag-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-movement] #'ghostel--mouse-drag-motion)
    ;; Movement events that land on a non-text area arrive with a
    ;; prefix (e.g. [mode-line mouse-movement]).  Route those prefixes
    ;; back through this same map so a drag straying over the
    ;; mode-line/fringe/margin still resolves to the motion handler and
    ;; does not prematurely tear the drag down.
    (dolist (prefix '( mode-line header-line tab-line vertical-line
                       left-fringe right-fringe left-margin right-margin
                       right-divider bottom-divider))
      (define-key map (vector prefix) map))
    map)
  "Transient keymap active while a mouse-tracking drag is in progress.
Installed by `ghostel--mouse-begin-drag-tracking'; routes
`mouse-movement' events to `ghostel--mouse-drag-motion' so the
running program receives a live motion stream during the drag.")

(defun ghostel--posn-cell (posn)
  "Return (COL . ROW) of POSN in the terminal grid of its window.
Unlike `posn-col-row', honors buffer-local text scaling and
`display-line-numbers'.  ROW is the viewport row of POSN's buffer line,
0 in scrollback; without a buffer position (mode line, header line,
frame) it is Y divided by the line height."
  (let ((xy (posn-x-y posn))
        (win (posn-window posn))
        (pos (posn-point posn)))
    (with-selected-window (if (framep win) (frame-selected-window win) win)
      (cons (max 0 (/ (- (car xy) (line-number-display-width t))
                      (default-font-width)))
            (if pos
                (or (ghostel--viewport-row-at pos) 0)
              (/ (cdr xy) (default-line-height)))))))

(defun ghostel--mouse-button-number (event)
  "Return the ghostty mouse button number for EVENT."
  (pcase (event-basic-type event)
    ('mouse-1 1)
    ('mouse-2 3)
    ('mouse-3 2)
    (_ 0)))

(defun ghostel--mouse-mods (event)
  "Return ghostty modifier bitmask for mouse EVENT."
  (let ((mods (event-modifiers event))
        (result 0))
    (when (memq 'shift mods) (setq result (logior result 1)))
    (when (memq 'control mods) (setq result (logior result 4)))
    (when (memq 'meta mods) (setq result (logior result 2)))
    result))

(defvar mwheel-coalesce-scroll-events)
(defvar last-event-device)
(declare-function device-class "frame" (frame name))

(defvar-local ghostel--scroll-pending 0.0
  "Wheel travel in pixels not yet forwarded as a whole terminal row.")

(defun ghostel--forward-scroll-event (event button)
  "Try to forward a scroll EVENT as mouse BUTTON to the terminal.
Return non-nil if the terminal consumed the event.
Forwards in the terminal input modes, and in Emacs mode on the
alternate screen, while the program tracks the mouse."
  (when (and event
             (or (ghostel--terminal-input-mode-p)
                 (and (eq ghostel--input-mode 'emacs)
                      (ghostel-alt-screen-p)))
             (ghostel--mouse-tracking-p ghostel--term))
    (let* ((posn (event-start event))
           (col-row (ghostel--posn-cell posn))
           (delta (cdr (nth 4 event)))
           (presses 1))
      ;; Uncoalesced, every trackpad tick is its own event: accumulate
      ;; pixels and send one press per full row of travel.
      (when (and delta (not mwheel-coalesce-scroll-events)
                 ;; X11 and pgtk report a mouse notch as several rows
                 ;; of pixels with no line count.
                 (not (and (fboundp 'device-class) ; Emacs 29+
                           (eq (device-class last-event-frame
                                             last-event-device)
                               'mouse))))
        (let* ((row-px (with-selected-window (ghostel--event-window event)
                         (default-line-height)))
               (pending (+ ghostel--scroll-pending delta))
               (rows (truncate pending row-px)))
          ;; LINES is 0 for a sub-row trackpad tick, but macOS reports a notch
          ;; as one line and fewer pixels than a row when `line-spacing' is set.
          (setq presses (max (abs rows) (min 1 (or (nth 3 event) 0)))
                ghostel--scroll-pending (- pending (* rows row-px)))))
      (dotimes (_ presses)
        (ghostel--mouse-event ghostel--term
                              0  ; press
                              button
                              (cdr col-row) (car col-row)
                              (ghostel--mouse-mods event)))
      t)))

(defun ghostel--mouse-press (event)
  "Handle mouse button press EVENT for terminal mouse tracking.
Return non-nil when the event was encoded and sent to the terminal."
  (interactive "e")
  (when (ghostel--terminal-input-mode-p)
    (select-window (posn-window (event-start event)))
    (let* ((posn (event-start event))
           (col-row (ghostel--posn-cell posn))
           (col (car col-row))
           (row (cdr col-row))
           (sent (ghostel--mouse-event ghostel--term
                                       0  ; press
                                       (ghostel--mouse-button-number event)
                                       row col
                                       (ghostel--mouse-mods event))))
      (when sent
        ;; Emacs only emits `mouse-movement' events while `track-mouse'is non-nil,
        ;; and coalesces a drag into a single `drag-mouse-N' event at release.
        ;; To give the running program a live motion stream during the drag,
        ;; start tracking after libghostty accepts the press.
        (ghostel--mouse-begin-drag-tracking event))
      sent)))

(defun ghostel--mouse-begin-drag-tracking (event)
  "Arm live motion forwarding for a drag started by EVENT.
Records the held button, enables Emacs motion events by setting the variable
`track-mouse', and installs `ghostel--mouse-drag-map' as a transient map so
each intermediate `mouse-movement' event is forwarded to the terminal by
`ghostel--mouse-drag-motion'.  The map stays active across motion and scroll
events; any other event ends the drag, normally the button release.  The
button stays recorded for the release handler."
  (setq ghostel--mouse-drag-button (ghostel--mouse-button-number event)
        ghostel--mouse-drag-last-cell nil)
  (let ((old-track-mouse track-mouse))
    (setq track-mouse 'dragging)
    (set-transient-map
     ghostel--mouse-drag-map
     (lambda ()
       (or (eq this-command 'ghostel--mouse-drag-motion)
           ;; Wheel ticks, which Emacs may also report as buttons 4-7,
           ;; and the `touch-end' that closes a scroll gesture.
           (memq (event-basic-type last-command-event)
                 '( wheel-up wheel-down wheel-left wheel-right
                    mouse-4 mouse-5 mouse-6 mouse-7 touch-end))))
     (lambda () (setq track-mouse old-track-mouse)))))

(defun ghostel--mouse-drag-motion (event)
  "Forward mouse-movement EVENT as a motion event during a drag.
Bound in `ghostel--mouse-drag-map' while a drag is in progress.
Labels the motion with the button recorded at press time
\(`mouse-movement' events carry no button) and skips events that stay
within the same cell so the PTY is not flooded with redundant motion."
  (interactive "e")
  (when ghostel--mouse-drag-button
    (let* ((posn (event-start event))
           (col-row (ghostel--posn-cell posn))
           (col (car col-row))
           (row (cdr col-row)))
      (unless (equal (cons row col) ghostel--mouse-drag-last-cell)
        (setq ghostel--mouse-drag-last-cell (cons row col))
        (ghostel--mouse-event ghostel--term
                              2  ; motion
                              ghostel--mouse-drag-button
                              row col
                              (ghostel--mouse-mods event))))))

(defun ghostel--mouse-release (event)
  "Handle mouse button release EVENT for terminal mouse tracking.
Return non-nil when the event was encoded and sent to the terminal."
  (interactive "e")
  ;; A forwarded press gets its release in any input mode.
  (when (or (prog1 ghostel--mouse-drag-button
              (setq ghostel--mouse-drag-button nil))
            (ghostel--terminal-input-mode-p))
    (let* ((posn (event-end event))
           (col-row (ghostel--posn-cell posn))
           (col (car col-row))
           (row (cdr col-row)))
      (ghostel--mouse-event ghostel--term
                            1  ; release
                            (ghostel--mouse-button-number event)
                            row col
                            (ghostel--mouse-mods event)))))

(defun ghostel--mouse-drag (event)
  "Handle drag-end EVENT as a button release for terminal mouse tracking.
A `drag-mouse-N' event is only delivered at the *end* of a drag, so it marks
the button release.  Live motion during the drag is streamed separately by
`ghostel--mouse-drag-motion'; this handler's job is to complete the protocol
with a release at the final position.  (Sending a release rather than a motion
also matters for DEC mode 1000, which reports releases but never motion.)
Return non-nil when the event was encoded and sent to the terminal."
  (interactive "e")
  ;; A forwarded press gets its release in any input mode.
  (when (or (prog1 ghostel--mouse-drag-button
              (setq ghostel--mouse-drag-button nil))
            (ghostel--terminal-input-mode-p))
    (let* ((posn (event-end event))
           (col-row (ghostel--posn-cell posn))
           (col (car col-row))
           (row (cdr col-row)))
      (ghostel--mouse-event ghostel--term
                            1  ; release
                            (ghostel--mouse-button-number event)
                            row col
                            (ghostel--mouse-mods event)))))

(defun ghostel-mouse-press-or-copy-mode (event)
  "Forward EVENT to the terminal, or hand off to `mouse-drag-region'.
When terminal input consumes the press, forwards it to the program.
Otherwise, active focus-only clicks are consumed before Emacs can move
point; interaction clicks hand off to `mouse-drag-region'.  Records in
`ghostel--mouse-press-was-selected' whether the window was already
selected, in an already-focused frame, before focusing it, for
`ghostel-mouse-release-or-set-point'."
  (interactive "e")
  (let* ((win (posn-window (event-start event)))
         (frame (window-frame win))
         ;; First press since the frame gained focus, or press dispatched
         ;; before the focus-in (nil, not `unknown'): a focus click.
         (refocused (or (frame-parameter frame 'ghostel--frame-refocused)
                        (null (frame-focus-state frame)))))
    (set-frame-parameter frame 'ghostel--frame-refocused nil)

    (setq ghostel--mouse-press-was-selected
          (and (eq win (selected-window)) (not refocused)))
    (select-window win)
    (let ((active (and ghostel-mouse-drag-input-mode
                       (eq ghostel--input-mode 'semi-char))))
      (unless (or (ghostel--mouse-press event)
                  (and active (not ghostel--mouse-press-was-selected)))
        ;; Do not call `mouse-drag-region' for focus-only clicks: it may
        ;; move point while preparing click/drag handling.
        ;; `mouse-drag-region' activates the mark mid-drag; the release
        ;; handler picks the input mode.  `ghostel--mark-activated' ignores
        ;; activations made under the mouse handlers, so the hook stays out of it.
        (mouse-drag-region event)))))

(defun ghostel-mouse-release-or-set-point (event &optional promote-to-region)
  "Forward EVENT to the terminal, or set point / switch input mode.
Without terminal mouse input, sets point (PROMOTE-TO-REGION keeps
the word/line selection of a multi-click) and, in semi-char mode,
switches to `ghostel-mouse-drag-input-mode' after a multi-click or
a single click in an already-selected window.  A single click that
only focuses a previously-unselected window or frame instead preserves
the pre-click view and stays in semi-char (skipped when
`ghostel-mouse-drag-input-mode' is nil)."
  (interactive "e\np")
  (let ((active (and ghostel-mouse-drag-input-mode
                     (eq ghostel--input-mode 'semi-char))))
    (cond
     ((ghostel--mouse-release event))
     ;; Focus-only clicks must not move point; the saved window view is
     ;; what the user clicked back to inspect.
     ((and active
           (= (event-click-count event) 1)
           (not ghostel--mouse-press-was-selected))
      (deactivate-mark))
     ;; Multi-click, or a single click in an already-selected window: set
     ;; point/selection, then freeze (a focus click never reaches here).
     (t
      (mouse-set-point event promote-to-region)
      (when active
        (ghostel--enter-readonly-input-mode ghostel-mouse-drag-input-mode))))))

(defun ghostel-mouse-drag-or-set-region (event)
  "Forward EVENT to the terminal, or hand off to `mouse-set-region'.
Companion to `ghostel-mouse-press-or-copy-mode' for the left-button
drag event.  Without terminal mouse input, defers to Emacs's
standard drag handler so the selection survives release; without
this, `mouse-drag-track's exit hook deactivates the mark and our
intercept keeps `mouse-set-region' from re-establishing the region.
When the buffer is in semi-char mode, switches input mode once the
region is set to the mode configured in `ghostel-mouse-drag-input-mode'.
An empty drag (a click that wiggled into a drag event without selecting
anything) is dispatched to `ghostel-mouse-release-or-set-point',
so a focus click stays in semi-char like a plain click."
  (interactive "e")
  (cond
   ((ghostel--mouse-drag event))
   ;; An empty drag selected nothing: the wiggle was really a click
   ((eq (posn-point (event-start event))
        (posn-point (event-end event)))
    (ghostel-mouse-release-or-set-point event))
   (t
    (mouse-set-region event)
    (when (eq ghostel--input-mode 'semi-char)
      (ghostel--enter-readonly-input-mode ghostel-mouse-drag-input-mode)))))

(defun ghostel-mouse-down-2-or-noop (event)
  "Offer middle-button press EVENT to the terminal.
If the terminal does not consume it, do nothing; the matching
release handler is responsible for primary-selection paste."
  (interactive "e")
  (ghostel--mouse-press event))

(defun ghostel-mouse-paste-primary-or-release (event)
  "Forward EVENT to the terminal, or paste the primary selection.
Selects the click's window first so a middle-click into an
unfocused ghostel window pastes into that terminal, not whichever
buffer happened to be current.  When terminal mouse input consumes
the event, behaves like `ghostel--mouse-release'.  Otherwise pastes
the X primary selection at the live cursor via `ghostel--paste-text',
which uses bracketed paste when the terminal has DEC 2004 enabled.
When in copy or Emacs mode and `ghostel-readonly-fast-exit' is
non-nil, exits to the prior input mode first so the paste lands at
the prompt."
  (interactive "e")
  (select-window (posn-window (event-start event)))
  (unless (ghostel--mouse-release event)
    (let ((text (gui-get-primary-selection)))
      (when (and text (not (string-empty-p text)))
        (ghostel--on-user-input)
        (ghostel--paste-text text)))))


;;; Mode line

(defvar ghostel--password-mode-p)         ; forward decls; defined below.
(defvar ghostel--password-handled-cursor) ;

(defvar-local ghostel--mode-line-tag nil
  "Current input-mode label rendered in `mode-line-process'.
String like \":Char\" / \":Line\" / \":Copy\" / \":Emacs\", or
nil for semi-char.  Composed with the other parts by
`ghostel--mode-line-refresh'.")

(defun ghostel--mode-line-tag-mouse-exit (event)
  "Mouse-1 handler on the input-mode mode-line tag.
EVENT is the mouse event that triggered the click.  Read-only modes return
to the pre-readonly mode; char and line modes return to semi-char."
  (interactive "e")
  (with-selected-window (posn-window (event-start event))
    (pcase ghostel--input-mode
      ((or 'copy 'emacs) (ghostel-readonly-exit))
      ((or 'char 'line)  (ghostel-semi-char-mode)))))

(defvar ghostel--mode-line-tag-mouse-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'ghostel--mode-line-tag-mouse-exit)
    map)
  "Keymap attached to the input-mode tag in `mode-line-process'.")

(defun ghostel--mode-line-tag-help-echo-text (mode)
  "Return current help-echo text for the input MODE mode-line tag.
MODE is one of `char', `line', `copy', `emacs'."
  (substitute-command-keys
   (pcase mode
     ('char
      "Ghostel char-mode: \\<ghostel-char-mode-map>\\[ghostel-semi-char-mode] or mouse-1 to exit")
     ('line
      "Ghostel line-mode: \\<ghostel-line-mode-map>\\[ghostel-semi-char-mode] or mouse-1 to exit")
     ((or 'copy 'emacs)
      (let ((name (if (eq mode 'copy) "copy" "emacs"))
            (exit (if ghostel--readonly-fast-exit
                      "\\`q' / \\`C-g' / mouse-1 to exit"
                    "\\<ghostel-mode-map>\\[ghostel-semi-char-mode] or mouse-1 to exit")))
        (format "Ghostel %s-mode: %s" name exit))))))

(defun ghostel--mode-line-tag-make (mode label)
  "Return LABEL propertized as a clickable mode-line tag for MODE."
  (propertize label
              'help-echo (lambda (window &rest _)
                           (with-current-buffer (window-buffer window)
                             (ghostel--mode-line-tag-help-echo-text mode)))
              'mouse-face 'mode-line-highlight
              'local-map ghostel--mode-line-tag-mouse-map))

(defun ghostel--mode-line-refresh ()
  "Recompute `mode-line-process' from the input-mode tag, spinner and status.
A single active component is used directly, several form a list.
Skips `force-mode-line-update' when the composed value is unchanged."
  (let* ((parts (delq nil
                      (list ghostel--mode-line-tag
                            ;; A symbol leading the composed list would make
                            ;; it a (SYMBOL THEN ELSE) conditional.
                            (and ghostel--spinner-active
                                 '("" spinner--mode-line-construct))
                            ;; A bare string value is shown literally, a list
                            ;; element gets %-processed; a list keeps "%%" uniform.
                            (and ghostel--mode-line-status
                                 (list ghostel--mode-line-status))
                            (and ghostel--password-mode-p
                                 (ghostel-fit-glyphs
                                  (propertize " 🔒Password" 'face 'warning)
                                  'mode-line)))))
         (new-val (pcase parts
                    ('() nil)
                    (`(,only) only)
                    (_ parts))))
    (unless (equal new-val mode-line-process)
      (setq mode-line-process new-val)
      (force-mode-line-update))))


;;; Input modes - state helpers

(defvar-local ghostel--saved-cursor-type nil
  "Saved `cursor-type' before entering a read-only mode.")

(defvar-local ghostel--saved-hl-line-mode nil
  "Non-nil if line highlighting was active when `ghostel-mode' suppressed it.
Covers both `global-hl-line-mode' and buffer-local `hl-line-mode'.")

(defun ghostel--enter-readonly-state ()
  "Common setup when entering copy or Emacs mode.
Saves the cursor style and re-enables `hl-line-mode' if it was
suppressed.  Does NOT cancel the redraw timer — that is the
caller's job when freezing."
  (ghostel--cursor-blink-stop)
  (setq ghostel--saved-cursor-type cursor-type)
  (setq cursor-type (default-value 'cursor-type))
  (when ghostel--saved-hl-line-mode
    (hl-line-mode 1))
  (add-hook 'pre-redisplay-functions #'ghostel--fake-cursor-update nil t))

(defun ghostel--leave-readonly-state ()
  "Common teardown when leaving copy or Emacs mode.
Restores the cursor style, deactivates the mark, and disables
`hl-line-mode' again."
  (remove-hook 'pre-redisplay-functions #'ghostel--fake-cursor-update t)
  (ghostel--fake-cursor-clear)
  (setq cursor-type ghostel--saved-cursor-type)
  (deactivate-mark)
  (when ghostel--saved-hl-line-mode
    (hl-line-mode -1)))

(defun ghostel--freeze-terminal ()
  "Cancel the redraw timer so new output stops updating the buffer."
  (when ghostel--redraw-timer
    (cancel-timer ghostel--redraw-timer)
    (setq ghostel--redraw-timer nil)))

(defvar-local ghostel--fake-cursor-overlay nil
  "Overlay rendering the hint cursor in copy and Emacs modes.
See `ghostel-readonly-fake-cursor'.")

(defun ghostel--fake-cursor-style ()
  "Resolve `cursor-in-non-selected-windows' to `hollow', `box', or nil.
Honours the variable's full range: nil returns nil; t derives
from `ghostel--saved-cursor-type' with box variants becoming
hollow; hollow and box pass through; bar and hbar fall back to
hollow."
  (pcase cursor-in-non-selected-windows
    ('nil nil)
    ('t (pcase ghostel--saved-cursor-type
          ('nil nil)
          (_ 'hollow)))
    ('hollow 'hollow)
    ((or 'box `(box . ,_)) 'box)
    (_ 'hollow)))

(defun ghostel--fake-cursor-clear ()
  "Delete the hint cursor overlay if any."
  (when ghostel--fake-cursor-overlay
    (delete-overlay ghostel--fake-cursor-overlay)
    (setq ghostel--fake-cursor-overlay nil)))

(defun ghostel--fake-cursor-update (&optional _window)
  "Refresh the hint cursor overlay.
Draws an overlay at the live terminal cursor position when in
copy or Emacs mode, point is somewhere other than the live cursor,
and `ghostel-readonly-fake-cursor' is non-nil with a non-nil
resolved style.  Otherwise clears the overlay.

Accepts an optional unused WINDOW argument so it can serve as a
`pre-redisplay-functions' entry."
  (let ((style (and ghostel-readonly-fake-cursor
                    (memq ghostel--input-mode '(copy emacs))
                    (ghostel--fake-cursor-style)))
        (pos ghostel--cursor-char-pos))
    (cond
     ((or (null style) (null pos) (= pos (point)))
      (ghostel--fake-cursor-clear))
     (t
      (let* ((face (if (eq style 'box)
                       'ghostel-fake-cursor-box
                     'ghostel-fake-cursor))
             (eol (or (= pos (point-max))
                      (= pos (save-excursion
                               (goto-char pos)
                               (line-end-position)))))
             (ov (or ghostel--fake-cursor-overlay
                     (let ((new (make-overlay 1 1 nil t nil)))
                       (overlay-put new 'priority 100)
                       (setq ghostel--fake-cursor-overlay new)))))
        (cond
         (eol
          (move-overlay ov pos pos)
          (overlay-put ov 'face nil)
          (overlay-put ov 'after-string
                       (propertize " " 'face face)))
         (t
          (move-overlay ov pos (1+ pos))
          (overlay-put ov 'after-string nil)
          (overlay-put ov 'face face))))))))


;;; Input mode switching commands

(defun ghostel--leave-input-mode (&optional discard)
  "Leave the current input mode for semi-char mode; return non-nil if left.
DISCARD non-nil leaves line mode without writing to or redrawing the
terminal, dropping pending input."
  (setq ghostel--line-mode-paused nil)
  (unless (eq ghostel--input-mode 'semi-char)
    (pcase ghostel--input-mode
      ('copy  (ghostel--leave-readonly-state))
      ('emacs (ghostel--leave-readonly-state))
      ('line  (ghostel--line-mode-teardown discard)))
    (setq ghostel--char-mode-override-active nil)
    (setq ghostel--input-mode 'semi-char)
    ;; Undo what `ghostel--shield-line-spacing' did for line mode.
    (when (eql line-spacing 0)
      (setq line-spacing nil)
      (ghostel--shield-line-spacing))
    (ghostel--sync-read-only)
    (use-local-map ghostel-semi-char-mode-map)
    (setq ghostel--mode-line-tag nil)
    (ghostel--mode-line-refresh)
    t))

(defun ghostel-semi-char-mode ()
  "Switch to semi-char mode — the default terminal input mode.
Most keys are sent to the terminal; keys in
`ghostel-keymap-exceptions' pass through to Emacs."
  (interactive)
  (ghostel--ensure-ghostel-buffer)
  (when (and (ghostel--leave-input-mode) ghostel--term)
    (deactivate-mark)  ; A region left active would grow with point.
    ;; Snap the window to the live viewport so the user lands back at the
    ;; prompt after exiting copy/emacs/line.  FORCE so a deliberate switch
    ;; wins over any `ghostel-inhibit-anchor-functions' roaming veto.
    (goto-char (point-max))
    (ghostel--anchor-window nil t)
    (setq ghostel--force-next-redraw t)
    (ghostel--invalidate)))

(defun ghostel-char-mode ()
  "Switch to char mode — send all keys to the terminal.
Even keys listed in `ghostel-keymap-exceptions' (\\`C-c', \\`C-x',
\\`C-h', \\`M-x', …) are sent to the terminal.
\\<ghostel-char-mode-map>The only way to exit is
\\[ghostel-semi-char-mode]."
  (interactive)
  (ghostel--ensure-ghostel-buffer)
  ;; A manual mode switch cancels an armed line-mode resume.
  (setq ghostel--line-mode-paused nil)
  (unless (eq ghostel--input-mode 'char)
    (ghostel--leave-input-mode)
    (setq ghostel--input-mode 'char)
    ;; Route char mode through `emulation-mode-map-alists' so it
    ;; overrides minor-mode keymaps (without this, a minor mode that
    ;; binds a prefix like \\`C-c' would steal those keys before
    ;; `ghostel-char-mode-map' got a chance).
    (setq ghostel--char-mode-override-active t)
    (use-local-map ghostel-char-mode-map)
    (setq ghostel--mode-line-tag (ghostel--mode-line-tag-make 'char ":Char"))
    (ghostel--mode-line-refresh)
    (when ghostel--term
      (deactivate-mark)  ; A region left active would grow with point.
      ;; FORCE: a deliberate switch wins over any roaming veto.
      (goto-char (point-max))
      (ghostel--anchor-window nil t)
      (setq ghostel--force-next-redraw t)
      (ghostel--invalidate))
    (message "Char mode (%s to exit)"
             (substitute-command-keys
              "\\<ghostel-char-mode-map>\\[ghostel-semi-char-mode]"))))

(defvar-local ghostel--pre-readonly-mode nil
  "Input mode to restore when exiting a read-only mode.
Set on entry to copy or Emacs mode from a non-read-only mode and
cleared on exit, so switching between the two keeps it.")

(defvar-local ghostel--readonly-exit-function nil
  "When non-nil, `ghostel-readonly-exit' calls this instead of the default restore.
The function is responsible for the full post-exit state (input mode, keymap,
read-only flag, mode line, redraw).  Set in compilation-style compile buffers,
whose exit must restore the view keymap rather than a terminal input mode.")

(defun ghostel--readonly-keymap ()
  "Return the keymap to use for the current read-only mode."
  (if ghostel--readonly-fast-exit
      ghostel-readonly-fast-exit-mode-map
    ghostel-readonly-mode-map))

(defun ghostel--enter-readonly-input-mode (spec)
  "Enter the read-only input mode SPEC names.
`copy' and `emacs' enter that mode directly; `default' follows
`ghostel-readonly-default-mode'; nil is a no-op."
  (pcase (if (eq spec 'default) ghostel-readonly-default-mode spec)
    ('copy  (ghostel-copy-mode))
    ('emacs (ghostel-emacs-mode))))

(defun ghostel-readonly-enter (&optional sticky)
  "Enter the read-only mode configured in `ghostel-readonly-default-mode'.
STICKY (the prefix argument) is passed to that mode's command."
  (interactive "P")
  (ghostel--ensure-ghostel-buffer)
  (if (eq ghostel-readonly-default-mode 'emacs)
      (ghostel-emacs-mode sticky)
    (ghostel-copy-mode sticky)))

(defun ghostel--readonly-entry-message (mode)
  "Return the message shown on entering read-only MODE."
  (let ((head (if (eq mode 'copy) "Copy mode:" "Emacs mode: terminal live,"))
        (semi-char (substitute-command-keys "\\[ghostel-semi-char-mode]")))
    (cond (ghostel--readonly-fast-exit
           (format "%s press any printable key to exit" head))
          ((eq mode 'copy)
           (format "%s %s or %s to exit" head
                   (substitute-command-keys "\\[ghostel-copy-mode]") semi-char))
          (t (format "%s %s to exit" head semi-char)))))

(defun ghostel--enter-readonly (mode freeze label &optional sticky)
  "Enter or transition between read-only modes.
MODE is `copy' or `emacs'.  FREEZE non-nil pauses live terminal
output (copy mode); nil keeps it streaming (Emacs mode).  LABEL is
the `mode-line-process' tag.  STICKY non-nil enters with fast exit
off, or toggles fast exit when already in a read-only mode."
  ;; A manual mode switch cancels an armed line-mode resume.
  (setq ghostel--line-mode-paused nil)
  (let* ((from ghostel--input-mode)
         (readonly-p (memq from '(copy emacs))))
    ;; Track the last non-read-only mode so a later exit returns to it.
    ;; Line mode is stateful and not safely resumable — fall back
    ;; to semi-char when exiting copy or Emacs in that case.
    (unless readonly-p
      (setq ghostel--pre-readonly-mode
            (if (eq from 'line) 'semi-char from)))
    (setq ghostel--readonly-fast-exit
          (cond ((not readonly-p) (and (not sticky) ghostel-readonly-fast-exit))
                (sticky (not ghostel--readonly-fast-exit))
                (t ghostel--readonly-fast-exit)))
    (unless readonly-p
      (pcase from
        ('line (ghostel--line-mode-teardown)
               (ghostel--enter-readonly-state))
        (_     (ghostel--enter-readonly-state)))
      (setq ghostel--char-mode-override-active nil))
    (when (or (not readonly-p) sticky)
      (message "%s" (ghostel--readonly-entry-message mode)))
    (if freeze
        (ghostel--freeze-terminal)
      ;; Live mode: the redraw timer must be running so output keeps
      ;; flowing.  `--invalidate' restarts it if a previous freeze
      ;; cancelled it.
      (when ghostel--term
        (ghostel--invalidate)))
    (setq ghostel--input-mode mode)
    (ghostel--sync-read-only)
    (use-local-map (ghostel--readonly-keymap))
    (setq ghostel--mode-line-tag (ghostel--mode-line-tag-make mode label))
    (ghostel--mode-line-refresh)
    (ghostel--fake-cursor-update)
    (run-hooks 'ghostel-readonly-enter-hook)))

(defun ghostel-emacs-mode (&optional sticky)
  "Toggle Emacs mode — read-only buffer with the terminal still running.
The terminal keeps running and scrollback keeps growing.
The buffer is read-only, so standard Emacs commands like `isearch', `occur',
`C-SPC' / `M-w', and regular navigation all work unmodified over the entire
materialised scrollback.  While point sits on the live terminal cursor the
window follows new output.
Moving point off the cursor stops scrolling until point returns to the cursor.
When already in Emacs mode this exits read-only mode.
With prefix argument STICKY, enter with `ghostel-readonly-fast-exit'
off; already in Emacs mode, toggle fast exit instead of exiting."
  (interactive "P")
  (ghostel--ensure-ghostel-buffer)
  (if (and (eq ghostel--input-mode 'emacs) (not sticky))
      (ghostel-readonly-exit)
    (ghostel--enter-readonly 'emacs nil ":Emacs" sticky)))

(defun ghostel-copy-mode (&optional sticky)
  "Enter copy mode for selecting and copying terminal text.
Freezes the terminal (live output is paused) and makes the buffer
read-only.  Standard Emacs navigation, search, and marking work
across the full scrollback.  When `ghostel-readonly-fast-exit' is
non-nil press \\`q' or \\[ghostel-readonly-exit] to exit; exiting
returns to the input mode active before entering read-only mode.
With prefix argument STICKY, enter with `ghostel-readonly-fast-exit'
off; already in copy mode, toggle fast exit instead of exiting."
  (interactive "P")
  (ghostel--ensure-ghostel-buffer)
  (if (and (eq ghostel--input-mode 'copy) (not sticky))
      (ghostel-readonly-exit)
    (ghostel--enter-readonly 'copy t ":Copy" sticky)))

(defun ghostel--mark-activated ()
  "Switch input mode when the region becomes active in semi-char mode.
On buffer-local `activate-mark-hook'; the keyboard analog of
`ghostel-mouse-drag-or-set-region'.  Runs after the activating
command set the region, so the selection survives the switch."
  ;; Mouse gestures pick the input mode in the mouse handlers themselves; the
  ;; command loop can finalize their (often empty) mark activation after the
  ;; handler has returned, so gate on the originating command rather than a
  ;; dynamic binding the activation outlives.
  (when (and (not (memq this-command '(ghostel-mouse-press-or-copy-mode
                                       ghostel-mouse-release-or-set-point
                                       ghostel-mouse-drag-or-set-region)))
             (eq ghostel--input-mode 'semi-char)
             (not ghostel--inhibit-insert-forwarding))
    (ghostel--enter-readonly-input-mode ghostel-mark-activation-input-mode)))

(defun ghostel-maybe-leave-input (&rest _)
  "Leave semi-char for `ghostel-point-leave-input-mode' if point left the input.
A no-op unless, in semi-char mode, point has moved off the live terminal
cursor (`ghostel--pos-on-cursor-p', so `point-max' counts as on it).
Wired into `isearch-mode-end-hook' and `minibuffer-exit-hook'.
Add it to other jump commands as a hook or `:after' advice (see the README)."
  (interactive)
  (when (and ghostel-point-leave-input-mode
             (eq ghostel--input-mode 'semi-char)
             (not ghostel--inhibit-insert-forwarding)
             ghostel--term
             ghostel--cursor-char-pos
             (not executing-kbd-macro)
             (not (ghostel--pos-on-cursor-p (point))))
    (ghostel--enter-readonly-input-mode ghostel-point-leave-input-mode)))

(defun ghostel-readonly-exit ()
  "Exit copy or Emacs mode and return to the mode active before entry."
  (interactive)
  (setq quit-flag nil)
  (when (memq ghostel--input-mode '(copy emacs))
    (let ((target (or ghostel--pre-readonly-mode 'semi-char)))
      (setq ghostel--pre-readonly-mode nil)
      (if ghostel--readonly-exit-function
          (funcall ghostel--readonly-exit-function)
        (deactivate-mark)  ; A region left active would grow with point.
        ;; Return to the live viewport before reenabling terminal input.
        (goto-char (point-max))
        (setq ghostel--force-next-redraw t)
        (pcase target
          ('char (ghostel-char-mode))
          (_     (ghostel-semi-char-mode)))
        (ghostel--adjust-size (selected-window) t)
        (ghostel--anchor-window nil t)
        (ghostel-force-redraw)))
    (message "Read-only mode exited")))

(defun ghostel-readonly-exit-and-clear ()
  "Exit read-only mode and clear the scrollback."
  (interactive)
  (ghostel-readonly-exit)
  (ghostel-clear-scrollback))

(defun ghostel-readonly-exit-and-send ()
  "Exit read-only mode and send the triggering key to the terminal."
  (interactive)
  (let ((custom-exit ghostel--readonly-exit-function))
    (ghostel-readonly-exit)
    (when (and ghostel--term (not custom-exit))
      (ghostel--self-insert))))

(defun ghostel-readonly-RET-or-exit-and-send ()
  "Open the link at point, or exit read-only mode and send RET.
Bound to RET / `<return>' in `ghostel-readonly-fast-exit-mode-map'
so RET behaves like other input keys when fast exit is on: a press
at a hyperlink opens the link and exits read-only mode, while a
press anywhere else exits and forwards a CR to the terminal."
  (interactive)
  (if-let* ((url (ghostel--uri-at-pos (point))))
      ;; Capture URL before exiting: `ghostel-readonly-exit' moves
      ;; point to `point-max', and opening a file:// or fileref:
      ;; link switches the current buffer.
      (progn
        (ghostel-readonly-exit)
        (ghostel--open-link url))
    (let ((custom-exit ghostel--readonly-exit-function))
      (ghostel-readonly-exit)
      (when (and ghostel--term (not custom-exit))
        (ghostel--send-encoded "return" "")))))

(defun ghostel-readonly-end-of-buffer ()
  "Move to the bottom of the buffer (current viewport) in read-only mode."
  (interactive)
  (goto-char (point-max))
  (skip-chars-backward " \t\n")
  (when (and ghostel--cursor-char-pos
             (<= ghostel--cursor-char-pos (point-max))
             (> ghostel--cursor-char-pos (point)))
    (goto-char ghostel--cursor-char-pos)))

;; Let isearch treat this as the buffer-end motion command.
(put 'ghostel-readonly-end-of-buffer 'isearch-motion
     (cons (lambda () (goto-char (point-max)) (recenter -1 t)) 'backward))

(defun ghostel-readonly-end-of-line ()
  "Move to the last non-whitespace character on the line."
  (interactive)
  (end-of-line)
  (skip-chars-backward " \t"))


;;; Copying text

(defun ghostel--filter-soft-wraps (text)
  "Remove newlines from TEXT that were inserted by soft line wrapping.
These are newlines with the `ghostel-wrap' text property."
  (let ((chunks nil)
        (chunk-start 0)
        (pos 0)
        (len (length text)))
    (while (< pos len)
      (when (and (eq (aref text pos) ?\n)
                 (get-text-property pos 'ghostel-wrap text))
        (when (< chunk-start pos)
          (push (substring text chunk-start pos) chunks))
        (setq chunk-start (1+ pos)))
      (setq pos (1+ pos)))
    (when (< chunk-start len)
      (push (substring text chunk-start len) chunks))
    (string-join (nreverse chunks))))

(defun ghostel--clean-copy-text (text)
  "Clean TEXT for copying: remove soft-wrap newlines, strip trailing whitespace."
  (let* ((unwrapped (ghostel--filter-soft-wraps text))
         (lines (split-string unwrapped "\n"))
         (trimmed (mapcar (lambda (line) (string-trim-right line)) lines)))
    (mapconcat #'identity trimmed "\n")))

(defun ghostel--filter-buffer-substring (beg end delete)
  "Filter Ghostel buffer text between BEG and END for copying.
DELETE has the same meaning as in `filter-buffer-substring'."
  (ghostel--clean-copy-text
   (funcall (default-value 'filter-buffer-substring-function) beg end delete)))

(defun ghostel-readonly-copy ()
  "Copy the selected region.
Soft-wrapped newlines are removed and trailing whitespace is
stripped so the copied text matches the original terminal content.
When `ghostel-readonly-fast-exit' is non-nil, also exits read-only mode."
  (interactive)
  (when (use-region-p)
    (kill-ring-save (region-beginning) (region-end)))
  (when ghostel--readonly-fast-exit
    (ghostel-readonly-exit)))

(defun ghostel-copy-all ()
  "Copy the entire scrollback buffer to the kill ring."
  (interactive)
  (when ghostel--term
    (let ((text (ghostel--copy-all-text ghostel--term)))
      (when (and text (> (length text) 0))
        (kill-new text)
        (message "Copied %d characters to kill ring" (length text))))))


;;; Prompt and cursor-state queries

(defun ghostel--regex-prompt-end (pos)
  "Return position past the prompt prefix on POS's line, or nil.
Matches `ghostel-prompt-regexp' anchored at BOL of POS's line.
Returns nil when the regexp is nil or doesn't match, or when the line
continues a soft-wrapped row."
  (when ghostel-prompt-regexp
    (save-excursion
      (goto-char pos)
      (let ((bol (line-beginning-position))
            (eol (line-end-position)))
        (goto-char bol)
        (when (and (or (bobp)
                       (not (get-text-property (1- bol) 'ghostel-wrap)))
                   (looking-at ghostel-prompt-regexp))
          (let ((end (match-end 0)))
            (and (<= end eol) end)))))))

(defun ghostel--cursor-row-input-start ()
  "Return the input start after a detected prompt on the cursor row, or nil.
The prompt ends at the rightmost OSC 133 `ghostel-prompt' char before the
cursor; without one, `ghostel-prompt-regexp' is consulted.  The result
never lies past the cursor: the regexp's trailing blanks can run over
padding that precedes a right prompt or border."
  (when-let* ((cursor-pos ghostel--cursor-char-pos))
    (let ((row-start (save-excursion
                       (goto-char cursor-pos)
                       (line-beginning-position)))
          (pos cursor-pos))
      (while (and (> pos row-start)
                  (not (get-text-property (1- pos) 'ghostel-prompt)))
        (setq pos (1- pos)))
      (if (> pos row-start)
          pos
        (when-let* ((end (ghostel--regex-prompt-end cursor-pos)))
          (min end cursor-pos))))))

(defun ghostel-input-start-point ()
  "Return the buffer position where the current input begins.
The cursor's buffer position is the source of truth — whatever the
terminal has written sits before it, and user input goes after.
When `ghostel--cursor-char-pos' is nil (no live terminal, or
cursor not yet positioned), fall back to the rightmost
`ghostel-prompt' text-property character.  When the cursor IS
available and the cursor's row carries `ghostel-prompt' characters
\(OSC 133 shell integration), return the position right after the
last contiguous `ghostel-prompt' char on that row.  Without the
prop, consult `ghostel-prompt-regexp' as a fallback; if neither
detects a prompt, return the cursor position itself.  Returns nil
when nothing can locate a position (no cursor and no detection)."

  (let ((cursor-pos ghostel--cursor-char-pos))
    (cond
     (cursor-pos
      (or (ghostel--cursor-row-input-start) cursor-pos))
     (t
      ;; No live terminal - fall back to the OSC 133 walk-back so the helper
      ;; stays useful in unit tests that exercise prompt markers in isolation.
      (let ((pos (point-max))
            (pmin (point-min)))
        (while (and (> pos pmin)
                    (not (get-text-property (1- pos) 'ghostel-prompt)))
          (setq pos (1- pos)))
        (when (and (> pos pmin)
                   (get-text-property (1- pos) 'ghostel-prompt))
          pos))))))

(defun ghostel-beginning-of-input-or-line ()
  "Move point to the start of input on a prompt row, else `beginning-of-line'.
On prompt rows, point moves to the first input character after the
prompt prefix.  On other rows, point moves to the line beginning."
  (interactive "^")
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         ;; Line-mode marker target — only meaningful when the
         ;; marker is on the current line.
         (line-mode-target
          (and (eq ghostel--input-mode 'line)
               (markerp ghostel--line-input-start)
               (let ((m (marker-position ghostel--line-input-start)))
                 (and m (>= m bol) (<= m eol) m))))
         ;; Text-property fallback: walk forward from BOL while
         ;; chars carry `ghostel-prompt'.  Only treat as input-start
         ;; when there is real content past the prefix; an
         ;; all-prompt line (multi-line prompt continuation) goes to
         ;; BOL instead of jumping to EOL.
         (prop-target
          (unless line-mode-target
            (save-excursion
              (goto-char bol)
              (let ((pos bol))
                (while (and (< pos eol)
                            (get-text-property pos 'ghostel-prompt))
                  (setq pos (1+ pos)))
                (and (> pos bol) (< pos eol) pos)))))
         ;; Regex fallback for shells/REPLs without OSC 133.  Suppressed
         ;; when OSC 133 is active and a real prompt sits below point:
         ;; this property-less line is then command output, not a prompt, so
         ;; prefer BOL over a stray mid-line %/>/#.  During a live REPL/tmux
         ;; session, the bottom line has no prompt and the regex still fires.
         (regex-target
          (unless (or line-mode-target prop-target
                      (and ghostel--prompt-positions
                           (text-property-not-all (point) (point-max)
                                                  'ghostel-prompt nil)))
            (ghostel--regex-prompt-end bol))))
    (cond
     (line-mode-target (goto-char line-mode-target))
     (prop-target      (goto-char prop-target))
     (regex-target     (goto-char regex-target))
     (t                (move-beginning-of-line 1)))))


;; Public cursor-state queries

(defun ghostel-cursor-point ()
  "Return the buffer position of the terminal cursor.
This is the live editing position — wherever readline / zle /
prompt_toolkit currently has the cursor — which can sit *inside*
the typed input when the user moved it back with arrow keys, not
necessarily at the end of typed content.

Returns nil when no terminal cursor is available."
  ghostel--cursor-char-pos)

(defun ghostel--pos-on-cursor-p (pos)
  "Non-nil if POS rides the live terminal cursor: on it, or at `point-max'.
Positions between the cursor and `point-max' do not count."
  (and ghostel--cursor-char-pos
       (or (= pos ghostel--cursor-char-pos)
           (= pos (point-max)))))

(defun ghostel--viewport-row-at (pos)
  "Return the 0-indexed viewport row of POS, or nil.
Counts newlines from `ghostel--viewport-start' to POS's line.
Returns nil when POS sits above the viewport (i.e. in scrollback)."
  (when-let* ((vp-start (ghostel--viewport-start)))
    (when (>= pos vp-start)
      (save-excursion
        (goto-char pos)
        (forward-line 0)
        (count-lines vp-start (point))))))

(defun ghostel-point-on-cursor-row-p (&optional pos)
  "Return non-nil when POS (default `point') is on the cursor's row.
Compares POS's buffer line to the terminal cursor's row (after
adjusting for scrollback).  Returns nil when no terminal cursor is
available."
  (when (and ghostel--term ghostel--cursor-pos)
    (let* ((p (or pos (point)))
           (trow (cdr ghostel--cursor-pos))
           (prow (ghostel--viewport-row-at p)))
      (and prow (= prow trow)))))


;;; Password prompt detection

;; Mirrors libghostty's heuristic (canonical mode + echo off, see
;; ghostty/src/termio/Exec.zig) so password input from sudo/ssh/gpg/etc is read
;; through `read-passwd' instead of streamed through Emacs's key handling (where
;; it would land in `view-lossage' and the recent-keys ring).  Falls back to a
;; regex match on the cursor row for remote shells, whose echo state the local
;; tty can't show.

(defvar-local ghostel--password-mode-p nil
  "Non-nil while a password prompt is currently active.
Set by `ghostel--detect-password-prompt' on the rising edge and
cleared by the handler when the password is submitted (or
aborted).  Used to render the mode-line indicator and to keep
the rising-edge detector from running its hook twice for one
prompt.")

(defvar-local ghostel--password-handled-cursor nil
  "Cursor (COL . ROW) where the most recent password handler returned.
Detection is suppressed while the cursor still sits on this row.
This bridges the race window between the user submitting a
password and the foreground program restoring echo (sudo, ssh,
gpg are all canonical+!echo for tens of milliseconds after they
read), which would otherwise look like a fresh rising edge.
Cleared automatically when the falling edge is observed (echo
restored) or when the cursor moves to a different row — both
naturally re-arm the detector for follow-on prompts (a second
`sudo' in a script, a wrong-password retry that prints `Sorry,
try again.' on a new row).")

(defvar-local ghostel--password-prompt-active nil
  "Non-nil while the `ghostel-password-prompt-functions' chain is running.
Set around the hook chain in `ghostel--prompt-password' and cleared
in its unwind.  Note: \"active\" means the source chain is executing,
not that a minibuffer is necessarily open - a source may complete
without opening one (e.g. `auth-source' returning a cached secret).
The falling-edge handler uses this together with
`ghostel--password-prompt-outer-depth' and the minibuffer-identity
gate in `ghostel--cancel-password-prompt' to abort only our own
minibuffer.")

(defvar-local ghostel--password-prompt-outer-depth nil
  "Value of `minibuffer-depth' captured when our prompt opened.
`ghostel--cancel-password-prompt' aborts the active minibuffer only
when the current depth is `(1+ outer-depth)' - i.e. our `read-passwd'
is the innermost recursive edit.  This keeps the cancel from
clobbering an unrelated minibuffer (e.g. an `M-x' the user opened
before the false-positive rising edge fired).")

(defvar-local ghostel--password-confirm-timer nil
  "Pending debounce timer for `ghostel-password-prompt-debounce'.
Scheduled by `ghostel--detect-password-prompt' on the rising edge;
cancelled on the falling edge or before re-scheduling.  The timer
body (`ghostel--confirm-and-prompt') re-runs the heuristic before calling
`ghostel--prompt-password' so short-lived flips never reach the user.")

(defvar-local ghostel--password-pid nil
  "Process whose terminal is also read for password prompts, or nil.
Set with `ghostel-set-password-pid'.")

(defvar-local ghostel--password-tty nil
  "Terminal `ghostel--password-pid' held when it was set, or nil.")

(defvar-local ghostel--password-prompt-mb-buffer nil
  "Minibuffer buffer of our currently-open `read-passwd' prompt, or nil.
Captured by a `minibuffer-with-setup-hook' wrapped around the
`ghostel-password-prompt-functions' chain, but only for minibuffers entered
from this ghostel buffer's window - so an unrelated minibuffer that happens
to open while our source is mid-IO doesn't poison the capture.")

(defun ghostel--remote-shell-p ()
  "Return non-nil when the foreground shell is on a remote host.
Trusts TRAMP `default-directory': ghostel's OSC 7 handler
\(`ghostel--update-directory') converts a remote shell's directory report
into a TRAMP path on `default-directory', so a non-nil `file-remote-p'
covers both TRAMP-spawned buffers and OSC-7-emitting remote shells."
  (and default-directory
       (file-remote-p default-directory)
       t))

(defun ghostel--cursor-row-text ()
  "Return the text of the row containing the terminal cursor, or nil.
The text is taken from the buffer (post-redraw), without text
properties, with trailing whitespace trimmed.  Returns nil for
the empty row so callers can pass the result through `or' to a
default."
  (when ghostel--term
    (let ((pos ghostel--cursor-pos)
          (vp-start (ghostel--viewport-start)))
      (when (and pos vp-start)
        (save-excursion
          (goto-char vp-start)
          (forward-line (cdr pos))
          (let ((line (string-trim-right
                       (buffer-substring-no-properties
                        (line-beginning-position) (line-end-position)))))
            (and (not (string-empty-p line)) line)))))))

(defun ghostel--password-prompt-detected-p ()
  "Return non-nil if the foreground program looks like it's reading a password.
The value names the test that hit:

  - `regex': in a remote shell, the cursor row matches
    `ghostel-password-prompt-regex'.
  - `tty': the terminal of the process given to `ghostel-set-password-pid'
    is in canonical mode with echo off.
  - `zig': the buffer's own PTY is in that mode."
  ;; A device name is reused once its PTY closes, so a dead terminal reads
  ;; no tty, and the pid's tty counts only while the pid holds it.
  (cond
   ;; A remote shell's echo state isn't visible on the local pty.
   ((ghostel--remote-shell-p)
    (when (ghostel--password-regex-matches-cursor-row-p) 'regex))
   ((and ghostel--password-tty
         (or ghostel--pty-out-function (process-live-p ghostel--process))
         (ghostel--tty-password-input-p ghostel--password-tty)
         (equal ghostel--password-tty
                (ghostel--process-tty ghostel--password-pid)))
    'tty)
   ((and (process-live-p ghostel--process)
         (ghostel--pty-password-input-p ghostel--term))
    'zig)))

(defun ghostel--process-tty (pid)
  "Return the terminal device of process PID on this machine, or nil."
  (when-let* ((tty (alist-get 'ttname
                              ;; A remote `default-directory' would ask its host.
                              (let ((default-directory temporary-file-directory))
                                (process-attributes pid)))))
    ;; On GNU/Linux Emacs names the PTY /dev/pts/1 "/dev/pts1".
    (replace-regexp-in-string "\\`/dev/pts\\([0-9]+\\)\\'" "/dev/pts/\\1"
                              (expand-file-name tty "/dev/"))))

(defun ghostel-set-password-pid (pid)
  "Detect password prompts on the terminal of process PID too.
Use it for a program behind a local relay or multiplexer, or in a bridged
terminal, whose terminal is not the buffer's own PTY.  PID is a process on
this machine, such as the shell of a multiplexer pane; nil reads only the
buffer's own PTY again.  The password goes to the buffer's program, so PID
must be on the terminal that program's input reaches.
Prompts count only while PID holds the terminal it held at this call.
Making the buffer a terminal again resets it.
Return PID's terminal, or nil when it has none."
  (setq ghostel--password-pid pid
        ghostel--password-tty (and pid (ghostel--process-tty pid)))
  (when ghostel--term
    (ghostel--invalidate))
  ghostel--password-tty)

(defun ghostel--password-regex-matches-cursor-row-p ()
  "Return non-nil if the cursor row looks like a password prompt.
Matches `ghostel-password-prompt-regex' against the cursor row.
Matching is case-insensitive, mirroring `comint-watch-for-password-prompt'."
  (when-let* ((row (ghostel--cursor-row-text))
              (case-fold-search t))
    (string-match-p ghostel-password-prompt-regex row)))

(defun ghostel--cancel-password-confirm-timer ()
  "Cancel the pending `ghostel--password-confirm-timer', if any."
  (when ghostel--password-confirm-timer
    (cancel-timer ghostel--password-confirm-timer)
    (setq ghostel--password-confirm-timer nil)))

(defun ghostel--cancel-password-prompt ()
  "Abort our in-flight `read-passwd' minibuffer, if it is the innermost ours.
Two gates make sure we abort only a minibuffer we opened:

  - Depth: current `minibuffer-depth' must be `outer+1', i.e. exactly
    one minibuffer-level (ours) opened since our prompt began.
  - Minibuffer identity: `(active-minibuffer-window)''s buffer must
    equal `ghostel--password-prompt-mb-buffer', captured by the
    setup hook when our `read-passwd' was entered.  This is robust
    to the user switching focus out of the minibuffer (which makes
    `minibuffer-selected-window' return nil) and to cross-buffer
    races where an unrelated minibuffer (e.g. `M-x' in another
    buffer) is at the matching depth."
  (when (and ghostel--password-prompt-active
             ghostel--password-prompt-outer-depth
             (= (minibuffer-depth)
                (1+ ghostel--password-prompt-outer-depth))
             ghostel--password-prompt-mb-buffer
             (let ((amw (active-minibuffer-window)))
               (and amw (eq (window-buffer amw)
                            ghostel--password-prompt-mb-buffer))))
    (abort-recursive-edit)))

(defun ghostel--confirm-and-prompt (buf)
  "Re-check the password heuristic in BUF and open `ghostel--prompt-password'.
Body of the `ghostel-password-prompt-debounce' timer scheduled on
the rising edge by `ghostel--detect-password-prompt'.  Re-running
`ghostel--password-prompt-detected-p' here is what filters sub-debounce
flickers — they cleared `ghostel--password-mode-p' on the falling
edge, so we no-op."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq ghostel--password-confirm-timer nil)
      (when (and ghostel--password-mode-p
                 (ghostel--password-prompt-detected-p))
        (ghostel--prompt-password)))))

(defun ghostel--detect-password-prompt ()
  "Update `ghostel--password-mode-p' and arm the confirm timer.
Called from `ghostel--redraw-now' once the buffer reflects the
latest output.  No-op when `ghostel-detect-password-prompts' is nil
\(e.g. ghostel-compile buffers, which run the pty in `canonical+!echo'
on purpose).  Suppresses re-fires while the cursor is still on the
row where the previous handler returned (see
`ghostel--password-handled-cursor').

A rising edge schedules `ghostel--confirm-and-prompt' after
`ghostel-password-prompt-debounce' seconds; the falling edge cancels
that timer and, if our `read-passwd' has already opened, aborts it
via `ghostel--cancel-password-prompt'.  Net effect: short-lived
canonical+!echo flips trigger nothing more than a brief mode-line
indicator flash, mirroring ghostty's transient lock-icon behavior."
  (when ghostel-detect-password-prompts
    (let ((now (ghostel--password-prompt-detected-p))
          (cursor ghostel--cursor-pos))
      (cond
       ;; Echo back on — clear all state so a future prompt re-arms.
       ((not now)
        (ghostel--cancel-password-confirm-timer)
        (ghostel--cancel-password-prompt)
        (when (or ghostel--password-mode-p ghostel--password-handled-cursor)
          (setq ghostel--password-mode-p nil
                ghostel--password-handled-cursor nil)
          (ghostel--mode-line-refresh)))
       ;; Already showing the indicator (handler is in flight).
       (ghostel--password-mode-p nil)
       ;; Just-handled prompt — wait for the cursor to move off the row.
       ((and ghostel--password-handled-cursor
             cursor
             (equal cursor ghostel--password-handled-cursor))
        nil)
       ;; Rising edge: a fresh prompt or a retry on a new row.
       (t
        (setq ghostel--password-mode-p t
              ghostel--password-handled-cursor nil)
        (ghostel--mode-line-refresh)
        ;; Defer so the prompt minibuffer doesn't open from inside the
        ;; process filter — opening it there blocks further PTY output
        ;; until the user submits.  The debounce additionally gates the
        ;; open on a re-check after `ghostel-password-prompt-debounce'.
        (ghostel--cancel-password-confirm-timer)
        (setq ghostel--password-confirm-timer
              (run-at-time ghostel-password-prompt-debounce nil
                           #'ghostel--confirm-and-prompt
                           (current-buffer))))))))

(defun ghostel--default-password-source (row)
  "Default password source: prompt with `read-passwd'.
ROW is the cursor row text (used as the prompt label); falls back
to \"Password:\" when nil.  Always returns a string (or signals
quit on `keyboard-quit'), so this source - at the tail of
`ghostel-password-prompt-functions' - acts as the fallback once
any prepended sources have returned nil."
  (read-passwd (concat (or row "Password:") " ")))

(defun ghostel--prompt-password ()
  "Run `ghostel-password-prompt-functions' until one returns a password.
The cursor row text is captured once and passed to each source,
so handlers that match against the prompt don't each pay for a
separate buffer scan.  Sends the result + carriage return to the
subprocess, clears the string, and arms the post-submission
suppression so the detector doesn't re-fire while the foreground
program restores echo.  State cleanup runs even when a source
signals quit (`keyboard-quit' during `read-passwd'), so the
indicator and suppression always reach a sane state."
  (let* ((pwd nil)
         (row (ghostel--cursor-row-text))
         (origin (current-buffer)))
    (setq ghostel--password-prompt-outer-depth (minibuffer-depth)
          ghostel--password-prompt-active t
          ghostel--password-prompt-mb-buffer nil)
    (unwind-protect
        (minibuffer-with-setup-hook
            (lambda ()
              ;; Runs in the minibuffer buffer during setup; `current-buffer' is
              ;; the new minibuffer and `selected-window' is its window.
              ;; Only capture when the minibuffer was entered from ORIGIN - an
              ;; unrelated minibuffer opened concurrently has a different parent
              ;; window and must not poison our captured buffer.
              (let ((sw (minibuffer-selected-window))
                    (mb (current-buffer)))
                (when (and sw (eq (window-buffer sw) origin))
                  (with-current-buffer origin
                    (setq ghostel--password-prompt-mb-buffer mb)))))
          (setq pwd (run-hook-with-args-until-success
                     'ghostel-password-prompt-functions
                     row)))
      (setq ghostel--password-prompt-active nil
            ghostel--password-prompt-outer-depth nil
            ghostel--password-prompt-mb-buffer nil)
      ;; The (concat pwd "\r") wire copy is freshly allocated and owned by us,
      ;; so `clear-string' it after the send.  Nested `unwind-protect' so the
      ;; wire is cleared even if `ghostel--write-pty' errors (e.g. the PTY dies
      ;; between prompt detection and the send).
      ;;
      ;; Deliberately do NOT clear PWD itself: an `auth-source' backend that
      ;; returns the secret as a string may share that string with the
      ;; auth-source cache (the :secret in the cached plist).  Clearing it would
      ;; zero the cache in place and break later lookups.  The default
      ;; `ghostel--default-password-source' uses `read-passwd' which returns a new
      ;; string; that one lives until GC.  Sources whose backend hands out shared
      ;; strings should `copy-sequence' before returning if they want clearing.
      (when pwd
        (let ((wire (concat pwd "\r")))
          (unwind-protect (ghostel--write-pty ghostel--term wire)
            (clear-string wire))))
      (setq ghostel--password-handled-cursor ghostel--cursor-pos)
      (setq ghostel--password-mode-p nil)
      (ghostel--mode-line-refresh))))


;;; Foreground process detection

(defun ghostel-foreground-pid ()
  "Return the foreground process-group id of the buffer's PTY, or nil.
The kernel's raw answer: at an idle prompt this is the shell's own group, which
equals `ghostel--pid' only absent a forking wrapper (see `ghostel--shell-pgid').
Nil when there is no live terminal, no probe (Windows), or the OS cannot tell.
Remote (TRAMP) sessions see only the local client, never remote commands.

`tcgetpgrp' only answers on the PTY primary, so the query goes through
whoever holds that fd: the native module, or Emacs for its own PTYs."
  (when ghostel--term
    (or (ghostel--pty-foreground-pgid ghostel--term)
        (when-let* ((proc ghostel--process)
                    ((eq (process-type proc) 'real))
                    ((process-live-p proc)))
          (pcase (ignore-errors (process-running-child-p proc))
            ((and (pred integerp) pgid) pgid)
            ('nil ghostel--pid))))))

(defun ghostel--shell-pgid (fg)
  "Return the shell's process-group id, given foreground group FG.
Normally `ghostel--pid'.  `ghostel-macos-login-shell' runs the shell under
`login\=', which forks, so there `ghostel--pid' is login and FG is adopted
as the shell instead.  Adoption is gated on `ghostel--shell-forked':
without a wrapper a command the shell starts is a direct child of
`ghostel--pid' too."
  (or ghostel--shell-pgid-cache
      (and ghostel--shell-forked
           ghostel--pid
           (eql (alist-get 'ppid (process-attributes fg)) ghostel--pid)
           (setq ghostel--shell-pgid-cache fg))
      ghostel--pid))

(defun ghostel-command-running-p ()
  "Return non-nil when something is running in the buffer's terminal.
True while the PTY's foreground process group differs from the shell's
\(`ghostel-foreground-pid' against `ghostel--shell-pgid') or, with OSC 133
shell integration, between the command-start and command-finish markers.
The OSC arm also covers remote (TRAMP) commands, which the PTY probe
cannot see.  A program run directly (`ghostel-exec') is the baseline
itself, so only its own children count."
  (or ghostel--command-running
      (when-let* ((fg (ghostel-foreground-pid)))
        (not (eql fg (ghostel--shell-pgid fg))))))

(defun ghostel--notify-foreground-change ()
  "Run `ghostel-foreground-change-functions' if the foreground changed.
Identity is the (PGID . COMM) pair: a forked command carries the shell's
comm until `exec'.  `process-attributes' is slow, so comm is re-read only
on a pgid change or while a command still carries the shell's comm."
  (when-let* ((pid (ghostel-foreground-pid)))
    (let* ((last ghostel--last-foreground)
           (shell (ghostel--shell-pgid pid))
           (pid-changed (not (eql pid (car last)))))
      (when (or pid-changed
                (and (not (eql pid shell))
                     (equal (cdr last) ghostel--shell-comm)))
        (let ((comm (alist-get 'comm (process-attributes pid))))
          (when (eql pid shell) (setq ghostel--shell-comm comm))
          (unless (and (not pid-changed) (equal comm (cdr last)))
            (setq ghostel--last-foreground (cons pid comm))
            (ghostel--run-hook-safely 'ghostel-foreground-change-functions
                                      (current-buffer) pid comm)))))))


;;; Callbacks from native module

(defun ghostel--osc52-eval (str)
  "Handle an OSC 52 elisp-eval payload from the terminal.
STR is the raw payload from OSC 52 with kind \\='e\\='.
Parses the command and arguments, looks up the command in
`ghostel-eval-cmds', and calls it if whitelisted."
  (let* ((parts (split-string-and-unquote str))
         (command (car parts))
         (args (cdr parts))
         (entry (assoc command ghostel-eval-cmds)))
    (if entry
        ;; Catch errors from the dispatched function: this callback runs
        ;; synchronously inside the native VT parser, so any unhandled
        ;; error propagates back up through `ghostel--write-vt' and
        ;; crashes the process filter / redraw timer.
        (condition-case err
            (apply (cadr entry) args)
          (error
           (message "ghostel: error calling %s: %s"
                    command (error-message-string err))))
      (message "ghostel: unknown eval command %S (add to `ghostel-eval-cmds' to allow)"
               command))))

(defun ghostel--osc52-handle (_selection base64-data)
  "Handle an OSC 52 clipboard set request.
SELECTION is the target (e.g. \"c\" for clipboard).
BASE64-DATA is the base64-encoded UTF-8 text.
Only acts when `ghostel-enable-osc52' is non-nil."
  (when ghostel-enable-osc52
    (let ((text (ignore-errors
                  (decode-coding-string (base64-decode-string base64-data)
                                        'utf-8-unix))))
      (when (and text (> (length text) 0))
        (kill-new text)
        (when (fboundp 'gui-set-selection)
          (gui-set-selection 'CLIPBOARD text))))))

(defvar ghostel-control-mode-function nil
  "Function handling tmux control mode (`tmux -CC') in terminal output.
Called in the terminal's buffer with EVENT and DATA: `enter' when the
control-mode DCS opens, `data' with the next part of its body as a unibyte
string, `exit' when it closes.  Parts split anywhere, also
inside a line or a character.  While nil, the body is discarded.")

(defun ghostel--control-mode (event &optional data)
  "Pass control-mode EVENT and DATA from the native module on."
  (when ghostel-control-mode-function
    (funcall ghostel-control-mode-function (intern event)
             (and data (encode-coding-string data 'utf-8-unix)))))

(defun ghostel--defer (function &rest args)
  "Run FUNCTION with ARGS soon, using the current buffer when it fires."
  (let ((buffer (current-buffer)))
    (run-at-time
     0 nil
     (lambda ()
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (apply function args)))))))

(defun ghostel-buffer-name-by-title (title)
  "Return \"*ghostel: TITLE*\", or nil when TITLE is nil.
A `ghostel-buffer-name-function' that names the buffer after the title."
  (and title (format "*ghostel: %s*" title)))

(defun ghostel-buffer-name-by-directory (_title)
  "Return \"*ghostel: DIR*\" from `default-directory', abbreviated.
Ignores the title; a `ghostel-buffer-name-function' that names by directory."
  (format "*ghostel: %s*"
          (abbreviate-file-name (directory-file-name default-directory))))

(defun ghostel--rename-managed (new-name)
  "Rename the current buffer to NEW-NAME for Ghostel name tracking.
Declines after a manual rename; a nil or unchanged NEW-NAME is a no-op."
  (when (and new-name
             (or (null ghostel--managed-buffer-name)
                 (equal (buffer-name) ghostel--managed-buffer-name))
             (not (equal new-name (buffer-name))))
    ;; Skip the rename when this buffer already is NEW-NAME<N>.
    (unless (equal (buffer-name)
                   (generate-new-buffer-name new-name (buffer-name)))
      (rename-buffer new-name t))
    (setq ghostel--managed-buffer-name (buffer-name))))

(defun ghostel-update-buffer-name ()
  "Rename the buffer to what `ghostel-buffer-name-function' returns now.
For a name function that reads more than the title and the directory."
  (when ghostel-buffer-name-function
    (ghostel--rename-managed
     (funcall ghostel-buffer-name-function ghostel-title))))

(defun ghostel--set-title (title)
  "Record the terminal's TITLE and update the buffer title.
A nil or empty TITLE clears it."
  (setq ghostel--osc-title (and title (not (string= "" title)) title))
  (ghostel--update-title))

(defun ghostel--update-title ()
  "Set `ghostel-title' from its sources and rename the buffer.
`ghostel--rename-managed' declines after a manual rename; a cleared
title reverts a title-derived name to the slot's creation-style name."
  (setq ghostel-title (or ghostel-status--title ghostel--osc-title))
  (when ghostel-buffer-name-function
    (ghostel--rename-managed
     (or (funcall ghostel-buffer-name-function ghostel-title)
         ;; Revert only names title tracking has claimed; a clear must
         ;; not rename a buffer it never touched.
         (and (null ghostel-title)
              ghostel--managed-buffer-name
              ghostel--initial-name))))
  (ghostel--buffer-identification-update))

(defun ghostel--buffer-identification (format)
  "Return a `mode-line-buffer-identification' value built from FORMAT.
See `ghostel-buffer-identification-format' for the specs.
%b stays a live mode-line construct.
A FORMAT with %t returns the plain buffer name while the terminal has no title."
  (if (and (null ghostel-title)
           ;; Skip quoted percents so e.g. "50%%tests" is not read as a
           ;; title reference.
           (string-match-p "%[ 0<>^_-]*[0-9]*\\(?:\\.[0-9]+\\)?t"
                           (string-replace "%%" "" format)))
      (propertized-buffer-identification "%b")
    (let* ((expanded
            ;; %b is passed through to the mode line, where `format-spec'
            ;; modifiers have no meaning; drop them so they cannot pad or
            ;; truncate the placeholder instead of the buffer name.
            (format-spec (replace-regexp-in-string
                          "%[ 0<>^_-]*[0-9]*\\(?:\\.[0-9]+\\)?b" "%b" format)
                         `((?b . "\0")
                           (?t . ,(propertize (or ghostel-title "")
                                              'help-echo ghostel-title))
                           (?d . ,(abbreviate-file-name
                                   (directory-file-name default-directory))))
                         'ignore))
           (name (propertized-buffer-identification "%b"))
           (parts (split-string expanded "\0"))
           (construct (list (string-replace "%" "%%" (car parts)))))
      (dolist (part (cdr parts))
        (push name construct)
        (push (string-replace "%" "%%" part) construct))
      (nreverse construct))))

(defun ghostel--buffer-identification-update ()
  "Recompute `mode-line-buffer-identification' from the configured format.
No-op when `ghostel-buffer-identification-format' is nil."
  (when ghostel-buffer-identification-format
    (let ((new (ghostel--buffer-identification
                ghostel-buffer-identification-format)))
      ;; Property-aware comparison: a truncated %t can render identically
      ;; for different titles while the help-echo differs.
      (unless (equal-including-properties new mode-line-buffer-identification)
        (setq-local mode-line-buffer-identification new)
        (force-mode-line-update)))))

(defun ghostel--windows-local-path (path)
  "Return PATH in a spelling native Windows Emacs can resolve.
Strips the slash from a slash-drive form (\"/d:/foo\"), which
`expand-file-name' does not resolve, and rewrites MSYS \"/d/foo\" and
Cygwin \"/cygdrive/d/foo\" mounts to the existing \"d:/foo\" directory."
  (if (string-match-p "\\`/[[:alpha:]]:[/\\]" path)
      (substring path 1)
    (let ((translated
           (and (string-match
                 "\\`\\(?:/cygdrive\\)?/\\([[:alpha:]]\\)\\(/.*\\)?\\'" path)
                (concat (match-string 1 path) ":"
                        (or (match-string 2 path) "/")))))
      (if (and translated (file-directory-p translated))
          translated
        path))))

(defun ghostel--file-uri-decode (path)
  "Percent-decode the file URI PATH as UTF-8, or nil if it contains NUL.
Encoding first keeps `url-unhex-string' from mangling unescaped
multibyte text; utf-8-unix keeps a %0D carriage return intact."
  (let ((decoded (decode-coding-string
                  (url-unhex-string (encode-coding-string path 'utf-8) t)
                  'utf-8-unix)))
    (unless (string-match-p "\0" decoded)
      decoded)))

(defun ghostel--tramp-path (host path)
  "Return a TRAMP file name for PATH on HOST.
HOST is ignored when `default-directory' is remote; its prefix is reused."
  (let ((prefix (file-remote-p default-directory)))
    (if prefix
        (concat prefix path)
      (format "/%s:%s:%s"
              (or ghostel-tramp-default-method
                  (substring-no-properties
                   (tramp-find-method nil nil host)))
              host path))))

(define-obsolete-function-alias 'ghostel--local-host-p
  #'ghostel-local-host-p "0.64.0")

(defun ghostel-local-host-p (host)
  "Return non-nil if HOST refers to the local machine.
A trailing \".local\" (mDNS) suffix on HOST is ignored: the macOS
kernel hostname drifts between NAME and NAME.local with network state,
while the function `system-name' keeps the value from Emacs startup."
  (or (null host)
      (string= host "")
      (save-match-data
        (let ((host (if (string-suffix-p ".local" host t)
                        (substring host 0 (- (length host) (length ".local")))
                      host)))
          (or (eq t (compare-strings host nil nil "localhost" nil nil t))
              (eq t (compare-strings host nil nil (system-name) nil nil t))
              (eq t (compare-strings
                     host nil nil
                     (car (split-string (system-name) "\\.")) nil nil t)))))))

(defun ghostel--update-directory (dir)
  "Update `default-directory' from terminal's OSC 7 report.
DIR may be a kitty-shell-cwd:// URL (raw, unencoded path), a file://
URL (path percent-decoded), or a plain path.  When the hostname in a
URL does not match the local machine, construct a TRAMP path."
  (when (and dir (not (equal dir ghostel--last-directory)))
    (setq ghostel--last-directory dir)
    (let (host raw filename path)
      (cond
       ;; Split scheme://host/path by hand: `url-generic-parse-url' would treat
       ;; `#'/`?' in the path as fragment/query, but emitters that don't escape
       ;; them (kitty-shell-cwd verbatim contract, nushell) send them literally.
       ((string-match "\\`\\(kitty-shell-cwd\\|file\\)://" dir)
        (let* ((rest (substring dir (match-end 0)))
               (slash (string-search "/" rest)))
          (when slash
            ;; Downcased like `url-host' - a mixed-case hostname must
            ;; not fork the TRAMP connection identity.
            (setq host (downcase (substring rest 0 slash))
                  raw (substring rest slash)
                  filename
                  (if (equal (match-string 1 dir) "kitty-shell-cwd")
                      raw
                    (or (ghostel--file-uri-decode raw) raw)))
            ;; A Windows-style $PWD ("d:/...", no leading slash) glues
            ;; its drive spec onto the authority: scheme://HOSTd:/...
            ;; Only a local-host prefix disambiguates this from an RFC 3986
            ;; empty-port authority; a foreign host keeps its glued spelling.
            (if (and (string-match "\\`\\(.*\\)\\([a-z]:\\)\\'" host)
                     (ghostel-local-host-p (match-string 1 host)))
                (setq raw (concat (match-string 2 host) raw)
                      filename (concat (match-string 2 host) filename)
                      host (match-string 1 host))
              ;; Trailing colon for an empty port is not part of a hostname
              (when (string-suffix-p ":" host)
                (setq host (substring host 0 -1)))))))
       ;; A URI with an unrecognized scheme is not a plain path (OSC 9;9).
       ((string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*://" dir)
        (message "ghostel: ignoring OSC 7 report with unknown scheme: %s"
                 (truncate-string-to-width dir 40)))
       (t (setq path dir)))
      (when filename
        (if (ghostel-local-host-p host)
            ;; Emitters that don't escape `%' (nushell) send `%XX' literally.
            ;; When only the raw spelling names a directory, it is the real one.
            (setq path (if (and raw
                                (not (file-directory-p filename))
                                (file-directory-p raw))
                           raw
                         filename))
          (setq path (ghostel--tramp-path host filename))))
      (when (and path (not (string= path "")))
        (if (file-remote-p path)
            ;; Trust the shell's report; skip file-directory-p to avoid
            ;; synchronous TRAMP connections on every cd.
            (setq default-directory (file-name-as-directory path)
                  list-buffers-directory default-directory)
          (when (eq system-type 'windows-nt)
            (setq path (ghostel--windows-local-path path)))
          (when (file-directory-p path)
            (setq default-directory (file-name-as-directory path)
                  list-buffers-directory default-directory))))
      (ghostel-update-buffer-name)
      (ghostel--buffer-identification-update))))

(defun ghostel-set-directory (dir)
  "Make DIR the terminal's directory, as an OSC 7 report of its program does.
DIR is a directory name, or a `file://' URL whose host says where it is.
For a client that learns the directory by other means."
  (ghostel--update-directory dir))


;;; Cursor style

(defun ghostel--cursor-blink-stop ()
  "Cancel the blink timer, restore the cursor, and remove the blink hooks.
Restores via `ghostel--cursor-blink-window' rather than this buffer's
current window, which may already show another buffer."
  (when ghostel--cursor-blink-timer
    (cancel-timer ghostel--cursor-blink-timer)
    (setq ghostel--cursor-blink-timer nil))
  (when (window-live-p ghostel--cursor-blink-window)
    (internal-show-cursor ghostel--cursor-blink-window t))
  (setq ghostel--cursor-blink-window nil)
  (remove-hook 'window-buffer-change-functions
               #'ghostel--cursor-blink-restore-window t)
  (remove-hook 'kill-buffer-hook #'ghostel--cursor-blink-stop t))

(defun ghostel--cursor-blink-restore-window (window)
  "Show WINDOW's cursor after this buffer enters or leaves it.
A buffer-local `window-buffer-change-functions' entry.  The blink sets
a per-window \"cursor off\" flag via `internal-show-cursor', which would
hide the cursor of whatever buffer the window shows next.  The restore
is deferred to a 0-delay timer because `internal-show-cursor' is inert
during redisplay, which is when these functions run."
  (run-at-time 0 nil
               (lambda ()
                 (when (window-live-p window)
                   (internal-show-cursor window t)))))

(defun ghostel--cursor-blink-tick (buffer)
  "Toggle BUFFER's cursor visibility.
Self-stops when BUFFER is no longer the selected window or has
left terminal input mode, so the navigation cursor stays solid."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((win (get-buffer-window buffer)))
        (if (and win
                 (eq win (selected-window))
                 (ghostel--terminal-input-mode-p))
            (progn
              (setq ghostel--cursor-blink-window win)
              (internal-show-cursor win (not (internal-show-cursor-p win))))
          (ghostel--cursor-blink-stop))))))

(defun ghostel--cursor-blink-start ()
  "Begin blinking the cursor.
No-op on text terminals, when already blinking, or when the global
`blink-cursor-mode' already drives the blink (avoids a double beat)."
  (when (and (display-graphic-p)
             (not ghostel--cursor-blink-timer)
             (not blink-cursor-mode))
    (add-hook 'kill-buffer-hook #'ghostel--cursor-blink-stop nil t)
    ;; Restore the cursor when the blinked window switches buffers, so a window
    ;; left in the blink's "off" phase never hides the next buffer's cursor.
    (add-hook 'window-buffer-change-functions
              #'ghostel--cursor-blink-restore-window nil t)
    (setq ghostel--cursor-blink-window (selected-window))
    (setq ghostel--cursor-blink-timer
          (run-with-timer blink-cursor-interval blink-cursor-interval
                          #'ghostel--cursor-blink-tick (current-buffer)))))

(defun ghostel--apply-cursor-style ()
  "Apply the cursor style and blink published by the native renderer.
Kept in Elisp so input modes and integrations can decide whether
`cursor-type' should change.  Reads the buffer-local
`ghostel--cursor-style' and `ghostel--cursor-blinking'."
  (when (and (ghostel--terminal-input-mode-p)
             (not ghostel-ignore-cursor-change))
    (setq cursor-type
		  (pcase ghostel--cursor-style
			(0 '(bar . 2))       ; bar
			(1 'box)             ; block
			(2 '(hbar . 2))      ; underline
			(3 'hollow)          ; hollow block
			('nil nil)
			(_ 'box)))
    (if (and ghostel--cursor-style ghostel--cursor-blinking)
        (ghostel--cursor-blink-start)
      (ghostel--cursor-blink-stop))))


;;; Palette

(defun ghostel--apply-palette (term)
  "Apply face-derived protocol defaults and palette colors to TERM."
  (when term
    (let-alist (ghostel-theme-colors)
      (ghostel--set-default-colors term .foreground .background .scheme)
      (when (> (length .palette) 0)
        (ghostel--set-palette term (mapconcat #'identity .palette ""))))))

(defun ghostel--apply-bold-config (term)
  "Apply `ghostel-bold-color' to terminal handle TERM."
  (when (user-ptrp term)
    (ghostel--load-module)
    (ghostel--set-bold-config
     term (if (eq ghostel-bold-color 'bright)
              'bright
            ghostel-bold-color))))


;;; Theme synchronization

(defun ghostel-sync-theme ()
  "Re-apply terminal color palette in all ghostel buffers.
Theme changes call this automatically; call it manually after changing
`ghostel-default' or palette faces directly."
  (interactive)
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (derived-mode-p 'ghostel-mode) ghostel--term)
          (ghostel--apply-palette ghostel--term)
          (ghostel--apply-bold-config ghostel--term)
          (when (ghostel--terminal-live-p)
            (setq ghostel--force-next-redraw t)
            (ghostel--redraw-now buf)))))))

(defun ghostel--on-theme-change (&rest _args)
  "Hook function to sync terminal colors after theme change."
  (ghostel-sync-theme))

(if (boundp 'enable-theme-functions)
    ;; Emacs 29+
    (progn
      (add-hook 'enable-theme-functions #'ghostel--on-theme-change)
      (add-hook 'disable-theme-functions #'ghostel--on-theme-change))
  ;; Emacs < 29 fallback
  (advice-add 'load-theme :after #'ghostel--on-theme-change))


;;; Focus events

(defvar-local ghostel--focus-state nil
  "Last focus state actually reported to the terminal for this buffer.
Non-nil means a focus-in event was delivered.  Only updated when
`ghostel--focus-event' actually emits (mode 1004 enabled), so that
enabling 1004 after a focus change still lets the next event fire.")

(define-obsolete-function-alias 'ghostel--buffer-focused-p
  #'ghostel-buffer-focused-p "0.64.0")

(defun ghostel-buffer-focused-p (buf)
  "Return non-nil if BUF is the buffer being looked at.
That is, BUF is shown in the selected window of a frame that has keyboard
focus or whose focus Emacs cannot tell, as on a tty without focus reporting."
  (seq-some (lambda (win)
              (let ((frame (window-frame win)))
                (and (memq (frame-focus-state frame) '(t unknown))
                     (eq win (frame-selected-window frame)))))
            (get-buffer-window-list buf nil t)))

(defun ghostel--frame-focus-flags (&rest _)
  "Flag each focused frame so its next left-press is a focus click.
For `ghostel-mouse-press-or-copy-mode'; called after a frame focus change."
  ;; The refocusing click delivers a focus-in just before the press, so flag
  ;; whichever frame reports focus at the event.  Read it fresh each time, not
  ;; diffed against a stored value that a dropped focus-out can leave stale.
  (dolist (frame (frame-list))
    (set-frame-parameter frame 'ghostel--frame-refocused
                         (eq (frame-focus-state frame) t))))

(defun ghostel--focus-change (&rest _)
  "Send terminal focus events for every live ghostel buffer.
Called from `after-focus-change-function', `window-selection-change-functions',
`window-buffer-change-functions'.  Sends a focus event only when the buffer's
logical focus state transitions.  Further gates on terminal mode 1004."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'ghostel-mode)
          (let ((focused (and (ghostel-buffer-focused-p buf) t)))
            (when (and (not (eq focused ghostel--focus-state))
                       (ghostel--focus-event ghostel--term focused))
              (setq ghostel--focus-state focused))
            (when focused
              (ghostel-status--acknowledge-seen))))))))


;;; Process management

(defun ghostel--filter (process output)
  "Feed Emacs-owned PTY output to the terminal.
PROCESS is the Emacs process whose PTY produced OUTPUT.  OUTPUT is
fed to the terminal immediately; rendering is scheduled separately by
`ghostel--invalidate' so the terminal may run ahead of the
materialized buffer."
  (when (buffer-live-p (process-buffer process))
    (with-current-buffer (process-buffer process)
      (ghostel-write-output output))))

(defun ghostel--events-filter (pipe output)
  "Process native PTY events received from PIPE.
OUTPUT is a byte string containing one or more Lisp forms.
Forms are evaluated in the ghostel buffer;
incomplete trailing input is kept on PIPE until more data arrives.

A bare numeric event is the native child's exit status; it is stored on
PIPE, which is then closed so its sentinel runs the normal exit cleanup.
Any event batch invalidates the buffer for redraw while the buffer is
still live."
  (let* ((buffer (process-buffer pipe))
         (str (concat (process-get pipe 'ghostel--event-buf) output))
         (len (length str))
         (offset 0))
    (while (< offset len)
      (let* ((result (condition-case _ (read-from-string str offset)
                       (end-of-file (cons :incomplete len))))
             (event (car result))
             (next (cdr result)))
        ;; A number is complete only once its trailing newline has arrived.
        (if (or (eq event :incomplete) (and (numberp event) (= next len)))
            (process-put pipe 'ghostel--event-buf (substring str offset))
          (process-put pipe 'ghostel--event-buf nil)
          (cond
           ;; The native thread writes the child exit status as a bare number.
           ((numberp event)
            (process-put pipe 'ghostel--exit-status event)
            (delete-process pipe))
           ;; Other events are Lisp forms generated by native terminal callbacks.
           ((and (buffer-live-p buffer) event)
            (with-current-buffer buffer
              ;; A quit, as from a prompt of EVENT, must not drop the
              ;; events after it.
              (condition-case err
                  (eval event t)
                ((error quit)
                 (message "ghostel: error handling event %S: %S"
                          event err)))))))
        (setq offset next)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (ghostel--invalidate)))))

(defun ghostel--sentinel (process event)
  "Clean up after the terminal process or event pipe changes state.
PROCESS is the Emacs process object that triggered the sentinel.
EVENT is the state-change description passed by Emacs."
  (let ((buf (process-buffer process)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (ghostel--cancel-password-confirm-timer)
        ;; Deferred, so that effects from the last output are applied first.
        (ghostel--defer #'ghostel-status--drop-running)
        (remove-hook 'pre-redisplay-functions #'ghostel--fake-cursor-update t)
        (ghostel--fake-cursor-clear)
        (when (and ghostel-exit-functions (not (ghostel--terminal-frozen-p)))
          (ghostel--commit-frame buf))
        (ghostel--run-hook-safely 'ghostel-exit-functions buf event))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (ghostel--sync-read-only)  ; Restore the plain read-only barrier
          (setq desktop-save-buffer nil)  ; Don't save/restore dead sessions
          (if ghostel-kill-buffer-on-exit
              (kill-buffer buf)
            ;; Written into the terminal, not the buffer: a redraw still
            ;; pending for the final output would otherwise overwrite it.
            ;; DECSTR restores a readable charset and margins.
            (ghostel-write-output (concat "\e[!p" ghostel--ended-reset
                                          "\r\n[Process exited]\r\n"))))))))

(defun ghostel--resolve-local-executable (program)
  "Return the absolute local executable path for PROGRAM.
Bare program names are resolved via variable `exec-path'.  PROGRAM with a
directory component is expanded relative to `default-directory'."
  (let ((resolved (if (file-name-directory program)
                      (expand-file-name program)
                    (executable-find program))))
    (unless (and resolved (file-executable-p resolved))
      (error "Searching for program: No such file or directory, %s" program))
    resolved))

(defconst ghostel--default-stty "-nl sane iutf8 -ixon erase '^?'"
  "Baseline stty flags applied before exec'ing the spawned program.
`sane' resets line discipline to known-good defaults — including
echo, canonical mode, and signal handling - which defends against
upstreams that leave the PTY in an unexpected state by the time the
spawned shell starts (TRAMP env stripping, custom remote /etc/bashrc, old
bash readline init order).  The explicit flags layer on top of `sane':
- `iutf8': kernel UTF-8 awareness so backspace erases multi-byte
  characters correctly.  `sane' may clear it on some implementations,
  so set it explicitly afterwards.
- `-ixon': disable XON/XOFF flow control so the XON/XOFF characters
  pass through to the application instead of being swallowed by the
  PTY line discipline.
- `erase ^?': set VERASE explicitly because shells like fish check
  it at startup to decide whether the DEL byte means backspace.")

(defconst ghostel--ghostty-version "1.4.0"
  "Ghostty version reported in TERM_PROGRAM_VERSION and XTVERSION replies.")

(defvar ghostel--terminfo-warned nil
  "Non-nil after a warning about missing bundled terminfo has been issued.
Suppresses repeat warnings on every spawn.")

(defun ghostel--terminfo-directory ()
  "Return absolute path to bundled `etc/terminfo/' directory if usable.
Usable means a compiled xterm-ghostty entry exists in either the
macOS hashed-dir layout (78/xterm-ghostty) or the Linux layout
\(x/xterm-ghostty).  Returns nil if missing."
  (let* ((root (ghostel--resource-root))
         (dir (and root (expand-file-name "etc/terminfo" root))))
    (and dir
         (file-directory-p dir)
         (or (file-readable-p (expand-file-name "78/xterm-ghostty" dir))
             (file-readable-p (expand-file-name "x/xterm-ghostty" dir)))
         dir)))

(defun ghostel--ssh-install-enabled-p ()
  "Return non-nil if remote terminfo install is enabled.
Honors `ghostel-ssh-install-terminfo'.  Always nil when
`ghostel-term' isn't \"xterm-ghostty\" — there's no point installing
ghostty terminfo on remotes when we're not even claiming it locally."
  (and (equal ghostel-term "xterm-ghostty")
       (pcase ghostel-ssh-install-terminfo
         ('auto (and ghostel-tramp-shell-integration t))
         ('nil  nil)
         (_     t))))

(defun ghostel-ssh-clear-terminfo-cache ()
  "Delete the outbound-ssh terminfo install cache file.
The bundled bash/zsh/fish wrappers cache per-host install outcomes
in `~/.cache/ghostel/ssh-terminfo-cache' (XDG-aware).  Cache keys
include a hash of the local terminfo, so libghostty bumps invalidate
the local entries automatically — but not stale entries from before
a remote out-of-band update.  Run this command after such an update
\(or whenever you suspect the cache is wrong) to force re-probe."
  (interactive)
  (let* ((dir (or (getenv "XDG_CACHE_HOME")
                  (expand-file-name ".cache" "~")))
         (cache (expand-file-name "ghostel/ssh-terminfo-cache" dir)))
    (if (file-exists-p cache)
        (progn (delete-file cache)
               (message "ghostel: cleared %s" cache))
      (message "ghostel: no cache at %s" cache))))

(defun ghostel--terminal-env ()
  "Return list of TERM-related env-var strings for ghostel processes.
Honors `ghostel-term' and `ghostel-ssh-install-terminfo'.  When
\"xterm-ghostty\" is requested but the bundled terminfo isn't readable,
falls back to xterm-256color and warns once per session.  The SSH
install env var is only exported when the resolved TERM is actually
xterm-ghostty — falling back to xterm-256color must not advertise a
wrapper that would re-claim ghostty over ssh."
  (let* ((env (cond
               ((not (equal ghostel-term "xterm-ghostty"))
                (list (concat "TERM=" ghostel-term) "COLORTERM=truecolor"))
               (t
                (let ((tinfo (ghostel--terminfo-directory)))
                  (cond
                   (tinfo
                    (list "TERM=xterm-ghostty"
                          (concat "TERMINFO=" tinfo)
                          "TERM_PROGRAM=ghostty"
                          (concat "TERM_PROGRAM_VERSION="
                                  ghostel--ghostty-version)
                          "COLORTERM=truecolor"))
                   (t
                    (unless ghostel--terminfo-warned
                      (setq ghostel--terminfo-warned t)
                      (display-warning
                       'ghostel
                       (format
                        "Bundled terminfo not found in %s; falling back to TERM=xterm-256color.  \
Apps like Claude Code may exhibit choppy redraws.  Reinstall ghostel \
to restore the terminfo/ directory, or customize `ghostel-term' to silence."
                        (or (ghostel--package-directory) "<unknown>"))
                       :warning))
                    (list "TERM=xterm-256color" "COLORTERM=truecolor"))))))))
    (if (and (member "TERM=xterm-ghostty" env)
             (ghostel--ssh-install-enabled-p))
        (append env (list "GHOSTEL_SSH_INSTALL_TERMINFO=1"))
      env)))

(defun ghostel--remote-term-preamble ()
  "Return a `/bin/sh' snippet that sets TERM for a remote spawn wrapper.
Designed to run *on the remote*, inside the per-spawn `/bin/sh -c'
wrapper, so the choice happens after TRAMP env propagation.  This
sidesteps `tramp-local-environment-variable-p', which strips
`TERM=' entries that match the local default top-level
`process-environment' — leaving the remote shell to inherit
TERM=dumb from TRAMP's connection shell, and disabling
readline/ZLE/fish line editing on the remote (issue #224).

When `ghostel-term' is the default \"xterm-ghostty\", the snippet:
1. Prepends ~/.local/share/ghostel/etc/terminfo to TERMINFO_DIRS
   when that directory holds the bundled entry, i.e. the copy that
   `ghostel ssh' / `ghostel ssh-install' or a manual setup (see
   README, \"Option 3: Manual setup\") put there.
2. Probes via `infocmp xterm-ghostty'.  The probe honors all of
   ncurses' standard lookup paths (the prepended dir, $TERMINFO,
   ~/.terminfo, $TERMINFO_DIRS, and the compiled defaults), so
   it succeeds whenever the entry is reachable any way — bundled,
   system-installed, or pushed via `ghostel-tramp-shell-integration'.
   On success, advertise ghostty; on failure, fall back to
   \"xterm-256color\" (universally available) so echo keeps working.

When `ghostel-term' was customized to anything else, honor it
verbatim.  `COLORTERM=truecolor' is exported unconditionally."
  (cond
   ((equal ghostel-term "xterm-ghostty")
    (concat
     ;; Pick up a co-located bundle if the user dropped one alongside
     ;; the shell integration scripts.  Tilde expands in assignment
     ;; context per POSIX; ${TERMINFO_DIRS:+:$TERMINFO_DIRS} preserves
     ;; any prior search list.
     "if [ -e ~/.local/share/ghostel/etc/terminfo/x/xterm-ghostty ] "
     "|| [ -e ~/.local/share/ghostel/etc/terminfo/78/xterm-ghostty ]; "
     "then export TERMINFO_DIRS=~/.local/share/ghostel/etc/terminfo"
     "${TERMINFO_DIRS:+:$TERMINFO_DIRS}; "
     "fi; "
     "TERM=xterm-256color; "
     "if infocmp xterm-ghostty >/dev/null 2>&1; then "
     "TERM=xterm-ghostty; "
     "TERM_PROGRAM=ghostty; TERM_PROGRAM_VERSION="
     ghostel--ghostty-version "; "
     "export TERM_PROGRAM TERM_PROGRAM_VERSION; "
     "fi; "
     "COLORTERM=truecolor; export TERM COLORTERM; "))
   (t
    (concat "TERM=" (shell-quote-argument ghostel-term)
            "; COLORTERM=truecolor; export TERM COLORTERM; "))))

(defun ghostel--logical-pwd-env (remote-p)
  "Return a PWD env entry naming the logical `default-directory', as a list.
Shells keep an inherited PWD naming the cwd; without this entry a shell
started in a symlinked directory shows the getcwd()-resolved physical
path in its prompt and OSC 7.  Nil when REMOTE-P, and on Windows: an
MSYS shell keeps the Windows-form value verbatim and reports it glued
into its OSC 7 authority."
  (unless (or remote-p (eq system-type 'windows-nt))
    (list (format "PWD=%s"
                  (directory-file-name (expand-file-name default-directory))))))

(defun ghostel--spawn-pty (program program-args extra-env &optional remote-p)
  "Spawn PROGRAM with PROGRAM-ARGS as a PTY-backed process in the current buffer.

The native local path execs PROGRAM directly and configures the PTY
in C (see `ghostel--spawn-via-native').  The Emacs path wraps PROGRAM
in `/bin/sh -c' so `stty' can configure the PTY before PROGRAM reads
its terminal attributes (see `ghostel--spawn-via-emacs').  EXTRA-ENV
is prepended to `process-environment'.  Non-nil REMOTE-P spawns the
process via the TRAMP file handler (for remote shells).

Returns the lifecycle process object for the PTY path: the shell
process for Emacs-owned PTYs, or the event pipe process that stands in
for the native child process."
  (let* ((process-environment
          (append
           ghostel-environment
           (cons "INSIDE_EMACS=ghostel"
                 ;; The remote wrapper sets TERM/TERMINFO/COLORTERM/
                 ;; TERM_PROGRAM* itself; keeping the local entries
                 ;; here would also push the local TERMINFO path,
                 ;; which is meaningless on the remote and (per
                 ;; terminfo(5)) makes ncurses ignore system entries.
                 (if remote-p '() (ghostel--terminal-env)))
           extra-env
           (ghostel--logical-pwd-env remote-p)
           process-environment))
         ;; Large TUI redraws (Claude Code, pi on resize) can emit
         ;; hundreds of KB in one write.  Before Emacs 31,
         ;; `process-adaptive-read-buffering' defaults to t and
         ;; throttles the filter to ~40 KB/s for bursty processes,
         ;; making resize feel like a slow cascade.
         ;; Also raise the per-read cap so one filter call can
         ;; consume a full redraw frame.  Both are captured at
         ;; `make-process' time, so they must be let-bound here.
         (process-adaptive-read-buffering nil)
         (read-process-output-max (max read-process-output-max (* 1024 1024))))
    ;; Pre-spawn hook: runs while `process-environment' is dynamically
    ;; bound to the about-to-be-spawned env, so hook functions can
    ;; `setenv' to inject/override entries that the child inherits.
    ;; See `ghostel-pre-spawn-hook'.
    (let ((buffer (current-buffer)))
      (run-hooks 'ghostel-pre-spawn-hook)
      (unless (buffer-live-p buffer)
        (user-error "Cannot start %s in dead buffer" program)))
    (ghostel--spawn-process program program-args remote-p)))

(defun ghostel--spawn-process (program program-args remote-p)
  "Dispatch the spawn of PROGRAM (with PROGRAM-ARGS) to native or Emacs.
Local PROGRAM is resolved to an absolute path before backend dispatch;
a remote PROGRAM is stripped to the path the remote shell sees.
Local buffers use the native PTY path when `ghostel-use-native-pty'
is non-nil; remote (REMOTE-P) buffers always go through Emacs so
TRAMP can manage the remote shell."
  (let* ((program (if remote-p
                      (file-local-name program)
                    (ghostel--resolve-local-executable program)))
         (process (if (and ghostel-use-native-pty (not remote-p))
                      (ghostel--spawn-via-native (cons program program-args))
                    (ghostel--spawn-via-emacs program program-args remote-p))))
    (when (processp process)
      (process-put process 'adjust-window-size-function #'ignore))
    (setq ghostel--process process)
    (ghostel--sync-read-only)
    process))

(defun ghostel--spawn-via-emacs (program program-args &optional remote-p)
  "Spawn PROGRAM with PROGRAM-ARGS through Emacs process machinery.
PROGRAM is wrapped in `/bin/sh -c' so that `stty' (with
`ghostel--default-stty') can configure the PTY line discipline before
PROGRAM reads its terminal attributes; the screen is then cleared to
hide the stty output and `exec' replaces the wrapper so only PROGRAM
remains.  See `ghostel--default-stty' for the default flag set and
rationale.  REMOTE-P is passed as `:file-handler' so TRAMP can run
remote commands, and selects an on-remote TERM probe preamble.  The
returned process owns the PTY and receives `ghostel--filter' and
`ghostel--sentinel'."
  (let* ((shell-command
          (list "/bin/sh" "-c"
                (concat
                 ;; Remote spawns: pick TERM via an on-remote probe
                 (and remote-p (ghostel--remote-term-preamble))
                 "stty " ghostel--default-stty " 2>/dev/null; "
                 "printf '\033[H\033[2J'; exec "
                 (shell-quote-argument program)
                 (and program-args
                      (concat " "
                              (mapconcat #'shell-quote-argument
                                         program-args " "))))))
         (proc (make-process
                :name "ghostel"
                :buffer (current-buffer)
                :command shell-command
                :connection-type 'pty
                :file-handler remote-p
                :filter #'ghostel--filter
                :sentinel #'ghostel--sentinel
                :noquery t)))
    (setq ghostel--pid (process-id proc))
    ;; Raw binary I/O — no encoding/decoding by Emacs
    (set-process-coding-system proc 'binary 'binary)
    ;; Set the PTY's actual window size (ioctl TIOCSWINSZ) so that
    ;; the program's line editor (readline/ZLE) can render properly.
    (set-process-window-size proc ghostel--term-rows ghostel--term-cols)
    ;; `ghostel--adjust-size' owns sizing; `ignore' (nil would fall
    ;; back to the default) opts out of core's all-frames
    ;; `window--adjust-process-windows'.
    (process-put proc 'adjust-window-size-function #'ignore)
    proc))

(defun ghostel--native-process-sentinel (process event)
  "Handle native PROCESS exit, using its recorded status or EVENT."
  (when-let* ((child (process-get process 'ghostel--native-child)))
    (condition-case err
        (ghostel--terminate-native-child child)
      (error
       (message "ghostel: Failed to terminate native child: %s"
                (error-message-string err))))
    (process-put process 'ghostel--native-child nil))
  ;; The pipe closes normally regardless of the child's numeric exit status.
  (ghostel--sentinel
   process
   (pcase (process-get process 'ghostel--exit-status)
     ('nil event)
     (0 "finished\n")
     (code (format "exited abnormally with code %d\n" code)))))

(defun ghostel--spawn-via-native (command)
  "Spawn COMMAND through the native PTY implementation.
COMMAND is an argv list.  Return the event pipe process, which retains
the child handle even after the terminal buffer is killed."
  (let ((pipe (make-pipe-process
               :name "ghostel-native-process"
               :buffer (current-buffer)
               :coding 'utf-8-unix
               :filter #'ghostel--events-filter
               :noquery t))
        child)
    (unwind-protect
        (setq child (ghostel--spawn-native-process ghostel--term command pipe))
      (unless child (delete-process pipe)))
    (process-put pipe 'ghostel--native-child child)
    (setq ghostel--pid (ghostel--native-child-pid child))
    (set-process-sentinel pipe #'ghostel--native-process-sentinel)
    (add-hook 'kill-buffer-hook #'ghostel--kill-native-process-hook nil t)
    pipe))

(defun ghostel--kill-native-processes-on-exit ()
  "Force native children to exit before Emacs disables process sentinels."
  (dolist (process (process-list))
    (when-let* ((child (process-get process 'ghostel--native-child)))
      (ignore-errors (ghostel--terminate-native-child child)))))

(add-hook 'kill-emacs-hook #'ghostel--kill-native-processes-on-exit)

(defun ghostel--kill-native-process-hook ()
  "Detach the native event pipe and stop the PTY reader.
Run from `kill-buffer-hook' in native PTY buffers."
  ;; Do not let `kill-buffer' delete the pipe early.  Keep the
  ;; pipe alive until the native thread reports that the child
  ;; exited, matching Emacs process lifetime semantics.
  (when ghostel--process
    (set-process-buffer ghostel--process nil))
  ;; A major-mode change after process exit wipes `ghostel--term'
  ;; while the permanent-local `kill-buffer-hook' keeps this entry;
  ;; nil means there is no native child to reap.
  (when ghostel--term
    (ghostel--kill-native-process ghostel--term)))

(defun ghostel--start-process ()
  "Start the configured shell with a PTY.
Local buffers use the native PTY path when `ghostel-use-native-pty'
is non-nil.  Remote TRAMP buffers spawn through Emacs so TRAMP can
run the shell on the remote host."
  (let* ((remote-p (file-remote-p default-directory))
         (shell-spec (ghostel--resolve-shell-spec))
         (shell (car shell-spec))
         (extra-shell-args (cdr shell-spec))
         (ghostel-dir (ghostel--resource-root))
         ;; Detect shell type when integration is enabled.
         ;; For remote, also check ghostel-tramp-shell-integration.
         (shell-type (and ghostel-shell-integration
                          (or (not remote-p)
                              (let ((st (ghostel--detect-shell shell)))
                                (and st
                                     (or (eq ghostel-tramp-shell-integration t)
                                         (and (listp ghostel-tramp-shell-integration)
                                              (memq st ghostel-tramp-shell-integration)))
                                     st)))
                          (ghostel--detect-shell shell)))
         (integration
          (when shell-type
            (if remote-p
                (ghostel--setup-remote-integration shell-type)
              (ghostel--setup-local-integration shell-type ghostel-dir))))
         ;; Start recognized remote shells login+interactive so they (and the
         ;; user's rc/profile) load.  When integration is active the default
         ;; adapts per shell (bash drops `-l' to keep `--rcfile').  Explicit
         ;; per-method args from `ghostel-tramp-shells' override the default.
         (shell-args (append
                      (plist-get integration :args)
                      (or extra-shell-args
                          (and remote-p
                               (ghostel--default-remote-shell-args
                                shell integration)))))
         (extra-env (append
                     (unless remote-p
                       (list (format "EMACS_GHOSTEL_PATH=%s" ghostel-dir)))
                     (plist-get integration :env)))
         ;; On macOS, wrap with `/usr/bin/login' so the shell starts as a login shell.
         ;; See `ghostel-macos-login-shell' for the rationale.
         ;; Skipped for remote spawns - login(1) is a local-session concept.
         (wrapped (and ghostel-macos-login-shell
                       (not remote-p)
                       (eq system-type 'darwin)))
         (spawn-spec (if wrapped
                         (ghostel--macos-login-wrap shell shell-args)
                       (cons shell shell-args)))
         (spawn-program (car spawn-spec))
         (spawn-args (cdr spawn-spec))
         (proc (ghostel--spawn-pty spawn-program spawn-args
                                   extra-env remote-p)))
    (setq ghostel--shell-program shell
          ghostel--shell-forked wrapped)
    (when (and remote-p integration)
      (let ((files (plist-get integration :temp-files))
            (dirs (plist-get integration :temp-dirs)))
        (add-hook 'kill-buffer-hook
                  (lambda () (ghostel--cleanup-temp-paths files dirs))
                  nil t)))
    proc))


;;; Rendering

(defvar-local ghostel--last-output-time nil
  "Time of the last process output, for adaptive frame rate.")

(defun ghostel--get-render-window (buffer)
  "Return a live window showing BUFFER.
Used as the reference window for determining graphics properties when
rendering, such as fonts and glyph sizes.  Prefer graphical windows over
terminal windows."
  (let ((wins (ghostel--windows buffer t)))
    (or (cl-find-if (lambda (w) (display-graphic-p (window-frame w)))
                    wins)
        (car wins))))

(defun ghostel--invalidate ()
  "Trigger a redraw for pending terminal output.
Visible output arriving within `ghostel-immediate-redraw-interval' of the
last keystroke is redrawn immediately; other visible output uses a coalescing
timer.  Hidden output remains pending until the buffer is displayed."
  (if (ghostel--get-render-window (current-buffer))
      ;; Interactive echo: output arriving within
      ;; `ghostel-immediate-redraw-interval' of the last keystroke.
      (if (and ghostel--last-send-time
               (< (float-time (time-subtract (current-time)
                                             ghostel--last-send-time))
                  ghostel-immediate-redraw-interval))
          (ghostel--redraw-now (current-buffer))
        ;; Bulk output: schedule a later redraw.
        (unless ghostel--redraw-timer
          (let ((delay (if (and ghostel-adaptive-fps ghostel--last-output-time)
                           (let ((idle-secs
                                  (float-time
                                   (time-subtract
                                    (current-time) ghostel--last-output-time))))
                             ;; If idle for more than 100ms, use a short delay
                             ;; for snappy first-frame response.
                             (if (> idle-secs 0.1)
                                 (min 0.016 ghostel-timer-delay)
                               ghostel-timer-delay))
                         ghostel-timer-delay)))
            (setq ghostel--last-output-time (current-time))
            (setq ghostel--redraw-timer
                  (run-with-timer delay nil
                                  #'ghostel--redraw-now
                                  (current-buffer))))))
    (when ghostel--redraw-timer
      (cancel-timer ghostel--redraw-timer)
      (setq ghostel--redraw-timer nil))
    (setq ghostel--pending-redraw t)))

(defun ghostel--viewport-start ()
  "Position of the first line of the terminal viewport, or nil if rows<=0."
  (let ((tr (or ghostel--term-rows 0)))
    (when (> tr 0)
      (save-excursion
        (goto-char (point-max))
        (forward-line (- tr))
        (line-beginning-position)))))

(defun ghostel--schedule-link-detection ()
  "Schedule deferred plain-text link detection over the repainted region.
The renderer publishes the buffer range it rewrote in
`ghostel--repainted-region', and every character of terminal output
goes through it, so queueing that range scans each row exactly once —
including rows a flood pushed past the viewport between two redraws.
Covers plain-text URL and file:line detection; native OSC-8 hyperlink
spans remain handled inside the renderer."
  (when-let* ((region ghostel--repainted-region))
    (setq ghostel--repainted-region nil)
    (when (or ghostel-enable-url-detection ghostel-enable-file-detection)
      (ghostel--queue-plain-link-detection (car region) (cdr region)))))

(defun ghostel--deactivate-repainted-region ()
  "Deactivate the region when the last redraw rewrote part of it.
Terminal output replaces text in place, so the selection would be left
covering text the user never selected.  An empty region is kept,
as is line mode's: it repaints the whole buffer on every redraw.
The primary selection keeps the text that was actually selected."
  (when-let* (((region-active-p))
              ((not (eq ghostel--input-mode 'line)))
              ((/= (region-beginning) (region-end)))
              (repainted ghostel--repainted-region)
              ((< (region-beginning) (cdr repainted)))
              ((> (region-end) (car repainted))))
    (with-demoted-errors "ghostel: deactivate-mark error: %S"
      (let ((select-active-regions nil))
        (deactivate-mark)))))

(defun ghostel--daemon-dummy-frame-p (frame)
  "Non-nil if FRAME is the daemon's invisible initial frame.
Killing a buffer can substitute a ghostel buffer into that frame's sole window.
Its 80x24 dummy size must never count as a display of the buffer.
`frame-visible-p' and `terminal-live-p' are both t on it,
so compare against `terminal-frame' instead."
  (and (daemonp) (eq frame terminal-frame)))

(defun ghostel--windows (&optional buffer all-frames)
  "Return Ghostel windows, optionally limited to BUFFER.
ALL-FRAMES has the same meaning as in `walk-windows'.
Windows on the daemon's dummy initial frame are excluded."
  (let (windows)
    (walk-windows
     (lambda (window)
       (let ((window-buffer (window-buffer window)))
         (when (and (or (null buffer) (eq window-buffer buffer))
                    (not (ghostel--daemon-dummy-frame-p (window-frame window)))
                    (with-current-buffer window-buffer
                      (derived-mode-p 'ghostel-mode)))
           (push window windows))))
     'no-minibuf all-frames)
    (nreverse windows)))

(defun ghostel--window-on-cursor-p (window)
  "Non-nil if WINDOW's point rides the live terminal cursor.
WINDOW's buffer must be current.  Riding is `ghostel--pos-on-cursor-p'.
An active region vetoes the ride, except in a non-selected window showing
the selected window's buffer."
  (and (not (and (region-active-p)
                 (or (eq window (selected-window))
                     (not (eq (window-buffer (selected-window))
                              (current-buffer))))))
       (ghostel--pos-on-cursor-p (window-point window))))

(defun ghostel--window-follows-p (window)
  "Non-nil if WINDOW's point lets it follow live terminal output.
WINDOW's buffer must be current.  Emacs mode follows on the live cursor,
a line-mode window selected in its frame on the live edge (other windows' point
carries no user intent); all other modes follow unless a region is active."
  (pcase ghostel--input-mode
    ('emacs (ghostel--window-on-cursor-p window))
    ('line (or (not (eq window (frame-selected-window
                                (window-frame window))))
               (ghostel--line-mode-on-live-edge-p window)))
    (_ (not (region-active-p)))))

(defun ghostel--lines-to-end (pos)
  "Return the number of lines from POS to the end of the buffer."
  ;; `count-lines' narrows the buffer, which costs a full window layout in
  ;; the next redisplay.
  (save-excursion
    (goto-char pos)
    (- most-positive-fixnum (forward-line most-positive-fixnum))))

(defun ghostel--window-anchored-p (window &optional body-pixel-height)
  "Non-nil if WINDOW is scrolled to follow the live terminal output.
WINDOW follows the output when the lines from its `window-start' to
`point-max' fit within its body, measured from BODY-PIXEL-HEIGHT (default
`window-body-height' in pixels, excluding the mode-line and header-line to
match the terminal grid), plus one line of tolerance for the partial top
line the graphical anchor leaves via `window-vscroll'.

A cursor-clamped anchor (see `ghostel--anchor-window') can start above
that geometric bound; WINDOW also counts as anchored while its
`window-start' sits exactly on the live cursor's line.
WINDOW additionally follows only while `ghostel--window-follows-p'
holds."
  (with-current-buffer (window-buffer window)
    (when (and (derived-mode-p 'ghostel-mode)
               (ghostel--window-follows-p window))
      (or (and ghostel--cursor-char-pos
               (not (eq ghostel--input-mode 'line))
               (eql (window-start window)
                    (save-excursion
                      (goto-char ghostel--cursor-char-pos)
                      (line-beginning-position))))
          (when-let* ((dlh (with-selected-window window
                             (default-line-height)))
                      (body-pixel-height (or body-pixel-height
                                             (window-body-height window t)))
                      (screen-lines (/ (float body-pixel-height)
                                       (float dlh)))
                      (ws (window-start window))
                      (ws-lines-to-end (ghostel--lines-to-end ws)))
            (<= ws-lines-to-end (1+ (floor screen-lines))))))))

(defun ghostel--anchored-windows (&optional buffer all-frames)
  "Return anchored Ghostel windows.
BUFFER and ALL-FRAMES have the same meaning as in `ghostel--windows'."
  (cl-remove-if-not #'ghostel--window-anchored-p
                    (ghostel--windows buffer all-frames)))

(defun ghostel--window-buffer-pairs (windows)
  "Return (WINDOW . BUFFER) pairs for WINDOWS."
  (mapcar (lambda (window) (cons window (window-buffer window))) windows))

(defun ghostel--window-buffer-pair-live-p (entry)
  "Return non-nil if ENTRY's window still shows ENTRY's buffer."
  (let ((window (car entry))
        (buffer (cdr entry)))
    (and (window-live-p window)
         (eq (window-buffer window) buffer))))

(defconst ghostel--set-window-vscroll-preserve-supported-p
  (let ((max-args (cdr (subr-arity (symbol-function 'set-window-vscroll)))))
    (or (eq max-args 'many)
        (and (integerp max-args) (>= max-args 4))))
  "Non-nil if `set-window-vscroll' accepts PRESERVE-VSCROLL-P.")

(defun ghostel--set-window-vscroll (window vscroll &optional pixels-p preserve-vscroll-p)
  "Call `set-window-vscroll' compatibly across Emacs versions.
Arguments will be WINDOW, VSCROLL, PIXELS-P and also PRESERVE-VSCROLL-P if
supported."
  (if ghostel--set-window-vscroll-preserve-supported-p
      (apply #'set-window-vscroll window vscroll pixels-p
             (list preserve-vscroll-p))
    (set-window-vscroll window vscroll pixels-p)))

(defconst ghostel--pixel-anchor-supported-p
  (let ((max-args (cdr (subr-arity (symbol-function 'window-text-pixel-size)))))
    (and (integerp max-args) (>= max-args 7)))
  "Non-nil when `window-text-pixel-size' accepts the cons FROM form.
Emacs 29 shipped the cons FROM that `ghostel--pixel-anchor' needs together
with IGNORE-LINE-AT-END (arity 7), so the arity probes for it; `fboundp'
would not, since the function predates the form.  Emacs 28 falls back to
line-count anchoring, exact for ghostel's uniform row heights.")

(defvar ghostel--uniform-windows nil
  "The windows for which `ghostel--uniform-rows-p' held before the redraw.")

(defun ghostel--uniform-rows-p (window)
  "Return non-nil if WINDOW shows only rows of the default height.
Return nil also if its display is out of date or ends before the buffer."
  (when-let* (((= (window-end window) (point-max)))
              (first (window-line-height 0 window))
              (last (window-line-height -1 window)))
    (pcase-let ((`(,height ,vpos ,ypos ,offbot) last))
      (= (- (+ ypos height offbot) (nth 2 first))
         (* (1+ vpos) (with-selected-window window (default-line-height)))))))

(defun ghostel--pixel-anchor-by-rows (window target body-height)
  "Return the `ghostel--pixel-anchor' of TARGET in WINDOW, or nil.
Lay out only the rows that fill BODY-HEIGHT at the default line height, and
of these in `ghostel--uniform-windows' only the repainted ones and those below.
Return nil when that is off by a row or more, when a row can span several
screen lines, or when TARGET is not at a line start."
  (let ((line-height (with-selected-window window (default-line-height))))
    (save-excursion
      (goto-char target)
      (when (and (bolp) truncate-lines (not (eq ghostel--input-mode 'line)))
        (forward-line (- (ceiling body-height line-height)))
        (let* ((start (point))
               (from (if (and (memq window ghostel--uniform-windows)
                              (<= (window-start window) start))
                         (max start (or (car ghostel--repainted-region) target))
                       start))
               (height (+ (* line-height (how-many "\n" start from))
                          ;; A height measured from a plain position is short
                          ;; by the vscroll.
                          (if (= from target)
                              0
                            (+ (window-vscroll window t)
                               (cdr (window-text-pixel-size
                                     window from target))))))
               (excess (- height body-height)))
          (when (and (< excess line-height)
                     (or (>= excess 0) (= start (point-min))))
            (list start (max 0 excess) height)))))))

(defun ghostel--pixel-anchor (window target)
  "Return (START VSCROLL HEIGHT) anchoring TARGET at WINDOW's bottom.
Ask Emacs redisplay for the exact pixel position that places TARGET at
the bottom of WINDOW.  HEIGHT is the pixel height of START..TARGET.
WINDOW's buffer must be current."
  (when-let* ((body-height (window-body-height window t))
              ((> body-height 0)))
    (or (ghostel--pixel-anchor-by-rows window target body-height)
        ;; The cons FROM lays the text out twice: up to START and back.
        (when-let* ((size (window-text-pixel-size
                           window (cons target (- body-height)) target nil nil))
                    (start (nth 2 size)))
          (list start (max 0 (- (nth 1 size) body-height)) (nth 1 size))))))

(defun ghostel--top-pad-set (pad)
  "Pad PAD pixels above the first row; 0 removes the pad.
The pad is a PAD-pixel display line: a newline in a tiny face whose
`line-height' sets the height.  A `line-height' on the first row's own
newline would not do: redisplay drops it when the row fills the window
width, and the renderer rewrites that newline."
  (unless (eql pad ghostel--top-pad)
    (if (= pad 0)
        (delete-overlay ghostel--top-pad-overlay)
      (let ((ov (or ghostel--top-pad-overlay
                    (setq ghostel--top-pad-overlay
                          (make-overlay (point-min) (point-min))))))
        (unless (overlay-buffer ov)
          (move-overlay ov (point-min) (point-min)))
        (overlay-put ov 'before-string
                     (propertize "\n" 'face '(:inherit default :height 10)
                                 'line-height pad))))
    (setq ghostel--top-pad pad)))

(defun ghostel--top-pad-leftover (window target anchor)
  "Return the pixels WINDOW leaves free below TARGET, 0 unless it shows row 1.
ANCHOR is WINDOW's `ghostel--pixel-anchor' for TARGET, measured when
nil.  Call only with the pad cleared - see `ghostel--balance-top-pad'."
  (pcase (or anchor (ghostel--pixel-anchor window target))
    (`(,start ,_ ,height)
     (if (= start (point-min))
         (max 0 (- (window-body-height window t) height))
       0))
    (_ 0)))

(defun ghostel--balance-top-pad (window target)
  "Return WINDOW's pixel anchor for TARGET, its free space padded on top."
  ;; Measure with the pad cleared: whether a measurement counts the pad
  ;; line varies with build and geometry, and a tainted leftover feeds
  ;; back into the next pad.
  (ghostel--top-pad-set 0)
  (when-let* ((anchor (ghostel--pixel-anchor window target)))
    (when (memq ghostel-window-padding-balance '(center bottom t))
      (let ((leftover most-positive-fixnum))
        (dolist (w (ghostel--windows (current-buffer) t))
          (when (display-graphic-p (window-frame w))
            (setq leftover
                  (min leftover
                       (ghostel--top-pad-leftover
                        w target (and (eq w window) anchor))))))
        ;; A row or more means an unfilled grid, not a fractional-row gap.
        (unless (>= leftover (default-font-height))
          (ghostel--top-pad-set
           (if (eq ghostel-window-padding-balance 'bottom)
               leftover
             (/ leftover 2))))))
    anchor))

(defun ghostel--partial-redisplay-p (window)
  "Return non-nil if redisplay is faster without a forced start of WINDOW.
With a forced start it lays out the window once.  Without, it lays out
only the repainted rows, if any, or the window up to twice where the
conditions of `try_window_id' in xdisp.c do not hold.
WINDOW's buffer must be current."
  (and (eq window (selected-window))
       (display-graphic-p)
       (not (or line-spacing word-wrap show-trailing-whitespace
                display-line-numbers))
       ;; `ghostel--balance-top-pad' changes the overlay in each redraw.
       (eql ghostel--top-pad 0)
       (null (cdr (ghostel--windows (current-buffer) t)))
       (pcase ghostel--repainted-region
         (`(,beg . ,end)
          ;; A change of more rows is faster with a forced start.
          (and (> beg (window-start window))
               (<= (- (ghostel--lines-to-end beg) (ghostel--lines-to-end end))
                   (/ (window-screen-lines) 5))))
         (_ t))))

(defun ghostel--anchor-window (&optional window force following)
  "Scroll WINDOW so that the last row is aligned to the bottom of the window.
In graphical frames, use Emacs's pixel layout for exact bottom alignment.
In text frames, use line-count geometry with no vscroll.
Do nothing unless WINDOW displays a live Ghostel terminal.
A `ghostel-inhibit-anchor-functions' hook can veto anchoring a window,
or only its point snap.

The live cursor is never scrolled out of view: when bottom-aligning
`point-max' would push the cursor's line above `window-start' (a shrunken
window over a mostly-empty grid), the anchor starts at the cursor's line
instead.  `ghostel--window-anchored-p' recognizes such a clamped window
as still following the output.

Copy mode is never anchored (the viewport is frozen).
Otherwise WINDOW anchors while `ghostel--window-follows-p' holds,
or when FOLLOWING (the caller established the follow before the render moved
the cursor) or FORCE (deliberate anchors such as paste/yank) is non-nil.
Semi-char/char/Emacs snap point to the live cursor;
line mode keeps the user's point."
  (when-let* ((window (or window (selected-window)))
              (buffer (window-buffer window))
              ((with-current-buffer buffer
                 (and (derived-mode-p 'ghostel-mode)
                      (ghostel--terminal-live-p)
                      (or force following
                          (ghostel--window-follows-p window)))))
              ;; Per-window veto: a consumer (e.g. evil-ghostel) can
              ;; keep point roaming off the live cursor while the
              ;; buffer stays in a follow-capable input mode.
              ;; Boxed in a list so that a nil result passes `when-let*'.
              (veto (list (with-current-buffer buffer
                            (run-hook-with-args-until-success
                             'ghostel-inhibit-anchor-functions window force))))
              ((memq (car veto) '(nil keep-point)))
              (partial (list (with-current-buffer buffer
                               (ghostel--partial-redisplay-p window)))))
    (with-selected-window window
      (with-current-buffer buffer
        (let* ((target (point-max))
               ;; Line mode's input region is user-owned; keep point instead
               ;; of snapping it to the terminal cursor.
               (orig (point))
               (cursor (and (not (eq ghostel--input-mode 'line))
                            ghostel--cursor-char-pos))
               (cursor-bol (and cursor
                                (save-excursion
                                  (goto-char cursor)
                                  (line-beginning-position))))
               (anchor (or (and (display-graphic-p (window-frame window))
                                ghostel--pixel-anchor-supported-p
                                (ghostel--balance-top-pad window target))
                           (save-excursion
                             (goto-char target)
                             (let ((lines (- (if (bolp) 0 1)
                                             (floor (window-screen-lines)))))
                               ;; Wrapped line-mode input spans several screen lines.
                               (if (eq ghostel--input-mode 'line)
                                   (vertical-motion lines)
                                 (forward-line lines)))
                             (list (point) 0))))
               (start (if (and cursor-bol (< cursor-bol (car anchor)))
                          cursor-bol
                        (car anchor)))
               ;; A vscroll would partially clip the cursor's row whenever
               ;; it is the top line; a clamped start sits on a line
               ;; boundary anyway.
               (vscroll (if (and cursor-bol (= cursor-bol start))
                            0
                          (nth 1 anchor))))
          ;; Setting the start makes redisplay lay out the whole window again,
          ;; also when the position stays the same.
          (unless (and (car partial)
                       (= start (window-start window))
                       (= vscroll (window-vscroll window t)))
            (set-window-start window start))
          (ghostel--set-window-vscroll window vscroll t t)
          ;; Only a terminal wider than WINDOW has columns to scroll to.
          (when (and (> (window-hscroll window) 0)
                     ghostel--term-cols
                     (<= ghostel--term-cols (window-max-chars-per-line window)))
            (set-window-hscroll window 0))
          (unless (car veto)
            (set-window-point window (if (eq ghostel--input-mode 'line)
                                         orig
                                       (or cursor target)))))))))

(defun ghostel--commit-frame (buffer)
  "Render BUFFER's terminal grid now, committing any pending resize.
`ghostel--redraw-now' declines without a render window, in copy mode,
and when a redraw-inhibit hook asks; the grid is then rendered directly."
  (ghostel--redraw-now buffer t)
  (with-current-buffer buffer
    (when (and ghostel--pending-redraw ghostel--term)
      (let ((inhibit-read-only t)
            (inhibit-modification-hooks t))
        (when (with-selected-window (or (ghostel--get-render-window buffer)
                                        (selected-window))
                (with-current-buffer buffer
                  (ghostel--redraw ghostel--term (eq ghostel--input-mode 'line) t)))
          (setq ghostel--pending-redraw nil
                ghostel--force-next-redraw nil)
          (ghostel--schedule-link-detection))))))

(defun ghostel--maybe-defer-redraw (buffer)
  "Defer BUFFER's redraw if a `ghostel-inhibit-redraw-functions' hook asks.
Return non-nil when deferred, after rescheduling `ghostel--redraw-now'
for BUFFER; return nil to let the redraw proceed."
  (when (with-demoted-errors "ghostel-inhibit-redraw-functions error: %S"
          (run-hook-with-args-until-success
           'ghostel-inhibit-redraw-functions buffer))
    (setq ghostel--redraw-timer
          (run-with-timer ghostel-timer-delay nil
                          #'ghostel--redraw-now buffer))
    t))

(defun ghostel--redraw-now (buffer &optional force)
  "Attempt to redraw BUFFER and retain the request until it succeeds.
The renderer preserves buffer positions while applying terminal mutations;
this function anchors windows that were following the live viewport.

With FORCE non-nil, redraw even while synchronized output (mode 2026)
is open.  Normal redraws remain pending when the native renderer declines
them during synchronized output or when BUFFER has no render window."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq ghostel--pending-redraw t)
      (when force (setq ghostel--force-next-redraw t))
      (when ghostel--redraw-timer
        (cancel-timer ghostel--redraw-timer)
        (setq ghostel--redraw-timer nil))
      (when (and ghostel--term
                 (ghostel--terminal-live-p)
                 (not (ghostel--maybe-defer-redraw buffer)))
        (when-let* ((render-win (ghostel--get-render-window buffer)))
          ;; Pause line mode if alt-screen just turned on.  This must run
          ;; before the snapshot so a pause can take ownership of its input.
          (ghostel--line-mode-pre-redraw)
          (let (rendered)
            (let* ((ghostel--uniform-windows
                    ;; First, as selecting another window for a moment makes
                    ;; Emacs report every display as out of date.
                    (seq-filter #'ghostel--uniform-rows-p
                                (get-buffer-window-list buffer nil t)))
                   (anchored (ghostel--anchored-windows buffer t))
                   ;; Line-mode input is not part of libghostty's grid.  Remove
                   ;; it while native rendering runs, then restore it after
                   ;; rendering.
                   (line-snapshot (and (eq ghostel--input-mode 'line)
                                       (ghostel--line-mode-snapshot)))
                   (inhibit-read-only t)
                   (inhibit-redisplay t)
                   (inhibit-modification-hooks t)
                   (gc-cons-threshold most-positive-fixnum))
              (setq rendered
                    (with-selected-window render-win
                      ;; FULL and FORCE-SYNC are separate native policies.
                      (ghostel--redraw ghostel--term
                                       (or ghostel--repair-pending
                                           (eq ghostel--input-mode 'line))
                                       ghostel--force-next-redraw)))
              (when rendered
                (when (and ghostel--repair-pending ghostel--cursor-char-pos)
                  (goto-char ghostel--cursor-char-pos))
                (setq ghostel--pending-redraw nil
                      ghostel--force-next-redraw nil
                      ghostel--repair-pending nil))
              (let ((type cursor-type))
                (ghostel--apply-cursor-style)
                ;; Redisplay does not notice a new `cursor-type' by itself.
                (unless (equal type cursor-type)
                  (force-mode-line-update)))
              ;; FOLLOWING=t: the render advanced the cursor while preserving
              ;; window-point, so the pre-render snapshot carries the Emacs-mode
              ;; follow decision.
              (dolist (win anchored) (ghostel--anchor-window win nil t))
              (let ((line-restored
                     (and line-snapshot
                          (ghostel--line-mode-restore line-snapshot))))
                ;; Restore failed because the prompt moved or disappeared;
                ;; forward the saved input rather than silently losing it.
                (when (and line-snapshot (not line-restored))
                  (let ((input (plist-get line-snapshot :input)))
                    (when (and input (> (length input) 0))
                      (ghostel--write-pty ghostel--term input)
                      (message
                       "ghostel: line-mode prompt lost; input forwarded raw"))))
                ;; Restored input can extend below the window.
                (when line-restored
                  (dolist (win anchored)
                    (unless (pos-visible-in-window-p
                             (save-excursion (goto-char (point-max))
                                             (vertical-motion 0 win)
                                             (point))
                             win)
                      (ghostel--anchor-window win nil t))))
                (when rendered (ghostel--deactivate-repainted-region))
                (ghostel--schedule-link-detection))
              ;; Resume line mode if alt-screen just turned off, and update the
              ;; alt-screen-prev cache for the next cycle.
              (ghostel--line-mode-post-redraw)
              (ghostel--detect-password-prompt))
            ;; Outside the render `let*' so user code runs without the
            ;; render inhibits.
            (when (and rendered ghostel-foreground-change-functions)
              (ghostel--notify-foreground-change))))))))

(defun ghostel-force-redraw ()
  "Force an immediate terminal redraw, bypassing synchronized-output batching.
Repaints now even while the terminal program holds mode 2026 open, so a
buffer left showing stale content (e.g. revealed mid-frame) recovers.
Requires the buffer to be visible in a window; has no effect otherwise."
  (interactive)
  (ghostel--redraw-now (current-buffer) t))


;;; Window resize

(defun ghostel--cell-pixel-scale ()
  "Return one positive integer multiplier for reporting and image rendering.
Use the configured override, or automatic frame detection."
  (cond
   ((eq ghostel-cell-pixel-scale 'auto)
    (or (ghostel--detect-cell-pixel-scale) 1))
   ((and (integerp ghostel-cell-pixel-scale) (> ghostel-cell-pixel-scale 0))
    ghostel-cell-pixel-scale)
   (t (user-error "Option ghostel-cell-pixel-scale must be auto or a positive integer (got %S)"
                  ghostel-cell-pixel-scale))))

(defun ghostel--detect-cell-pixel-scale ()
  "Return the graphical frame's backing scale rounded up, or nil on a TTY.
The resulting positive integer is used for both reporting and rendering."
  (when (display-graphic-p)
    (max 1 (ceiling (frame-scale-factor (selected-frame))))))

(defun ghostel--cell-height ()
  "Return the terminal cell height in logical pixels.
The buffer's default font height plus its `line-spacing' in pixels.
Redisplay scales a float `line-spacing' by the frame's char height, not
by the buffer's font height, and truncates the result."
  (+ (default-font-height) (ghostel--line-spacing-pixels)))

(defun ghostel--apply-line-spacing ()
  "Set `line-spacing' from `ghostel-line-spacing'.
Use nil for 0: with any other value redisplay does not update single rows."
  (setq-local line-spacing (unless (eql ghostel-line-spacing 0)
                             ghostel-line-spacing))
  (ghostel--shield-line-spacing))

(defun ghostel--shield-line-spacing (&optional frame)
  "Set a nil `line-spacing' to 0 where nil does not do.
That is if the default value or FRAME sets a spacing, and in line mode, where
Emacs can show wrong text after an edit of Hebrew or Arabic input."
  (unless (or line-spacing
              (and (not (eq ghostel--input-mode 'line))
                   (memq (default-value 'line-spacing) '(nil 0))
                   (memq (frame-parameter frame 'line-spacing) '(nil 0))))
    (setq-local line-spacing 0)))

(defun ghostel--line-spacing-pixels ()
  "Return the buffer's nonnegative extra row spacing in logical pixels."
  (cond ((not (display-graphic-p)) 0)
        ((integerp line-spacing) (max 0 line-spacing))
        ((floatp line-spacing)
         (max 0 (truncate (* line-spacing (frame-char-height)))))
        (t 0)))

(defun ghostel--set-size-with-cell-dims (term rows cols)
  "Resize TERM to ROWS×COLS with the render window's cell dimensions.
Native code derives reported pixels and raster density from these metrics."
  (let* ((buffer (current-buffer))
         (window (or (ghostel--get-render-window buffer) (selected-window))))
    (with-selected-window window
      (with-current-buffer buffer
        (ghostel--set-size term rows cols (default-font-width)
                           (ghostel--cell-height) (ghostel--cell-pixel-scale)))))
  (setq ghostel--given-size (cons cols rows)))

(define-obsolete-function-alias 'ghostel--desired-size
  #'ghostel-window-size "0.64.0")

(defun ghostel-window-size ()
  "Return (COLS . ROWS) fitting the windows showing this buffer, nil if none."
  (when-let* ((windows (ghostel--windows (current-buffer) t)))
    (funcall (or (default-value 'window-adjust-process-window-size-function)
                 #'window-adjust-process-window-size-smallest)
             ghostel--process windows)))

(defun ghostel--adjust-size (window &optional force)
  "Resize the terminal to match WINDOW's buffer dimensions.
If WINDOW was anchored to the live viewport before the size change,
keep it anchored.  Redraw synchronously when the terminal size
actually changes.  When FORCE is non-nil, run the resize/redraw
path even when the row/column count is unchanged."
  ;; Buffer-local `window-size-change-functions' are run by redisplay
  ;; with an arbitrary buffer current, so the terminal state must be
  ;; resolved from WINDOW's buffer.
  (with-current-buffer (window-buffer window)
    (when (and ghostel--term (or ghostel--process ghostel--resize-function)
               (ghostel--terminal-live-p))
      (when (ghostel--window-anchored-p
             window (window-old-body-pixel-height window))
        (ghostel--anchor-window window))
      (when-let* ((size (ghostel-window-size))
                  (width (car size))
                  (height (cdr size)))
        (let* ((same-size-p (and (eql height ghostel--term-rows)
                                 (eql width ghostel--term-cols)))
               ;; Don't resize on minibuffer-induced rows-only change.
               ;; E.g. fish clears and re-emits its prompt on every SIGWINCH; a
               ;; `consult-buffer'/`M-x' cycle that grows then shrinks the body
               ;; would otherwise produce two prompt repaints in quick succession.
               ;; Skip the deferral on the alt screen TUIs.
               (minibuffer-excepted-p (and (active-minibuffer-window)
                                           (eql width ghostel--term-cols)
                                           (not (ghostel--alt-screen-p ghostel--term)))))
          (when (or force (and (not same-size-p) (not minibuffer-excepted-p)))
            (if ghostel--resize-function
                (funcall ghostel--resize-function
                         (cons (max 1 width) (max 1 height)))
              (ghostel--set-size-with-cell-dims ghostel--term (max 1 height) (max 1 width))
              (setq ghostel--force-next-redraw t)
              ;; Redraw synchronously so the buffer is updated before
              ;; Emacs displays the stale content at the new window size.
              (ghostel--redraw-now (current-buffer)))))))))

(defun ghostel-fit-window (window)
  "Size the terminal that WINDOW shows to the windows showing it.
The size is applied, or passed to a bridged terminal's RESIZE function,
also when it is the terminal's size already.  Copy mode keeps the size."
  (ghostel--adjust-size window t))

(defun ghostel--adjust-displayed-sizes (_frame)
  "Refit every displayed terminal whose windows no longer match its grid."
  (dolist (buffer (ghostel-buffer-list))
    (with-current-buffer buffer
      (when-let* ((size (and (or ghostel--process ghostel--resize-function)
                             (ghostel-window-size))))
        (unless (and (eql (cdr size) ghostel--term-rows)
                     (eql (car size) ghostel--term-cols))
          (ghostel--adjust-size (car (ghostel--windows buffer t))))))))

(defun ghostel--around-font-scale (fn args &optional buffer)
  "Resize and re-anchor Ghostel windows around font scaling by FN with ARGS.
When BUFFER is non-nil, only refit windows showing BUFFER."
  (let ((anchored (ghostel--window-buffer-pairs
                   (ghostel--anchored-windows buffer 'visible))))
    (prog1 (apply fn args)
      (dolist (window (ghostel--windows buffer 'visible))
        (when (window-live-p window)
          (with-current-buffer (window-buffer window)
            (ghostel--adjust-size window t))))
      (dolist (entry anchored)
        (when (ghostel--window-buffer-pair-live-p entry)
          (ghostel--anchor-window (car entry)))))))

(defun ghostel--around-local-font-scale (fn &rest args)
  "Resize and re-anchor around local text scaling by FN with ARGS."
  (ghostel--around-font-scale fn args (current-buffer)))

(defun ghostel--around-global-font-scale (fn &rest args)
  "Resize and re-anchor around global text scaling by FN with ARGS."
  (ghostel--around-font-scale fn args))

(unless (advice-member-p #'ghostel--around-local-font-scale 'text-scale-mode)
  (advice-add 'text-scale-mode :around #'ghostel--around-local-font-scale))
;; `buffer-face-set', `buffer-face-toggle' and `variable-pitch-mode' all
;; remap through `buffer-face-mode', which rescales the font.
(unless (advice-member-p #'ghostel--around-local-font-scale 'buffer-face-mode)
  (advice-add 'buffer-face-mode :around #'ghostel--around-local-font-scale))
(when (and (fboundp 'global-text-scale-adjust)
           (not (advice-member-p #'ghostel--around-global-font-scale
                                 'global-text-scale-adjust)))
  (advice-add 'global-text-scale-adjust :around #'ghostel--around-global-font-scale))


;;; Mode hooks

(defun ghostel--sync-tty-composition (window)
  "Sync `auto-composition-mode' with WINDOW's frame for ghostel buffers.
On a TTY frame, set the buffer-local value to the frame's `tty-type'
so composition is inhibited there (works around TTY column drift on
VS-16 emoji clusters, see debbugs#81052).
On a GUI frame, leave the value alone: it is either t (mode-init default;
composition stays on) or a string from a prior TTY display (string never
matches a GUI's nil `tty-type', so composition still stays on for the GUI
and the TTY display that needs it off keeps working in parallel)."
  (when-let* (((windowp window))
              (tt (tty-type (window-frame window))))
    (with-current-buffer (window-buffer window)
      (when (and (derived-mode-p 'ghostel-mode)
                 (not (equal auto-composition-mode tt)))
        (setq-local auto-composition-mode tt)))))

(defun ghostel--tty-esc (map)
  "Translate a lone ESC to `escape' in ghostel terminal-input buffers.
`menu-item' filter on the ESC entry of a TTY's `input-decode-map'.
When no follow-up byte arrives within `ghostel-tty-escape-delay',
yield the `escape' event; otherwise return MAP so escape sequences
and ESC-as-meta decode as usual."
  (if (and ghostel-tty-escape-delay
           (ghostel--terminal-input-mode-p)
           ghostel--term
           (let* ((keys (this-single-command-keys))
                  (len (length keys)))
             (and (> len 0)
                  (eq (aref keys (1- len)) ?\e)
                  ;; The first ESC of a fast pair is already committed
                  ;; when the second decodes; leave the second raw so
                  ;; [27 27] reaches the ESC ESC binding instead of
                  ;; the unbound ESC <escape>.
                  (not (and (> len 1) (eq (aref keys (- len 2)) ?\e)))))
           (sit-for ghostel-tty-escape-delay))
      [escape]
    map))

(defun ghostel--tty-esc-init (&optional frame)
  "Install the lone-ESC to `escape' filter on FRAME's terminal.
Only acts on text terminals; re-wraps if another package later
replaced the entry.  The wrapped entry may itself be another
package's filter (e.g. evil's) — nested filters compose, with at
most one translation delay paid per key.  The filter is inert
outside ghostel terminal-input buffers, so no uninstall is needed."
  (let ((term (frame-terminal frame)))
    (when (eq (terminal-live-p term) t)
      ;; `input-decode-map' is terminal-local; select the frame to
      ;; read and modify the right terminal's map.
      (with-selected-frame (or frame (selected-frame))
        ;; `lookup-key' resolves menu-item filters to the wrapped map,
        ;; dropping another package's wrapper — read the entry
        ;; structurally.
        (let* ((cell (assq ?\e (cdr input-decode-map)))
               (raw (if cell (cdr cell)
                      (lookup-key input-decode-map [?\e]))))
          ;; Recognize our wrapper by its :filter tag; `define-key'
          ;; copies the menu-item list, so object identity won't do.
          (unless (if cell
                      (and (eq (car-safe raw) 'menu-item)
                           (eq (cadr (memq :filter raw)) 'ghostel--tty-esc))
                    (terminal-parameter term 'ghostel--tty-esc-map))
            (set-terminal-parameter term 'ghostel--tty-esc-map (or raw t))
            ;; package-lint's reserved-key check matches literal
            ;; vectors only; a translation-map entry is not a
            ;; reserved binding.
            (define-key input-decode-map (vector ?\e)
              `(menu-item "" ,raw :filter ghostel--tty-esc))))))))

(defun ghostel--tty-esc-window-change (window)
  "Install the lone-ESC filter on WINDOW's frame terminal.
Covers ghostel buffers displayed on frames created after the buffer,
e.g. a later \"emacsclient -t\" session."
  (when (windowp window)
    (ghostel--tty-esc-init (window-frame window))))

(defun ghostel--pre-redisplay (window)
  "Render pending terminal state before displaying this buffer in WINDOW."
  (ghostel--shield-line-spacing (window-frame window))
  (when ghostel--pending-redraw
    (ghostel--redraw-now (current-buffer))))

(defun ghostel--window-buffer-change (window)
  "Anchor WINDOW when its buffer is displayed.
Before Emacs 31 the hook runs in whatever buffer is current; from Emacs 31
it runs in its own buffer, also for the buffer WINDOW lost."
  (when (and (window-live-p window)
             (or (< emacs-major-version 31)
                 (eq (window-buffer window) (current-buffer))))
    (ghostel--anchor-window window)))

(defun ghostel--minibuffer-exit ()
  "Schedule anchoring of all the currently anchored Ghostel windows.
The minibuffer when used with packages such as Vertico can cause a resize of
a Ghostel window making it lose its anchoring."
  (when-let* ((anchored (ghostel--window-buffer-pairs
                         (ghostel--anchored-windows))))
    (run-at-time 0 nil
                 (lambda ()
                   (dolist (entry anchored)
                     (when (ghostel--window-buffer-pair-live-p entry)
                       (ghostel--anchor-window (car entry))))))))

(defun ghostel--minibuffer-exit-maybe-leave ()
  "Run `ghostel-maybe-leave-input' after a minibuffer command, deferred.
Deferred so the originating window and point settle first (`consult-line's
marker-based point landing can lag minibuffer teardown).  Only fires in the
buffer the minibuffer was entered from: switching to a ghostel buffer via
the minibuffer is an arrival, often with a stale restored point, not point
leaving the input.  See `ghostel-point-leave-input-mode'."
  (when-let* ((win (minibuffer-selected-window))
              (origin (window-buffer win))
              ((provided-mode-derived-p
                (buffer-local-value 'major-mode origin) 'ghostel-mode)))
    (run-at-time 0 nil
                 (lambda ()
                   (when (and (buffer-live-p origin)
                              (eq (window-buffer (selected-window)) origin))
                     (with-current-buffer origin
                       (ghostel-maybe-leave-input)))))))

(defun ghostel--query-before-killing-p ()
  "Return non-nil when `ghostel-query-before-killing' wants confirmation."
  (and (process-live-p ghostel--process)
       (or (eq ghostel-query-before-killing t)
           (and (eq ghostel-query-before-killing 'auto)
                (ghostel-command-running-p)))))

(defun ghostel--kill-buffer-query ()
  "Return non-nil when the current ghostel buffer may be killed."
  (or (not (ghostel--query-before-killing-p))
      (yes-or-no-p (format "Buffer %S has a running process; kill it? "
                           (buffer-name (current-buffer))))))

(defun ghostel--kill-emacs-query ()
  "Return non-nil when no ghostel buffer objects to Emacs exiting."
  (let ((names (mapcan (lambda (b)
                         (and (with-current-buffer b (ghostel--query-before-killing-p))
                              (list (buffer-name b))))
                       (ghostel-buffer-list))))
    (or (null names)
        (yes-or-no-p (format "Ghostel buffers with running processes (%s); exit anyway? "
                             (string-join names ", "))))))

(add-hook 'kill-emacs-query-functions #'ghostel--kill-emacs-query)


;;; Major mode

(defun ghostel--change-major-mode-guard ()
  "Signal a `user-error' while the buffer's terminal process is live.
A mode change runs `kill-all-local-variables', wiping the buffer-locals
the native module and PTY depend on; once the process is dead the mode
may change freely (`ghostel-compile' finalize relies on this).  A stream
of the terminal is closed."
  (when (process-live-p ghostel--process)
    (user-error "Cannot change major mode in a live ghostel buffer"))
  (ghostel-close-stream)
  (ghostel--top-pad-set 0))

;; Like `term-mode': the buffer is not for ordinary text editing, and
;; `read-only-mode' must not drag in `view-mode' under `view-read-only'.
(put 'ghostel-mode 'mode-class 'special)

(define-derived-mode ghostel-mode fundamental-mode "Ghostel"
  "Major mode for Ghostel terminal emulator."
  (hack-dir-local-variables)
  (when-let* ((cell (assq 'ghostel-environment dir-local-variables-alist))
              (value (cdr cell))
              ((ghostel--safe-environment-p value)))
    (setq-local ghostel-environment value))
  (buffer-disable-undo)
  (font-lock-mode -1)
  (face-remap-add-relative 'default 'ghostel-default)
  ;; `font-lock-mode' can still be re-enabled by user configuration that
  ;; forces `font-lock-defaults' globally (e.g. Doom Emacs).  When active,
  ;; JIT-lock calls `font-lock-unfontify-region' on every redraw, which
  ;; strips the per-cell `face' text-properties the native module writes.
  ;; Neutralise the unfontify pass so face props survive regardless of
  ;; whether font-lock ends up on.  `ghostel-mode' has no keywords, so
  ;; skipping unfontify has no other effect.
  (setq-local font-lock-unfontify-region-function #'ignore)
  ;; The terminal renderer owns the buffer contents.  Read-only until
  ;; a process spawn runs `ghostel--sync-read-only'.
  (setq buffer-read-only t)
  ;; Live terminal-input modes clear `buffer-read-only' and instead
  ;; intercept foreign edits here: insertions are forwarded to the PTY,
  ;; deletions repaired by a full redraw after the command;
  ;; see `ghostel--sync-read-only'.
  ;; Depth 90 so other hook members still see an insertion before the
  ;; forwarding removes it.
  (add-hook 'after-change-functions
            #'ghostel--forward-inserts-after-change 90 t)
  (setq-local scroll-margin 0)
  (setq-local auto-hscroll-mode nil)
  (setq-local hscroll-margin 0)
  ;; `visual-line-mode' off resets `truncate-lines', so this has to come first.
  (when global-visual-line-mode (visual-line-mode -1))
  (setq-local truncate-lines t)
  ;; Rows start at the left edge whatever their text.
  (setq-local bidi-paragraph-direction 'left-to-right)
  (setq-local scroll-conservatively 101)
  ;; NBSP is ordinary terminal padding; don't let `nobreak-space' repaint it.
  (setq-local nobreak-char-display nil)
  (ghostel--apply-line-spacing)
  ;; Shield row geometry from a global `default-text-properties':
  ;; `line-spacing'/`line-height' properties supplied through its fallback
  ;; inflate rendered rows invisibly to the `window-screen-lines' sizing math.
  (setq-local default-text-properties nil)
  (setq-local filter-buffer-substring-function #'ghostel--filter-buffer-substring)
  ;; expose cwd to buffer-menu/ibuffer
  (setq-local list-buffers-directory (expand-file-name default-directory))
  (ghostel--buffer-identification-update)
  ;; bookmark this buffer's cwd (loads ghostel-bookmark.el lazily on use)
  (setq-local bookmark-make-record-function #'ghostel-bookmark-make-record)
  ;; X11 and pgtk deliver drops through `special-event-map' and the
  ;; `dnd-protocol-alist' machinery, so the `<drag-n-drop>' binding in
  ;; `ghostel-mode-map' is never consulted there; intercept file drops
  ;; buffer-locally instead.  NS and w32 bind `[drag-n-drop]' in the
  ;; global map, which the keymap binding shadows.
  (setq-local dnd-protocol-alist
              (append '(("^file:///" . ghostel--dnd-handle-file)
                        ("^file://"  . ghostel--dnd-handle-file)
                        ("^file:"    . ghostel--dnd-handle-file))
                      dnd-protocol-alist))
  ;; `yank-media' sends a clipboard image or PDF as a temp file.
  (when (fboundp 'yank-media-handler)   ; Emacs 29+
    (yank-media-handler '("image/.*" application/pdf)
                        #'ghostel--yank-media-data))
  ;; Accept any image flavor and PDF: stock autoselect only prefers
  ;; png/jpeg, stranding e.g. TIFF-only clipboards (Qt apps on macOS).
  (when (boundp 'yank-media-preferred-types)  ; Emacs 31+
    (setq-local yank-media-preferred-types
                (append yank-media-preferred-types
                        (list (lambda (types)
                                (append
                                 (seq-filter
                                  (lambda (type)
                                    (string-prefix-p "image/"
                                                     (symbol-name type)))
                                  types)
                                 (and (memq 'application/pdf types)
                                      '(application/pdf))))))))
  ;; Save this buffer's dir + identity in the desktop file
  (setq-local desktop-save-buffer #'ghostel-desktop-save-buffer)
  (setq ghostel--input-mode 'semi-char)
  (setq ghostel--scroll-intercept-active t)
  ;; Let C-g reach the keymap instead of triggering keyboard-quit.
  ;; When inhibit-quit is non-nil, C-g sets quit-flag and delivers
  ;; the character through normal input dispatch.
  (setq-local inhibit-quit t)

  (add-function :after after-focus-change-function #'ghostel--frame-focus-flags)
  (add-function :after after-focus-change-function #'ghostel--focus-change)
  (add-hook 'window-selection-change-functions #'ghostel--focus-change)
  (add-hook 'window-buffer-change-functions #'ghostel--focus-change)
  (add-hook 'window-buffer-change-functions #'ghostel--adjust-displayed-sizes)
  (add-hook 'window-buffer-change-functions #'ghostel--window-buffer-change nil t)
  (add-hook 'window-buffer-change-functions #'ghostel--sync-tty-composition nil t)
  (add-hook 'window-buffer-change-functions #'ghostel--tty-esc-window-change nil t)
  (add-hook 'kill-buffer-hook #'ghostel-status--kill-buffer nil t)
  (add-hook 'pre-redisplay-functions #'ghostel--pre-redisplay nil t)
  (add-hook 'window-size-change-functions #'ghostel--adjust-size nil t)
  (add-hook 'minibuffer-exit-hook #'ghostel--minibuffer-exit)
  (add-hook 'minibuffer-exit-hook #'ghostel--minibuffer-exit-maybe-leave)
  (add-hook 'activate-mark-hook #'ghostel--mark-activated nil t)
  (add-hook 'isearch-mode-end-hook #'ghostel-maybe-leave-input nil t)
  (add-hook 'kill-buffer-query-functions #'ghostel--kill-buffer-query nil t)
  (add-hook 'change-major-mode-hook #'ghostel--change-major-mode-guard nil t)
  ;; Eldoc link echo, thing-at-point providers, file-name-at-point.
  (ghostel-links-setup)
  ;; Lone-ESC decoding on the creating terminal
  ;; (later TTY frames are covered by `ghostel--tty-esc-window-change' above).
  (ghostel--tty-esc-init)

  ;; Set up the comint/shell completion plumbing once per buffer so
  ;; `ghostel-line-mode-complete-at-point' has the right
  ;; `comint-dynamic-complete-functions', `comint-file-name-chars',
  ;; etc. ready when the user enters line mode.  The plumbing is
  ;; cheap and harmless outside line mode (the capf is added to
  ;; `completion-at-point-functions' but no one calls it).
  (shell-completion-vars)

  (use-local-map ghostel-semi-char-mode-map)
  (ghostel--suppress-interfering-modes)
  (ghostel-imenu-setup))

(defun ghostel--suppress-interfering-modes ()
  "Disable global minor modes that interfere with ghostel.
Suppresses `global-hl-line-mode' (and buffer-local `hl-line-mode') to
prevent redraw flicker."
  ;; global-hl-line-mode: opt this buffer out by setting the variable
  ;; buffer-locally to nil (as documented in the hl-line.el commentary).
  (when (bound-and-true-p global-hl-line-mode)
    (setq ghostel--saved-hl-line-mode t)
    (setq-local global-hl-line-mode nil)
    (when (fboundp 'global-hl-line-unhighlight)
      (global-hl-line-unhighlight)))
  ;; Buffer-local hl-line-mode
  (when (bound-and-true-p hl-line-mode)
    (setq ghostel--saved-hl-line-mode t)
    (hl-line-mode -1)))


;;; Buffer identity

(defun ghostel--identity-normalize (identity)
  "Return a copy of IDENTITY with its pairs sorted by key name."
  (sort (copy-sequence identity)
        (lambda (a b) (string< (symbol-name (car a)) (symbol-name (car b))))))

(defun ghostel--identity-equal (a b)
  "Return non-nil when identities A and B contain the same pairs."
  (equal (ghostel--identity-normalize a) (ghostel--identity-normalize b)))

(defun ghostel-identity-match-p (pattern identity)
  "Return non-nil when every (KEY . VALUE) pair of PATTERN is in IDENTITY.
PATTERN and IDENTITY are `ghostel-identity' alists."
  (seq-every-p (lambda (pair)
                 (equal (alist-get (car pair) identity) (cdr pair)))
               pattern))

(defun ghostel--normalize-root (root)
  "Return ROOT as a normalized directory path for `project-root' keys.
Remote ROOTs are used as-is; TRAMP expansion and abbreviation
depend on connection state and would make the key unstable."
  (if (file-remote-p root)
      (file-name-as-directory root)
    (abbreviate-file-name (file-name-as-directory (expand-file-name root)))))

(define-obsolete-function-alias 'ghostel--next-instance
  #'ghostel-next-instance "0.64.0")

(defun ghostel-next-instance (context)
  "Return 1 + the highest slot instance in use for CONTEXT.
CONTEXT is an identity alist without its `instance' pair."
  (let ((max 0))
    (dolist (b (buffer-list))
      (let ((id (buffer-local-value 'ghostel-identity b)))
        (when (and id
                   (ghostel--identity-equal
                    context (assq-delete-all 'instance (copy-alist id))))
          (setq max (max max (or (alist-get 'instance id) 0))))))
    (1+ max)))

(define-obsolete-function-alias 'ghostel--find-buffer-by-identity
  #'ghostel-find-buffer-by-identity "0.64.0")

(defun ghostel-find-buffer-by-identity (identity &optional predicate)
  "Return the first live ghostel buffer whose identity equals IDENTITY, or nil.
Only `ghostel-mode' buffers are considered: the permanent-local
identity outlives a major-mode change, but the slot claim must not.
Non-nil PREDICATE further filters candidates (called with the buffer),
so several buffers sharing IDENTITY cannot shadow one the caller wants."
  (seq-find (lambda (b)
              (and (buffer-live-p b)
                   (with-current-buffer b
                     (and (derived-mode-p 'ghostel-mode)
                          (ghostel--identity-equal ghostel-identity
                                                   identity)))
                   (if predicate (funcall predicate b) t)))
            (buffer-list)))


;;; Entry point

(defun ghostel--init-buffer (buffer &optional rows cols bridged)
  "Initialize BUFFER as a ghostel terminal.
This is the invariant boundary between an Emacs buffer and its native
terminal handle: BUFFER is made empty, renderer-coupled buffer-local
state is reset, and the newly created terminal is attached immediately
as BUFFER's buffer-local `ghostel--term'.  It intentionally does not
reset unrelated buffer-local state such as manual rename/identity bookkeeping.

Optional ROWS and COLS override size detection.  Otherwise terminal
dimensions come from BUFFER's displayed window when one exists,
otherwise from the selected window.  Height uses `window-screen-lines',
the metric the standard `adjust-window-size-function' path also uses,
not `window-body-height'.  The former divides the window's pixel height
by the buffer's `default-line-height', which respects
`face-remapping-alist' and `:height' on the default face; the latter
divides by frame char height.  When a theme remaps default —
`nano-light' / `nano-dark' do this — the two metrics disagree, and
using `window-body-height' would size the terminal to N rows only to
have the standard adjust-fn immediately resize to N-K, sending a
startup SIGWINCH that some TUI apps (Claude Code's /tui fullscreen)
handle imperfectly (issue #192).

This function does not start a process; callers decide what program to
spawn after initialization.  With BRIDGED non-nil none will be, and
`default-directory' need not exist."
  (unless (buffer-live-p buffer)
    (user-error "Cannot initialize dead buffer as ghostel terminal"))
  (unless (eq (null rows) (null cols))
    (user-error "ROWS and COLS must be provided together"))
  (with-current-buffer buffer
    ;; A local child's chdir failure would only surface as an immediate
    ;; exit; TRAMP reports remote ones itself.
    (unless (or bridged
                (file-remote-p default-directory)
                (file-directory-p default-directory))
      (user-error "Ghostel: directory %s does not exist" default-directory))
    (when (process-live-p ghostel--process)
      (user-error "Buffer %s already has a running ghostel process"
                  (buffer-name buffer)))
    (unless (derived-mode-p 'ghostel-mode)
      (ghostel-mode)
      ;; A mode hook that waits for a process can get BUFFER killed.
      (unless (buffer-live-p buffer)
        (user-error "Cannot initialize dead buffer as ghostel terminal")))
    (when ghostel--redraw-timer
      (cancel-timer ghostel--redraw-timer))
    (when ghostel--plain-link-detection-timer
      (cancel-timer ghostel--plain-link-detection-timer))
    (ghostel--clear-plain-link-detection-bounds)
    (ghostel-status--clear "")
    (ghostel-close-stream)
    (setq ghostel--term nil
          ghostel--term-rows nil
          ghostel--term-cols nil
          ghostel--process nil
          ghostel--pty-out-function nil
          ghostel--resize-function nil
          ghostel--send-files-function nil
          ghostel--password-pid nil
          ghostel--password-tty nil
          ghostel--pid nil
          ghostel--last-directory nil
          ghostel-title nil
          ghostel--osc-title nil
          ghostel--command-running nil
          ghostel--prompt-positions nil
          ghostel--given-size nil
          ghostel--last-foreground nil
          ghostel--shell-comm nil
          ghostel--shell-pgid-cache nil
          ghostel--shell-forked nil
          ghostel--shell-program nil
          ghostel--redraw-timer nil
          ghostel--pending-redraw nil
          ghostel--plain-link-detection-timer nil
          ghostel--force-next-redraw nil
          ghostel--repair-pending nil
          ghostel--cursor-pos nil
          ghostel--cursor-char-pos nil
          ghostel--repainted-region nil
          ghostel--pending-initial-line-mode nil)
    ;; A reused buffer may be in another input mode.  Leave it before
    ;; erasing, so that mode's change hooks don't see the erase.
    (ghostel--leave-input-mode t)
    (let ((inhibit-read-only t))
      (erase-buffer))
    (ghostel--sync-read-only)
    (ghostel--top-pad-set 0)
    ;; Reused buffers hold the previous session's title; drop it from
    ;; the mode line along with the buffer-local reset above.
    (ghostel--buffer-identification-update)
    (let* ((w (or (get-buffer-window buffer t) (selected-window)))
           (height (max 1 (or rows
                              (if (window-live-p w)
                                  (with-selected-window w
                                    (floor (window-screen-lines)))
                                24))))
           (width  (max 1 (or cols
                              (if (window-live-p w)
                                  (window-max-chars-per-line w)
                                80)))))
      ;; A TTY frame cannot show images: disable the protocol so apps'
      ;; support probes fail and they fall back to text rendering.
      (setq ghostel--term
            (ghostel--new height width
                          ghostel-max-scrollback
                          (if (or (display-graphic-p (window-frame w))
                                  (ghostel--daemon-dummy-frame-p (window-frame w)))
                              ghostel-kitty-graphics-storage-limit
                            0)
                          (ghostel--kitty-mediums-bits)
                          (and (equal ghostel-term "xterm-ghostty")
                               (concat "ghostty " ghostel--ghostty-version))))
      ;; Seed libghostty's cell dimensions before the process starts —
      ;; otherwise kitty graphics placements arriving in the very first
      ;; output (e.g. timg's transmit-and-place) compute grid_rows=0
      ;; and the terminal advances the cursor zero rows, leaving the
      ;; next prompt on top of the image.
      (ghostel--set-size-with-cell-dims ghostel--term height width)
      (ghostel--apply-palette ghostel--term)
      (ghostel--apply-bold-config ghostel--term))
    buffer))

(defun ghostel--create (name &optional display-action rows cols bridged)
  "Create a fresh ghostel buffer NAME and initialize its terminal.
DISPLAY-ACTION, when non-nil, is passed to `pop-to-buffer' before
terminal creation so size detection observes the window that will
display the terminal.  Optional ROWS, COLS and BRIDGED are passed
through to `ghostel--init-buffer'.  If initialization is interrupted by an error
or quit, the partially created buffer is killed before re-signaling."
  (let ((buffer (generate-new-buffer name)))
    (condition-case err
        (progn
          ;; Put the buffer in `ghostel-mode' before display so
          ;; `display-buffer-alist' rules can match on `derived-mode-p'.
          (with-current-buffer buffer
            (ghostel-mode))
          (when display-action
            (pop-to-buffer buffer display-action))
          (ghostel--init-buffer buffer rows cols bridged)
          buffer)
      ((error quit)
       (when (buffer-live-p buffer)
         (kill-buffer buffer))
       (signal (car err) (cdr err))))))

(defun ghostel--apply-initial-input-mode ()
  "Switch a new `ghostel' terminal to `ghostel-initial-input-mode'.
`char' applies now; `line' is deferred to the first prompt;
`semi-char' needs nothing."
  (pcase ghostel-initial-input-mode
    ('char (ghostel-char-mode))
    ('line (setq ghostel--pending-initial-line-mode t))))

(defun ghostel--start (context name &optional arg)
  "Find or create the ghostel slot for CONTEXT and pop to it.
CONTEXT is an identity alist without its `instance' pair; NAME is
the buffer name for a new instance-1 buffer.  ARG follows
`ghostel''s prefix conventions: a number selects that instance, any
other non-nil value creates the next free instance.  Returns the
buffer."
  (let* ((fresh (and arg (not (numberp arg))))
         (instance (cond ((numberp arg) arg)
                         (fresh (ghostel-next-instance context))
                         (t 1)))
         (identity (append context `((instance . ,instance))))
         (buf-name (if (> instance 1) (format "%s<%d>" name instance) name))
         (display-action (append display-buffer--same-window-action
                                 '((category . comint))))
         (existing (and (not fresh)
                        (ghostel-find-buffer-by-identity identity))))
    (if existing
        (progn
          (unless (buffer-local-value 'ghostel--term existing)
            (user-error "Ghostel buffer %s has no terminal"
                        (buffer-name existing)))
          (pop-to-buffer existing display-action)
          existing)
      (ghostel-create buf-name display-action identity))))

;;;###autoload
(defun ghostel (&optional arg)
  "Start a new Ghostel terminal.  If the buffer already exists, switch to it.
With a non-numeric prefix arg, create a new buffer.
With a numeric prefix ARG, switch to the buffer with that number or
create it if it doesn't exist yet.
The name of the buffer is determined by the value of `ghostel-buffer-name'.
Returns the buffer."
  (interactive "P")
  ;; The configured name is part of the plain-terminal slot key, so
  ;; wrappers that let-bind `ghostel-buffer-name' get their own slots.
  (ghostel--start `((kind . term) (name . ,ghostel-buffer-name))
                  ghostel-buffer-name arg))

;;;###autoload
(defun ghostel-new ()
  "Create a new Ghostel terminal, like \\[universal-argument] `ghostel'.
Returns the buffer."
  (interactive)
  (ghostel t))

(defun ghostel-exec (buffer program &optional args identity)
  "Run PROGRAM with ARGS as a ghostel terminal in BUFFER.

BUFFER is switched into `ghostel-mode' and sized to its displayed
window, or 80x24 if BUFFER is not displayed.  PROGRAM and ARGS are
passed as distinct argv entries, so shell metacharacters are not
interpreted.  Shell integration is not applied.

IDENTITY, when non-nil, is stored verbatim as the buffer's
`ghostel-identity'; include a `command' key to make bookmarks respawn the
program.  It defaults to \((kind . exec) (command . (PROGRAM . ARGS))).

Returns the lifecycle process object.
Signals `user-error' if BUFFER already has a live ghostel process."
  (ghostel--load-module t)
  (when (with-current-buffer buffer
          (process-live-p ghostel--process))
    (user-error "Buffer %s already has a running ghostel process"
                (buffer-name buffer)))
  (let* ((window (get-buffer-window buffer t))
         ;; Use `window-screen-lines' (not `window-body-height') so the
         ;; height matches the unit `window-adjust-process-window-size-smallest'
         ;; uses — see `ghostel--init-buffer' for why.
         (height (if window
                     (max 1 (with-selected-window window
                              (floor (window-screen-lines))))
                   24))
         (width (if window
                    (max 1 (window-max-chars-per-line window))
                  80)))
    (with-current-buffer buffer
      (ghostel--init-buffer buffer height width)
      (setq ghostel--initial-name (buffer-name)
            ghostel-identity
            (or identity
                ;; Copy ARGS so a caller reusing its list cannot mutate
                ;; the identity in place.
                `((kind . exec) (command . (,program . ,(copy-sequence args))))))
      (let ((remote-p (file-remote-p default-directory)))
        (ghostel--spawn-pty program args nil remote-p)))))

(defun ghostel-create (&optional name display identity)
  "Create and return a new ghostel terminal running `ghostel-shell'.

NAME is the buffer name (default `ghostel-buffer-name'), uniquified
when already taken.  DISPLAY, when non-nil, is a `display-buffer'
ACTION used to show the buffer.  The terminal starts in
`default-directory'.

Always creates a fresh terminal; reuse is the caller's job.
IDENTITY, when non-nil, is stored verbatim as the buffer's `ghostel-identity';
it defaults to the plain-terminal slot identity for NAME with the next free
instance - the same slot `ghostel' would allocate.
To run a specific program instead of a shell, see `ghostel-exec'."
  (ghostel--load-module t)
  ;; An empty name (a create-on-miss minibuffer submission) would make
  ;; `generate-new-buffer' signal; treat it as nil.
  (let* ((name (if (and name (not (string= name ""))) name
                 ghostel-buffer-name))
         (buf-name name))
    (unless identity
      (let* ((context `((kind . term) (name . ,name)))
             (instance (ghostel-next-instance context)))
        (setq identity `(,@context (instance . ,instance)))
        ;; Keep `ghostel--start's NAME<N> = instance N convention, so the
        ;; name suffix and the slot number cannot drift apart after a
        ;; kill-then-create.
        (when (> instance 1)
          (setq buf-name (format "%s<%d>" name instance)))))
    (let ((buffer (ghostel--create buf-name display)))
      (condition-case err
          (with-current-buffer buffer
            (setq ghostel--managed-buffer-name (buffer-name)
                  ghostel--initial-name (buffer-name)
                  ghostel-identity identity)
            (ghostel--start-process)
            (ghostel--apply-initial-input-mode))
        ((error quit)
         (when (buffer-live-p buffer) (kill-buffer buffer))
         (signal (car err) (cdr err))))
      buffer)))

(defun ghostel-other ()
  "Switch to the next ghostel terminal buffer, or create one."
  (interactive)
  (let* ((bufs (cl-remove-if-not
                (lambda (b)
                  (with-current-buffer b
                    (derived-mode-p 'ghostel-mode)))
                (buffer-list)))
         (current (current-buffer))
         (others (cl-remove current bufs)))
    (if others
        (pop-to-buffer (car others) (append display-buffer--same-window-action
                                            '((category . comint))))
      (ghostel (and bufs t)))))

(defun ghostel-buffer-list ()
  "Return all live `ghostel-mode' buffers, sorted alphabetically by name.
Sorted (not `buffer-list' order) so cycle commands advance through
the same sequence regardless of recent buffer-switch history."
  (sort (cl-remove-if-not
         (lambda (b) (with-current-buffer b (derived-mode-p 'ghostel-mode)))
         (buffer-list))
        (lambda (a b) (string< (buffer-name a) (buffer-name b)))))

(defun ghostel--cycle (bufs direction empty-msg single-msg)
  "Pop to the BUFS entry DIRECTION steps from current; wraps around.
DIRECTION is +1 or -1.  Signals `user-error' with EMPTY-MSG when
BUFS is empty.  Shows SINGLE-MSG when BUFS contains only the
current buffer.  If the current buffer is not in BUFS, jump to
the first or last entry depending on DIRECTION."
  (cond
   ((null bufs)
    (user-error "%s" empty-msg))
   ((and (= (length bufs) 1) (eq (car bufs) (current-buffer)))
    (message "%s" single-msg))
   (t
    (let* ((current (current-buffer))
           (idx (cl-position current bufs))
           (n (length bufs))
           (next (cond
                  ((null idx) (if (> direction 0) (car bufs) (car (last bufs))))
                  (t (nth (mod (+ idx direction) n) bufs)))))
      (pop-to-buffer next (append display-buffer--same-window-action
                                  '((category . comint))))))))

;;;###autoload
(defun ghostel-next ()
  "Switch to the next ghostel buffer (sorted by name, wraps around)."
  (interactive)
  (ghostel--cycle (ghostel-buffer-list) +1
                  "No ghostel buffers"
                  "Only one ghostel buffer"))

;;;###autoload
(defun ghostel-previous ()
  "Switch to the previous ghostel buffer (sorted by name, wraps around)."
  (interactive)
  (ghostel--cycle (ghostel-buffer-list) -1
                  "No ghostel buffers"
                  "Only one ghostel buffer"))

(defvar-local ghostel-annotation-function nil
  "Function adding text to this buffer's completion annotation.
It is called in the buffer without arguments and returns a string or nil,
which `ghostel-annotate-buffer' shows before the terminal title.")

(defun ghostel-annotate-buffer (name)
  "Return a completion annotation for the ghostel buffer named NAME, or nil.
The program status as in the buffer's mode line, the text of
`ghostel-annotation-function', then the terminal title capped at
`ghostel-annotation-title-width' columns."
  (when-let* ((buffer (get-buffer name)))
    (with-current-buffer buffer
      (let ((status (ghostel-status-label ghostel-program-status))
            (extra (and ghostel-annotation-function
                        (condition-case-unless-debug nil
                            (funcall ghostel-annotation-function)
                          (error nil))))
            (title ghostel-title))
        (when (or status extra title)
          (concat status
                  (and extra (concat "  " extra))
                  (when title
                    (concat "  " (if ghostel-annotation-title-width
                                     (truncate-string-to-width
                                      title ghostel-annotation-title-width nil nil t)
                                   title)))))))))

(defun ghostel--read-buffer (prompt bufs)
  "Prompt with PROMPT for one of BUFS via `read-buffer'.
Default candidate is the buffer `ghostel-next' would land on, so RET
matches the forward-cycle direction.  Returns the chosen buffer or
signals `user-error' if BUFS is empty."
  (when (null bufs)
    (user-error "No ghostel buffers"))
  (let* ((names (mapcar #'buffer-name bufs))
         (current (current-buffer))
         (idx (cl-position current bufs))
         (default (cond
                   ((null idx) (car names))
                   (t (nth (mod (1+ idx) (length bufs)) names))))
         (completion-extra-properties
          (list :annotation-function #'ghostel-annotate-buffer))
         (chosen (read-buffer prompt default t
                              (lambda (cand)
                                (let ((name (if (consp cand) (car cand) cand)))
                                  (member name names))))))
    (get-buffer chosen)))

;;;###autoload
(defun ghostel-list-buffers ()
  "Pick a ghostel buffer to switch to via `read-buffer'."
  (interactive)
  (pop-to-buffer (ghostel--read-buffer "Ghostel buffer: " (ghostel-buffer-list))
                 (append display-buffer--same-window-action
                         '((category . comint)))))

(provide 'ghostel)

;;; ghostel.el ends here
