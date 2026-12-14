;;; a2ui-render.el --- Rendering and UI mode for a2ui.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; Turns A2UI surfaces into buffer text with widget islands, keeps
;; track of rendered regions, and patches only what changed.  The
;; buffer is writable but `self-insert-command' is remapped, the same
;; technique `Custom-mode' uses, so text cannot be typed outside an
;; input field.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'widget)
(require 'wid-edit)
(require 'a2ui-core)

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

;;;; Mode

(defvar a2ui--current-indent 0
  "Current indentation while rendering; dynamically bound.")

(defvar a2ui--render-synchronously nil
  "When non-nil, apply messages immediately instead of queueing them.")

(defvar a2ui-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "TAB") #'widget-forward)
    (define-key map (kbd "<backtab>") #'widget-backward)
    (define-key map (kbd "S-TAB") #'widget-backward)
    (define-key map (kbd "RET") #'a2ui--activate)
    (define-key map (kbd "q") #'quit-window)
    (define-key map (kbd "g") #'a2ui-refresh)
    (define-key map [remap self-insert-command] #'a2ui--no-edit)
    map)
  "Keymap for `a2ui-mode'.")

(define-derived-mode a2ui-mode fundamental-mode "A2UI"
  "Major mode for rendering A2UI surfaces.
The buffer is writable so that `editable-field' widgets work, but
`self-insert-command' is remapped: typing outside an input field
signals an error."
  (setq buffer-read-only nil)
  (setq-local truncate-lines nil)
  (setq-local line-spacing 0)
  (visual-line-mode 1))

(defun a2ui--inside-field-p ()
  "Return non-nil when point is inside an editable widget field."
  (let ((widget (widget-at (point))))
    (and widget (eq (widget-type widget) 'editable-field))))

(defun a2ui--no-edit (&optional arg)
  "Insert ARG characters only inside an input field."
  (interactive "p")
  (if (a2ui--inside-field-p)
      (self-insert-command (or arg 1))
    (user-error "A2UI buffer is read-only outside input fields")))

(defun a2ui--activate ()
  "Activate the widget at point."
  (interactive)
  (let ((widget (widget-at (point))))
    (if (null widget)
        (user-error "No widget at point")
      (widget-apply-action widget))))

;;;; Buffer plumbing

(defun a2ui--buffer-create (connection)
  "Create and return a rendering buffer for CONNECTION."
  (let ((buffer (generate-new-buffer
                 (format "*a2ui:%s*" (a2ui--connection-name connection)))))
    (with-current-buffer buffer
      (a2ui-mode)
      (setq-local a2ui--current-connection connection)
      (setq-local a2ui--current-surface nil))
    (setf (a2ui--connection-buffer connection) buffer)
    buffer))

(defun a2ui--widget-reset ()
  "Forget widgets whose text is gone, before a programmatic redraw.
Deleting text does not delete an overlay: it collapses it to zero
length.  Drop such a widget from the list *and* delete its overlay,
because a leftover stub makes the next `widget-setup' invert the new
field's markers, after which the field refuses input.  Call this
AFTER the destructive edit, never before it."
  (setq widget-field-list
        (seq-filter (lambda (widget)
                      (let ((overlay (widget-get widget :field-overlay)))
                        (cond
                         ((not (and (overlayp overlay) (overlay-buffer overlay)))
                          nil)
                         ((zerop (- (overlay-end overlay)
                                    (overlay-start overlay)))
                          (delete-overlay overlay)
                          nil)
                         (t t))))
                    widget-field-list))
  (setq widget-field-new nil))

(defun a2ui--insert-chrome (string &rest props)
  "Insert STRING as non-editable chrome, with PROPS applied."
  (insert (apply #'propertize string
                 (append props (list 'read-only t 'rear-nonsticky t
                                     'front-sticky nil)))))

(defun a2ui--insert-value (string)
  "Insert STRING as content that the user still cannot edit."
  (a2ui--insert-chrome string))

(defun a2ui--newline-indent ()
  "Insert a newline and indent to the current level."
  (insert "\n")
  (insert (make-string a2ui--current-indent ?\s)))

;;;; Agent prose

(defvar-local a2ui--agent-texts nil
  "Prose received from the agent, oldest first.
Kept buffer-local so a full redraw can render the conversation's text
again after it erased the buffer: the surfaces are rebuilt from the
surface state, and this list is the equivalent state for the prose.")

(defun a2ui--insert-agent-paragraph (text)
  "Insert TEXT as a body paragraph at the end of the current buffer.
TEXT is trimmed; callers have already rejected blank input."
  (let ((text (string-trim text)))
    (goto-char (point-max))
    (unless (bobp) (insert "\n"))
    (a2ui--insert-chrome text 'face 'a2ui-body)
    (insert "\n")))

(defun a2ui--insert-agent-text (connection text)
  "Append TEXT, the agent's prose, to the buffer of CONNECTION.
TEXT becomes its own paragraph after the surfaces, so a new turn never
rewrites what came before.  Blank TEXT inserts nothing, as does a
connection whose buffer is gone.  Point is kept where it was, which
matters while the user is typing in a field."
  (when (and (a2ui--connection-p connection)
             (stringp text)
             (not (string-blank-p text)))
    (let ((buffer (a2ui--connection-buffer connection)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (let ((inhibit-read-only t)
                (inhibit-modification-hooks t)
                (position (copy-marker (point)))
                (mark (and a2ui--current-surface
                           (a2ui--save-focus a2ui--current-surface))))
            (unwind-protect
                (progn
                  (atomic-change-group
                    (a2ui--insert-agent-paragraph text))
                  (push (string-trim text) a2ui--agent-texts)
                  (if mark
                      (a2ui--restore-focus mark a2ui--current-surface)
                    (goto-char position)))
              (set-marker position nil))))))))

(defun a2ui--surface-catalogs (surface)
  "Return the catalog names SURFACE may use."
  (let ((catalog (a2ui--surface-catalog-id surface)))
    (cond
     ((null catalog) (list a2ui-catalog-extensions))
     ((string-match-p "standard" catalog) (list a2ui-catalog-extensions))
     (t (list a2ui-catalog-extensions a2ui-catalog-standard)))))

(defun a2ui--instance-key (id &optional context container)
  "Return the instance key of component ID rendered at CONTEXT.
A key is (ID CONTEXT CONTAINER-KEY), where ID is the component id,
CONTEXT is the iterator path or nil, and CONTAINER-KEY is the key of
the enclosing node or nil at the root.  ID may already be a key,
which is then returned unchanged; every entry point normalizes
through here."
  (if (and (consp id) (stringp (car id)))
      id
    (list id context container)))

(defun a2ui--instance-context (key)
  "Return the iterator path of instance KEY, or nil."
  (nth 1 key))

(defun a2ui--instance-container (key)
  "Return the container key of instance KEY, or nil."
  (nth 2 key))

(defvar a2ui--current-instance nil
  "Instance key of the node being rendered.")

(defvar a2ui--instance-parent nil
  "Instance key of the node's parent, or nil at the root.")

(defun a2ui--tag-node (start end id instance)
  "Tag text between START and END with ID and its INSTANCE key.
Only text that carries no `a2ui-node' property yet is tagged.  Both
properties are written over the same spans, so an inner node's key
is never overwritten by its parent's."
  (let ((position (if (markerp start) (marker-position start) start))
        (limit (if (markerp end) (marker-position end) end)))
    (while (< position limit)
      (let ((next (next-single-property-change position 'a2ui-node nil limit)))
        (unless (get-text-property position 'a2ui-node)
          (put-text-property position next 'a2ui-node id)
          (put-text-property position next 'a2ui-instance instance))
        (setq position next)))))

(defun a2ui--render-node (connection surface id &optional context-path)
  "Render the component ID of SURFACE at point.
CONNECTION reports render failures, and CONTEXT-PATH is the iterator
path of the node, if any.  The return value is the recorded marker
pair for the node."
  (let* ((start (copy-marker (point) nil))
         (key (a2ui--instance-key id context-path a2ui--instance-parent))
         (node (gethash (car key) (a2ui--surface-components surface))))
    (when a2ui--instance-parent
      (puthash key a2ui--instance-parent
               (a2ui--surface-instance-parents surface)))
    (let ((a2ui--current-instance key)
          (a2ui--instance-parent key))
      (cond
       ((null node)
        (a2ui--insert-chrome (format "⟪missing: %s⟫" (car key)) 'help-echo (car key)))
       (t
        (let ((renderer (a2ui--component-renderer
                         (a2ui--node-type node)
                         (a2ui--surface-catalogs surface))))
          (if (null renderer)
              (progn
                (a2ui--report-error connection "UNKNOWN_COMPONENT"
                                    (format "No renderer for component %s"
                                            (a2ui--node-type node))
                                    'render)
                (a2ui--insert-chrome
                 (format "⟪unknown: %s (%s)⟫" (a2ui--node-type node) (car key))
                 'help-echo (format "No renderer registered for %s"
                                    (a2ui--node-type node))))
            (condition-case err
                (funcall renderer node context-path surface)
              (error
               (a2ui--report-error connection "RENDER_ERROR"
                                   (error-message-string err)
                                   'render)
               (a2ui--insert-chrome
                (format "⟪error: %s⟫" (a2ui--node-type node))
                'help-echo (error-message-string err))))))))
      ;; The end marker must not move when a later sibling is inserted
      ;; at the same position, otherwise a region swallows its sibling.
      (let ((end (copy-marker (point) nil)))
        (when (> (marker-position end) (marker-position start))
          (a2ui--tag-node start end (car key) key))
        (puthash key (cons start end) (a2ui--surface-regions surface))
        (cons start end)))))

(defun a2ui-render-child (child-id &optional context-path inline)
  "Render CHILD-ID of the current surface.
CONTEXT-PATH is the iterator path.  With INLINE non-nil do not start
a new line."
  (unless inline
    (a2ui--newline-indent))
  (a2ui--render-node a2ui--current-connection a2ui--current-surface
                     child-id context-path))

(defun a2ui--render-children (node prop surface context-path)
  "Render the children of NODE stored under PROP.
SURFACE is the surface being rendered and CONTEXT-PATH is the
iterator path the children are resolved against."
  (let ((ids (a2ui--child-ids node prop))
        (template (a2ui--child-template node prop)))
    (cond
     (ids
      (dolist (child ids)
        (a2ui-render-child child context-path)))
     (template
      (let* ((child-id (car template))
             (pointer (cdr template))
             (resolved (a2ui--resolve-path pointer context-path))
             (list (a2ui--ptr-get (a2ui--surface-data surface) resolved)))
        (when a2ui--current-instance
          (puthash a2ui--current-instance resolved
                   (a2ui--surface-templates surface)))
        (if (vectorp list)
            (dotimes (index (length list))
              ;; RESOLVED may be nil when the template carries no path,
              ;; and `(format "%s/%d" nil 0)' is the literal "nil/0",
              ;; which resolves nowhere; the empty string yields "/0".
              (a2ui-render-child child-id
                                 (concat (or resolved "") "/"
                                         (number-to-string index))))
          (a2ui--insert-chrome "  (empty list)")))))))

(defun a2ui--render-surface (surface)
  "Render SURFACE at point."
  (let ((a2ui--current-surface surface)
        (a2ui--current-indent 0)
        (a2ui--current-instance nil)
        (a2ui--instance-parent nil)
        (start (copy-marker (point) nil)))
    (clrhash (a2ui--surface-regions surface))
    (clrhash (a2ui--surface-instance-parents surface))
    (clrhash (a2ui--surface-templates surface))
    (clrhash (a2ui--surface-rendered surface))
    (a2ui--insert-chrome (format "── [%s] ──" (a2ui--surface-id surface))
                         'face 'a2ui-h3)
    (let ((root (a2ui--surface-effective-root surface)))
      (cond
       (root
        (a2ui--newline-indent)
        (a2ui--render-node a2ui--current-connection surface root nil))
       ((> (hash-table-count (a2ui--surface-components surface)) 0)
        (a2ui--newline-indent)
        (a2ui--insert-chrome "(waiting for beginRendering)" 'face 'a2ui-muted))
       (t
        (a2ui--newline-indent)
        (a2ui--insert-chrome "(empty surface)" 'face 'a2ui-muted))))
    ;; A section must not absorb a sibling inserted after it.
    (setf (a2ui--surface-section surface)
          (cons start (copy-marker (point) nil)))))

(defun a2ui-render-connection (connection)
  "Redraw every surface of CONNECTION."
  (let ((buffer (a2ui--connection-buffer connection)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((inhibit-read-only t)
              (inhibit-modification-hooks t)
              (a2ui--current-connection connection)
              (a2ui--current-surface nil))
          (atomic-change-group
            (erase-buffer)
            ;; Reset after the erase: a deleted overlay survives as a
            ;; zero-length stub, so filtering beforehand keeps ghosts.
            (a2ui--widget-reset)
            (dolist (id (a2ui--connection-surface-order connection))
              (let ((surface (a2ui--surface-get connection id)))
                (when surface
                  (unless (= (point) (point-min)) (insert "\n"))
                  (a2ui--render-surface surface))))
            (a2ui--render-errors connection)
            ;; The prose lives only in the buffer, so the erase above
            ;; would drop the conversation; replay it after the
            ;; surfaces and keep it the tail of the buffer, where
            ;; `a2ui--insert-agent-text' appends the next paragraph.
            (dolist (text (reverse a2ui--agent-texts))
              (a2ui--insert-agent-paragraph text))
            (widget-setup)))))))

(defun a2ui-refresh ()
  "Redraw every surface of the current connection."
  (interactive)
  (when a2ui--current-connection
    (a2ui-render-connection a2ui--current-connection)))

(defun a2ui--redraw-surface (surface)
  "Redraw SURFACE in place, or the whole buffer when unknown.
Binds `inhibit-read-only' because this runs from timers and widget
actions, not only from the flush path."
  (let ((inhibit-read-only t)
        (inhibit-modification-hooks t)
        (a2ui--current-surface surface)
        (section (a2ui--surface-section surface)))
    (if (null section)
        (a2ui-render-connection a2ui--current-connection)
      (let ((start (car section))
            (end (cdr section)))
        (goto-char start)
        (delete-region start end)
        (a2ui--widget-reset)
        (a2ui--render-surface surface)
        (widget-setup)))))

(defun a2ui--render-errors (connection)
  "Render the recent errors of CONNECTION at the end of the buffer."
  (let ((errors (seq-filter (lambda (entry) (eq (nth 1 entry) 'error))
                            (a2ui--connection-log connection))))
    (when errors
      (insert "\n")
      (a2ui--insert-chrome "⚠ errors" 'face 'a2ui-error)
      (dolist (entry (seq-take (nreverse errors) 5))
        (insert "\n")
        (a2ui--insert-chrome (format "  %s: %s" (nth 2 entry) (nth 3 entry))
                             'face 'a2ui-error)))))

;;;; Applying protocol results

(defun a2ui-apply-result (connection result)
  "Queue RESULT for CONNECTION and schedule a flush.
A closed connection is dropped here: a late result arriving after
`a2ui-disconnect' must not mutate surface state."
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
  "Apply every queued result of CONNECTION now.
Return the applied results."
  (let ((timer (a2ui--connection-timer connection)))
    (when timer
      (cancel-timer timer)
      (setf (a2ui--connection-timer connection) nil)))
  (let ((results (nreverse (a2ui--connection-pending connection))))
    (setf (a2ui--connection-pending connection) nil)
    (let ((buffer (a2ui--connection-buffer connection)))
      (when (and results (buffer-live-p buffer))
        (with-current-buffer buffer
          (let ((inhibit-read-only t)
                (inhibit-modification-hooks t)
                (a2ui--current-connection connection))
            (atomic-change-group
              (dolist (result results)
                (a2ui--apply-result-now result)))))))
    results))

(defun a2ui--apply-result-now (result)
  "Apply one RESULT inside the rendering buffer.
Nodes listed in :dirty are patched in place, and after a data change
so are the instances bound to the changed paths; a changed path that
reshapes a template array repaints that container.  All three sources
are collapsed into one root set, because patching a container purges
its own instances."
  (let ((surface (plist-get result :surface))
        (removed (plist-get result :removed)))
    (cond
     (removed
      (a2ui-render-connection a2ui--current-connection))
     ((plist-get result :redraw)
      (when surface (a2ui--redraw-surface surface)))
     (surface
      (let* ((mark (a2ui--save-focus surface))
             (paths (plist-get result :paths))
             (keys (append
                    (a2ui--dirty-instance-keys
                     surface
                     (a2ui--dirty-roots surface (plist-get result :dirty)))
                    (when (plist-get result :data-changed)
                      (append
                       (mapcan (lambda (path)
                                 (a2ui--referencing-instances surface path))
                               paths)
                       (a2ui--template-containers surface paths)))))
             (roots (a2ui--instance-roots surface keys)))
        (dolist (key (a2ui--instance-keys-by-region surface roots))
          (a2ui--patch-node surface key))
        (a2ui--restore-focus mark surface))))))

;;;; Parents, dirty roots and patching

(defconst a2ui--parent-props
  '("children" "child" "tabs" "tabItems" "trigger" "content"
    "entryPointChild" "contentChild")
  "Properties that can carry child component references.")

(defun a2ui--child-refs (node prop)
  "Return the child ids NODE references under PROP.
Covers a single id (`child', `trigger', `content', ...), a children
list, and a tabs/tabItems array of {title, child} objects."
  (let* ((raw (a2ui--node-prop node prop))
         (value (a2ui--unwrap-raw raw))
         (single (and (consp raw)
                      (eq (car raw) :lit)
                      (stringp (cadr raw))
                      (cadr raw))))
    ;; A bare vector prop makes `a2ui--child-ids' return its elements
    ;; verbatim, which for a tab array are `{title, child}' objects; the
    ;; contract here is ids, so keep only strings.
    (seq-filter #'stringp
                (append (when single (list single))
                        (when (stringp value) (list value))
                        (a2ui--child-ids node prop)
                        (when (vectorp value)
                          (delq nil
                                (mapcar (lambda (item)
                                          (let ((child (and (a2ui--jobject-p item)
                                                            (a2ui--jget item "child"))))
                                            (and (stringp child) child)))
                                        (append value nil))))))))

(defun a2ui--surface-parents (surface)
  "Return a hash mapping child component id to parent id for SURFACE."
  (let ((parents (make-hash-table :test #'equal))
        (components (a2ui--surface-components surface)))
    (maphash
     (lambda (id node)
       (dolist (prop a2ui--parent-props)
         (dolist (child (a2ui--child-refs node prop))
           (when (and (stringp child) (gethash child components))
             (unless (gethash child parents)
               (puthash child id parents))))
         (let ((template (a2ui--child-template node prop)))
           (when template
             (unless (gethash (car template) parents)
               (puthash (car template) id parents))))))
     components)
    parents))

(defun a2ui--has-dirty-ancestor (parents id dirty)
  "Return non-nil when ID has an ancestor listed in DIRTY.
PARENTS is the child-to-parent map built by the helper above."
  (let ((parent (gethash id parents))
        (found nil))
    (while (and parent (not found))
      (if (member parent dirty)
          (setq found t)
        (setq parent (gethash parent parents))))
    found))

(defun a2ui--dirty-roots (surface ids)
  "Return the ids in IDS of SURFACE that have no ancestor in IDS.
Re-rendering the topmost node of SURFACE also refreshes its
descendants."
  (let ((parents (a2ui--surface-parents surface))
        (ids (seq-uniq ids)))
    (seq-filter (lambda (id) (not (a2ui--has-dirty-ancestor parents id ids)))
                ids)))

(defun a2ui--resolve-instance (surface instance)
  "Return the region-table key that names INSTANCE in SURFACE.
INSTANCE may be an instance key or a bare component id.  A bare id
uses its exact normalized key when that key is recorded, otherwise
it names the first rendered instance of that component, chosen by
smallest start position and then by the full key text."
  (let* ((direct (a2ui--instance-key instance))
         (regions (a2ui--surface-regions surface))
         (direct-region (gethash direct regions))
         (found nil)
         (best-start nil))
    (cond
     ((and (consp direct-region)
           (markerp (car direct-region))
           (marker-position (car direct-region)))
      direct)
     ((stringp instance)
      (maphash
       (lambda (key region)
         (let ((start (and (consp region)
                           (markerp (car region))
                           (marker-position (car region)))))
           (when (and (stringp (car key))
                      (equal (car key) instance)
                      start
                      (or (null found)
                          (< start best-start)
                          (and (= start best-start)
                               (string< (format "%S" key)
                                        (format "%S" found)))))
             (setq found key
                   best-start start))))
       regions)
      (or found direct))
     (t direct))))

(defun a2ui--node-region (surface instance)
  "Return the (START . END) marker pair recorded for INSTANCE in SURFACE.
INSTANCE is an instance key or a bare component id, which names the
static instance when present or otherwise the first rendered
instance of that component.  The marker pair is nil when the node
was never rendered."
  (let ((region (gethash (a2ui--resolve-instance surface instance)
                         (a2ui--surface-regions surface))))
    (and region
         (marker-position (car region))
         (marker-position (cdr region))
         region)))

(defun a2ui--save-focus (surface)
  "Return (KEY . OFFSET) of the node at point in SURFACE, or nil.
KEY is the instance key of the node and OFFSET is the point offset
into its region.  Typed text carries no `a2ui-node' property, so the
smallest region containing point is the fallback."
  (let* ((surface (or surface a2ui--current-surface))
         (prop (or (get-text-property (point) 'a2ui-instance)
                   (get-text-property (point) 'a2ui-node)))
         (key (and prop (a2ui--instance-key prop)))
         (region (and key (gethash key (a2ui--surface-regions surface)))))
    (when (and region
               (or (null (marker-position (car region)))
                   (null (marker-position (cdr region)))))
      (setq region nil))
    (maphash (lambda (candidate candidate-region)
               (let ((start (marker-position (car candidate-region)))
                     (end (marker-position (cdr candidate-region))))
                 (when (and start end (<= start (point)) (< (point) end)
                            (or (null region)
                                (let ((current-start (marker-position (car region)))
                                      (current-end (marker-position (cdr region))))
                                  (and current-start current-end
                                       (< (- end start)
                                          (- current-end current-start))))))
                   (setq key candidate
                         region candidate-region))))
             (a2ui--surface-regions surface))
    (when (and region (marker-position (car region))
               (stringp (car key)))
      (cons key (- (point) (marker-position (car region)))))))

(defun a2ui--restore-focus (mark &optional surface)
  "Move point to MARK, a (KEY . OFFSET) pair, in SURFACE."
  (when mark
    (let* ((region (gethash (a2ui--instance-key (car mark))
                            (a2ui--surface-regions
                             (or surface a2ui--current-surface))))
           (start (and region (marker-position (car region))))
           (end (and region (marker-position (cdr region)))))
      (when start
        (goto-char (min (+ start (cdr mark)) (max start (1- (or end start)))))))))

(defun a2ui--instance-ancestors (surface key)
  "Return the instance ancestor keys of KEY in SURFACE, nearest first.
Stops at a cycle so malformed input cannot hang."
  (let* ((parents (a2ui--surface-instance-parents surface))
         (normalized (a2ui--instance-key key))
         (result nil)
         (current (gethash normalized parents))
         (seen (list normalized)))
    (while (and current (not (member current seen)))
      (push current result)
      (push current seen)
      (setq current (gethash current parents)))
    (nreverse result)))

(defun a2ui--repair-region-ends (surface instance new-end)
  "Grow SURFACE's ancestor regions so none ends before NEW-END.
Deleting INSTANCE's region collapses ancestor end markers to the
patch start; they must cover the freshly rendered text again.  A
region whose end marker has no position cannot cover anything, so it
counts as an infinite deficit rather than as one to skip."
  (let ((key (a2ui--instance-key instance)))
    (dolist (owner (cons key (a2ui--instance-ancestors surface key)))
      (let ((region (gethash owner (a2ui--surface-regions surface))))
        (when (and region
                   (< (or (marker-position (cdr region)) most-negative-fixnum)
                      new-end))
          (set-marker (cdr region) new-end)))))
  (let ((section (a2ui--surface-section surface)))
    (when (and section
               (< (or (marker-position (cdr section)) most-negative-fixnum)
                  new-end))
      (set-marker (cdr section) new-end))))

(defun a2ui--purge-descendant-instances (surface key)
  "Forget every instance of SURFACE below instance KEY.
A removed template item must not leave a region, a parent entry or a
template record behind, or a later patch aims at a phantom.  KEY is
normalized first and is never removed itself."
  (let ((key (a2ui--instance-key key))
        (doomed nil)
        (regions (a2ui--surface-regions surface)))
    (dolist (table (list regions
                         (a2ui--surface-instance-parents surface)
                         (a2ui--surface-templates surface)))
      (maphash (lambda (candidate _value)
                 (when (and (not (equal candidate key))
                            (member key (a2ui--instance-ancestors
                                         surface candidate)))
                   (push candidate doomed)))
               table))
    (dolist (candidate (seq-uniq doomed))
      (remhash candidate regions)
      (remhash candidate (a2ui--surface-instance-parents surface))
      (remhash candidate (a2ui--surface-templates surface)))))

(defun a2ui--instance-keys (surface ids)
  "Return the instance keys of SURFACE whose component id is in IDS.
Ordered by region start, so patching them is deterministic."
  (let ((keys nil))
    (maphash (lambda (key region)
               (when (and (stringp (car key))
                          (member (car key) ids)
                          (marker-position (car region)))
                 (push (cons key region) keys)))
             (a2ui--surface-regions surface))
    (mapcar #'car
            (sort keys (lambda (a b)
                         (let ((sa (or (marker-position (car (cdr a)))
                                       most-positive-fixnum))
                               (sb (or (marker-position (car (cdr b)))
                                       most-positive-fixnum)))
                           (cond ((/= sa sb) (< sa sb))
                                 (t (string< (format "%S" (car a))
                                             (format "%S" (car b)))))))))))

(defun a2ui--dirty-instance-keys (surface ids)
  "Return the instance keys of SURFACE to repaint for dirty component IDS.
A component with no recorded instance answers as its static key
\(ID nil nil), so a surface that was never rendered still reaches
`a2ui--patch-node' and its whole-surface fallback.  A component that
does have regions contributes exactly those keys."
  (let ((keys nil))
    (dolist (id ids)
      (setq keys (append keys (or (a2ui--instance-keys surface (list id))
                                  (list (a2ui--instance-key id))))))
    keys))

(defun a2ui--instance-ancestor-p (surface key candidates)
  "Return non-nil when KEY has an instance ancestor in CANDIDATES.
SURFACE supplies the recorded instance parents."
  (let ((found nil))
    (dolist (ancestor (a2ui--instance-ancestors surface key))
      (when (member ancestor candidates)
        (setq found t)))
    found))

(defun a2ui--instance-roots (surface keys)
  "Return the keys of KEYS in SURFACE that have no ancestor in KEYS.
Patching the topmost instance already refreshes its descendants, and
a descendant patched after its ancestor was purged has no region, so
patching it would redraw the whole surface and lose focus.  Duplicate
keys are dropped."
  (let ((candidates (seq-uniq keys)))
    (seq-filter (lambda (key)
                  (not (a2ui--instance-ancestor-p surface key candidates)))
                candidates)))

(defun a2ui--instance-keys-by-region (surface keys)
  "Return KEYS of SURFACE ordered by region start.
A key without a recorded region sorts last, keeping the patch order
deterministic for the keys that can be patched in place."
  (let ((start (lambda (key)
                 (let ((region (a2ui--node-region surface key)))
                   (and region (marker-position (car region)))))))
    (sort (seq-uniq keys)
          (lambda (a b)
            (let ((sa (funcall start a))
                  (sb (funcall start b)))
              (cond ((and sa sb)
                     (or (< sa sb)
                         (and (= sa sb)
                              (string< (format "%S" a) (format "%S" b)))))
                    (sa t)
                    (sb nil)
                    (t (string< (format "%S" a) (format "%S" b)))))))))

(defun a2ui--template-containers (surface paths)
  "Return the container keys of SURFACE that PATHS reshape.
A path equal to or above a template's array path changes how many
items exist, so the container is repainted; a path strictly below it
names one instance instead and must not add the container."
  (let ((containers nil))
    (maphash
     (lambda (key array-path)
       (when (seq-some
              (lambda (path)
                ;; `(concat nil "/")' is "/", so a nil path would match
                ;; every array; a path is always a string here.
                (and (stringp path)
                     (or (member path '("" "/"))
                         (and (stringp array-path)
                              (or (equal path array-path)
                                  (string-prefix-p (concat path "/")
                                                   array-path))))))
              paths)
         (push key containers)))
     (a2ui--surface-templates surface))
    containers))

(defun a2ui--patch-node (surface instance)
  "Re-render component INSTANCE of SURFACE in place.
INSTANCE is an instance key or a bare component id, which names the
static instance.  Return non-nil when the node was patched.  Falls
back to redrawing the whole surface when the node has no recorded
region.  The current surface and connection are bound here, because
widget callbacks and timers reach this function outside a full
render."
  (let* ((key (a2ui--resolve-instance surface instance))
         (region (a2ui--node-region surface instance)))
    (if (null region)
        (progn (a2ui--redraw-surface surface) t)
      (let ((inhibit-read-only t)
            (inhibit-modification-hooks t)
            (a2ui--current-surface surface)
            (start (car region))
            (end (cdr region)))
        (goto-char start)
        (delete-region start end)
        (a2ui--widget-reset)
        (remhash key (a2ui--surface-regions surface))
        (remhash key (a2ui--surface-templates surface))
        (a2ui--purge-descendant-instances surface key)
        (let ((a2ui--instance-parent (a2ui--instance-container key)))
          (a2ui--render-node a2ui--current-connection surface
                             (car key) (a2ui--instance-context key)))
        (widget-setup)
        (a2ui--repair-region-ends surface key (point))
        t))))

(provide 'a2ui-render)
;;; a2ui-render.el ends here
