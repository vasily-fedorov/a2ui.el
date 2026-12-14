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
Keyed by (BUFFER SURFACE-ID GENERATION NODE-ID KEY).  The generation
scopes the key so a surface recreated after deleteSurface starts
clean instead of inheriting the old widgets' state.")

(defun a2ui--state-key (surface id key)
  "Return the widget-state key for SURFACE, ID and KEY.
The buffer scopes the key so two connections reusing a surface id
cannot share widget state, and the surface generation scopes it
again so the state of a deleted surface never reaches its
replacement."
  (list (current-buffer) (a2ui--surface-id surface)
        (a2ui--surface-generation surface) id key))

(defun a2ui--widget-state-forget (buffer surface-id)
  "Drop widget state of SURFACE-ID, in every generation, for BUFFER.
Called by `a2ui--handle-delete-surface'."
  (let (doomed)
    (maphash (lambda (key _value)
               (when (and (eq (nth 0 key) buffer)
                          (equal (nth 1 key) surface-id))
                 (push key doomed)))
             a2ui--widget-state)
    (dolist (key doomed)
      (remhash key a2ui--widget-state))))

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

(defun a2ui--text (node key &optional context surface)
  "Return property KEY of NODE unless it resolves to an empty string.
`a2ui--string' maps JSON null to \"\", and `or' accepts that as a
value, so a null name or description would render as nothing instead
of falling through to the next candidate or a placeholder."
  (let ((value (a2ui--string node key context surface)))
    (and value (not (string-empty-p value)) value)))

;;;; Containers

