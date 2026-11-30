;;; bridged-setup.el --- Shared elate startup for the bridged-terminal scenario -*- lexical-binding: t; -*-

;; Loaded from a scenario's session.load, after which `(bridged-start)'
;; bridges an interactive zsh on an Emacs PTY into a `ghostel-make-terminal'
;; buffer: the buffer has no process of its own, the zsh's output is written
;; with `ghostel-write-output' and typed bytes go to the zsh through :send.

;;; Code:

(load (expand-file-name "evil-ghostel-setup.el"
                        (file-name-directory (or load-file-name buffer-file-name))))

(defvar bridged-proc nil
  "The zsh process behind the bridged terminal buffer.")

(defun bridged-start ()
  "Bridge a zsh into a new bridged terminal buffer and select it."
  (let* ((buf (ghostel-make-terminal
               "*bridged*" :size '(80 . 24)
               :send (lambda (data) (process-send-string bridged-proc data))))
         (process-environment (cons "TERM=xterm-256color" process-environment)))
    (setq bridged-proc
          (make-process :name "bridged" :buffer nil :noquery t
                        :command '("/bin/sh" "-c" "stty onlcr; exec /bin/zsh -f -i")
                        :connection-type 'pty :coding 'binary
                        :filter (lambda (_proc string)
                                  (when (buffer-live-p buf)
                                    (with-current-buffer buf
                                      (ghostel-write-output string))))))
    (set-process-window-size bridged-proc 24 80)
    (switch-to-buffer buf)))

(provide 'bridged-setup)
;;; bridged-setup.el ends here
