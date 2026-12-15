# A2UI Renderer Migration to VUI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the custom `widget.el` renderer of `a2ui.el` with a declarative `vui.el` renderer that returns vnodes, keeps revision-based surface updates, and preserves the A2UI catalog and plugin behavior.

**Architecture:** One `vui-mount` per connection buffer renders a root component (`a2ui-root`) containing error nodes, keyed `a2ui-surface` components ordered by `a2ui--connection-surface-order`, and a `vui-stream` transcript. Each A2UI component instance becomes a keyed `a2ui-node` component that calls the registered renderer and receives a vnode. Input fields read and write the A2UI data model through `a2ui-write-value`; local UI state lives in VUI component state.

**Tech Stack:** GNU Emacs 30.1+, `vui.el` 1.4.0 (Package-Requires dependency), ERT batch tests, existing `curl` transports.

**Spec:** `docs/superpowers/specs/2026-12-15-a2ui-vui-migration-design.md`

## Global Constraints

- Target Emacs 30.1+ (validated on this machine with 30.2).
- `vui.el` is an external dependency: add `(vui "1.4.0")` to `Package-Requires`; do not vendor or copy its source into this repository.
- The package keeps `SPDX-License-Identifier: Apache-2.0`; `vui.el` remains its own GPL-3.0-or-later dependency.
- Keep A2A/MCP wire logic and `curl` untouched in this plan; only the AG-UI chunk-growth path in `a2ui-transport-a2a.el` changes to update the `vui-stream` transcript.
- Plugin contract: `a2ui-register-component` renderer is called as `(RENDER-FN COMP-DEF CONTEXT-PATH SURFACE)` and returns a vnode, a list of vnodes, or nil.
- Public helpers to provide: `a2ui-node-prop`, `a2ui-node-value`, `a2ui-node-string`, `a2ui-render-child`, `a2ui-render-children`, `a2ui-write-value`, plus unchanged `a2ui-dispatch-action`, `a2ui-resolve-value`, `a2ui-set-data-value`, faces.
- Run the suite with `./test/run-tests.sh`; verify the count two ways (`./test/run-tests.sh | grep '^Ran'` and `grep -c '^(ert-deftest' test/a2ui-test.el`) after updating the count in `AGENTS.md`.
- Compilation gate must have zero warnings: `emacs --batch -Q -L . -L "$VUI_DIR" --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el`; delete `*.elc` and `test/*.elc` afterwards.
- Do not suppress type/compiler errors with `as any`/`@ts-ignore` equivalents (`with-no-warnings`/`setq byte-compile-warnings nil` are forbidden for this migration).
- Tasks 3-6 are a migration sequence on one branch: targeted selectors named in each task must pass, while the full suite is restored to green in Task 7. Do not claim the full suite is green before Task 7.

---

### Task 1: Add VUI dependency and test harness support

**Files:**
- Modify: `a2ui-pkg.el`, `a2ui.el:8`, `a2ui-core.el:8`, `a2ui-render.el:8`, `a2ui-widgets.el:8`, `a2ui-transport-a2a.el:8`, `a2ui-transport-mcp.el:8`
- Modify: `test/run-tests.sh:1-13`
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: none.
- Produces: `VUI_DIR` environment variable (default `/tmp/vui-el`) usable by `test/run-tests.sh`; ERT test `a2ui-vui-dependency-available`.

- [ ] **Step 1: Write the failing smoke test**

Add near the top of `test/a2ui-test.el`, after the `(require ...)` forms:

```elisp
(ert-deftest a2ui-vui-dependency-available ()
  (require 'vui)
  (should (fboundp 'vui-mount))
  (should (fboundp 'vui-stream-append))
  (should (fboundp 'vui-element-by-key)))
```

- [ ] **Step 2: Run it to verify it fails**

Run: `./test/run-tests.sh "a2ui-vui-dependency-available"`

Expected: FAIL with a load error such as `Cannot open load file: No such file or directory, vui` because `vui` is not on the batch load path yet.

- [ ] **Step 3: Update the test runner to load VUI**

Replace `test/run-tests.sh` with:

```sh
#!/bin/sh
# Run the ERT suite. Optional argument is an ERT selector: a regexp
# matched against test names, or a test name/substring. Default: all.
set -eu
cd "$(dirname "$0")/.."
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
if [ ! -f "$VUI_DIR/vui.el" ]; then
  echo "vui.el not found in $VUI_DIR (set VUI_DIR to your vui.el checkout)" >&2
  exit 1
fi
if [ "$#" -gt 0 ]; then
  A2UI_TEST_SELECTOR="$1" exec emacs --batch -Q -L . -L "$VUI_DIR" -L test \
    -l ert -l test/a2ui-test.el \
    --eval '(ert-run-tests-batch-and-exit (getenv "A2UI_TEST_SELECTOR"))'
fi
exec emacs --batch -Q -L . -L "$VUI_DIR" -L test -l ert -l test/a2ui-test.el \
  --eval '(ert-run-tests-batch-and-exit t)'
```

- [ ] **Step 4: Add the package dependency**

In every file listed under **Files**, change the header line:

```elisp
;; Package-Requires: ((emacs "30.1"))
```

to:

```elisp
;; Package-Requires: ((emacs "30.1") (vui "1.4.0"))
```

In `a2ui-pkg.el`, change the `define-package` dependency list to:

```elisp
'((emacs "30.1") (vui "1.4.0"))
```

- [ ] **Step 5: Run the smoke test and commit**

Run: `./test/run-tests.sh "a2ui-vui-dependency-available"`

Expected: `Ran 1 test, 1 results, 0 failed`.

```sh
git add a2ui-pkg.el a2ui.el a2ui-core.el a2ui-render.el a2ui-widgets.el \
  a2ui-transport-a2a.el a2ui-transport-mcp.el test/run-tests.sh test/a2ui-test.el
git commit -m "build(deps): require vui.el in package metadata and tests"
```

---

### Task 2: Add surface revisions and public node/value helpers to core

**Files:**
- Modify: `a2ui-core.el` (surface struct, message handlers, public helpers)
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: existing `a2ui-set-data-value`, `a2ui-resolve-value`, `a2ui--node-prop`, `a2ui--normalize-component`.
- Produces:
  - `(a2ui--surface-revision SURFACE)` accessor (struct slot starts at 0).
  - `(a2ui--surface-touch SURFACE)` bumps revision and returns it.
  - `(a2ui-node-prop NODE PROP)`
  - `(a2ui-node-value NODE PROP &optional CONTEXT-PATH SURFACE)`
  - `(a2ui-node-string NODE PROP &optional CONTEXT-PATH SURFACE)`
  - `(a2ui-write-value PATH VALUE &optional SURFACE)` -> non-nil when changed; calls `(funcall a2ui--request-redraw-function SURFACE)`.
  - `(defvar a2ui--request-redraw-function #'ignore)`.

- [ ] **Step 1: Write failing tests**

Add to `test/a2ui-test.el`:

