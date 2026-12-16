# План интеграции `OrgView` на базе `vui-modes.el`

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Добавить read-only расширение `OrgView` в `a2ui-catalog-extensions`, которое рендерит Org-разметку из dataModel через `vui-modes-org-view`, с подсветкой `org-mode`, опциональным `org-modern`, сворачиванием заголовков и навигацией.

**Architecture:** Весь движок режимов и Org-виджет уже реализованы в соседнем пакете `vui-modes.el` (версия 0.1.0). `a2ui.el` добавляет его в `Package-Requires`, загружает в тестовом раннере через `VUI_MODES_DIR` и регистрирует компонент `OrgView` тонким адаптером: разрешает свойство `text` через `a2ui-node-string` и вызывает `vui-modes-org-view` с `:key (a2ui--widget-key 'org-view)`. Отдельно в `../vui-modes.el` исправляется чтение свойств строки, чтобы навигация и `TAB` работали внутри отступов `Column`.

**Tech Stack:** GNU Emacs 29.4+, Emacs Lisp (`lexical-binding: t`), `vui.el` 1.4.0, `vui-modes.el` 0.1.0, ERT batch tests.

**Spec:** `docs/superpowers/specs/2026-12-16-a2ui-org-view-design.md`

## Global Constraints

- `vui-modes.el` 0.1.0 добавляется в `Package-Requires` (как `vui.el`); исходники не вендорятся. `org-modern` остаётся опциональным и в зависимости не попадает.
- Виджет только читает модель: никаких `a2ui-write-value`, `a2ui-dispatch-action`, файлов и путей; единственный вход — свойство `text` (строка или binding), разрешаемое `a2ui-node-string`.
- `OrgView` регистрируется только в `a2ui-catalog-extensions` со схемой `{"type":"object","properties":{"text":{"type":["string","object"]}},"required":["text"]}` и никогда в `a2ui-catalog-standard`.
- Собственных движка, кэша, defcustom, keymap и команд в `a2ui.el` нет: всё берётся из `vui-modes` (`vui-modes-org-view`, `vui-modes-org-view-map`, `vui-modes-org-modern`).
- Тесты и compile gate используют `VUI_DIR` (по умолчанию `/tmp/vui-el`) и `VUI_MODES_DIR` (по умолчанию `../vui-modes.el`).
- Гейт `a2ui.el`: `./test/run-tests.sh` (0 unexpected), `./test/run-tests.sh | grep '^Ran'` и `grep -c '^(ert-deftest' test/a2ui-test.el` равны 318; compile gate с `-L "$VUI_MODES_DIR"` и `byte-compile-error-on-warn t` без предупреждений; удалить `*.elc test/*.elc`. Никогда не передавать `t` как ERT-селектор вручную.
- Коммиты локальные, не пушить. Стиль сообщений репозитория: `fix(org-view): ...`, `feat(deps): ...`, `feat(widgets): ...`, `docs: ...`.

---

### Task 0: Предусловие в `../vui-modes.el` — свойства строк с учётом отступа

**Files:**
- Modify: `../vui-modes.el/vui-modes.el` (функции `vui-modes--goto-property`, `vui-modes--property-at-point`; добавить `vui-modes--line-content-position`)
- Test: `../vui-modes.el/test/vui-modes-test.el` (раздел Org view, после `vui-modes-org-view-navigation-stays-in-instance`)

**Interfaces:**
- Consumes: `vui-modes-org-view`, `vui-modes-org-view-toggle`, `vui-modes-org-view-next-heading`, `vui-modes-org-view-prev-heading`, text properties `vui-modes-org-heading`/`vui-modes-org-path`.
- Produces: `vui-modes--line-content-position (POSITION)`; `vui-modes--goto-property` и `vui-modes--property-at-point` читают свойства с первой непробельной позиции строки.

- [ ] **Step 1: Write the failing tests**

Insert in `../vui-modes.el/test/vui-modes-test.el` immediately after `vui-modes-org-view-navigation-stays-in-instance` (before `vui-modes-org-view-blank-lines-and-empty`):