(defun a2ui--render-inline-children (node prop surface context)
  "Render the children of NODE stored under PROP on one line.
SURFACE is the surface being rendered and CONTEXT is the iterator
context the bindings resolve against.  Understands both an id list
and a list template, which is what a horizontal Row or List needs;
the template instances are rendered with their own iterator path so
relative bindings resolve."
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
             (resolved (a2ui--resolve-path pointer context))
             (list (a2ui--ptr-get (a2ui--surface-data surface) resolved)))
        (when a2ui--current-instance
          (puthash a2ui--current-instance resolved
                   (a2ui--surface-templates surface)))
        (if (vectorp list)
            (dotimes (index (length list))
              (unless first (insert "  "))
              (setq first nil)
              ;; RESOLVED may be nil when the template carries no path,
              ;; and `(format "%s/%d" nil 0)' is the literal "nil/0",
              ;; which resolves nowhere; the empty string yields "/0".
              (a2ui-render-child child-id
                                 (concat (or resolved "") "/"
                                         (number-to-string index))
                                 t))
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
    (format "icon: %s" (or (a2ui--text node "name" context surface) "?"))
    'face 'a2ui-muted)))

(a2ui-register-component
 "Image"
 (lambda (node context surface)
   (let ((url (a2ui--text node "url" context surface)))
     (a2ui--insert-chrome
      (format "image: %s"
              (or (a2ui--text node "description" context surface)
                  (a2ui--text node "alt" context surface)
                  url
                  "?"))
      'face 'a2ui-muted
      'help-echo url))))

(a2ui-register-component
 "AudioPlayer"
 (lambda (node context surface)
   (a2ui--insert-chrome
    (format "audio: %s" (or (a2ui--text node "url" context surface) "?"))
    'face 'a2ui-muted)))

(a2ui-register-component
 "Video"
 (lambda (node context surface)
   (a2ui--insert-chrome
    (format "video: %s" (or (a2ui--text node "url" context surface) "?"))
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
    (format " «%s» " (or (a2ui--text node "text" context surface) "?"))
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
    ;; `json-mode' is not part of Emacs 30; `js-json-mode' is, and
    ;; `json-ts-mode' only exists where tree-sitter does.
    ((or "json")
     (cond ((fboundp 'js-json-mode) 'js-json-mode)
           ((fboundp 'json-ts-mode) 'json-ts-mode)
           (t 'fundamental-mode)))
    ((or "sh" "bash" "shell") 'sh-mode)
    ((or "c") 'c-mode)
    ((or "html") 'html-mode)
    ((or "css") 'css-mode)
    (_ 'fundamental-mode)))

(defun a2ui--activate-mode (mode)
  "Enable MODE in the current buffer and return non-nil on success.
Activation is deliberately quiet: a tree-sitter mode warns once per
attempt when Emacs cannot load a grammar, and modes such as
`python-mode' message about guessed indentation, both of which would
reach the user on every render.  A mode that cannot be activated
leaves the buffer unhighlighted rather than breaking the render."
  ;; `fboundp' signals a `wrong-type-argument' on a non-symbol, and a
  ;; guessed mode is data from the server.
  (and (symbolp mode)
       (fboundp mode)
       (condition-case nil
           (let ((inhibit-message t)
                 ;; `message' logs even when it does not echo, and the
                 ;; log is what reaches `*Messages*' in batch mode.
                 (message-log-max nil)
                 ;; `display-warning' logs before it decides, so the
                 ;; suppression list is what keeps `*Warnings*' empty.
                 (warning-suppress-types '((treesit)))
                 (warning-suppress-log-types '((treesit))))
             (with-no-warnings (delay-mode-hooks (funcall mode)))
             ;; Both lists are read by `display-warning' rather than
             ;; here; naming them keeps the byte compiler quiet.
             (ignore warning-suppress-types warning-suppress-log-types)
             t)
         (error nil))))

(defun a2ui--highlight-code (code language)
  "Return CODE highlighted in the major mode guessed from LANGUAGE.
Font-lock runs in a temporary buffer, so the faces are carried back
as text properties.  A mode that is not loaded or cannot be
activated is skipped instead of signalled."
  (let ((mode (a2ui--guess-mode language)))
    (with-temp-buffer
      (insert code)
      (when (a2ui--activate-mode mode)
        (setq-local font-lock-mode nil)
        (condition-case nil
            (font-lock-ensure)
          (error nil)))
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

;;;; Interactive

(defun a2ui--bound-path (node key &optional context)
  "Return the data model path bound to property KEY of NODE, or nil.
CONTEXT is the iterator path of the instance being rendered.  A
relative binding resolves against it, because a write needs the path
of this instance and the raw pointer `name' names no instance."
  (let ((value (a2ui--node-prop node key)))
    (when (and (consp value) (eq (car value) :path))
      (a2ui--resolve-path (nth 1 value) context))))

(defun a2ui--action-of (node)
  "Return (NAME . CONTEXT) for the action of NODE, or nil.
Understands v0.8 {name, context} and v0.9+ {event: {name, context}}."
  (let ((action (a2ui--unwrap-raw (a2ui--node-prop node "action"))))
    (when (a2ui--jobject-p action)
      (let ((event (a2ui--jget action "event")))
        (cond
         ;; A missing event reads as nil, which `a2ui--jobject-p' also
         ;; accepts, so it has to be tested for null first.
         ((and event (a2ui--jobject-p event))
          (cons (a2ui--jget event "name") (a2ui--jget event "context")))
         ((a2ui--jget action "name")
          (cons (a2ui--jget action "name") (a2ui--jget action "context"))))))))

(defun a2ui--node-label (node context surface)
  "Return the visible label of NODE.
A Button usually points at a child Text component; CONTEXT and
SURFACE resolve the bindings."
  (let ((child (a2ui--string node "child" context surface)))
    (or (and child
             (let ((child-node (gethash child (a2ui--surface-components surface))))
               (and child-node
                    (a2ui--text child-node "text" context surface))))
        (a2ui--text node "label" context surface)
        (a2ui--text node "text" context surface)
        (a2ui--node-type node))))

(defun a2ui--number-prop (node key context surface default)
  "Return property KEY of NODE as a number, or DEFAULT.
A binding may resolve to a string or to JSON null, neither of which
`+' accepts."
  (let ((value (a2ui-resolve-value (a2ui--node-prop node key) context surface)))
    (if (numberp value) value default)))

(defun a2ui--insert-label (node context surface)
  "Insert the label of NODE followed by \": \", unless it has none.
CONTEXT and SURFACE resolve the label binding.  A bare separator in
front of a field reads as an empty label."
  (when-let ((label (a2ui--text node "label" context surface)))
    (a2ui--insert-chrome (concat label ": "))))

(defun a2ui--node-containing-point (surface)
  "Return the instance key of the innermost recorded node at point.
Typed text inside an `editable-field' carries no `a2ui-node'
property, so fall back to the recorded regions of SURFACE, which are
keyed by instance: the smallest one holding point is the instance
the user is working in.  A key names one item of a template, so a
sibling's patch does not mistake it for its own."
  (or (get-text-property (point) 'a2ui-instance)
      (let ((best nil)
            (best-span nil))
        (maphash (lambda (key region)
                   (let ((start (marker-position (car region)))
                         (end (marker-position (cdr region))))
                     (when (and start end (<= start (point)) (< (point) end))
                       (when (or (null best-span) (< (- end start) best-span))
                         (setq best key
                               best-span (- end start))))))
                 (a2ui--surface-regions surface))
        best)))

(defun a2ui--write-path (path value surface &optional force)
  "Write VALUE at PATH in SURFACE and redraw bound nodes.
The instance containing point is skipped, because a field's `:notify'
fires on every keystroke and rebuilding the field being edited would
destroy it.  FORCE names one instance to repaint regardless, for a
widget whose action must refresh its own readout.  A boolean force
would repaint every bound instance, including a field the user is
editing, so the caller names an instance key instead; a bare
component id is accepted too and matches every instance of it."
  (when (and path (a2ui-set-data-value path value surface))
    (let* ((active (a2ui--node-containing-point surface))
           (mark (copy-marker (point))))
      (unwind-protect
          (dolist (key (a2ui--referencing-instances surface path))
            ;; A FORCE that names this instance repaints it even at
            ;; point, which is what a Slider needs; anything else
            ;; leaves the instance being edited alone.  `(null force)'
            ;; must not count as a match, or every keystroke would
            ;; rebuild the field it came from.
            (when (or (and force
                           (or (equal key force)
                               (and (stringp force) (equal (car key) force))
                               (and (consp force)
                                    (equal key (a2ui--instance-key force)))))
                      (not (equal key active)))
              (a2ui--patch-node surface key)))
        (when (marker-buffer mark)
          (goto-char (marker-position mark)))
        (set-marker mark nil)))))

(a2ui-register-component
 "Button"
 (lambda (node context surface)
   (let* ((label (a2ui--node-label node context surface))
          (action (a2ui--action-of node))
          (target-id (a2ui--node-id node)))
     (widget-create 'push-button
                    :tag label
                    :help-echo (or (car action) label)
                    :action (lambda (&rest _)
                              ;; The action runs outside rendering, so
                              ;; the dynamic context must be re-bound.
                              (let ((a2ui--current-surface surface)
                                    (a2ui--current-connection
                                     a2ui--current-connection))
                                 (a2ui-dispatch-action target-id
                                                       (or (car action) "click")
                                                       ;; The raw context, not
                                                       ;; the IR (:raw ...) form.
                                                       (cdr action))))))
     nil))

(a2ui-register-component
 "TextField"
 (lambda (node context surface)
   (let* ((path (a2ui--bound-path node "value" context))
          (hint (or (a2ui--text node "variant" context surface)
                    (a2ui--text node "textFieldType" context surface)
                    ""))
          ;; A number written by a Slider on the same path is a real
          ;; value; rendering it as "" emptied the field.
          (initial (or (a2ui--string node "value" context surface) ""))
          (obscured (string-match-p "obscur\\|password" hint)))
     (a2ui--insert-label node context surface)
     (if obscured
         (widget-create 'push-button
                        :tag (make-string (max 3 (length initial)) ?•)
                        :help-echo "Set a new value"
                        :action (lambda (&rest _)
                                  (a2ui--write-path path
                                                    (read-passwd "New value: ")
                                                    surface)))
       (widget-create 'editable-field
                      :value initial
                      ;; Without :size an empty value makes a
                      ;; zero-width field and typing is ambiguous.
                      :size (max 20 (1+ (length initial)))
                      :format "%v"
                      :help-echo (or (a2ui--text node "placeholder" context surface)
                                     (a2ui--text node "label" context surface))
                      :notify (lambda (widget &rest _)
                                (a2ui--write-path path (widget-value widget)
                                                  surface))))
      nil)))

(a2ui-register-component
 "CheckBox"
 (lambda (node context surface)
   (let* ((path (a2ui--bound-path node "value" context))
          (value (a2ui-resolve-value (a2ui--node-prop node "value") context surface)))
     (widget-create 'checkbox
                    ;; Only JSON true checks the box: `:null', 0, "" and
                    ;; "false" are all values a server can send and none
                    ;; of them means "checked".
                    :value (eq value t)
                    ;; The toggle redraws the glyph, which sits next to
                    ;; read-only chrome, so it must ignore read-only text.
                    :action
                    (lambda (widget &rest _)
                      (let ((inhibit-read-only t))
                        (widget-value-set widget
                                          (not (widget-value widget)))
                        ;; A nil value would serialize as {}, so an
                        ;; unchecked box writes the JSON false sentinel.
                        (a2ui--write-path path
                                          (if (widget-value widget)
                                              t
                                            a2ui--false)
                                          surface))))
     (insert " ")
     (a2ui--insert-chrome (or (a2ui--text node "label" context surface) ""))
     nil)))

(defun a2ui--option-label (item context surface)
  "Return the visible label for option ITEM.
A null or empty resolved label counts as absent, so it falls through
to the value and then to a placeholder instead of rendering `:null'
or an invisible tag.  CONTEXT and SURFACE resolve the bindings."
  (let* ((label (a2ui-resolve-value (a2ui--jget item "label")
                                    context surface))
         (label (if (and (stringp label) (not (string-empty-p label)))
                    label
                  nil))
         (value (a2ui-resolve-value (a2ui--jget item "value")
                                    context surface))
         (value (if (stringp value) value nil)))
    (or label value "?")))

(defun a2ui--options (node context surface)
  "Return the option list of NODE as a list of (LABEL . VALUE).
CONTEXT and SURFACE resolve the bindings."
  (let ((raw (a2ui--unwrap-raw (a2ui--node-prop node "options"))))
    (when (vectorp raw)
      (mapcar (lambda (item)
                (cons (a2ui--option-label item context surface)
                      (a2ui-resolve-value (a2ui--jget item "value")
                                          context surface)))
              (append raw nil)))))

(a2ui-register-component
 "ChoicePicker"
 (lambda (node context surface)
   (let* ((options (a2ui--options node context surface))
          (path (or (a2ui--bound-path node "selections" context)
                    (a2ui--bound-path node "value" context)))
          (maximum (a2ui--number-prop node "maxAllowedSelections"
                                      context surface 1))
          (multiple (> maximum 1))
          (selected (a2ui-resolve-value (a2ui--node-prop node "selections")
                                        context surface)))
     (if multiple
         (dolist (option options)
           (widget-create 'checkbox
                          :value (and (vectorp selected)
                                      (member (cdr option) (append selected nil))
                                      t)
                          :notify
                          (lambda (widget &rest _)
                            (let* ((current (a2ui-resolve-value
                                             (a2ui--node-prop node "selections")
                                             context surface))
                                   (current (if (vectorp current)
                                                (append current nil)
                                              nil))
                                   (value (cdr option))
                                   (next (if (widget-value widget)
                                             (append current (list value))
                                           (seq-remove (lambda (each) (equal each value))
                                                       current))))
                              (if (and (widget-value widget)
                                       (> (length next) maximum))
                                  ;; Over the allowed count: undo the
                                  ;; tick instead of writing an
                                  ;; invalid selection list.
                                  (let ((inhibit-read-only t))
                                    (widget-value-set widget nil))
                                (a2ui--write-path path (vconcat next)
                                                  surface)))))
           (insert " ")
           (a2ui--insert-chrome (format "%s" (car option)))
           (a2ui--newline-indent))
       (let* ((label (a2ui--text node "label" context surface))
              (resolved (a2ui-resolve-value (a2ui--node-prop node "value")
                                            context surface))
              ;; A model value that is not one of the options, JSON null
              ;; among them, makes `menu-choice' report the widget as
              ;; "invalid"; fall back to the first option instead.
              (current (if (seq-find (lambda (option)
                                       (equal (cdr option) resolved))
                                     options)
                           resolved
                         (cdr (car options)))))
         (widget-create 'menu-choice
                        :tag (or label "choice")
                        ;; The tag is what carries the button overlay:
                        ;; a menu rendered as a bare "%v" has no button
                        ;; and cannot be tabbed to or clicked.
                        :format "%[%t%]: %v"
                        :value current
                        ;; `item' takes :tag and :value; passing the
                        ;; label positionally yields "invalid".
                        :args (mapcar (lambda (option)
                                        (list 'item :tag (car option)
                                              :value (cdr option)))
                                      options)
                        :notify (lambda (widget &rest _)
                                  (a2ui--write-path path (widget-value widget)
                                                    surface))))
       nil))))

(a2ui-register-component
 "MultipleChoice"
 (lambda (node context surface)
   ;; The v0.8 name for the same widget.
   (let ((renderer (a2ui--component-renderer "ChoicePicker"
                                             (list a2ui-catalog-standard))))
     (funcall renderer node context surface))))

(a2ui-register-component
 "Slider"
 (lambda (node context surface)
   (let* ((path (a2ui--bound-path node "value" context))
          (step (a2ui--number-prop node "step" context surface 1))
          (minimum (a2ui--number-prop node "minValue" context surface 0))
          (maximum (a2ui--number-prop node "maxValue" context surface 100))
          ;; The buttons are clicked long after this render, when
          ;; `a2ui--current-instance' is no longer bound; the key has to
          ;; be closed over here to name this instance there.
          (key (a2ui--instance-key (a2ui--node-id node) context))
          ;; Widget actions re-run the closure of the render that
          ;; created them, so a captured value would repeat the first
          ;; increment on every later press.  Read the model instead.
          (live (lambda ()
                  (let ((value (a2ui-resolve-value
                                (a2ui--node-prop node "value")
                                context surface)))
                    (if (numberp value) value 0))))
          (clamp (lambda (candidate)
                   (max (min minimum maximum)
                        (min (max minimum maximum) candidate)))))
     (a2ui--insert-label node context surface)
     (widget-create 'push-button
                    :tag "−"
                    :help-echo "Decrease"
                     :action (lambda (&rest _)
                               ;; FORCE-KEY repaints this instance,
                               ;; because the readout is the only
                               ;; visible state.
                               (let ((inhibit-read-only t))
                                 (a2ui--write-path path
                                                   (funcall clamp
                                                            (- (funcall live)
                                                               step))
                                                   surface
                                                   key))))
     (a2ui--insert-chrome
      (format " %s/%s " (funcall clamp (funcall live))
              (max minimum maximum))
      'face 'a2ui-muted)
     (widget-create 'push-button
                    :tag "+"
                    :help-echo "Increase"
                     :action (lambda (&rest _)
                               (let ((inhibit-read-only t))
                                 (a2ui--write-path path
                                                   (funcall clamp
                                                            (+ (funcall live)
                                                               step))
                                                   surface
                                                   key))))
     nil)))

(a2ui-register-component
 "DateTimeInput"
 (lambda (node context surface)
   (let* ((path (a2ui--bound-path node "value" context))
          (value (a2ui-resolve-value (a2ui--node-prop node "value") context surface))
          ;; Only an explicit false disables the date; a missing
          ;; property keeps the default.  Time is the opposite: it is
          ;; opt-in, and JSON false must not read as "some value".
          (date (not (eq (a2ui-resolve-value (a2ui--node-prop node "enableDate")
                                             context surface)
                         a2ui--false)))
          (time (eq (a2ui-resolve-value (a2ui--node-prop node "enableTime")
                                        context surface)
                    t))
          (date-regexp "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'")
          (time-regexp "\\`[0-9]\\{2\\}:[0-9]\\{2\\}\\'")
          (pattern (cond ((and date time)
                          "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\([ T][0-9]\\{2\\}:[0-9]\\{2\\}\\)?\\'")
                         (time time-regexp)
                         (date date-regexp)
                         ;; Neither part enabled: accept either shape
                         ;; rather than reject every value.
                         (t "\\`\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\([ T][0-9]\\{2\\}:[0-9]\\{2\\}\\)?\\)\\|\\([0-9]\\{2\\}:[0-9]\\{2\\}\\)\\'")))
          (hint (cond ((and date time) "YYYY-MM-DD or YYYY-MM-DD HH:MM")
                      (time "HH:MM")
                      (date "YYYY-MM-DD")
                      (t "YYYY-MM-DD or HH:MM"))))
     (a2ui--insert-label node context surface)
     (widget-create 'editable-field
                    :value (if (stringp value) value "")
                    :size 20
                    :format "%v"
                    :help-echo hint
                    :valid-regexp pattern
                    :error "Invalid date or time"
                    ;; The `:notify' guard below is what rejects bad
                    ;; input: `:valid-regexp' never fires for a field
                    ;; that is merely edited and not activated, so RET
                    ;; on a half-typed date leaves the model untouched
                    ;; without any message either.
                    :notify (lambda (widget &rest _)
                              (let ((text (widget-value widget)))
                                (when (string-match-p pattern text)
                                  (a2ui--write-path path text surface)))))
      nil)))

(provide 'a2ui-widgets)
;;; a2ui-widgets.el ends here
