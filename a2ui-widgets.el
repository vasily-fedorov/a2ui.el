;;; a2ui-widgets.el --- Standard A2UI component catalog  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; The standard A2UI catalog on top of `widget.el' and text
;; properties.  The `a2ui-extensions' catalog (Badge, Progress,
;; CodeBlock) is not here: those components arrive with the display
;; catalog.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'widget)
(require 'wid-edit)
(require 'a2ui-core)
(require 'a2ui-render)

(defgroup a2ui nil
  "Native A2UI client for Emacs."
  :group 'tools
  :prefix "a2ui-")

(defvar a2ui--widget-state (make-hash-table :test #'equal)
  "Widget-local UI state, such as the active tab.
Keyed by (BUFFER SURFACE-ID NODE-ID KEY).")

(defun a2ui--state-key (surface id key)
  "Return the widget-state key for SURFACE, ID and KEY.
The buffer scopes the key so two connections reusing a surface id
cannot share widget state."
  (list (current-buffer) (a2ui--surface-id surface) id key))

(defun a2ui--widget-state-prune ()
  "Drop widget state that belongs to dead buffers."
  (let (dead)
    (maphash (lambda (key _value)
               (unless (buffer-live-p (car key))
                 (push key dead)))
             a2ui--widget-state)
    (dolist (key dead)
      (remhash key a2ui--widget-state))))

(defun a2ui--state (surface id key default)
  "Return the UI state KEY of component ID in SURFACE, or DEFAULT."
  (gethash (a2ui--state-key surface id key) a2ui--widget-state default))

(defun a2ui--set-state (surface id key value)
  "Store VALUE as the UI state KEY of component ID in SURFACE."
  (a2ui--widget-state-prune)
  (puthash (a2ui--state-key surface id key) value a2ui--widget-state))

(defun a2ui--value (node key &optional context surface)
  "Resolve property KEY of NODE in CONTEXT against SURFACE."
  (a2ui-resolve-value (a2ui--node-prop node key) context
                      (or surface a2ui--current-surface)))

(defun a2ui--string (node key &optional context surface)
  "Resolve property KEY of NODE to a string, or nil when it is absent."
  (let ((value (a2ui--value node key context surface)))
    (cond ((null value) nil)
          ((stringp value) value)
          ((eq value t) "true")
          ((eq value a2ui--false) "false")
          ((eq value a2ui--null) "")
          ((vectorp value)
            (mapconcat (lambda (each) (format "%s" each))
                      (append value nil) ", "))
          ((listp value) (a2ui-json-serialize value))
          (t (format "%s" value)))))

;;;; Containers

(defun a2ui--render-inline-children (node prop surface context)
  "Render the children of NODE stored under PROP on one line.
Understands both an id list and a list template, which is what a
horizontal Row or List needs; the template instances are rendered
with their own iterator path so relative bindings resolve."
  (let ((ids (a2ui--child-ids node prop))
        (template (a2ui--child-template node prop))
        (first t))
    (cond
     (ids
      (dolist (id ids)
        (unless first (insert "  "))
        (setq first nil)
        (a2ui-render-child id context t)))
     (template
      (let* ((child-id (car template))
             (pointer (cdr template))
             (list (a2ui--ptr-get (a2ui--surface-data surface)
                                  (a2ui--resolve-path pointer context))))
        (if (vectorp list)
            (dotimes (index (length list))
              (unless first (insert "  "))
              (setq first nil)
              (a2ui-render-child child-id (format "%s/%d" pointer index) t))
          (a2ui--insert-chrome "  (empty list)")))))))

(a2ui-register-component
 "Column"
 (lambda (node context surface)
   (let ((a2ui--current-indent (+ a2ui--current-indent a2ui-indent-step)))
     (a2ui--render-children node "children" surface context))))

(a2ui-register-component
 "Row"
 (lambda (node context surface)
   (a2ui--render-inline-children node "children" surface context)))

(a2ui-register-component
 "Card"
 (lambda (node context surface)
   (let* ((width (max 20 (- (window-body-width) a2ui--current-indent 4)))
          (child (a2ui--string node "child" context surface)))
     (a2ui--insert-chrome (concat "╭" (make-string width ?─) "╮")
                          'face 'a2ui-card-border)
     (a2ui--newline-indent)
     (a2ui--insert-chrome "│ " 'face 'a2ui-card-border)
     (when child
       (let ((a2ui--current-indent (+ a2ui--current-indent a2ui-indent-step)))
         (a2ui--render-node a2ui--current-connection surface child context)))
     (a2ui--newline-indent)
     (a2ui--insert-chrome (concat "╰" (make-string width ?─) "╯")
                          'face 'a2ui-card-border))))

(a2ui-register-component
 "Divider"
 (lambda (_node _context _surface)
   (a2ui--insert-chrome
    (make-string (max 10 (- (window-body-width) a2ui--current-indent)) ?─)
    'face 'a2ui-muted)))

(a2ui-register-component
 "List"
 (lambda (node context surface)
   (let ((direction (or (a2ui--string node "direction" context surface)
                        "vertical")))
     (if (equal direction "horizontal")
         (a2ui--render-inline-children node "children" surface context)
       (a2ui--render-children node "children" surface context)))))

(a2ui-register-component
 "Tabs"
 (lambda (node context surface)
   (let* ((id (a2ui--node-id node))
          (raw (a2ui--unwrap-raw (a2ui--node-prop node "tabs")))
          (items (if (vectorp raw) (append raw nil) nil))
          (stored (a2ui--state surface id "active" 0))
          (active (if (and items (integerp stored) (>= stored 0)
                           (< stored (length items)))
                      stored
                    0)))
     ;; `push-button' draws its own brackets, so the active tab is
     ;; marked with a bullet instead of wrapping the button in more.
     (dotimes (index (length items))
       (let ((item (nth index items))
             (position index))
         (a2ui--insert-chrome (if (= position active) "• " "  "))
         (widget-create 'push-button
                        :tag (or (a2ui--jget item "title")
                                 (format "Tab %d" (1+ position)))
                        :help-echo (format "Show tab %d" (1+ position))
                        :action (lambda (&rest _)
                                  (a2ui--set-state surface id "active" position)
                                  (a2ui--redraw-surface surface)))
         (a2ui--insert-chrome " ")))
     (a2ui--newline-indent)
     (let* ((item (nth active items))
            (child (and item (a2ui--jget item "child"))))
       (when (and child (stringp child))
         (a2ui--render-node a2ui--current-connection surface child context)))
     nil)))

(a2ui-register-component
 "Modal"
 (lambda (node context surface)
   (let* ((id (a2ui--node-id node))
          (open (a2ui--state surface id "open" nil))
          (trigger (or (a2ui--string node "trigger" context surface)
                       (a2ui--string node "entryPointChild" context surface)))
          (content (or (a2ui--string node "content" context surface)
                       (a2ui--string node "contentChild" context surface))))
     (widget-create 'push-button
                    :tag (if open "▾ Close" "▸ Open")
                    :action (lambda (&rest _)
                              (a2ui--set-state surface id "open" (not open))
                              (a2ui--redraw-surface surface)))
     (when open
       (let ((a2ui--current-indent (+ a2ui--current-indent a2ui-indent-step)))
         (when trigger
           (a2ui--newline-indent)
           (a2ui--render-node a2ui--current-connection surface trigger
                              context))
         (when content
           (a2ui--newline-indent)
           (a2ui--render-node a2ui--current-connection surface content
                              context))))
     nil)))

(provide 'a2ui-widgets)
;;; a2ui-widgets.el ends here
