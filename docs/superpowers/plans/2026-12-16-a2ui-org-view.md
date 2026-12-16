# OrgView (read-only mode-widget) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add the read-only `OrgView` extension widget that renders Org markup from the A2UI data model with `org-mode` highlighting, optional `org-modern` decorations, local heading folding, and heading navigation.

**Architecture:** A generic internal highlight engine (`a2ui--mode-highlight`) renders text in a temporary buffer, activates a major mode only for font-lock, keeps an allowlist of text properties, drops `invisible` text, and caches the resulting propertized string. `a2ui-org-view` projects highlighted Org text into per-line `vui-text` nodes with heading-path text properties; a keymap on the vstack folds headings in local VUI state and moves between headings. The component is registered in `a2ui-catalog-extensions` with a JSON schema for `inlineCatalogs`; nothing is sent to the agent and no file is accessed.

**Tech Stack:** GNU Emacs 29.4+ (newer features guarded), Emacs Lisp with `lexical-binding: t`, `vui.el` 1.4.0, ERT batch tests, optional `org-modern` loaded with `(require 'org-modern nil t)`.

**Spec:** `docs/superpowers/specs/2026-12-16-a2ui-org-view-design.md`

## Global Constraints

- Target GNU Emacs 29.4 or newer; `vui.el` 1.4.0 is already in `Package-Requires`; do not add `org-modern` to `Package-Requires`: `org-mode` comes from Emacs and `org-modern` is optional.
- `OrgView` is registered in `a2ui-catalog-extensions` with a `:schema`, never in `a2ui-catalog-standard`. Because it carries a schema, `a2ui-catalog-extensions` becomes an inline catalog; `Badge`, `Progress`, and `CodeBlock` carry no schema and must not appear in its inline definition.
- The widget is read-only: it never calls `a2ui-write-value`, never calls `a2ui-dispatch-action`, never touches files, and has no `path`/`file`/`src` properties. Its only A2UI input is the `text` property resolved with `a2ui-node-string`.
- Highlighting transfers only `face`, `display`, `help-echo`; characters carrying an `invisible` property are dropped. Do not pass `:face` to `vui-text` for highlighted lines, because `vui--render-vnode` would overwrite the per-run font-lock faces.
- Cache key is `(mode flags text)`; cap the cache at 32 entries; changing `a2ui-org-view-org-modern` clears the cache.
- Run the suite from the repository root: `./test/run-tests.sh` (optionally with an ERT regexp selector). Never use `t` as a hand-typed selector. Final count after all tasks: 307 + 14 = 321 tests; update `AGENTS.md` and `docs/testing.md` counts in Task 4.
- Compile gate must have zero warnings: `emacs --batch -Q -L . -L "$VUI_DIR" --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el`; delete `*.elc test/*.elc` afterwards.
- Commit locally only; do not push. Use the repository's semantic commit style (`feat(widgets): ...`).

---

### Task 1: Mode highlight engine

**Files:**
- Modify: `a2ui-widgets.el` (insert a new `;;;; Mode widgets` section before `(provide 'a2ui-widgets)`)
- Test: `test/a2ui-test.el` (insert a new `;;; Mode widgets` section before `;;; Interactive widgets`)

**Interfaces:**
- Consumes: `a2ui--activate-mode` (already in `a2ui-widgets.el`), `cl-lib` and `seq` (already required).
- Produces: `a2ui--mode-highlight-cache` (equal hash table), `a2ui--mode-highlight-cache-max` (32), `a2ui--clear-mode-highlight-cache`, `a2ui--mode-allowed-properties`, `a2ui--mode-extract`, `a2ui--mode-highlight (TEXT MODE &optional SETUP-FN FLAGS)` returning a propertized string.

- [ ] **Step 1: Write the failing tests**

Insert this section in `test/a2ui-test.el` immediately before `;;; Interactive widgets`:

```elisp
;;; Mode widgets

(ert-deftest a2ui-widget-mode-highlight-extracts-allowlisted-properties ()
  (a2ui--clear-mode-highlight-cache)
  (unwind-protect
      (let ((highlighted
             (a2ui--mode-highlight
              "abc" 'fundamental-mode
              (lambda ()
                (put-text-property (point-min) (1+ (point-min)) 'face 'bold)
                (put-text-property (point-min) (1+ (point-min)) 'keymap 'ignore)
                (put-text-property (point-min) (1+ (point-min)) 'line-prefix "L")
                (put-text-property (point-min) (1+ (point-min)) 'wrap-prefix "W")
                (put-text-property (point-min) (1+ (point-min)) 'help-echo "hint")
                (put-text-property (+ (point-min) 2) (+ (point-min) 3) 'display "Z"))
              nil)))
        (should (equal (substring-no-properties highlighted) "abc"))
        (should (eq (get-text-property 0 'face highlighted) 'bold))
        (should (equal (get-text-property 0 'help-echo highlighted) "hint"))
        (should-not (get-text-property 0 'keymap highlighted))
        (should-not (get-text-property 0 'line-prefix highlighted))
        (should-not (get-text-property 0 'wrap-prefix highlighted))
        (should (equal (get-text-property 2 'display highlighted) "Z"))
        (should (equal (a2ui--mode-highlight "" 'org-mode) ""))
        (should (equal (a2ui--mode-highlight nil 'org-mode) "")))
    (a2ui--clear-mode-highlight-cache)))

(ert-deftest a2ui-widget-mode-highlight-drops-invisible-text ()
  (a2ui--clear-mode-highlight-cache)
  (unwind-protect
      (let ((highlighted
             (a2ui--mode-highlight
              "abc" 'fundamental-mode
              (lambda ()
                (put-text-property (+ (point-min) 1) (+ (point-min) 2)
                                   'invisible 'org-modern))
              nil)))
        (should (equal (substring-no-properties highlighted) "ac")))
    (a2ui--clear-mode-highlight-cache)))

(ert-deftest a2ui-widget-mode-highlight-caches ()
  (a2ui--clear-mode-highlight-cache)
  (let ((calls 0)
        (original (symbol-function 'a2ui--activate-mode)))
    (unwind-protect
        (cl-letf (((symbol-function 'a2ui--activate-mode)
                   (lambda (mode)
                     (setq calls (1+ calls))
                     (funcall original mode))))
          (let ((first (a2ui--mode-highlight "* Cached\n" 'org-mode))
                (again (a2ui--mode-highlight "* Cached\n" 'org-mode))
                (changed (a2ui--mode-highlight "* Changed\n" 'org-mode)))
            (should (equal first again))
            (should (stringp first))
            (should (stringp changed))
            (should (= calls 2))
            (a2ui--clear-mode-highlight-cache)
            (should (= (hash-table-count a2ui--mode-highlight-cache) 0))))
      (a2ui--clear-mode-highlight-cache))))
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `./test/run-tests.sh "a2ui-widget-mode-highlight"`

Expected: FAIL — the three tests error with `void-function a2ui--mode-highlight` (and the cache variable/clear function are also undefined).

- [ ] **Step 3: Implement the engine**

Insert this block in `a2ui-widgets.el` immediately before `(provide 'a2ui-widgets)`:

```elisp
;;;; Mode widgets

(defvar a2ui--mode-highlight-cache (make-hash-table :test #'equal)
  "Highlighted text cache for mode widgets, keyed by (MODE FLAGS TEXT).")

(defconst a2ui--mode-highlight-cache-max 32
  "Maximum number of entries kept in `a2ui--mode-highlight-cache'.")

(defun a2ui--clear-mode-highlight-cache ()
  "Clear the mode highlight cache."
  (interactive)
  (clrhash a2ui--mode-highlight-cache))

(defun a2ui--mode-allowed-properties (position)
  "Return allowlisted text properties at POSITION as a plist."
  (let ((props nil))
    (dolist (prop '(face display help-echo))
      (let ((value (get-text-property position prop)))
        (when value
          (setq props (plist-put props prop value)))))
    props))

(defun a2ui--mode-extract ()
  "Return the current buffer text with only widget-safe properties.
Keep `face', `display' and `help-echo', and drop characters carrying an
`invisible' property: the A2UI buffer has no invisibility spec, so
text a mode hides would otherwise show up."
  (let ((position (point-min))
        (end (point-max))
        (chunks nil))
    (while (< position end)
      (let* ((next (min (or (next-single-property-change
                             position 'invisible nil end)
                            end)
                        (let ((boundary end))
                          (dolist (prop '(face display help-echo))
                            (setq boundary
                                  (min boundary
                                       (or (next-single-property-change
                                            position prop nil end)
                                           end))))
                          boundary)))
             (hidden (get-text-property position 'invisible)))
        (unless hidden
          (let ((text (buffer-substring-no-properties position next))
                (props (a2ui--mode-allowed-properties position)))
            (when props
              (set-text-properties 0 (length text) props text))
            (push text chunks)))
        (setq position next)))
    (apply #'concat (nreverse chunks))))

(defun a2ui--mode-highlight (text mode &optional setup-fn flags)
  "Return TEXT highlighted in MODE for a mode widget.
SETUP-FN, when non-nil and MODE activates, runs in the temporary
buffer before font-lock.  FLAGS is part of the cache key.  Only
`face', `display' and `help-echo' survive; text hidden by an
`invisible' property is removed."
  (let* ((text (if (stringp text)
                   (replace-regexp-in-string
                    "\n+\\'" ""
                    (replace-regexp-in-string "\r\n?" "\n" text))
                 ""))
         (key (list mode flags text)))
    (if (string-empty-p text)
        ""
      (or (gethash key a2ui--mode-highlight-cache)
          (let ((result
                 (with-temp-buffer
                   (insert text)
                   (when (a2ui--activate-mode mode)
                     (when setup-fn
                       (condition-case nil
                           (funcall setup-fn)
                         (error nil)))
                     (setq-local font-lock-mode nil)
                     (condition-case nil
                         (font-lock-ensure)
                       (error nil)))
                   (a2ui--mode-extract))))
            (when (>= (hash-table-count a2ui--mode-highlight-cache)
                      a2ui--mode-highlight-cache-max)
              (clrhash a2ui--mode-highlight-cache))
            (puthash key result a2ui--mode-highlight-cache)
            result)))))
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `./test/run-tests.sh "a2ui-widget-mode-highlight"`

Expected: PASS — `Ran 3 tests, 3 results as expected`.

- [ ] **Step 5: Run the compilation gate and remove byte-compiled files**

Run:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
emacs --batch -Q -L . -L "$VUI_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

Expected: no compiler warnings and no errors; `.elc` files are removed.

- [ ] **Step 6: Commit**

```sh
git add a2ui-widgets.el test/a2ui-test.el
git commit -m "feat(widgets): add mode highlight engine for read-only mode widgets"
```

---

### Task 2: OrgView projection, highlighting, schema and registration

**Files:**
- Modify: `a2ui-widgets.el`
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: `a2ui--mode-highlight`, `a2ui--activate-mode`, `vui-defcomponent`, `vui-component`, `vui-vstack`, `vui-text`, `a2ui-node-string`, `a2ui--widget-key`, `a2ui-register-component`.
- Produces: `a2ui-org-view--highlight (TEXT)`, `a2ui-org-view--heading-level (LINE)`, `a2ui-org-view--split-lines (TEXT)`, `a2ui-org-view--project (TEXT COLLAPSED)` returning a list of propertized line strings, component `a2ui-org-view (text)` with `:state ((collapsed nil))`, and A2UI component `"OrgView"` in `a2ui-catalog-extensions` with schema `{"type":"object","properties":{"text":{"type":["string","object"]}},"required":["text"]}`.

- [ ] **Step 1: Write the failing tests and update catalog assertions**

Insert this helper and tests in `test/a2ui-test.el` in the `;;; Mode widgets` section, after `a2ui-widget-mode-highlight-caches` (before `;;; Interactive widgets`):

```elisp
(defun a2ui-test--org-view-surface (text)
  "Render a surface with a single OrgView holding TEXT."
  (a2ui-test--render-surface
   (format "[{\"id\":\"root\",\"component\":\"OrgView\",\"text\":%s}]"
           (a2ui-json-serialize text))))

(ert-deftest a2ui-widget-org-view-renders-highlighted-org ()
  (let* ((result (a2ui-test--org-view-surface
                  "* Heading\nbody\n** Sub\nsub body"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "\\* Heading" (buffer-string)))
      (should (string-match-p "body" (buffer-string)))
      (goto-char (point-min))
      (search-forward "* Heading")
      (should (eq (get-text-property (match-beginning 0) 'face)
                  'org-level-1))
      (goto-char (point-min))
      (search-forward "** Sub")
      (should (eq (get-text-property (match-beginning 0) 'face)
                  'org-level-2)))))

(ert-deftest a2ui-widget-org-view-renders-data-model-binding ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"OrgView\",\"text\":{\"path\":\"/doc\"}}]"
                  "{\"doc\":\"* Bound Heading\\nbound body\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "Bound Heading" (buffer-string)))
      (a2ui-write-value "/doc" "* Updated Heading\nupdated body" surface)
      (vui-flush-sync)
      (should (string-match-p "Updated Heading" (buffer-string)))
      (should-not (string-match-p "Bound Heading" (buffer-string))))))

(ert-deftest a2ui-widget-org-view-validates-required-text ()
  (let* ((conn (a2ui-test--conn))
         (buffer (a2ui--buffer-create conn)))
    (a2ui-test--apply
     conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"root\":\"root\"}}")
    (a2ui-test--apply
     conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"OrgView\"}]}}")
    (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                   "VALIDATION_ERROR"))
    (with-current-buffer buffer
      (should (string-match-p "invalid: root (OrgView)" (buffer-string))))))

(ert-deftest a2ui-widget-org-view-annotates-headings-and-body ()
  (let* ((result (a2ui-test--org-view-surface
                  "pre\n* One\nbody one\n** Sub\nsub body"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "pre")
      (should-not (get-text-property (match-beginning 0) 'a2ui-org-path))
      (goto-char (point-min))
      (search-forward "* One")
      (should (equal (get-text-property (match-beginning 0) 'a2ui-org-path)
                     '(0)))
      (should (= (get-text-property (match-beginning 0) 'a2ui-org-heading) 1))
      (goto-char (point-min))
      (search-forward "body one")
      (should (equal (get-text-property (match-beginning 0) 'a2ui-org-path)
                     '(0)))
      (should-not (get-text-property (match-beginning 0) 'a2ui-org-heading))
      (goto-char (point-min))
      (search-forward "** Sub")
      (should (equal (get-text-property (match-beginning 0) 'a2ui-org-path)
                     '(0 0)))
      (should (= (get-text-property (match-beginning 0) 'a2ui-org-heading) 2)))))
```

In `a2ui-client-capabilities-inline-catalog`, replace the line:

```elisp
               (catalog (aref inline 0))
```

with:

```elisp
               (catalog (seq-find
                         (lambda (entry)
                           (equal (a2ui--jget entry "catalogId") "sigcat"))
                         (append inline nil)))
```

Replace the body of `a2ui-widget-extensions-catalog-isolation` with:

```elisp
(ert-deftest a2ui-widget-extensions-catalog-isolation ()
  ;; Extensions are a separate catalog: they must not appear in the
  ;; standard catalog.  OrgView carries a schema, so the extension
  ;; catalog is advertised as an inline catalog; the schema-less
  ;; extensions are not included in its definition.
  (dolist (name '("Badge" "Progress" "CodeBlock" "OrgView"))
    (should (member name (a2ui-list-components a2ui-catalog-extensions)))
    (should-not (member name (a2ui-list-components a2ui-catalog-standard))))
  (dolist (name '("Text" "Icon" "Image" "AudioPlayer" "Video"))
    (should (member name (a2ui-list-components))))
  (should (member a2ui-catalog-extensions (a2ui--inline-catalog-names)))
  (let* ((catalog (seq-find
                   (lambda (entry)
                     (equal (a2ui--jget entry "catalogId")
                            a2ui-catalog-extensions))
                   (append (a2ui--inline-catalogs) nil)))
         (components (a2ui--jget catalog "components")))
    (should (a2ui--jget components "OrgView"))
    (dolist (name '("Badge" "Progress" "CodeBlock"))
      (should-not (a2ui--jget components name)))))
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `./test/run-tests.sh "a2ui-widget-org-view"`

Expected: FAIL — the four new tests fail because component `OrgView` is not registered (the rendered surface reports unknown component or validation fails differently), and the projection/annotation assertions fail.

Run: `./test/run-tests.sh "a2ui-widget-extensions-catalog-isolation"`

Expected: FAIL — `OrgView` is missing from `a2ui-list-components a2ui-catalog-extensions` and `a2ui-catalog-extensions` is not in `a2ui--inline-catalog-names`.

Run: `./test/run-tests.sh "a2ui-client-capabilities-inline-catalog"`

Expected: PASS — this assertion change only makes catalog lookup order-independent.

- [ ] **Step 3: Implement OrgView projection and registration**

Insert this block in `a2ui-widgets.el` in the `;;;; Mode widgets` section, after `a2ui--mode-highlight` and before `(provide 'a2ui-widgets)`:

```elisp
(defun a2ui-org-view--highlight (text)
  "Return Org TEXT highlighted for OrgView."
  (a2ui--mode-highlight text 'org-mode))

(defun a2ui-org-view--heading-level (line)
  "Return the Org heading level of LINE, or nil."
  (when (and (stringp line)
             (string-match "\\`\\(\\*+\\)[ \t]" line))
    (length (match-string 1 line))))

(defun a2ui-org-view--split-lines (text)
  "Split highlighted TEXT into lines."
  (if (string-empty-p text)
      nil
    (split-string text "\n")))

(defun a2ui-org-view--project (text collapsed)
  "Return propertized lines of Org TEXT with COLLAPSED headings folded.
Each heading has a path of sibling indices; a line belongs to its
heading and carries `a2ui-org-path', and heading lines also carry
`a2ui-org-heading'.  A folded heading keeps its line with a trailing
ellipsis; its body is omitted."
  (let* ((lines (a2ui-org-view--split-lines (a2ui-org-view--highlight text)))
         (stack nil)
         (counts (make-hash-table :test #'equal))
         (result nil))
    (dolist (line lines)
      (let ((level (a2ui-org-view--heading-level line)))
        (if level
            (progn
              (while (and stack (>= (nth 0 (car stack)) level))
                (setq stack (cdr stack)))
              (let* ((parent (and stack (nth 1 (car stack))))
                     (index (gethash parent counts 0))
                     (path (append parent (list index)))
                     (hidden (seq-some (lambda (entry)
                                         (member (nth 1 entry) collapsed))
                                       stack)))
                (puthash parent (1+ index) counts)
                (push (list level path) stack)
                (unless hidden
                  (let ((output (copy-sequence line)))
                    (when (member path collapsed)
                      (setq output
                            (concat output
                                    (propertize " …" 'face 'a2ui-muted))))
                    (put-text-property 0 (length output)
                                       'a2ui-org-path path output)
                    (put-text-property 0 (length output)
                                       'a2ui-org-heading level output)
                    (push output result)))))
          (let ((owner (and stack (nth 1 (car stack))))
                (hidden (seq-some (lambda (entry)
                                    (member (nth 1 entry) collapsed))
                                  stack)))
            (unless hidden
              (let ((output (copy-sequence line)))
                (when owner
                  (put-text-property 0 (length output)
                                     'a2ui-org-path owner output))
                (push output result)))))))
    (nreverse result)))

(vui-defcomponent a2ui-org-view (text)
  "Render Org TEXT read-only with heading folding."
  :state ((collapsed nil))
  :render
  (let ((lines (a2ui-org-view--project text collapsed)))
    (when lines
      (vui-vstack
       (mapcar (lambda (line) (vui-text line)) lines)))))

(a2ui-register-component
 "OrgView"
 (lambda (node context surface)
   (vui-component 'a2ui-org-view
                  :key (a2ui--widget-key 'org-view)
                  :text (a2ui-node-string node "text" context surface)))
 :catalog a2ui-catalog-extensions
 :schema (a2ui-json-parse
          "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":[\"string\",\"object\"]}},\"required\":[\"text\"]}"))
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `./test/run-tests.sh "a2ui-widget-org-view"`

Expected: PASS — `Ran 4 tests, 4 results as expected`.

Run: `./test/run-tests.sh "a2ui-widget-extensions-catalog-isolation"`

Expected: PASS.

Run: `./test/run-tests.sh "a2ui-client-capabilities-inline-catalog"`

Expected: PASS.

- [ ] **Step 5: Run the compilation gate and remove byte-compiled files**

Run:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
emacs --batch -Q -L . -L "$VUI_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

Expected: no compiler warnings and no errors; `.elc` files are removed.

- [ ] **Step 6: Commit**

```sh
git add a2ui-widgets.el test/a2ui-test.el
git commit -m "feat(widgets): add OrgView extension widget with schema"
```

---

### Task 3: Heading folding and keyboard commands

**Files:**
- Modify: `a2ui-widgets.el` (insert commands and keymap before `(vui-defcomponent a2ui-org-view ...)`; add `:keymap` to the vstack in the component render)
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: `a2ui-org-view--project`, `a2ui-org-path` and `a2ui-org-heading` text properties, `vui-key-at`, `vui-get-instance-by-key`, `vui-set-state`.
- Produces: `a2ui-org-view--property-at-point (PROPERTY)`, `a2ui-org-view-toggle`, `a2ui-org-view--goto-heading (DIRECTION)`, `a2ui-org-view-next-heading`, `a2ui-org-view-prev-heading`, `a2ui-org-view-map` with `TAB`/`<tab>` -> toggle, `n` -> next heading, `p` -> previous heading.

- [ ] **Step 1: Write the failing tests**

Insert these tests in `test/a2ui-test.el` in the `;;; Mode widgets` section, after `a2ui-widget-org-view-annotates-headings-and-body` (before `;;; Interactive widgets`):

```elisp
(ert-deftest a2ui-widget-org-view-folds-heading-with-tab ()
  (let* ((result (a2ui-test--org-view-surface
                  "intro\n* One\nbody one\n* Two\nbody two"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (let ((before (a2ui--surface-data surface))
            (dispatched nil)
            (activations 0)
            (original (symbol-function 'a2ui--activate-mode)))
        (goto-char (point-min))
        (search-forward "* One")
        (goto-char (match-beginning 0))
        (cl-letf (((symbol-function 'a2ui-dispatch-action)
                   (lambda (&rest _)
                     (setq dispatched t)
                     nil))
                  ((symbol-function 'a2ui--activate-mode)
                   (lambda (mode)
                     (setq activations (1+ activations))
                     (funcall original mode))))
          (call-interactively (key-binding (kbd "TAB")))
          (vui-flush-sync))
        (should (string-match-p "intro" (buffer-string)))
        (should (string-match-p "\\* One …" (buffer-string)))
        (should-not (string-match-p "body one" (buffer-string)))
        (should (string-match-p "body two" (buffer-string)))
        (should-not dispatched)
        (should (= activations 0))
        (should (equal (a2ui--surface-data surface) before))
        (goto-char (point-min))
        (search-forward "* One")
        (goto-char (match-beginning 0))
        (call-interactively (key-binding (kbd "TAB")))
        (vui-flush-sync)
        (should (string-match-p "body one" (buffer-string)))))))

(ert-deftest a2ui-widget-org-view-folds-nested-heading ()
  (let* ((result (a2ui-test--org-view-surface
                  "* One\nbody one\n** Sub\nsub body\n* Two\nbody two"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "** Sub")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "TAB")))
      (vui-flush-sync)
      (should (string-match-p "\\*\\* Sub …" (buffer-string)))
      (should-not (string-match-p "sub body" (buffer-string)))
      (should (string-match-p "body one" (buffer-string)))
      (goto-char (point-min))
      (search-forward "* One")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "TAB")))
      (vui-flush-sync)
      (should-not (string-match-p "\\*\\* Sub" (buffer-string)))
      (should-not (string-match-p "body one" (buffer-string))))))

(ert-deftest a2ui-widget-org-view-navigation-stays-in-widget ()
  (let* ((result (a2ui-test--render-surface
                  (format "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"OrgView\",\"text\":%s},{\"id\":\"b\",\"component\":\"OrgView\",\"text\":%s}]"
                          (a2ui-json-serialize "* One\nbody\n** Sub\nsub body\n* Two\nbody two")
                          (a2ui-json-serialize "* Next widget\nnext body"))))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "* One")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p "\\*\\* Sub"
                              (buffer-substring-no-properties
                               (line-beginning-position)
                               (line-end-position))))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p "\\* Two"
                              (buffer-substring-no-properties
                               (line-beginning-position)
                               (line-end-position))))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p "\\* Two"
                              (buffer-substring-no-properties
                               (line-beginning-position)
                               (line-end-position))))
      (call-interactively (key-binding (kbd "p")))
      (should (string-match-p "\\*\\* Sub"
                              (buffer-substring-no-properties
                               (line-beginning-position)
                               (line-end-position)))))))

(ert-deftest a2ui-widget-org-view-keymap-keeps-base-keys ()
  (let* ((result (a2ui-test--org-view-surface "* Heading\nbody"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "* Heading")
      (goto-char (match-beginning 0))
      (should (eq (key-binding (kbd "TAB")) 'a2ui-org-view-toggle))
      (should (eq (key-binding (kbd "<tab>")) 'a2ui-org-view-toggle))
      (should (eq (key-binding (kbd "n")) 'a2ui-org-view-next-heading))
      (should (eq (key-binding (kbd "p")) 'a2ui-org-view-prev-heading))
      (should (eq (key-binding (kbd "q")) 'vui-quit))
      (should (eq (key-binding (kbd "g")) 'a2ui--refresh-or-insert)))))
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `./test/run-tests.sh "a2ui-widget-org-view"`

Expected: FAIL — the four new tests fail because the OrgView text does not carry `a2ui-org-view-map` and the commands are not defined.

- [ ] **Step 3: Implement the commands, keymap and component wiring**

Insert this block in `a2ui-widgets.el` in the `;;;; Mode widgets` section immediately before `(vui-defcomponent a2ui-org-view ...)`:

```elisp
(defun a2ui-org-view--property-at-point (property)
  "Return text PROPERTY on the line at point, or nil."
  (or (get-text-property (point) property)
      (get-text-property (line-beginning-position) property)))

(defun a2ui-org-view-toggle ()
  "Fold or unfold the Org heading at point."
  (interactive)
  (let* ((path (a2ui-org-view--property-at-point 'a2ui-org-path))
         (heading (a2ui-org-view--property-at-point 'a2ui-org-heading))
         (instance (and path heading
                        (vui-get-instance-by-key
                         (vui-key-at) nil 'a2ui-org-view))))
    (when instance
      (vui-set-state :collapsed
                     (lambda (collapsed)
                       (if (member path collapsed)
                           (seq-remove (lambda (item) (equal item path))
                                       collapsed)
                         (cons path collapsed)))
                     instance))))

(defun a2ui-org-view--goto-heading (direction)
  "Move to the next Org heading in DIRECTION, staying in this widget.
Return non-nil when point moved."
  (let ((key (vui-key-at (point)))
        (found nil))
    (when key
      (save-excursion
        (beginning-of-line)
        (while (and (not found)
                    (zerop (forward-line direction))
                    (not (eobp))
                    (equal (vui-key-at (line-beginning-position)) key))
          (when (get-text-property (line-beginning-position)
                                   'a2ui-org-heading)
            (setq found (line-beginning-position)))))
      (when found
        (goto-char found)
        t))))

(defun a2ui-org-view-next-heading ()
  "Move to the next Org heading inside the current OrgView."
  (interactive)
  (a2ui-org-view--goto-heading 1))

(defun a2ui-org-view-prev-heading ()
  "Move to the previous Org heading inside the current OrgView."
  (interactive)
  (a2ui-org-view--goto-heading -1))

(defvar a2ui-org-view-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "TAB") #'a2ui-org-view-toggle)
    (define-key map (kbd "<tab>") #'a2ui-org-view-toggle)
    (define-key map (kbd "n") #'a2ui-org-view-next-heading)
    (define-key map (kbd "p") #'a2ui-org-view-prev-heading)
    map)
  "Keymap active over `OrgView' text.
Only folding and heading navigation are bound; other keys fall through
to the buffer's modes.")
```

Then change the `:render` form of `a2ui-org-view` from:

```elisp
  (let ((lines (a2ui-org-view--project text collapsed)))
    (when lines
      (vui-vstack
       (mapcar (lambda (line) (vui-text line)) lines)))))
```

to:

```elisp
  (let ((lines (a2ui-org-view--project text collapsed)))
    (when lines
      (vui-vstack
       :keymap a2ui-org-view-map
       (mapcar (lambda (line) (vui-text line)) lines)))))
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `./test/run-tests.sh "a2ui-widget-org-view"`

Expected: PASS — `Ran 8 tests, 8 results as expected`.

- [ ] **Step 5: Run the compilation gate and remove byte-compiled files**

Run:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
emacs --batch -Q -L . -L "$VUI_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

Expected: no compiler warnings and no errors; `.elc` files are removed.

- [ ] **Step 6: Commit**

```sh
git add a2ui-widgets.el test/a2ui-test.el
git commit -m "feat(widgets): add OrgView heading folding and keyboard commands"
```

---

### Task 4: Optional org-modern support, documentation and final gates

**Files:**
- Modify: `a2ui-widgets.el`
- Modify: `test/a2ui-test.el`
- Modify: `README.org`
- Modify: `AGENTS.md`
- Modify: `docs/testing.md`

**Interfaces:**
- Consumes: `a2ui--mode-highlight`, `a2ui--clear-mode-highlight-cache`, `a2ui-org-view--highlight`.
- Produces: `a2ui-org-view-org-modern` (`defcustom`, default `t`, `:set` clears highlight cache), `a2ui-org-view--org-modern-available-p`, `a2ui-org-view--enable-org-modern`; `a2ui-org-view--highlight` now passes the setup function and `(a2ui-org-view-org-modern (featurep 'org-modern))` flags to the engine.

- [ ] **Step 1: Write the failing tests**

Insert these tests in `test/a2ui-test.el` in the `;;; Mode widgets` section, after `a2ui-widget-org-view-keymap-keeps-base-keys` (before `;;; Interactive widgets`):

```elisp
(ert-deftest a2ui-widget-org-view-works-without-org-modern ()
  (let* ((a2ui-org-view-org-modern nil)
         (result (a2ui-test--org-view-surface
                  "* One\nbody one\n* Two\nbody two"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "\\* One" (buffer-string)))
      (goto-char (point-min))
      (search-forward "* One")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "TAB")))
      (vui-flush-sync)
      (should-not (string-match-p "body one" (buffer-string)))
      (should (string-match-p "body two" (buffer-string))))))

(ert-deftest a2ui-widget-org-view-flag-change-clears-highlight-cache ()
  (a2ui--clear-mode-highlight-cache)
  (let ((original a2ui-org-view-org-modern))
    (unwind-protect
        (progn
          (a2ui--mode-highlight "cache entry" 'fundamental-mode nil nil)
          (should (> (hash-table-count a2ui--mode-highlight-cache) 0))
          (customize-set-variable 'a2ui-org-view-org-modern (not original))
          (should (= (hash-table-count a2ui--mode-highlight-cache) 0)))
      (customize-set-variable 'a2ui-org-view-org-modern original))))

(ert-deftest a2ui-widget-org-view-org-modern-decorations ()
  (skip-unless (require 'org-modern nil t))
  (let* ((a2ui-org-view-org-modern t)
         (result (a2ui-test--org-view-surface "- bullet\nbody"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "- bullet")
      (should (get-text-property (match-beginning 0) 'display)))))
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `./test/run-tests.sh "a2ui-widget-org-view"`

Expected: FAIL — `a2ui-widget-org-view-flag-change-clears-highlight-cache` fails because the cache is not cleared (and `a2ui-org-view-org-modern` has no setter yet); `a2ui-widget-org-view-org-modern-decorations` fails if `org-modern` is installed or is skipped if it is absent. `a2ui-widget-org-view-works-without-org-modern` is a guard and may already pass.

- [ ] **Step 3: Implement optional org-modern support**

Insert this block in `a2ui-widgets.el` in the `;;;; Mode widgets` section immediately before `(defun a2ui-org-view--highlight ...)`:

```elisp
(defcustom a2ui-org-view-org-modern t
  "When non-nil, use `org-modern' in `OrgView' when it is installed."
  :type 'boolean
  :group 'a2ui
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'a2ui--clear-mode-highlight-cache)
           (a2ui--clear-mode-highlight-cache))))

(declare-function org-modern-mode "org-modern" (&optional arg))

(defun a2ui-org-view--org-modern-available-p ()
  "Return non-nil when `org-modern' is enabled and can be loaded."
  (and a2ui-org-view-org-modern
       (require 'org-modern nil t)
       (fboundp 'org-modern-mode)))

(defun a2ui-org-view--enable-org-modern ()
  "Enable `org-modern-mode' in the current highlighting buffer."
  (when (a2ui-org-view--org-modern-available-p)
    (org-modern-mode 1)))
```

Then replace `a2ui-org-view--highlight`:

```elisp
(defun a2ui-org-view--highlight (text)
  "Return Org TEXT highlighted for OrgView."
  (a2ui--mode-highlight text 'org-mode))
```

with:

```elisp
(defun a2ui-org-view--highlight (text)
  "Return Org TEXT highlighted for OrgView."
  (a2ui--mode-highlight
   text 'org-mode #'a2ui-org-view--enable-org-modern
   (list a2ui-org-view-org-modern
         (and a2ui-org-view-org-modern (featurep 'org-modern)))))
```

- [ ] **Step 4: Update documentation and test counts**

In `README.org`, replace:

```org
- =Badge=, =Progress= and =CodeBlock= are extensions, not part of the
  standard catalog.
```

with:

```org
- =Badge=, =Progress=, =CodeBlock= and =OrgView= are extensions, not
  part of the standard catalog.  =OrgView= renders Org markup read-only
  with =org-mode= highlighting (=org-modern= when installed) and =TAB=
  heading folding; it reads only the data model, never files.
```

In `AGENTS.md`, replace `# Unit tests (307 tests,` with `# Unit tests (321 tests,`.

In `docs/testing.md`, replace:

```markdown
RFC 6902 JSON Patch (`a2ui-json-patch-applies-rfc6902-operations`,
`a2ui-a2a-activity-delta-*`), schema validation
(`a2ui-validation-*`), and frame logging
(`a2ui-.*-logs-.*-frame`). The suite reports 307 tests, and
`grep -c '^(ert-deftest' test/a2ui-test.el` is 307.
```

with:

```markdown
RFC 6902 JSON Patch (`a2ui-json-patch-applies-rfc6902-operations`,
`a2ui-a2a-activity-delta-*`), schema validation
(`a2ui-validation-*`), mode-widget highlighting and OrgView
(`a2ui-widget-mode-highlight-*`, `a2ui-widget-org-view-*`), and frame
logging (`a2ui-.*-logs-.*-frame`). The suite reports 321 tests, and
`grep -c '^(ert-deftest' test/a2ui-test.el` is 321.
```

- [ ] **Step 5: Run the focused tests**

Run: `./test/run-tests.sh "a2ui-widget-org-view"`

Expected: PASS — `Ran 11 tests` with no unexpected results (the org-modern decoration test may report skipped when the package is unavailable).

Run: `./test/run-tests.sh "a2ui-widget-mode-highlight"`

Expected: PASS — `Ran 3 tests, 3 results as expected`.

- [ ] **Step 6: Run the full suite, verify the count and run the compile gate**

Run:

```sh
./test/run-tests.sh | grep '^Ran'
grep -c '^(ert-deftest' test/a2ui-test.el
```

Expected: both outputs are `321` (the first line reads `Ran 321 tests...`).

Then run:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
emacs --batch -Q -L . -L "$VUI_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

Expected: no compiler warnings and no errors; `.elc` files are removed.

- [ ] **Step 7: Commit**

```sh
git add a2ui-widgets.el test/a2ui-test.el README.org AGENTS.md docs/testing.md
git commit -m "feat(widgets): make OrgView org-modern optional and document it"
```