```elisp
(ert-deftest a2ui-surface-revision-tracks-changes ()
  (let* ((conn (a2ui-test--conn))
         (surface (a2ui--surface-ensure conn "s" "v1.0"))
         (start (a2ui--surface-revision surface)))
    (a2ui--surface-touch surface)
    (should (= (a2ui--surface-revision surface) (1+ start)))
    (a2ui--surface-set-components
     surface
     (a2ui-json-parse "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"hi\"}]")
     "v1.0")
    (should (= (a2ui--surface-revision surface) (+ start 2)))
    (a2ui--surface-apply-ops surface (list (list 'set "/x" 1)))
    (should (= (a2ui--surface-revision surface) (+ start 3)))))

(ert-deftest a2ui-node-accessors-resolve-values ()
  (let* ((node (a2ui--normalize-component
                "v1.0"
                (a2ui-json-parse
                 "{\"id\":\"t\",\"component\":\"Text\",\"text\":{\"path\":\"/name\"},\"n\":5}")))
         (surface (a2ui-test--surface (a2ui-json-parse "{\"name\":\"Ada\"}"))))
    (should (equal (a2ui-node-prop node "text") '(:path "/name")))
    (should (equal (a2ui-node-value node "text" nil surface) "Ada"))
    (should (equal (a2ui-node-string node "n" nil surface) "5"))
    (should-not (a2ui-node-string node "missing" nil surface))))

(ert-deftest a2ui-write-value-touches-and-requests-redraw ()
  (let* ((surface (a2ui-test--surface nil))
         (asked nil)
         (a2ui--request-redraw-function (lambda (s) (setq asked s))))
    (should (a2ui-write-value "/name" "Ada" surface))
    (should (eq asked surface))
    (should (= (a2ui--surface-revision surface) 1))
    (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/name") "Ada"))
    (should-not (a2ui-write-value "/name" "Ada" surface))
    (should (= (a2ui--surface-revision surface) 1))))
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `./test/run-tests.sh "a2ui-surface-revision-tracks-changes\\|a2ui-node-accessors-resolve-values\\|a2ui-write-value-touches-and-requests-redraw"`

Expected: FAIL, complaining that `a2ui--surface-revision` or `a2ui-node-prop` is undefined.

- [ ] **Step 3: Add the revision slot and touch function**

In the `a2ui--surface` `cl-defstruct`, add after `(generation 0)`:

```elisp
  (revision 0)
```

Add `a2ui--surface-touch` near `a2ui--surface-ensure`:

```elisp
(defun a2ui--surface-touch (surface)
  "Bump SURFACE revision so its VUI subtree renders again.
Return the new revision."
  (setf (a2ui--surface-revision surface)
        (1+ (or (a2ui--surface-revision surface) 0)))
  (a2ui--surface-revision surface))
```

Update `a2ui--surface-set-components` so it touches only when changed and still returns the changed ids:

```elisp
    (let ((result (nreverse changed)))
      (when result
        (a2ui--surface-touch surface))
      result)))
```

Update `a2ui--surface-apply-ops`:

```elisp
      (setf (a2ui--surface-data surface) new)
      (a2ui--surface-touch surface)
      t)))
```

In `a2ui--handle-create-surface`, before returning `(list :surface surface :redraw id)`, add:

```elisp
        (a2ui--surface-touch surface)
```

- [ ] **Step 4: Add public node helpers and `a2ui-write-value`**

Add after `a2ui-resolve-value` in `a2ui-core.el`:

```elisp
(defun a2ui-node-prop (node prop)
  "Return the normalized property PROP of NODE, or nil."
  (a2ui--node-prop node prop))

(defun a2ui-node-value (node prop &optional context-path surface)
  "Resolve PROP of NODE against CONTEXT-PATH and SURFACE."
  (a2ui-resolve-value (a2ui-node-prop node prop) context-path
                      (or surface a2ui--current-surface)))

(defun a2ui-node-string (node prop &optional context-path surface)
  "Resolve PROP of NODE to a string, or nil when it is absent."
  (let ((value (a2ui-node-value node prop context-path surface)))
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
```

Add next to `a2ui-set-data-value`:

```elisp
(defvar a2ui--request-redraw-function #'ignore
  "Function called with SURFACE after a value write changed the model.")

(defun a2ui-write-value (path value &optional surface)
  "Set VALUE at PATH on SURFACE and request a redraw when it changed.
Return non-nil when the data model changed."
  (let ((surface (or surface (a2ui--surface-current))))
    (when (a2ui-set-data-value path value surface)
      (a2ui--surface-touch surface)
      (funcall a2ui--request-redraw-function surface)
      t)))
```

- [ ] **Step 5: Run targeted tests and commit**

Run: `./test/run-tests.sh "a2ui-surface-revision-tracks-changes\\|a2ui-node-accessors-resolve-values\\|a2ui-write-value-touches-and-requests-redraw"`

Expected: `Ran 3 tests, 3 results, 0 failed`.

```sh
git add a2ui-core.el test/a2ui-test.el
git commit -m "feat(core): add surface revisions and vnode plugin helpers"
```

---

### Task 3: Replace the renderer with a VUI tree and port containers/display components

**Files:**
- Rewrite: `a2ui-render.el` (keep faces and customization group; remove old widget/region machinery)
- Modify: `a2ui-widgets.el` (containers, display, Badge, Progress; leave interactive components for Task 4 and CodeBlock for Task 5)
- Modify: `test/a2ui-test.el` (existing renderer tests and probes to vnode renderers)

**Interfaces:**
- Consumes: `a2ui--surface-revision`, `a2ui--surface-touch`, `a2ui-node-prop/value/string`, `a2ui-write-value` from Task 2; `vui.el` API.
- Produces:
  - `a2ui-mode` derived from `vui-mode`.
  - `a2ui--buffer-create` creates the buffer, `a2ui-mode`, local `a2ui--stream`, and mounts `a2ui-root` with `no-display`.
  - Dynamic vars `a2ui--render-node-key`, `a2ui--render-full-key`, `a2ui--render-context`, `a2ui--render-synchronously`.
  - `a2ui--widget-key`, `a2ui-render-child`, `a2ui-render-children`, `a2ui--request-redraw`, `a2ui--redraw-surface`, `a2ui-render-connection`, `a2ui-refresh`, `a2ui--flush`.
  - VUI components `a2ui-root`, `a2ui-surface`, `a2ui-node`.
  - Catalog registrations for `Column`, `Row`, `Card`, `Divider`, `List`, `Tabs` placeholders are Task 4; display components `Text`, `Icon`, `Image`, `AudioPlayer`, `Video`, `Badge`, `Progress` in this task.

- [ ] **Step 1: Add the new renderer tests before implementation**

Add to `test/a2ui-test.el`:

```elisp
(ert-deftest a2ui-vui-root-and-mode ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"hello\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (derived-mode-p 'vui-mode))
      (should (vui-get-instance buffer))
      (should (string-match-p "hello" (buffer-string))))))

(ert-deftest a2ui-vui-renderer-returns-vnode ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "VnodeProbe" (lambda (_node _context _surface)
                        (vui-text "probe-vnode" :face 'a2ui-body)))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"VnodeProbe\"}]"))
               (buffer (nth 1 result)))
          (with-current-buffer buffer
            (should (string-match-p "probe-vnode" (buffer-string))))))
    (a2ui-unregister-component "VnodeProbe")))

(ert-deftest a2ui-vui-renders-updated-surface-text ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"one\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result))
         (start (a2ui--surface-revision surface)))
    (with-current-buffer buffer
      (should (string-match-p "one" (buffer-string)))
      (a2ui-test--apply
       conn
       "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"two\"}]}}")
      (should (string-match-p "two" (buffer-string)))
      (should (> (a2ui--surface-revision surface) start)))))
