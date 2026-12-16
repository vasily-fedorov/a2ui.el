;;; a2ui-render.el --- Rendering and UI mode for a2ui.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.4") (vui "1.4.0") (vui-modes "0.1.0"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; Turns A2UI surfaces into a keyed VUI tree mounted in a buffer.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'vui)
(require 'a2ui-core)

(declare-function vui-field-at "vui" (&optional pos))

(defgroup a2ui nil
  "Native A2UI client for Emacs."
  :group 'tools
  :prefix "a2ui-")

;;;; Faces

(defface a2ui-h1 '((t :inherit outline-1 :height 1.6)) "A2UI level 1 heading." :group 'a2ui)
(defface a2ui-h2 '((t :inherit outline-2 :height 1.35)) "A2UI level 2 heading." :group 'a2ui)
(defface a2ui-h3 '((t :inherit outline-3 :height 1.2)) "A2UI level 3 heading." :group 'a2ui)
(defface a2ui-h4 '((t :inherit outline-4 :weight bold)) "A2UI level 4 heading." :group 'a2ui)
(defface a2ui-h5 '((t :inherit outline-5 :weight bold)) "A2UI level 5 heading." :group 'a2ui)
(defface a2ui-body '((t :inherit default)) "A2UI body text." :group 'a2ui)
(defface a2ui-caption '((t :inherit shadow :height 0.9)) "A2UI caption." :group 'a2ui)
(defface a2ui-code '((t :inherit fixed-pitch)) "A2UI code." :group 'a2ui)
(defface a2ui-muted '((t :inherit shadow)) "A2UI secondary text." :group 'a2ui)
(defface a2ui-error '((t :inherit error)) "A2UI error text." :group 'a2ui)
(defface a2ui-badge '((t :inherit mode-line-highlight)) "A2UI badge." :group 'a2ui)
(defface a2ui-progress-filled '((t :inherit success)) "A2UI filled progress cell." :group 'a2ui)
(defface a2ui-progress-empty '((t :inherit shadow)) "A2UI empty progress cell." :group 'a2ui)
(defface a2ui-card-border '((t :inherit shadow)) "A2UI card border." :group 'a2ui)

;;;; Customization

(defcustom a2ui-stream-flush-delay 0
  "Seconds to wait before flushing queued protocol messages to the buffer.
Zero flushes on the next redisplay."
  :type 'number
  :group 'a2ui)

(defcustom a2ui-indent-step 2
  "Indentation added per container nesting level."
  :type 'integer
  :group 'a2ui)

(defvar a2ui--render-synchronously nil
  "When non-nil, apply messages and flush VUI renders immediately.")

(defvar a2ui--render-node-key nil
  "A2UI instance key of the node currently being rendered.")

(defvar a2ui--render-full-key nil
  "VUI reconciliation key of the node currently being rendered.")

(defvar a2ui--render-context nil
  "Iterator context path of the node currently being rendered.")

(defvar-local a2ui--stream nil
  "The `vui-stream-handle' holding the agent transcript in this buffer.")

(defvar-local a2ui--redraw-fn nil
  "Closure that asks the mounted root to render again.")

(defun a2ui--field-at-p (pos)
  "Return the VUI editable field at POS, or nil.
Older vui.el releases have no `vui-field-at'; fall back to the
element API there."
  (if (fboundp 'vui-field-at)
      (vui-field-at pos)
    (let ((elt (vui-element-at pos)))
      (and elt (widgetp elt) elt))))

(defun a2ui--refresh-or-insert ()
  "Refresh A2UI surfaces, or insert g inside an input field."
  (interactive)
  (if (a2ui--field-at-p (point))
      (self-insert-command 1)
    (a2ui-refresh)))

(defvar a2ui-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'a2ui--refresh-or-insert)
    map)
  "Keymap for `a2ui-mode'.")

(define-derived-mode a2ui-mode vui-mode "A2UI"
  "Major mode for rendering A2UI surfaces."
  (setq-local truncate-lines nil)
  (setq-local line-spacing 0)
  ;; The agent's progress text moves too often to live in the buffer:
  ;; redrawing text there would shift the widgets under the user's
  ;; point while they type.  The mode line carries it instead.
  (setq-local mode-line-process '(:eval (a2ui--mode-line-status)))
  (visual-line-mode 1))

(defun a2ui--mode-line-status ()
  "Return the mode-line fragment showing the agent's last status."
  (let ((status (and (boundp 'a2ui--current-connection)
                     a2ui--current-connection
                     (a2ui--connection-status a2ui--current-connection))))
    (and (stringp status)
         (not (string-empty-p status))
         (concat " [" status "]"))))

(defun a2ui--surface-catalogs (surface)
  "Return the catalog names SURFACE may use."
  (let ((catalog (a2ui--surface-catalog-id surface)))
    (cond
     ((null catalog) (list a2ui-catalog-extensions))
     ((string-match-p "standard" catalog) (list a2ui-catalog-extensions))
     (t (list a2ui-catalog-extensions a2ui-catalog-standard)))))

(defun a2ui--full-key (surface instance)
  "Return the VUI reconciliation key for INSTANCE on SURFACE."
  (list 'a2ui (a2ui--surface-id surface)
        (a2ui--surface-generation surface) instance))

(defun a2ui--widget-key (slot)
  "Return a VUI :key for widget SLOT in the current A2UI node."
  (append a2ui--render-full-key (list slot)))

(defun a2ui--normalize-vnode (value)
  "Return VALUE as a vnode, or nil."
  (cond
   ((null value) nil)
   ((vui-vnode-p value) value)
   ((listp value) (apply #'vui-fragment value))
   (t (vui-text (format "%s" value)))))

(defvar a2ui--error-redraw-requested nil
  "Non-nil when a render reported a new error and requested a redraw.")

(defun a2ui--flush-vui-sync ()
  "Flush VUI renders, repeating when a render reported a new error."
  (let ((again t))
    (while again
      (setq a2ui--error-redraw-requested nil)
      (vui-flush-sync)
      (setq again a2ui--error-redraw-requested))))

(defun a2ui--request-redraw (&optional _surface)
  "Schedule a VUI render of the current A2UI buffer.
SURFACE is the informational argument passed by the redraw hook; the
render targets the connection buffer when it is current, as in normal
UI calls.  When `a2ui--render-synchronously' is non-nil, flush the VUI
render synchronously unless a render is already in progress."
  (when a2ui--redraw-fn
    (funcall a2ui--redraw-fn))
  (when (and a2ui--render-synchronously
             (not (and (boundp 'vui--rendering-p)
                       (symbol-value 'vui--rendering-p))))
    (a2ui--flush-vui-sync)))

(defun a2ui--render-error-key (child-id)
  "Return the per-instance key used to deduplicate render errors."
  (or a2ui--render-node-key a2ui--render-full-key child-id))

(defun a2ui--report-render-error (connection surface key code message)
  "Report render CODE and MESSAGE for KEY of SURFACE on CONNECTION once.
The error is remembered until KEY renders healthy again or its
component changes; a new error requests a root redraw.  Return non-nil
when the error was reported."
  (let* ((table (a2ui--surface-render-errors surface))
         (signature (list code message)))
    (unless (equal (gethash key table) signature)
      (puthash key signature table)
      (a2ui--report-error connection code message 'render)
      (setq a2ui--error-redraw-requested t)
      (a2ui--request-redraw)
      t)))

(defun a2ui--clear-render-error (surface key)
  "Forget any reported render error for KEY of SURFACE."
  (when (hash-table-p (a2ui--surface-render-errors surface))
    (remhash key (a2ui--surface-render-errors surface))))

(defun a2ui--errors-vnode (connection)
  "Return a vnode showing recent errors of CONNECTION, or nil."
  (let* ((errors (seq-filter (lambda (entry) (eq (nth 1 entry) 'error))
                             (a2ui--connection-log connection)))
         (recent (seq-take (nreverse errors) 5)))
    (when recent
      (vui-vstack
       (vui-text "⚠ errors" :face 'a2ui-error)
       (mapcar (lambda (entry)
                 (vui-text (format "  %s: %s" (nth 2 entry) (nth 3 entry))
                           :face 'a2ui-error))
               recent)))))

(vui-defcomponent a2ui-root (connection stream)
  "Root of an A2UI connection buffer."
  :state ((tick 0))
  :on-mount
  (progn
    (setq-local a2ui--redraw-fn
                (vui-with-async-context
                  (vui-set-state :tick #'1+)))
    nil)
  :render
  (progn
    (ignore tick)
    (let ((a2ui--current-connection connection))
      (vui-vstack
       (a2ui--errors-vnode connection)
       (apply #'vui-vstack
              (delq nil
                    (mapcar (lambda (id)
                              (when-let* ((surface (a2ui--surface-get connection id)))
                                (vui-component 'a2ui-surface
                                  :key (list 'a2ui id
                                             (a2ui--surface-generation surface))
                                  :surface surface
                                  :revision (a2ui--surface-revision surface))))
                            (a2ui--connection-surface-order connection))))
       (vui-stream stream)))))

(vui-defcomponent a2ui-surface (surface revision)
  "Render one A2UI surface, re-rendering only when REVISION changes."
  :should-update (not (equal revision (plist-get prev-props :revision)))
  :render
  (let ((a2ui--current-surface surface)
        (a2ui--render-node-key nil)
        (a2ui--render-full-key nil)
        (a2ui--render-context nil))
    (clrhash (a2ui--surface-rendered surface))
    (clrhash (a2ui--surface-templates surface))
    (vui-vstack
     ;; Tag the header so surface lookup still works when vui-key-at
     ;; has no key for plain text (vui.el 1.4.0).
     (vui-text (propertize (format "── [%s] ──" (a2ui--surface-id surface))
                           'a2ui-surface (a2ui--surface-id surface))
               :face 'a2ui-h3)
     (a2ui--surface-body-vnode surface))))

(defun a2ui--surface-body-vnode (surface)
  "Return the body vnode of SURFACE."
  (let ((root (a2ui--surface-effective-root surface)))
    (cond
     (root
      (let ((a2ui--render-node-key nil)
            (a2ui--render-full-key nil)
            (a2ui--render-context nil))
        (a2ui-render-child root nil)))
     ((> (hash-table-count (a2ui--surface-components surface)) 0)
      (vui-text "(waiting for beginRendering)" :face 'a2ui-muted))
     (t (vui-text "(empty surface)" :face 'a2ui-muted)))))

(vui-defcomponent a2ui-node (surface instance node child-id context-path full-key)
  "Render one A2UI component instance as a VUI subtree."
  :render
  (let ((a2ui--current-surface surface)
        (a2ui--render-node-key (a2ui--instance-key instance))
        (a2ui--render-full-key full-key)
        (a2ui--render-context context-path))
    (a2ui--node-vnode surface node child-id context-path)))

(defun a2ui--node-vnode (surface node child-id context-path)
  "Return a vnode for NODE of SURFACE."
  (let ((connection a2ui--current-connection)
        (key (a2ui--render-error-key child-id)))
    (cond
     ((null node)
      (a2ui--clear-render-error surface key)
      (vui-text (format "⟪missing: %s⟫" child-id)
                'help-echo child-id :face 'a2ui-muted))
     ((gethash (a2ui--node-id node)
               (a2ui--surface-validation-errors surface))
      (a2ui--clear-render-error surface key)
      (let ((errors (gethash (a2ui--node-id node)
                             (a2ui--surface-validation-errors surface))))
        (vui-text (format "⟪invalid: %s (%s): %s⟫"
                          (a2ui--node-id node) (a2ui--node-type node)
                          (string-join errors "; "))
                  'help-echo (string-join errors "; ")
                  :face 'a2ui-muted)))
     (t
      (let ((renderer (a2ui--component-renderer
                       (a2ui--node-type node)
                       (a2ui--surface-catalogs surface))))
        (if (null renderer)
            (progn
              (a2ui--report-render-error connection surface key
                                         "UNKNOWN_COMPONENT"
                                         (format "No renderer for component %s"
                                                 (a2ui--node-type node)))
              (vui-text (format "⟪unknown: %s (%s)⟫"
                                (a2ui--node-type node) child-id)
                        'help-echo (format "No renderer registered for %s"
                                           (a2ui--node-type node))
                        :face 'a2ui-muted))
          (condition-case err
              (let ((vnode (a2ui--normalize-vnode
                            (funcall renderer node context-path surface))))
                (a2ui--clear-render-error surface key)
                vnode)
            (error
             (a2ui--report-render-error connection surface key
                                        "RENDER_ERROR"
                                        (error-message-string err))
             (vui-text (format "⟪error: %s⟫" (a2ui--node-type node))
                       'help-echo (error-message-string err)
                       :face 'a2ui-muted)))))))))

(defun a2ui-render-child (child-id &optional context-path)
  "Return the vnode for CHILD-ID of the current surface.
CONTEXT-PATH is the iterator path of the instance."
  (let* ((surface (a2ui--surface-current))
         (parent a2ui--render-node-key)
         (instance (a2ui--instance-key child-id context-path parent))
         (full-key (a2ui--full-key surface instance))
         (node (gethash child-id (a2ui--surface-components surface))))
    (puthash instance t (a2ui--surface-rendered surface))
    (vui-component 'a2ui-node
      :key full-key
      :surface surface
      :instance instance
      :node node
      :child-id child-id
      :context-path context-path
      :full-key full-key)))

(defun a2ui-render-children (node prop &optional context-path)
  "Return a list of vnodes for the children of NODE under PROP."
  (let ((ids (a2ui--child-ids node prop))
        (template (a2ui--child-template node prop))
        (surface (a2ui--surface-current))
        (result nil))
    (cond
     (ids
      (dolist (id ids)
        (push (a2ui-render-child id context-path) result)))
     (template
      (let* ((child-id (car template))
             (pointer (cdr template))
             (resolved (a2ui--resolve-path pointer context-path))
             (items (a2ui--ptr-get (a2ui--surface-data surface) resolved)))
        (when a2ui--render-node-key
          (puthash a2ui--render-node-key resolved
                   (a2ui--surface-templates surface)))
        (if (vectorp items)
            (dotimes (index (length items))
              (push (a2ui-render-child
                     child-id
                     (concat (or resolved "") "/" (number-to-string index)))
                    result))
          (push (vui-text "  (empty list)" :face 'a2ui-muted) result)))))
    (nreverse result)))

(defun a2ui--redraw-surface (surface)
  "Mark SURFACE for redraw."
  (when (a2ui--surface-p surface)
    (a2ui--surface-touch surface)
    (a2ui--request-redraw surface)))

(defun a2ui-render-connection (connection)
  "Redraw every surface of CONNECTION."
  (let ((buffer (a2ui--connection-buffer connection)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (dolist (id (a2ui--connection-surface-order connection))
          (when-let* ((surface (a2ui--surface-get connection id)))
            (a2ui--surface-touch surface)))
        (a2ui--request-redraw)))))

(defun a2ui-refresh ()
  "Redraw every surface of the current connection."
  (interactive)
  (when a2ui--current-connection
    (a2ui-render-connection a2ui--current-connection)))

(defun a2ui--buffer-create (connection)
  "Create and return a rendering buffer for CONNECTION."
  (let ((buffer (generate-new-buffer
                 (format "*a2ui:%s*" (a2ui--connection-name connection)))))
    (with-current-buffer buffer
      (a2ui-mode)
      (setq-local a2ui--current-connection connection)
      (setq-local a2ui--current-surface nil)
      (setq-local a2ui--stream (vui-make-stream "\n\n")))
    (setf (a2ui--connection-buffer connection) buffer)
    (with-current-buffer buffer
      (let* ((vnode (vui-component 'a2ui-root
                                   :connection connection
                                   :stream a2ui--stream))
             ;; Later vui.el releases take a third NO-DISPLAY argument.
             (args (ignore-errors (help-function-arglist 'vui-mount t))))
        (apply #'vui-mount vnode buffer
               (and (memq 'no-display args) (list t)))))
    buffer))

(defun a2ui-apply-result (connection result)
  "Queue RESULT for CONNECTION and schedule a flush."
  (when (and result (a2ui--connection-live-p connection))
    (push result (a2ui--connection-pending connection))
    (cond
     (a2ui--render-synchronously
      (a2ui--flush connection))
     ((null (a2ui--connection-timer connection))
      (setf (a2ui--connection-timer connection)
            (run-at-time a2ui-stream-flush-delay nil
                         #'a2ui--flush connection)))))
  result)

(defun a2ui--flush (connection)
  "Apply every queued result of CONNECTION now.  Return them."
  (let ((timer (a2ui--connection-timer connection)))
    (when timer
      (cancel-timer timer)
      (setf (a2ui--connection-timer connection) nil)))
  (let ((results (nreverse (a2ui--connection-pending connection))))
    (setf (a2ui--connection-pending connection) nil)
    (let ((buffer (a2ui--connection-buffer connection)))
      (when (and results (buffer-live-p buffer))
        (with-current-buffer buffer
          (let ((a2ui--current-connection connection))
            (dolist (result results)
              (a2ui--apply-result-now result))
            (a2ui--request-redraw)))))
    results))

(defun a2ui--apply-result-now (result)
  "Apply RESULT to core state.
Rendering is driven by surface revisions, so there is no buffer patch.
A service progress text lives in the mode line, not in the buffer, so
that one result has to refresh it."
  (when (plist-get result :status)
    (force-mode-line-update))
  nil)

(defun a2ui--insert-agent-text (connection text)
  "Append TEXT, the agent's prose, to the transcript of CONNECTION."
  (when (and (a2ui--connection-p connection)
             (stringp text)
             (not (string-blank-p text)))
    (let ((buffer (a2ui--connection-buffer connection)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (vui-stream-append a2ui--stream
                             (vui-text (string-trim text) :face 'a2ui-body))
          (when a2ui--render-synchronously
            (a2ui--flush-vui-sync)))))))

(setq a2ui--request-redraw-function #'a2ui--request-redraw)

(provide 'a2ui-render)
;;; a2ui-render.el ends here
