;;; a2a-check.el --- Live A2A check for a2ui.el  -*- lexical-binding: t; -*-

;;; Commentary:

;; Connects to an already running A2A server, sends one message and
;; renders whatever surfaces arrive.  Exits non-zero when no A2UI
;; envelope was applied.
;;
;; Usage:
;;   VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
;;   emacs --batch -Q -L . -L "$VUI_DIR" -l test/e2e/a2a-check.el \
;;     --eval '(a2ui-e2e-check "http://localhost:10010" "hello")'

;;; Code:

(require 'a2ui)

(defvar a2ui-e2e--applied 0
  "Number of A2UI envelopes applied during the check.")

(defun a2ui-e2e--count (&rest _)
  "Count one applied A2UI envelope.
A named function, not an inline lambda, because `advice-remove' needs
the same object that `advice-add' installed (R40)."
  (cl-incf a2ui-e2e--applied))

(defun a2ui-e2e-check (url text)
  "Connect to URL, send TEXT and wait for A2UI envelopes."
  (let* ((connection (a2ui-a2a-connect url nil "e2e"))
         (deadline (+ (float-time) 60)))
    (advice-add 'a2ui-handle-message :before #'a2ui-e2e--count)
    (unwind-protect
        (let ((a2ui--render-synchronously t))
          (a2ui-a2a-send-text connection text)
          (while (and (< (float-time) deadline) (< a2ui-e2e--applied 1))
            (accept-process-output nil 0.2))
          (a2ui--flush connection)
          (let* ((surface (a2ui--surface-get connection "login"))
                 (count (length (a2ui--connection-surface-order connection)))
                 (buffer-text (and (a2ui--connection-buffer connection)
                                   (with-current-buffer
                                       (a2ui--connection-buffer connection)
                                     (vui-flush-sync)
                                     (buffer-string)))))
            (princ (format "applied=%d surfaces=%d root=%S buffer-bytes=%d\n"
                           a2ui-e2e--applied count
                           (and surface (a2ui--surface-root surface))
                           (length (or buffer-text ""))))
            (kill-emacs (if (> a2ui-e2e--applied 0) 0 1))))
      (advice-remove 'a2ui-handle-message #'a2ui-e2e--count))))

;;; a2a-check.el ends here