```elisp
(ert-deftest vui-modes-org-view-navigation-in-indented-container ()
  (vui-modes-test--with-clean
   (vui-modes-test--with-render
       (vui-vstack :indent 2
        (vui-modes-org-view vui-modes-test--org :key 'o1)
        (vui-modes-org-view "* Other\nother body" :key 'o2))
     (goto-char (point-min))
     (should (search-forward "* One" nil t))
     (goto-char (match-beginning 0))
     (should (vui-modes-org-view-next-heading))
     (should (string-match-p "\\*\\* Child" (vui-modes-test--line)))
     (should (vui-modes-org-view-next-heading))
     (should (string-match-p "\\* Two" (vui-modes-test--line)))
     (should-not (vui-modes-org-view-next-heading))
     (should (vui-modes-org-view-prev-heading))
     (should (string-match-p "\\*\\* Child" (vui-modes-test--line))))))

(ert-deftest vui-modes-org-view-toggle-from-indentation ()
  (vui-modes-test--with-clean
   (vui-modes-test--with-render
       (vui-vstack :indent 2
        (vui-modes-org-view vui-modes-test--org :key 'o1))
     (goto-char (point-min))
     (should (search-forward "* One" nil t))
     (goto-char (line-beginning-position))
     (should (vui-modes-org-view-toggle))
     (vui-flush-sync)
     (should (string-match-p "\\* One …" (buffer-string)))
     (should-not (string-match-p "body1" (buffer-string))))))
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `cd ../vui-modes.el && ./test/run-tests.sh "vui-modes-org-view-.*indent"`

Expected: FAIL — both tests fail (navigation stays on `* One`, toggle returns nil), because properties are read at `line-beginning-position` which is the indent whitespace.

- [ ] **Step 3: Fix the property lookup**

Insert this helper in `../vui-modes.el/vui-modes.el` immediately before `vui-modes--goto-property`:

```elisp
(defun vui-modes--line-content-position (position)
  "Return the first non-whitespace position on the line at POSITION."
  (save-excursion
    (goto-char position)
    (beginning-of-line)
    (skip-chars-forward " \t")
    (point)))
```

Replace `vui-modes--goto-property` with:

```elisp
(defun vui-modes--goto-property (property direction)
  "Move to the nearest line with PROPERTY in DIRECTION, staying in this widget.
Search stays within the keyed widget instance at point; returns non-nil
when point moved."
  (let ((key (vui-key-at (point)))
        (found nil)
        (continue t))
    (when key
      (save-excursion
        (beginning-of-line)
        (while (and (not found) continue
                    (zerop (forward-line direction))
                    (not (eobp)))
          (let ((position (vui-modes--line-content-position (point))))
            (cond
             ((not (equal (vui-key-at position) key))
              (setq continue nil))
             ((get-text-property position property)
              (setq found position))))))
      (when found
        (goto-char found)
        t))))
```

Replace `vui-modes--property-at-point` with:

```elisp
(defun vui-modes--property-at-point (property)
  "Return text PROPERTY on the line at point, or nil."
  (or (get-text-property (point) property)
      (get-text-property (line-beginning-position) property)
      (get-text-property (vui-modes--line-content-position (point))
                         property)))