```

- [ ] **Step 2: Run them to verify failure**

Run: `./test/run-tests.sh "a2ui-vui-root-and-mode\\|a2ui-vui-renderer-returns-vnode\\|a2ui-vui-renders-updated-surface-text"`

Expected: FAIL because `a2ui-mode` is still derived from `fundamental-mode` and old renderer returns nothing for vnode renderers.

- [ ] **Step 3: Replace `a2ui-render.el` with the VUI renderer**

Keep the faces and `defgroup`/`defcustom` block; replace the rest with:

```elisp
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'vui)
(require 'a2ui-core)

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

(defun a2ui--refresh-or-insert ()
  "Refresh A2UI surfaces, or insert g inside an input field."
  (interactive)
  (if (vui-field-at (point))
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
  (visual-line-mode 1))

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
  :render
  (ignore tick)
  (let ((a2ui--current-connection connection))
    (vui-vstack
     (a2ui--errors-vnode connection)
     (apply #'vui-vstack
            (delq nil
                  (mapcar (lambda (id)
                            (when-let* ((surface (a2ui--surface-get connection id)))
                              (vui-component 'a2ui-surface
                                :key (list 'a2ui-surface id
                                           (a2ui--surface-generation surface))
                                :surface surface
                                :revision (a2ui--surface-revision surface))))
                          (a2ui--connection-surface-order connection))))
     (vui-stream stream))))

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
     (vui-text (format "── [%s] ──" (a2ui--surface-id surface))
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
  (let ((connection a2ui--current-connection))
    (cond
     ((null node)
      (vui-text (format "⟪missing: %s⟫" child-id)
                :help-echo child-id :face 'a2ui-muted))
     ((gethash (a2ui--node-id node)
               (a2ui--surface-validation-errors surface))
      (let ((errors (gethash (a2ui--node-id node)
                             (a2ui--surface-validation-errors surface))))
        (vui-text (format "⟪invalid: %s (%s): %s⟫"
                          (a2ui--node-id node) (a2ui--node-type node)
                          (string-join errors "; "))
                  :help-echo (string-join errors "; ")
                  :face 'a2ui-muted)))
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
              (vui-text (format "⟪unknown: %s (%s)⟫"
                                (a2ui--node-type node) child-id)
                        :help-echo (format "No renderer registered for %s"
                                           (a2ui--node-type node))
                        :face 'a2ui-muted))
          (condition-case err
              (a2ui--normalize-vnode
               (funcall renderer node context-path surface))
            (error
             (a2ui--report-error connection "RENDER_ERROR"
                                 (error-message-string err)
                                 'render)
             (vui-text (format "⟪error: %s⟫" (a2ui--node-type node))
                       :help-echo (error-message-string err)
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

(defun a2ui--request-redraw (&optional _surface)
  "Schedule a VUI render of the current A2UI buffer."
  (when-let* ((instance (vui-get-instance (current-buffer))))
    (vui-set-state :tick #'1+ instance)))

(defun a2ui--redraw-surface (surface)
  "Mark SURFACE for redraw."
  (when (a2ui--surface-p surface)
    (a2ui--surface-touch surface)
    (a2ui--request-redraw surface)
    (when (and a2ui--render-synchronously (fboundp 'vui-flush-sync))
      (vui-flush-sync))))

(defun a2ui-render-connection (connection)
  "Redraw every surface of CONNECTION."
  (let ((buffer (a2ui--connection-buffer connection)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (dolist (id (a2ui--connection-surface-order connection))
          (when-let* ((surface (a2ui--surface-get connection id)))
            (a2ui--surface-touch surface)))
        (a2ui--request-redraw)
        (when a2ui--render-synchronously
          (vui-flush-sync))))))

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
      (vui-mount (vui-component 'a2ui-root
                                :connection connection
                                :stream a2ui--stream)
                 buffer t))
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
            (a2ui--request-redraw)
            (when a2ui--render-synchronously
              (vui-flush-sync))))))
    results))

(defun a2ui--apply-result-now (_result)
  "Apply RESULT to core state.
Rendering is driven by surface revisions, so there is no buffer patch."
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
            (vui-flush-sync)))))))
```

Set the redraw hook after defining `a2ui--request-redraw`:

```elisp
(setq a2ui--request-redraw-function #'a2ui--request-redraw)
```

- [ ] **Step 4: Port containers and display components in `a2ui-widgets.el`**

Delete the old `a2ui--widget-state*`, `a2ui--state*`, `a2ui--insert-chrome`, `a2ui--newline-indent`, `a2ui--render-inline-children`, `a2ui--write-path`, `a2ui--node-containing-point` helpers and replace the container/display registrations with:

```elisp
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'vui)
(require 'a2ui-core)
(require 'a2ui-render)

(defun a2ui--text-vnode (text face)
  "Return a vnode for TEXT with FACE, honoring a Markdown heading."
  (if (and (stringp text)
           (string-match "\\`\\(#\\{1,6\\}\\)[ \t]+\\(.+\\)\\'" text))
      (let* ((level (min 5 (length (match-string 1 text))))
             (body (match-string 2 text)))
        (vui-text body :face (cdr (assoc level a2ui--heading-faces))))
    (vui-text (or text "") :face face)))

(a2ui-register-component
 "Column"
 (lambda (node context surface)
   (apply #'vui-vstack :indent a2ui-indent-step
          (a2ui-render-children node "children" context))))

(a2ui-register-component
 "Row"
 (lambda (node context surface)
   (apply #'vui-hstack :spacing 2
          (a2ui-render-children node "children" context))))

(a2ui-register-component
 "Card"
 (lambda (node context surface)
   (let* ((width (max 20 (- (window-body-width) 4)))
          (child (a2ui-node-string node "child" context surface))
          (inner (if child (a2ui-render-child child context) nil)))
     (vui-vstack
      (vui-text (concat "╭" (make-string width ?─) "╮")
                :face 'a2ui-card-border)
      (vui-vstack :indent a2ui-indent-step inner)
      (vui-text (concat "╰" (make-string width ?─) "╯")
                :face 'a2ui-card-border)))))

(a2ui-register-component
 "Divider"
 (lambda (_node _context _surface)
   (vui-text (make-string (max 10 (window-body-width)) ?─)
             :face 'a2ui-muted)))

(a2ui-register-component
 "List"
 (lambda (node context surface)
   (let ((direction (or (a2ui-node-string node "direction" context surface)
                        "vertical")))
     (if (equal direction "horizontal")
         (apply #'vui-hstack :spacing 2
                (a2ui-render-children node "children" context))
       (apply #'vui-vstack :indent a2ui-indent-step
              (a2ui-render-children node "children" context))))))

(a2ui-register-component
 "Text"
 (lambda (node context surface)
   (let* ((text (a2ui-node-string node "text" context surface))
          (hint (let ((variant (a2ui-node-string node "variant" context surface)))
                  (if (and variant (not (string-empty-p variant)))
                      variant
                    (a2ui-node-string node "usageHint" context surface))))
          (face (or (cdr (assoc hint a2ui--variant-faces)) 'a2ui-body)))
     (a2ui--text-vnode text face))))

(a2ui-register-component
 "Icon"
 (lambda (node context surface)
   (vui-text (format "icon: %s"
                     (or (a2ui-node-string node "name" context surface) "?"))
             :face 'a2ui-muted)))

(a2ui-register-component
 "Image"
 (lambda (node context surface)
   (let ((url (a2ui-node-string node "url" context surface)))
     (vui-text (format "image: %s"
                       (or (and (a2ui-node-string node "description" context surface)
                                (not (string-empty-p
                                      (a2ui-node-string node "description" context surface)))
                                (a2ui-node-string node "description" context surface))
                           (and (a2ui-node-string node "alt" context surface)
                                (not (string-empty-p
                                      (a2ui-node-string node "alt" context surface)))
                                (a2ui-node-string node "alt" context surface))
                           (and url (not (string-empty-p url)) url)
                           "?"))
               :face 'a2ui-muted
               :help-echo url))))

(a2ui-register-component
 "AudioPlayer"
 (lambda (node context surface)
   (vui-text (format "audio: %s"
                     (or (a2ui-node-string node "url" context surface) "?"))
             :face 'a2ui-muted)))

(a2ui-register-component
 "Video"
 (lambda (node context surface)
   (vui-text (format "video: %s"
                     (or (a2ui-node-string node "url" context surface) "?"))
             :face 'a2ui-muted)))

(a2ui-register-component
 "Badge"
 (lambda (node context surface)
   (vui-text (format " «%s» "
                     (or (a2ui-node-string node "text" context surface) "?"))
             :face 'a2ui-badge))
 :catalog a2ui-catalog-extensions)

(defconst a2ui--progress-width 20
  "Number of cells in a rendered progress bar.")

(defun a2ui--progress-state (value max)
  "Return (FILLED . PERCENT) for VALUE out of MAX."
  (let* ((value (if (numberp value) value 0))
         (ratio (if (and (numberp max) (> max 0)) (/ (float value) max) 0))
         (clamped (max 0 (min 1 ratio))))
    (cons (round (* a2ui--progress-width clamped))
          (round (* 100 clamped)))))

(a2ui-register-component
 "Progress"
 (lambda (node context surface)
   (let* ((state (a2ui--progress-state
                  (a2ui-node-value node "value" context surface)
                  (let ((max (a2ui-node-value node "maxValue" context surface)))
                    (if (numberp max) max 100))))
          (filled (car state))
          (percent (cdr state)))
     (vui-hstack :spacing 0
      (vui-text "[" :face 'a2ui-muted)
      (vui-text (make-string filled ?█) :face 'a2ui-progress-filled)
      (vui-text (make-string (- a2ui--progress-width filled) ?░)
                :face 'a2ui-progress-empty)
      (vui-text "]" :face 'a2ui-muted)
      (vui-text (format " %d%%" percent) :face 'a2ui-muted))))
 :catalog a2ui-catalog-extensions)
```

Keep `a2ui--heading-faces`, `a2ui--variant-faces`, `a2ui--guess-mode`, `a2ui--activate-mode`, `a2ui--highlight-code`, `a2ui--options`, `a2ui--option-label`, `a2ui--action-of`, `a2ui--node-label`, `a2ui--number-prop`, `a2ui--bound-path`, `a2ui--unwrap-raw` (or use `a2ui-node-*` where appropriate). Keep `a2ui--child-ids`/`a2ui--child-template` in core.

- [ ] **Step 5: Update test helpers and probes to return vnodes**

In `test/a2ui-test.el`, replace `TestText` and `a2ui-test--register-probes` registrations with vnode renderers:

```elisp
(a2ui-register-component
 "TestText"
 (lambda (node context surface)
   (vui-text (or (a2ui-node-string node "text" context surface) ""))))

(defun a2ui-test--register-probes ()
  "Register leaf and container probes returning vnodes."
  (a2ui-register-component
   "Probe" (lambda (node _context _surface)
             (vui-text (format "probe:%s"
                               (a2ui-node-string node "label" _context _surface)))))
  (a2ui-register-component
   "TestColumn" (lambda (node _context _surface)
                  (apply #'vui-vstack
                         (a2ui-render-children node "children" _context)))))
```

Update `a2ui-test--render-surface` so it sets `a2ui--render-synchronously` before rendering (it already does), and update custom renderer lambdas in tests that used `insert`/`a2ui--insert-chrome` to return `vui-text` vnodes (for example the `ProseProbe` test in Task 6, the `Field` test in `a2ui-render-partial-redraw-keeps-field-live`, and the `Custom` validation test can return `(vui-text "ok")`). Remove tests that only assert old region internals in Task 7; keep their behavioral replacements.

- [ ] **Step 6: Run targeted tests and commit**

Run: `./test/run-tests.sh "a2ui-vui-root-and-mode\\|a2ui-vui-renderer-returns-vnode\\|a2ui-vui-renders-updated-surface-text\\|a2ui-widget-column-and-row\\|a2ui-widget-card-and-divider\\|a2ui-widget-list-template\\|a2ui-widget-text-"`

Expected: all selected tests pass. (Task 4-6 port remaining components; the full suite is restored in Task 7.)

```sh
git add a2ui-render.el a2ui-widgets.el test/a2ui-test.el
git commit -m "refactor(render): switch A2UI rendering to VUI tree and display components"
```

---

### Task 4: Port interactive components to VUI

**Files:**
- Modify: `a2ui-widgets.el` (Button, TextField, CheckBox, ChoicePicker, MultipleChoice, Slider, DateTimeInput, Tabs, Modal)
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: `a2ui--widget-key`, `a2ui-render-child`, `a2ui-write-value`, `vui-field`, `vui-button`, `vui-checkbox`, `vui-select`, `vui-defined` component support.
- Produces: VUI components `a2ui-datetime-field`, `a2ui-tabs`, `a2ui-modal`; interactive catalog registrations.

- [ ] **Step 1: Write failing interactive tests**

Add/rewrite tests in `test/a2ui-test.el`:

```elisp
(ert-deftest a2ui-vui-button-dispatches-action ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Button\",\"child\":\"label\",\"action\":{\"event\":{\"name\":\"sign_in\",\"context\":{\"email\":\"a@b\"}}}},{\"id\":\"label\",\"component\":\"Text\",\"text\":\"Sign In\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (sent nil))
    (with-current-buffer buffer
      (setf (a2ui--connection-send conn)
            (lambda (envelope &optional _meta) (push envelope sent)))
      (goto-char (point-min))
      (should (search-forward "Sign In" nil t))
      (goto-char (match-beginning 0))
      (should (vui-activate (point)))
      (should sent)
      (should (equal (a2ui--jget (a2ui--jget (car sent) "action") "name")
                     "sign_in")))))

(ert-deftest a2ui-vui-text-field-writes-on-change ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"TextField\",\"label\":\"Email\",\"value\":{\"path\":\"/email\"}}]"
                  "{\"email\":\"\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Email: " nil t))
      (let ((field (vui-field-at (point))))
        (should field)
        (goto-char (car (vui-element-bounds field)))
        (insert "hi")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/email")
                       "hi"))))))

(ert-deftest a2ui-vui-checkbox-writes-data ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CheckBox\",\"label\":\"Agree\",\"value\":{\"path\":\"/agree\"}}]"
                  "{\"agree\":false}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "[ ]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (eq (a2ui--ptr-get (a2ui--surface-data surface) "/agree") t)))))
```

Add corresponding tests for `ChoicePicker` (single: stub `completing-read` to return `"Large"` and `vui-activate` on `"Small"`; multiple: activate the second `"[ ]"`), `Slider` (activate `"[+]"` and assert `/volume` increments and clamps), `DateTimeInput` (invalid draft does not write; valid date writes), `Tabs` (activate `[Two]`, `vui-flush-sync`, assert `tab two body` visible and `tab one body` absent), `Modal` (activate `Open`, `vui-flush-sync`, assert modal body visible), and `TextField` with a password hint (`"obscured"` or `"password"`): render it, find the `vui-field-at` element, assert `(widget-get field :secret)` is non-nil (or that the field text is masked) and that typing writes to the bound path.

- [ ] **Step 2: Run tests to verify they fail**

Run: `./test/run-tests.sh "a2ui-vui-button-dispatches-action\\|a2ui-vui-text-field-writes-on-change\\|a2ui-vui-checkbox-writes-data"`

Expected: FAIL because the old widget catalog still calls `widget-create`/`a2ui--insert-chrome`.

- [ ] **Step 3: Implement the interactive VUI widgets in `a2ui-widgets.el`**

Add the components and registrations:

```elisp
(vui-defcomponent a2ui-datetime-field (path pattern hint value surface)
  "DateTimeInput with a draft that keeps invalid text across renders."
  :state ((draft value) (written value))
  :on-update
  (unless (equal value written)
    (vui-set-state :draft value)
    (vui-set-state :written value))
  :render
  (vui-field
   :key 'field
   :value draft
   :size 20
   :placeholder hint
   :on-change
   (lambda (text)
     (vui-set-state :draft text)
     (when (and path (string-match-p pattern text))
       (vui-set-state :written text)
       (a2ui-write-value path text surface)))))

(vui-defcomponent a2ui-tabs (items render-child)
  "Tabs with local active-tab state."
  :state ((active 0))
  :render
  (let* ((count (length items))
         (index (if (and (integerp active) (>= active 0) (< active count))
                    active
                  0))
         (active-item (nth index items)))
    (vui-vstack
     (vui-hstack :spacing 1
      (cl-loop
       for item in items
       for i from 0
       collect
       (vui-button (if (= i index) (format "• %s" (car item)) (car item))
                   :key (list 'tab i)
                   :on-click (lambda () (vui-set-state :active i)))))
     (when active-item
       (funcall render-child active-item)))))

(vui-defcomponent a2ui-modal (trigger content render-child)
  "Modal with local open/closed state."
  :state ((open nil))
  :render
  (vui-vstack
   (vui-button (if open "▾ Close" "▸ Open")
               :key 'toggle
               :on-click (lambda () (vui-set-state :open (not open))))
   (when open
     (let ((trigger-vnode (when trigger (funcall render-child trigger)))
           (content-vnode (when content (funcall render-child content))))
       (vui-vstack trigger-vnode content-vnode)))))
```

Note: the `surface` prop is part of the component arglist so the `:on-change` lambda can call `a2ui-write-value` with it. Pass `:surface surface` from the `DateTimeInput` renderer as shown below.

Add the catalog registrations:

```elisp
(a2ui-register-component
 "Button"
 (lambda (node context surface)
   (let* ((label (a2ui--node-label node context surface))
          (action (a2ui--action-of node))
          (target-id (a2ui--node-id node)))
     (vui-button label
                 :key (a2ui--widget-key 'button)
                 :help-echo (or (car action) label)
                 :on-click
                 (lambda ()
                   (let ((a2ui--current-surface surface)
                         (a2ui--current-connection a2ui--current-connection))
                     (a2ui-dispatch-action target-id
                                           (or (car action) "click")
                                           (cdr action))))))))

(a2ui-register-component
 "TextField"
 (lambda (node context surface)
   (let* ((path (a2ui--bound-path node "value" context))
          (hint (or (a2ui-node-string node "variant" context surface)
                    (a2ui-node-string node "textFieldType" context surface)
                    ""))
          (initial (or (a2ui-node-string node "value" context surface) ""))
          (obscured (string-match-p "obscur\\|password" hint))
          (label (a2ui-node-string node "label" context surface))
          (placeholder (or (a2ui-node-string node "placeholder" context surface)
                           (a2ui-node-string node "label" context surface)
                           hint)))
     (vui-hstack :spacing 0
      (when (and label (not (string-empty-p label)))
        (vui-text (concat label ": ")))
      (vui-field
       :key (a2ui--widget-key 'value)
       :value initial
       :size (max 20 (1+ (length initial)))
       :placeholder placeholder
       :secret obscured
       :on-change (lambda (text)
                    (when path (a2ui-write-value path text surface))))))))

(a2ui-register-component
 "CheckBox"
 (lambda (node context surface)
   (let* ((path (a2ui--bound-path node "value" context))
          (value (a2ui-resolve-value (a2ui--node-prop node "value")
                                     context surface))
          (label (or (a2ui-node-string node "label" context surface) "")))
     (vui-checkbox
      :key (a2ui--widget-key 'value)
      :checked (eq value t)
      :label label
      :on-change (lambda (next)
                   (when path
                     (a2ui-write-value path (if next t a2ui--false)
                                       surface)))))))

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
         (let ((current (if (vectorp selected) (append selected nil) nil)))
           (vui-vstack
            (mapcar
             (lambda (option)
               (vui-checkbox
                :key (a2ui--widget-key (list 'option (cdr option)))
                :checked (and (member (cdr option) current) t)
                :label (car option)
                :on-change
                (lambda (next)
                  (let* ((live (a2ui-resolve-value
                                (a2ui--node-prop node "selections")
                                context surface))
                         (live (if (vectorp live) (append live nil) nil))
                         (value (cdr option))
                         (next-list (if next
                                        (append live (list value))
                                      (seq-remove
                                       (lambda (each) (equal each value))
                                       live))))
                    (when (and path
                               (or (not next) (<= (length next-list) maximum)))
                      (a2ui-write-value path (vconcat next-list) surface))))))
             options)))
       (let* ((label (a2ui-node-string node "label" context surface))
              (resolved (a2ui-resolve-value (a2ui--node-prop node "value")
                                            context surface))
              (current (if (seq-find (lambda (option)
                                       (equal (cdr option) resolved))
                                     options)
                           resolved
                         (cdr (car options)))))
         (vui-hstack :spacing 0
          (when label (vui-text (concat label ": ")))
          (vui-select
           :key (a2ui--widget-key 'value)
           :value current
           :options (mapcar (lambda (option)
                              (cons (cdr option) (car option)))
                            options)
           :prompt (or label "Select: ")
           :on-change (lambda (value)
                        (when path (a2ui-write-value path value surface))))))))))

(a2ui-register-component
 "MultipleChoice"
 (lambda (node context surface)
   (let ((renderer (a2ui--component-renderer
                    "ChoicePicker" (list a2ui-catalog-standard))))
     (funcall renderer node context surface))))

(a2ui-register-component
 "Slider"
 (lambda (node context surface)
   (let* ((path (a2ui--bound-path node "value" context))
          (step (a2ui--number-prop node "step" context surface 1))
          (minimum (a2ui--number-prop node "minValue" context surface 0))
          (maximum (a2ui--number-prop node "maxValue" context surface 100))
          (label (a2ui-node-string node "label" context surface))
          (live (lambda ()
                  (let ((value (a2ui-resolve-value
                                (a2ui--node-prop node "value")
                                context surface)))
                    (if (numberp value) value 0))))
          (clamp (lambda (candidate)
                   (max (min minimum maximum)
                        (min (max minimum maximum) candidate))))
          (update (lambda (delta)
                    (when path
                      (a2ui-write-value path
                                        (funcall clamp
                                                 (+ (funcall live) delta))
                                        surface))))
          (current (funcall clamp (funcall live)))
          (range-max (max minimum maximum)))
     (vui-hstack :spacing 1
      (when (and label (not (string-empty-p label)))
        (vui-text (concat label ": ")))
      (vui-button "−" :key (a2ui--widget-key 'decrease)
                  :help-echo "Decrease"
                  :on-click (lambda () (funcall update (- step))))
      (vui-text (format "%s/%s" current range-max) :face 'a2ui-muted)
      (vui-button "+" :key (a2ui--widget-key 'increase)
                  :help-echo "Increase"
                  :on-click (lambda () (funcall update step)))))))

(a2ui-register-component
 "DateTimeInput"
 (lambda (node context surface)
   (let* ((path (a2ui--bound-path node "value" context))
          (value (a2ui-resolve-value (a2ui--node-prop node "value")
                                     context surface))
          (date (not (eq (a2ui-resolve-value
                          (a2ui--node-prop node "enableDate")
                          context surface)
                         a2ui--false)))
          (time (eq (a2ui-resolve-value
                     (a2ui--node-prop node "enableTime")
                     context surface)
                    t))
          (date-regexp "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'")
          (time-regexp "\\`[0-9]\\{2\\}:[0-9]\\{2\\}\\'")
          (pattern
           (cond ((and date time)
                  "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\([ T][0-9]\\{2\\}:[0-9]\\{2\\}\\)?\\'")
                 (time time-regexp)
                 (date date-regexp)
                 (t "\\`\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\([ T][0-9]\\{2\\}:[0-9]\\{2\\}\\)?\\)\\|\\([0-9]\\{2\\}:[0-9]\\{2\\}\\)\\'")))
          (hint (cond ((and date time) "YYYY-MM-DD or YYYY-MM-DD HH:MM")
                      (time "HH:MM")
                      (date "YYYY-MM-DD")
                      (t "YYYY-MM-DD or HH:MM")))
          (label (a2ui-node-string node "label" context surface))
          (initial (if (stringp value) value "")))
     (vui-hstack :spacing 0
      (when label (vui-text (concat label ": ")))
      (vui-component 'a2ui-datetime-field
        :key (a2ui--widget-key 'value)
        :path path
        :pattern pattern
        :hint hint
        :value initial
        :surface surface)))))

(a2ui-register-component
 "Tabs"
 (lambda (node context surface)
   (let* ((raw (a2ui--unwrap-raw (a2ui--node-prop node "tabs")))
          (items
           (when (vectorp raw)
             (mapcar (lambda (item)
                       (let ((title (or (a2ui--jget item "title")
                                        (format "Tab"))))
                         (let ((child (a2ui--jget item "child")))
                           (when (not (stringp child))
                             (setq child nil))
                           (cons title child))))
                     (append raw nil))))
          (parent a2ui--render-node-key)
          (render-child
           (lambda (item)
             (let ((a2ui--current-surface surface)
                   (a2ui--render-node-key parent)
                   (a2ui--render-context context))
               (when (cdr item)
                 (a2ui-render-child (cdr item) context))))))
     (vui-component 'a2ui-tabs
       :key (a2ui--widget-key 'tabs)
       :items items
       :render-child render-child))))

(a2ui-register-component
 "Modal"
 (lambda (node context surface)
   (let* ((trigger (or (a2ui-node-string node "trigger" context surface)
                       (a2ui-node-string node "entryPointChild" context surface)))
          (content (or (a2ui-node-string node "content" context surface)
                       (a2ui-node-string node "contentChild" context surface)))
          (parent a2ui--render-node-key)
          (render-child
           (lambda (child)
             (let ((a2ui--current-surface surface)
                   (a2ui--render-node-key parent)
                   (a2ui--render-context context))
               (when (stringp child)
                 (a2ui-render-child child context))))))
     (vui-component 'a2ui-modal
       :key (a2ui--widget-key 'modal)
       :trigger trigger
       :content content
       :render-child render-child))))
```

Fix `a2ui-datetime-field` signature to include `surface` as a prop, as noted above.

- [ ] **Step 4: Run interactive tests and commit**

Run: `./test/run-tests.sh "a2ui-vui-button-dispatches-action\\|a2ui-vui-text-field-writes-on-change\\|a2ui-vui-checkbox-writes-data\\|a2ui-widget-slider\\|a2ui-widget-choice-picker\\|a2ui-widget-datetime-input\\|a2ui-widget-tabs\\|a2ui-widget-modal"`

Expected: selected tests pass (with `vui-flush-sync` called in stateful tab/modal tests).

```sh
git add a2ui-widgets.el test/a2ui-test.el
git commit -m "feat(widgets): port interactive A2UI components to VUI primitives"
```

---

### Task 5: Port CodeBlock syntax-highlighted component

**Files:**
- Modify: `a2ui-widgets.el` (CodeBlock registration)
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: existing `a2ui--highlight-code`, `a2ui--guess-mode`, `a2ui--activate-mode`, `a2ui-node-string`.
- Produces: `CodeBlock` registered in `a2ui-catalog-extensions` returning a `vui-vstack` of propertized text lines.

- [ ] **Step 1: Add a failing CodeBlock test**

Add to `test/a2ui-test.el`:

```elisp
(ert-deftest a2ui-vui-codeblock-keeps-token-faces ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CodeBlock\",\"code\":\"(defun f () 1)\",\"language\":\"emacs-lisp\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "(defun f () 1)" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "defun" nil t))
      (should (facep (get-text-property (match-beginning 0) 'face))))))
```

- [ ] **Step 2: Run it to verify failure**

Run: `./test/run-tests.sh "a2ui-vui-codeblock-keeps-token-faces"`

Expected: FAIL because the old CodeBlock still inserts text imperatively.

- [ ] **Step 3: Replace the CodeBlock registration**

Replace the old `CodeBlock` registration with:

```elisp
(a2ui-register-component
 "CodeBlock"
 (lambda (node context surface)
   (let* ((code (or (a2ui-node-string node "code" context surface)
                    (a2ui-node-string node "text" context surface)
                    ""))
          (code (replace-regexp-in-string "\n+\\'" "" code))
          (language (a2ui-node-string node "language" context surface))
          (lines (split-string (a2ui--highlight-code code language) "\n"))
          (pad (make-string a2ui-indent-step ?\s)))
     (when (not (string-empty-p code))
       (vui-vstack
        (mapcar (lambda (line)
                  (if (string-empty-p line)
                      (vui-text pad)
                    (vui-text (concat pad line))))
                lines))))))
 :catalog a2ui-catalog-extensions)
```

Do not pass `:face` to `vui-text` here: the string is already propertized by font-lock (or `a2ui-code` fallback in `a2ui--insert-code-line`).

- [ ] **Step 4: Run CodeBlock tests and commit**

Run: `./test/run-tests.sh "a2ui-widget-codeblock\\|a2ui-vui-codeblock-keeps-token-faces\\|a2ui-widget-guess-mode\\|a2ui-widget-activate-mode"`

Expected: all selected tests pass.

```sh
git add a2ui-widgets.el test/a2ui-test.el
git commit -m "feat(widgets): render CodeBlock through VUI text nodes"
```

---

### Task 6: Move the agent transcript to `vui-stream` and update AG-UI chunk growth

**Files:**
- Modify: `a2ui-render.el` (`a2ui--insert-agent-text` already uses stream; verify/add buffer-local stream handling)
- Modify: `a2ui-transport-a2a.el:408-450` (`a2ui--a2a-chunk-grow`, `a2ui--a2a-text-event`)
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: `a2ui--stream`, `vui-stream-append`, `vui-stream-update-last`, `a2ui--insert-agent-text`.
- Produces:
  - `a2ui--insert-agent-text` appends a `vui-text` vnode to `a2ui--stream`; no `a2ui--agent-texts`, no markers.
  - `a2ui--a2a-chunk-grow` continuation rewrites the last stream item with the full accumulated text; connection options use `:chunk-visible` instead of `:chunk-marker`.

- [ ] **Step 1: Update/add prose tests**

Keep and adapt `a2ui-render-agent-text-appended`, `a2ui-agui-text-message-accumulates`, and `a2ui-render-agent-text-ignores-blank`. Ensure each test calls `(vui-flush-sync)` after the prose append where it checks `(buffer-string)` immediately. Add:

```elisp
(ert-deftest a2ui-vui-agent-text-uses-stream ()
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair)))
    (unwind-protect
        (with-current-buffer buffer
          (a2ui--insert-agent-text conn "First paragraph.")
          (vui-flush-sync)
          (should (string-match-p "First paragraph\\." (buffer-string)))
          (a2ui--insert-agent-text conn "Second paragraph.")
          (vui-flush-sync)
          (should (string-match-p
                   "First paragraph\\.\n+Second paragraph\\."
                   (buffer-string))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-vui-stream-chunk-replaces-last-item ()
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair)))
    (unwind-protect
        (with-current-buffer buffer
          (a2ui--a2a-chunk-grow conn "m1" "Hel" "Hello" nil)
          (vui-flush-sync)
          (should (string-match-p "Hello" (buffer-string)))
          (a2ui--a2a-chunk-grow conn "m1" "lo" "Hello" t)
          (vui-flush-sync)
          (should (string-match-p "Hello" (buffer-string)))
          (should (= (a2ui-test--occurrences "Hello" (buffer-string)) 1)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))
```

- [ ] **Step 2: Run them to verify current failures**

Run: `./test/run-tests.sh "a2ui-vui-agent-text-uses-stream\\|a2ui-vui-stream-chunk-replaces-last-item\\|a2ui-render-agent-text-appended\\|a2ui-agui-text-message-accumulates"`

Expected: FAIL in chunk-growth due to `a2ui--insert-chrome`/marker code and stream expectations.

- [ ] **Step 3: Replace `a2ui--a2a-chunk-grow` and update `:chunk-marker` usage**

In `a2ui-transport-a2a.el`, replace `a2ui--a2a-chunk-grow` with:

```elisp
(defun a2ui--a2a-chunk-grow (connection id _delta text extend)
  "Show DELTA of chunk message ID on CONNECTION as the built-up TEXT.
A chunk run has no END to wait for, so every delta reaches the buffer
at once; the run is one paragraph, so when EXTEND says this chunk
continues the message the previous one opened, the delta extends that
paragraph instead of starting a paragraph per chunk."
  (let* ((options (a2ui--connection-options connection))
         (live (and extend
                    (plist-get options :chunk-visible)
                    (equal (plist-get options :chunk-message) id)))
         (buffer (a2ui--connection-buffer connection)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (if live
            (vui-stream-update-last
             a2ui--stream
             (vui-text (string-trim text) :face 'a2ui-body))
          (a2ui--insert-agent-text connection text))))
    (setf (a2ui--connection-options connection)
          (plist-put (plist-put (a2ui--connection-options connection)
                                :chunk-message id)
                     :chunk-visible (and (not (string-blank-p text)) t)))))
```

In `a2ui--a2a-text-event`, replace the TEXT_MESSAGE_START branch assignment:

```elisp
      (setf (a2ui--connection-options connection)
            (plist-put (a2ui--connection-options connection)
                       :chunk-marker nil)))
```

with:

```elisp
      (setf (a2ui--connection-options connection)
            (plist-put (a2ui--connection-options connection)
                       :chunk-visible nil)))
```

Ensure `a2ui-transport-a2a.el` has `(require 'vui)` or that `vui-stream-update-last` is declared via `(declare-function vui-stream-update-last "vui" (handle vnode))`; add the `declare-function` near the top to keep byte compilation clean.

- [ ] **Step 4: Ensure `a2ui--insert-agent-text` flushes in synchronous tests**

In `a2ui-render.el`, keep the `a2ui--insert-agent-text` implementation from Task 3 and verify it binds `a2ui--stream` from the connection buffer. If `a2ui--stream` is nil (connection buffer created before this code), create it in `a2ui--buffer-create` (Task 3 already does). Run the prose tests:

Run: `./test/run-tests.sh "a2ui-vui-agent-text-uses-stream\\|a2ui-vui-stream-chunk-replaces-last-item\\|a2ui-render-agent-text\\|a2ui-agui-text-message"`

Expected: all selected tests pass.

- [ ] **Step 5: Commit**

```sh
git add a2ui-render.el a2ui-transport-a2a.el test/a2ui-test.el
git commit -m "feat(render): stream agent transcript through vui-stream"
```

---

### Task 7: Remove obsolete renderer machinery, migrate tests, and add plugin contract tests

**Files:**
- Modify: `a2ui-core.el` (surface struct slots, `a2ui--referencing-instances`, delete-surface widget-state hook)
- Modify: `a2ui-render.el` (remove obsolete region/focus/patch helpers)
- Modify: `a2ui-widgets.el` (remove obsolete widget-state/write helpers)
- Modify: `test/a2ui-test.el` (replace/rewrite tests tied to internals)
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: all public helpers from Tasks 2-6.
- Produces: final surface struct slots `rendered` and `templates`; `a2ui--referencing-instances` reading `rendered`; no `regions`, `instance-parents`, `section` slots; no widget-state table; full ERT suite green; plugin contract tests.

- [ ] **Step 1: Add plugin contract tests**

Add to `test/a2ui-test.el`:

```elisp
(ert-deftest a2ui-plugin-vnode-component-with-state ()
  (unwind-protect
      (progn
        (vui-defcomponent a2ui-test-counter ()
          :state ((count 0))
          :render
          (vui-button (format "count:%d" count)
                      :key 'inc
                      :on-click (lambda () (vui-set-state :count #'1+))))
        (a2ui-register-component
         "Counter" (lambda (_node _context _surface)
                     (vui-component 'a2ui-test-counter :key 'counter)))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"Counter\"}]"))
               (buffer (nth 1 result)))
          (with-current-buffer buffer
            (goto-char (point-min))
            (should (search-forward "count:0" nil t))
            (goto-char (match-beginning 0))
            (should (vui-activate (point)))
            (vui-flush-sync)
            (goto-char (point-min))
            (should (search-forward "count:1" nil t)))))
    (a2ui-unregister-component "Counter")))

(ert-deftest a2ui-plugin-children-helper-returns-vnodes ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "VnodeBox" (lambda (node context _surface)
                      (apply #'vui-vstack
                             (a2ui-render-children node "children" context))))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"VnodeBox\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"Text\",\"text\":\"A\"},{\"id\":\"b\",\"component\":\"Text\",\"text\":\"B\"}]"))
               (buffer (nth 1 result)))
          (with-current-buffer buffer
            (should (string-match-p "A" (buffer-string)))
            (should (string-match-p "B" (buffer-string))))))
    (a2ui-unregister-component "VnodeBox")))
```

- [ ] **Step 2: Remove obsolete surface slots and widget state**

In `a2ui-core.el` `a2ui--surface` struct remove slots:

```elisp
  (regions (make-hash-table :test #'equal))
  (instance-parents (make-hash-table :test #'equal))
  (section nil)
```

Keep `rendered` and `templates`. Update `a2ui--referencing-instances` to iterate `(a2ui--surface-rendered surface)` instead of `(a2ui--surface-regions surface)`. It currently iterates region keys to learn rendered instances and sort by marker start; use the rendered hash:

```elisp
(defun a2ui--referencing-instances (surface pointer)
  "Return the instance keys of SURFACE whose bindings answer POINTER."
  (let ((components (a2ui--surface-components surface))
        (rendered (a2ui--surface-rendered surface))
        (rendered-ids (make-hash-table :test #'equal))
        (matched nil))
    (maphash
     (lambda (key _value)
       (puthash (car key) t rendered-ids)
       (let ((bindings
              (a2ui--collect-bindings
               (a2ui--node-props (gethash (car key) components))
               (a2ui--instance-context key) nil)))
         (when (seq-some (lambda (binding)
                           (a2ui--binding-matches-p pointer (car binding)))
                         bindings)
           (push key matched))))
     rendered)
    (maphash
     (lambda (id node)
       (unless (gethash id rendered-ids)
         (let ((bindings (a2ui--collect-bindings (a2ui--node-props node) nil nil)))
           (when (seq-some (lambda (binding)
                             (a2ui--binding-matches-p pointer (car binding)))
                           bindings)
             (push (a2ui--instance-key id) matched)))))
     components)
    (sort (seq-uniq matched)
          (lambda (a b)
            (string< (format "%S" a) (format "%S" b))))))
```

In `a2ui--handle-delete-surface`, remove the `a2ui--widget-state-forget` declare-function/fboundp block and the call; deleting the surface removes it from `a2ui--connection-surfaces` and `surface-order`, and the generation bump prevents state reuse.

- [ ] **Step 3: Delete obsolete renderer functions and tests tied to regions/patches**

Remove from `a2ui-render.el`: `a2ui--tag-node`, `a2ui--render-node`, `a2ui--render-children` (old), `a2ui--insert-chrome`, `a2ui--insert-value`, `a2ui--newline-indent`, `a2ui--inside-field-p`, `a2ui--no-edit`, `a2ui--activate`, `a2ui--widget-reset`, `a2ui--save-focus`, `a2ui--restore-focus`, `a2ui--patch-node`, `a2ui--resolve-instance`, `a2ui--node-region`, `a2ui--instance-keys`, `a2ui--dirty-instance-keys`, `a2ui--instance-ancestor-p`, `a2ui--instance-roots`, `a2ui--instance-keys-by-region`, `a2ui--template-containers`, `a2ui--purge-descendant-instances`, `a2ui--instance-ancestors`, `a2ui--repair-region-ends`, `a2ui--parent-props`, `a2ui--child-refs`, `a2ui--surface-parents`, `a2ui--has-dirty-ancestor`, `a2ui--dirty-roots`, old `a2ui--render-errors`, `a2ui--redraw-surface` old body (replace with Task 3 body), `a2ui--insert-agent-paragraph`, `a2ui--agent-texts`.

Remove from `a2ui-widgets.el`: `a2ui--widget-state`, `a2ui--state-key`, `a2ui--widget-state-forget`, `a2ui--widget-state-prune`, `a2ui--state`, `a2ui--set-state`, `a2ui--value`/`a2ui--string` if replaced by `a2ui-node-*`, `a2ui--text` if replaced, `a2ui--insert-code-line` (old insertion helper), `a2ui--insert-label`.

Rewrite/retire tests that coupled to those internals, replacing them with behavioral assertions:
- `a2ui-render-partial-redraw-keeps-field-live` → keep a vnode `Field` renderer test asserting two fields exist and typing in the second edits it (use `vui-field-at`/`vui-field-value`).
- `a2ui-patch-only-dirty-region`, `a2ui-dirty-roots-collapse-to-ancestor`, `a2ui-patch-restores-focus`, `a2ui-data-update-patches-bound-nodes` → assert updated text/fields and preserved point after `updateComponents`/`updateDataModel`, using `vui-flush-sync`.
- `a2ui-patch-keeps-ancestor-regions-intact`, `a2ui-parents-understand-explicit-child-lists`, `a2ui-repair-region-ends-grows-detached-markers`, `a2ui-save-focus-ignores-dead-marker-region` → remove old region-marker assertions and replace with a single test that shrinking a container removes the removed child's text and updating a data path changes only the bound text.
- `a2ui-widget-parent-edges-single-id-and-tabs`, `a2ui-child-refs-returns-only-ids` → test rendered Tabs/Card output with their children, not parent map.
- `a2ui-widget-state-isolated-per-buffer`, `a2ui-render-surface-state-resets-after-recreate`, `a2ui-render-delete-surface-prunes-widget-state` → test Tabs active state is per buffer and resets after `deleteSurface` + recreate.
- `a2ui-widget-node-containing-point-falls-back-to-regions`, `a2ui-template-instance-regions`, `a2ui-static-region-addressable-by-id`, `a2ui-template-data-update-patches-one-instance`, `a2ui-template-array-grow-shrink`, `a2ui-template-bindings-referencing-names-instance-child`, `a2ui-template-focus-survives-sibling-patch`, `a2ui-template-two-containers-share-template`, `a2ui-patch-clears-stale-template-record` → assert template rows render per item, relative bindings resolve per instance, and editing one row/template item updates its own field while siblings keep their values. Keep `a2ui-template-nested-relative-paths` and `a2ui-template-bindings-referencing` by asserting rendered output and `a2ui-bindings-referencing` results.
- `a2ui-widget-text-field-keeps-typed-text-when-sibling-writes` → change expectation to controlled-from-model: after typing `abc` into the field bound to `/v` (value becomes `"abc5"`), activating Slider `+` writes `1` to `/v`; after `(vui-flush-sync)` the field shows `"1"` (model wins).
- Update `a2ui-no-edit-guard` to test `vui-field-at`/read-only behavior via `a2ui-mode` and `vui-field` (typing outside a field signals or is refused; typing inside a field works).
- Update all `a2ui-register-component` test renderers from `insert`/`a2ui--insert-chrome` to returning `(vui-text ...)` / vnode lists.

- [ ] **Step 4: Run the full suite**

Run: `./test/run-tests.sh`

Expected: all tests pass. Update expected count in `AGENTS.md` (see Task 8) after counting.

- [ ] **Step 5: Commit**

```sh
git add a2ui-core.el a2ui-render.el a2ui-widgets.el test/a2ui-test.el
git commit -m "refactor(render): drop widget.el region machinery and adapt tests to VUI"
```

---

### Task 8: Documentation, compile gate, and verification

**Files:**
- Modify: `README.org`, `AGENTS.md`, `docs/testing.md`, `docs/templates.md`
- Modify: `test/run-tests.sh` if VUI_DIR usage needs documentation
- Verify: all `.el` files, `test/`, `docs/e2e-report.md` if e2e is rerun

**Interfaces:**
- Consumes: completed migration from Tasks 1-7.
- Produces: accurate user/agent docs, zero-warning compile gate, verified test counts, updated templates documentation.

- [ ] **Step 1: Update `README.org`**

Replace the sentence claiming “No wrapper servers, no external Emacs packages; the only external process is `curl`” with explicit dependency text:

```org
It renders surfaces with =vui.el=, which is declared in =Package-Requires=;
install it from MELPA or your package manager.  The only external process is =curl=.
```

Update the “Writing a widget package” section to the new vnode contract:

```elisp
(require 'a2ui)

(defun my-widget-render (comp-def context-path surface)
  "Return a VUI vnode for COMP-DEF."
  (vui-hstack :spacing 1
    (vui-text "my widget: " :face 'a2ui-body)
    (vui-text (or (a2ui-node-string comp-def "title" context-path surface) ""))))

(a2ui-register-component "MyWidget" #'my-widget-render
                         :catalog "my-catalog"
                         :schema '((type . "object")
                                   (properties . ((title . ((type . "string")))))))
```

Document the public helpers `a2ui-node-prop`, `a2ui-node-value`, `a2ui-node-string`, `a2ui-render-child`, `a2ui-render-children`, `a2ui-write-value` and the vnode/stateful-component example.

- [ ] **Step 2: Update `AGENTS.md`**

- Change Environment to mention Emacs 30.1+ and `vui.el` 1.4.0 as `Package-Requires`, with a checkout at `/tmp/vui-el` or `VUI_DIR` for batch tests.
- Update the test count (`./test/run-tests.sh` and `grep -c '^(ert-deftest' test/a2ui-test.el` must agree); replace the old 261 count with the new measured number.
- Update compile command to include `-L "$VUI_DIR"`; keep the warning “delete `.elc` after the compile gate”.
- Keep the traps section, add a trap that VUI renders asynchronously by default (`vui-render-delay`) and tests use `a2ui--render-synchronously` + `vui-flush-sync`.

- [ ] **Step 3: Update `docs/testing.md` and `docs/templates.md`**

- `docs/testing.md`: add the VUI_DIR requirement for `./test/run-tests.sh` and the compile gate, and note `vui-flush-sync` in synchronous batch tests.
- `docs/templates.md`: replace region-key wording with the VUI vnode key wording (`(surface-id generation instance-key)` and per-iterator context keys); keep the explanation of why template instances are keyed by iterator path.

- [ ] **Step 4: Run the full verification**

Run:

```sh
./test/run-tests.sh | grep '^Ran'
grep -c '^(ert-deftest' test/a2ui-test.el
./test/run-tests.sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}" emacs --batch -Q -L . -L "$VUI_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

Expected: the `Ran` count equals the `grep -c` count, all tests pass, and the compile command exits 0 with no warnings. Do not commit any `.elc`.

- [ ] **Step 5: e2e check (truthful evidence only)**

If `/tmp/a2ui-upstream` is available, rerun the live stands from `docs/testing.md`:

```sh
A2UI_UPSTREAM=/tmp/a2ui-upstream ./test/e2e/run-a2a-stand.sh
```

Record the pasted command output in `docs/e2e-report.md` with a clear date/commit. If a stand cannot run (missing upstream, missing `GEMINI_API_KEY`, missing bearer token), record a truthful SKIP with the exact failure message; do not mark it passed.

- [ ] **Step 6: Commit documentation and final verification**

```sh
git add README.org AGENTS.md docs/testing.md docs/templates.md docs/e2e-report.md
git commit -m "docs: document VUI renderer dependency and plugin contract"
```
