;;; a2ui-widgets.el --- Standard A2UI component catalog  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; The standard A2UI catalog and the `a2ui-extensions' catalog on top
;; of `widget.el' and text properties.  Display components (Text,
;; Icon, Image, AudioPlayer, Video) belong to the standard catalog;
;; Badge, Progress and CodeBlock are extensions registered under
;; `a2ui-catalog-extensions' and deliberately carry no schema.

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

;;;; Display

(defconst a2ui--heading-faces
  '((1 . a2ui-h1) (2 . a2ui-h2) (3 . a2ui-h3) (4 . a2ui-h4) (5 . a2ui-h5))
  "Face per Markdown heading level.")

(defconst a2ui--variant-faces
  '(("h1" . a2ui-h1) ("h2" . a2ui-h2) ("h3" . a2ui-h3)
    ("h4" . a2ui-h4) ("h5" . a2ui-h5)
    ("caption" . a2ui-caption) ("code" . a2ui-code) ("body" . a2ui-body))
  "Face per A2UI text variant or usage hint.")

(defun a2ui--insert-text-content (text face)
  "Insert TEXT with FACE.
A leading Markdown heading marker wins over FACE, because agents
routinely emit \"### Title\" without setting a variant."
  (if (and (stringp text)
           (string-match "\\`\\(#\\{1,6\\}\\)[ \t]+\\(.+\\)\\'" text))
      (let* ((level (min 5 (length (match-string 1 text))))
             (body (match-string 2 text)))
        (a2ui--insert-chrome
         body 'face (cdr (assoc level a2ui--heading-faces))))
    (a2ui--insert-chrome (or text "") 'face face)))

(a2ui-register-component
 "Text"
 (lambda (node context surface)
   (let* ((text (a2ui--string node "text" context surface))
          ;; `a2ui--string' maps a JSON null to "", so an explicit
          ;; null variant must still fall through to the v0.8 hint.
          (hint (let ((variant (a2ui--string node "variant" context surface)))
                  (if (and variant (not (string-empty-p variant)))
                      variant
                    (a2ui--string node "usageHint" context surface))))
          (face (or (cdr (assoc hint a2ui--variant-faces)) 'a2ui-body)))
     (a2ui--insert-text-content text face))))

(a2ui-register-component
 "Icon"
 (lambda (node context surface)
   (a2ui--insert-chrome
    (format "icon: %s" (or (a2ui--string node "name" context surface) "?"))
    'face 'a2ui-muted)))

(a2ui-register-component
 "Image"
 (lambda (node context surface)
   (a2ui--insert-chrome
    (format "image: %s"
            (or (a2ui--string node "description" context surface)
                (a2ui--string node "alt" context surface)
                (a2ui--string node "url" context surface)
                "?"))
    'face 'a2ui-muted
    'help-echo (a2ui--string node "url" context surface))))

(a2ui-register-component
 "AudioPlayer"
 (lambda (node context surface)
   (a2ui--insert-chrome
    (format "audio: %s" (or (a2ui--string node "url" context surface) "?"))
    'face 'a2ui-muted)))

(a2ui-register-component
 "Video"
 (lambda (node context surface)
   (a2ui--insert-chrome
    (format "video: %s" (or (a2ui--string node "url" context surface) "?"))
    'face 'a2ui-muted)))

;;;; Extensions catalog
;;
;; These names are not part of the A2UI standard catalog.  They are
;; registered under `a2ui-catalog-extensions' and advertised to the
;; server only through inline catalogs.

(a2ui-register-component
 "Badge"
 (lambda (node context surface)
   (a2ui--insert-chrome
    (format " «%s» " (or (a2ui--string node "text" context surface) ""))
    'face 'a2ui-badge))
 :catalog a2ui-catalog-extensions)

(defconst a2ui--progress-width 20
  "Number of cells in a rendered progress bar.")

(defun a2ui--progress-state (value max)
  "Return (FILLED . PERCENT) for VALUE out of MAX.
MAX of zero or less yields an empty bar and 0 percent instead of a
division error, and FILLED stays within 0..`a2ui--progress-width'."
  (let* ((value (if (numberp value) value 0))
         (ratio (if (and (numberp max) (> max 0)) (/ (float value) max) 0))
         (clamped (max 0 (min 1 ratio))))
    (cons (round (* a2ui--progress-width clamped))
          (round (* 100 clamped)))))

(a2ui-register-component
 "Progress"
 (lambda (node context surface)
   (let* ((state (a2ui--progress-state
                  (a2ui--value node "value" context surface)
                  ;; A JSON null means "not supplied", so it falls back
                  ;; to the full bar just like a missing property.  An
                  ;; explicit 0 is kept and renders empty.
                  (let ((max (a2ui--value node "maxValue" context surface)))
                    (if (numberp max) max 100))))
          (filled (car state))
          (percent (cdr state)))
     (a2ui--insert-chrome "[" 'face 'a2ui-muted)
     (a2ui--insert-chrome (make-string filled ?█)
                          'face 'a2ui-progress-filled)
     (a2ui--insert-chrome
      (make-string (- a2ui--progress-width filled) ?░)
      'face 'a2ui-progress-empty)
     (a2ui--insert-chrome "]" 'face 'a2ui-muted)
     (a2ui--insert-chrome (format " %d%%" percent) 'face 'a2ui-muted)))
 :catalog a2ui-catalog-extensions)

(defun a2ui--guess-mode (language)
  "Return the major mode symbol for LANGUAGE, or `fundamental-mode'."
  (pcase (downcase (or language ""))
    ((or "elisp" "emacs-lisp" "lisp") 'emacs-lisp-mode)
    ((or "python" "py") 'python-mode)
    ((or "js" "javascript" "node") 'js-mode)
    ((or "ts" "typescript") 'typescript-ts-mode)
    ((or "json") 'json-mode)
    ((or "sh" "bash" "shell") 'sh-mode)
    ((or "c") 'c-mode)
    ((or "html") 'html-mode)
    ((or "css") 'css-mode)
    (_ 'fundamental-mode)))

(defun a2ui--highlight-code (code language)
  "Return CODE highlighted in the major mode guessed from LANGUAGE.
Font-lock runs in a temporary buffer, so the faces are carried back
as text properties.  A mode that is not loaded is skipped instead of
signalled."
  (let ((mode (a2ui--guess-mode language)))
    (with-temp-buffer
      (insert code)
      (when (fboundp mode)
        (delay-mode-hooks (funcall mode))
        (setq-local font-lock-mode nil)
        (font-lock-ensure))
      (buffer-substring (point-min) (point-max)))))

(defun a2ui--insert-code-line (line)
  "Insert code LINE as chrome, keeping the face of every run.
Runs without a font-lock face default to `a2ui-code'."
  (let ((position 0)
        (length (length line)))
    (while (< position length)
      (let* ((next (next-single-property-change position 'face line length))
             (face (or (get-text-property position 'face line) 'a2ui-code)))
        (a2ui--insert-chrome (substring-no-properties line position next)
                             'face face)
        (setq position next)))))

(a2ui-register-component
 "CodeBlock"
 (lambda (node context surface)
   (let* ((code (or (a2ui--string node "code" context surface)
                    (a2ui--string node "text" context surface)
                    ""))
          (code (replace-regexp-in-string "\n+\\'" "" code))
          (language (a2ui--string node "language" context surface))
          (lines (split-string (a2ui--highlight-code code language) "\n"))
          (pad (make-string a2ui-indent-step ?\s)))
     ;; The first line starts where the container already indented to;
     ;; every continuation is re-indented by `a2ui--newline-indent', so
     ;; both get the same extra step and the block lines up.
     (unless (string-empty-p code)
       (dotimes (index (length lines))
         (let ((line (nth index lines)))
           (unless (= index 0)
             (a2ui--newline-indent))
           (unless (string-empty-p line)
             (a2ui--insert-chrome pad)
             (a2ui--insert-code-line line)))))))
 :catalog a2ui-catalog-extensions)

(provide 'a2ui-widgets)
;;; a2ui-widgets.el ends here