```

- [ ] **Step 4: Run the focused tests to verify they pass**

Run: `cd ../vui-modes.el && ./test/run-tests.sh "vui-modes-org-view-.*indent"`

Expected: PASS — `Ran 2 tests, 2 results as expected`.

- [ ] **Step 5: Run the sibling full suite and compile gate**

Run:

```sh
cd ../vui-modes.el
./test/run-tests.sh | grep '^Ran'
grep -c '^(ert-deftest' test/vui-modes-test.el
VUI_DIR="${VUI_DIR:-/tmp/vui-el}" emacs --batch -Q -L . -L "$VUI_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile vui-modes.el vui-modes-pkg.el
rm -f *.elc test/*.elc
```

Expected: both counts are 46; byte compilation prints no warnings; `.elc` removed.

- [ ] **Step 6: Commit in the `../vui-modes.el` repository**

Run:

```sh
cd ../vui-modes.el
git add vui-modes.el test/vui-modes-test.el
git commit -m "fix(org-view): read heading properties past container indentation"
```

---

### Task 1: Зависимость `vui-modes` и загрузка в тестах

**Files:**
- Modify: `a2ui.el:7`, `a2ui-core.el:7`, `a2ui-render.el:7`, `a2ui-widgets.el:7`, `a2ui-transport-a2a.el:7`, `a2ui-transport-mcp.el:7`, `a2ui-pkg.el:7` и `define-package`
- Modify: `a2ui-widgets.el` (добавить `(require 'vui-modes)` после `(require 'vui)`)
- Modify: `test/run-tests.sh`
- Test: `test/a2ui-test.el`

**Interfaces:**
- Consumes: пакет `vui-modes` 0.1.0 с `vui-modes-org-view`, `vui-mode-propertize`.
- Produces: `VUI_MODES_DIR` (по умолчанию `../vui-modes.el`), загрузка `vui-modes` во всех прогонах; ERT-тест `a2ui-widget-vui-modes-dependency`.

- [ ] **Step 1: Write the failing test**

Insert a new section in `test/a2ui-test.el` immediately before `;;; Interactive widgets`:

```elisp
;;; Mode widgets

(ert-deftest a2ui-widget-vui-modes-dependency ()
  (require 'vui-modes)
  (should (fboundp 'vui-modes-org-view))
  (should (fboundp 'vui-modes-org-view-map))
  (should (fboundp 'vui-mode-propertize)))
```

- [ ] **Step 2: Run it to verify it fails**

Run: `./test/run-tests.sh "a2ui-widget-vui-modes-dependency"`

Expected: FAIL with `Cannot open load file: No such file or directory, vui-modes` (the runner has no load path for it yet).

- [ ] **Step 3: Add the dependency, require and test runner path**

Change the `Package-Requires` header in all seven files (`a2ui.el`, `a2ui-core.el`, `a2ui-render.el`, `a2ui-widgets.el`, `a2ui-transport-a2a.el`, `a2ui-transport-mcp.el`, `a2ui-pkg.el`) from:

```elisp
;; Package-Requires: ((emacs "29.4") (vui "1.4.0"))
```

to:

```elisp
;; Package-Requires: ((emacs "29.4") (vui "1.4.0") (vui-modes "0.1.0"))
```

In `a2ui-pkg.el`, change the `define-package` dependency list from:

```elisp
  '((emacs "29.4") (vui "1.4.0"))
```

to:

```elisp
  '((emacs "29.4") (vui "1.4.0") (vui-modes "0.1.0"))
```

In `a2ui-widgets.el`, after `(require 'vui)` add:

```elisp
(require 'vui-modes)
```

Replace `test/run-tests.sh` with:

```sh
#!/bin/sh
# Run the ERT suite. Optional argument is an ERT selector: a regexp
# matched against test names, or a test name/substring. Default: all.
set -eu
cd "$(dirname "$0")/.."
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"
if [ ! -f "$VUI_DIR/vui.el" ]; then
  echo "vui.el not found in $VUI_DIR (set VUI_DIR to your vui.el checkout)" >&2
  exit 1
fi
if [ ! -f "$VUI_MODES_DIR/vui-modes.el" ]; then
  echo "vui-modes.el not found in $VUI_MODES_DIR (set VUI_MODES_DIR to your vui-modes.el checkout)" >&2
  exit 1
fi
if [ "$#" -gt 0 ]; then
  A2UI_TEST_SELECTOR="$1" exec emacs --batch -Q -L . -L "$VUI_DIR" -L "$VUI_MODES_DIR" -L test \
    -l ert -l test/a2ui-test.el \
    --eval '(ert-run-tests-batch-and-exit (getenv "A2UI_TEST_SELECTOR"))'
fi
exec emacs --batch -Q -L . -L "$VUI_DIR" -L "$VUI_MODES_DIR" -L test -l ert -l test/a2ui-test.el \
  --eval '(ert-run-tests-batch-and-exit t)'
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `./test/run-tests.sh "a2ui-widget-vui-modes-dependency"`

Expected: PASS — `Ran 1 test, 1 result as expected`.

- [ ] **Step 5: Run the compilation gate and remove byte-compiled files**

Run:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"
emacs --batch -Q -L . -L "$VUI_DIR" -L "$VUI_MODES_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

Expected: no compiler warnings or errors; `.elc` files are removed.

- [ ] **Step 6: Commit**

```sh
git add a2ui.el a2ui-core.el a2ui-render.el a2ui-widgets.el \
  a2ui-transport-a2a.el a2ui-transport-mcp.el a2ui-pkg.el \
  test/run-tests.sh test/a2ui-test.el
git commit -m "feat(deps): depend on vui-modes and load it in the test runner"
```

---

### Task 2: Компонент `OrgView`, интеграционные тесты и документация

**Files:**
- Modify: `a2ui-widgets.el` (добавить раздел `;;;; OrgView` перед `(provide 'a2ui-widgets)`)
- Modify: `test/a2ui-test.el` (дополнить раздел `;;; Mode widgets`, обновить `a2ui-client-capabilities-inline-catalog` и `a2ui-widget-extensions-catalog-isolation`)
- Modify: `README.org`, `AGENTS.md`, `docs/testing.md`

**Interfaces:**
- Consumes: `vui-modes-org-view (TEXT &key keymap key)` и `a2ui-node-string`, `a2ui--widget-key`, `a2ui-register-component`.
- Produces: компонент `OrgView` в `a2ui-catalog-extensions` со схемой `{"type":"object","properties":{"text":{"type":["string","object"]}},"required":["text"]}`; 10 новых ERT-тестов (итого 11 с Task 1).

- [ ] **Step 1: Write the failing tests and update catalog tests**

Insert these helpers and tests in `test/a2ui-test.el` in the `;;; Mode widgets` section, after `a2ui-widget-vui-modes-dependency` (before `;;; Interactive widgets`):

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
      (should (memq 'org-level-1
                    (ensure-list (get-text-property (match-beginning 0)
                                                    'face))))
      (goto-char (point-min))
      (search-forward "** Sub")
      (should (memq 'org-level-2
                    (ensure-list (get-text-property (match-beginning 0)
                                                    'face)))))))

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
      (should-not (get-text-property (match-beginning 0)
                                     'vui-modes-org-path))
      (goto-char (point-min))
      (search-forward "* One")
      (should (equal (get-text-property (match-beginning 0)
                                        'vui-modes-org-path)
                     '(0)))
      (should (= (get-text-property (match-beginning 0)
                                    'vui-modes-org-heading)
                 1))
      (goto-char (point-min))
      (search-forward "body one")
      (should (equal (get-text-property (match-beginning 0)
                                        'vui-modes-org-path)
                     '(0)))
      (should-not (get-text-property (match-beginning 0)
                                     'vui-modes-org-heading))
      (goto-char (point-min))
      (search-forward "** Sub")
      (should (equal (get-text-property (match-beginning 0)
                                        'vui-modes-org-path)
                     '(0 0)))
      (should (= (get-text-property (match-beginning 0)
                                    'vui-modes-org-heading)
                 2)))))

(ert-deftest a2ui-widget-org-view-folds-heading-with-tab ()
  (let* ((result (a2ui-test--org-view-surface
                  "intro\n* One\nbody one\n* Two\nbody two"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (let ((before (a2ui--surface-data surface))
            (dispatched nil))
        (goto-char (point-min))
        (search-forward "* One")
        (goto-char (match-beginning 0))
        (cl-letf (((symbol-function 'a2ui-dispatch-action)
                   (lambda (&rest _)
                     (setq dispatched t)
                     nil)))
          (call-interactively (key-binding (kbd "TAB")))
          (vui-flush-sync))
        (should (string-match-p "intro" (buffer-string)))
        (should (string-match-p "\\* One …" (buffer-string)))
        (should-not (string-match-p "body one" (buffer-string)))
        (should (string-match-p "body two" (buffer-string)))
        (should-not dispatched)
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
                          (a2ui-json-serialize
                           "* One\nbody\n** Sub\nsub body\n* Two\nbody two")
                          (a2ui-json-serialize
                           "* Next widget\nnext body"))))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "* One")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p
               "\\*\\* Sub"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position))))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p
               "\\* Two"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position))))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p
               "\\* Two"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position))))
      (call-interactively (key-binding (kbd "p")))
      (should (string-match-p
               "\\*\\* Sub"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position)))))))

(ert-deftest a2ui-widget-org-view-keymap-keeps-base-keys ()
  (let* ((result (a2ui-test--org-view-surface "* Heading\nbody"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "* Heading")
      (goto-char (match-beginning 0))
      (should (eq (key-binding (kbd "TAB")) 'vui-modes-org-view-toggle))
      (should (eq (key-binding (kbd "<tab>")) 'vui-modes-org-view-toggle))
      (should (eq (key-binding (kbd "n"))
                  'vui-modes-org-view-next-heading))
      (should (eq (key-binding (kbd "p"))
                  'vui-modes-org-view-prev-heading))
      (should (eq (key-binding (kbd "q")) 'vui-quit))
      (should (eq (key-binding (kbd "g")) 'a2ui--refresh-or-insert))
      (should-not (lookup-key (get-char-property (point) 'keymap)
                              (kbd "C-c"))))))

(ert-deftest a2ui-widget-org-view-empty-text-renders-nothing ()
  (let* ((result (a2ui-test--org-view-surface "  \n  "))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "── \\[s\\] ──" (buffer-string)))
      (should-not (string-match-p "invalid\\|unknown" (buffer-string))))))

(ert-deftest a2ui-widget-org-view-works-without-org-modern ()
  (let* ((vui-modes-org-modern nil)
         (result (a2ui-test--org-view-surface
                  "* One\nbody one\n* Two\nbody two"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "\\* One" (buffer-string)))
      (goto-char (point-min))
      (search-forward "* One")
      (should (memq 'org-level-1
                    (ensure-list (get-text-property (match-beginning 0)
                                                    'face))))
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "TAB")))
      (vui-flush-sync)
      (should-not (string-match-p "body one" (buffer-string)))
      (should (string-match-p "body two" (buffer-string))))))
```

In `a2ui-client-capabilities-inline-catalog`, replace:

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

Expected: FAIL — all ten tests fail because component `OrgView` is not registered (the rendered surface reports an unknown component and the validation test reports a different marker).

Run: `./test/run-tests.sh "a2ui-widget-extensions-catalog-isolation"`

Expected: FAIL — `OrgView` missing from `a2ui-list-components a2ui-catalog-extensions` and catalog not inline-advertised.

Run: `./test/run-tests.sh "a2ui-client-capabilities-inline-catalog"`

Expected: PASS — the `catalogId` lookup change is order-independent and should already pass.

- [ ] **Step 3: Register the OrgView component**

Insert this block in `a2ui-widgets.el` immediately before `(provide 'a2ui-widgets)`:

```elisp
;;;; OrgView

(a2ui-register-component
 "OrgView"
 (lambda (node context surface)
   (vui-modes-org-view (a2ui-node-string node "text" context surface)
                       :key (a2ui--widget-key 'org-view)))
 :catalog a2ui-catalog-extensions
 :schema (a2ui-json-parse
          "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":[\"string\",\"object\"]}},\"required\":[\"text\"]}"))
```

- [ ] **Step 4: Update documentation and test counts**

In `README.org`, in Requirements, after the `vui.el` line add:

```org
- =vui-modes.el= 0.1.0 (declared in =Package-Requires=).
```

In `README.org`, replace:

```org
- =Badge=, =Progress= and =CodeBlock= are extensions, not part of the
  standard catalog.
```

with:

```org
- =Badge=, =Progress=, =CodeBlock= and =OrgView= are extensions, not
  part of the standard catalog.  =OrgView= renders Org markup read-only
  through =vui-modes= (with =org-mode= highlighting, =org-modern= when
  installed, and =TAB= heading folding); it reads only the data model,
  never files.
```

In `README.org`, replace:

```org
The runner loads =vui.el= from =VUI_DIR= (default =/tmp/vui-el=).  See
```

with:

```org
The runner loads =vui.el= from =VUI_DIR= (default =/tmp/vui-el=) and
=vui-modes.el= from =VUI_MODES_DIR= (default =../vui-modes.el=).  See
```

In `AGENTS.md`, after the `vui.el` environment bullet add:

```markdown
- `vui-modes.el` **0.1.0** is a `Package-Requires` dependency. Batch tests
  and the compile gate load it from a checkout at `$VUI_MODES_DIR` (default
  `../vui-modes.el`); set `VUI_MODES_DIR` to your own checkout if it lives
  elsewhere.
```

In `AGENTS.md`, replace `# Unit tests (307 tests, offline, no process or socket except the one` with `# Unit tests (318 tests, offline, no process or socket except the one`.

In `AGENTS.md`, replace the compile gate block:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
emacs --batch -Q -L . -L "$VUI_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

with:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"
emacs --batch -Q -L . -L "$VUI_DIR" -L "$VUI_MODES_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

In `AGENTS.md`, replace:

```markdown
  do not add a new dependency: the package targets Emacs built-ins,
  `vui.el` 1.4.0, and `curl`.
```

with:

```markdown
  do not add a new dependency: the package targets Emacs built-ins,
  `vui.el` 1.4.0, `vui-modes.el` 0.1.0, and `curl`.
```

In `docs/testing.md`, replace:

```markdown
Everything below runs on GNU Emacs 29.4 or newer with `vui.el` 1.4.0, the
system `curl` binary, and no other third-party Emacs packages.
```

with:

```markdown
Everything below runs on GNU Emacs 29.4 or newer with `vui.el` 1.4.0,
`vui-modes.el` 0.1.0, the system `curl` binary, and no other third-party
Emacs packages.
```

In `docs/testing.md`, replace:

```markdown
The runner loads `vui.el` from `$VUI_DIR`, defaulting to `/tmp/vui-el`,
and exits 1 with an error if `vui.el` is missing. Point it at your
checkout when it lives elsewhere:

```sh
VUI_DIR=/path/to/vui-el ./test/run-tests.sh
```
```

with:

```markdown
The runner loads `vui.el` from `$VUI_DIR`, defaulting to `/tmp/vui-el`,
and `vui-modes.el` from `$VUI_MODES_DIR`, defaulting to
`../vui-modes.el`, and exits 1 with an error if either is missing. Point
them at your checkouts when they live elsewhere:

```sh
VUI_DIR=/path/to/vui-el VUI_MODES_DIR=/path/to/vui-modes.el ./test/run-tests.sh
```
```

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
(`a2ui-validation-*`), OrgView (`a2ui-widget-org-view-*`,
`a2ui-widget-vui-modes-dependency`), and frame logging
(`a2ui-.*-logs-.*-frame`). The suite reports 318 tests, and
`grep -c '^(ert-deftest' test/a2ui-test.el` is 318.
```

In `docs/testing.md`, replace the compile gate block:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
emacs --batch -Q -L . -L "$VUI_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

with:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"
emacs --batch -Q -L . -L "$VUI_DIR" -L "$VUI_MODES_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

In `docs/testing.md`, replace:

```markdown
The gate also needs `vui.el` on the load path through `VUI_DIR` (default
`/tmp/vui-el`). Exit status 0 with no output is the pass condition: the
```

with:

```markdown
The gate also needs `vui.el` on the load path through `VUI_DIR` (default
`/tmp/vui-el`) and `vui-modes.el` through `VUI_MODES_DIR` (default
`../vui-modes.el`). Exit status 0 with no output is the pass condition: the
```

- [ ] **Step 5: Run the focused tests**

Run: `./test/run-tests.sh "a2ui-widget-org-view"`

Expected: PASS — `Ran 10 tests, 10 results as expected`.

Run: `./test/run-tests.sh "a2ui-widget-vui-modes-dependency"`

Expected: PASS — `Ran 1 test, 1 result as expected`.

Run: `./test/run-tests.sh "a2ui-widget-extensions-catalog-isolation"`

Expected: PASS.

Run: `./test/run-tests.sh "a2ui-client-capabilities-inline-catalog"`

Expected: PASS.

- [ ] **Step 6: Run the full suite, verify the count and run the compile gate**

Run:

```sh
./test/run-tests.sh | grep '^Ran'
grep -c '^(ert-deftest' test/a2ui-test.el
```

Expected: both show `318` (the first line reads `Ran 318 tests...`; no unexpected results).

Then run:

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"
emacs --batch -Q -L . -L "$VUI_DIR" -L "$VUI_MODES_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

Expected: no compiler warnings or errors; `.elc` files are removed.

- [ ] **Step 7: Commit**

```sh
git add a2ui-widgets.el test/a2ui-test.el README.org AGENTS.md docs/testing.md
git commit -m "feat(widgets): add OrgView adapter over vui-modes"
```
