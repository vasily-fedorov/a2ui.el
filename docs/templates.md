# Templates: instance identity

Status: fixed.  A template instance is identified by the three-element
instance key `(ID CONTEXT CONTAINER-KEY)`: ID is the component id string,
CONTEXT is the iterator path or nil, and CONTAINER-KEY is the enclosing
node's instance key or nil at the root.  VUI mounts each instance under
the reconciliation key `(a2ui SURFACE-ID GENERATION INSTANCE-KEY)`: the
surface id and generation wrap the instance key, so every rendered
appearance of a template component is distinct and a recreated surface
never reuses old component state.  Every lookup that has to reach one
item uses the iterator context.  This file began as the tracked record of
a measured defect; it now records the delivered fix, the numbers that
closed it, and the tests that keep it closed.

## 1. What a template is

A `List` or `Row` may carry its children as a template instead of a
static list: `{"componentId":"row","path":"/items"}`.  One component
description is rendered once per element of the data array.
`a2ui--child-template` parses both the v0.8 `{"template":{...}}` form and
the v0.9+ `{"componentId":..., "path":...}` form.  `a2ui-render-children`
handles both explicit child lists and templates: it resolves the array
path, records it in `a2ui--surface-templates` under the container's
instance key, and calls `a2ui-render-child` per index with a context path
like `/items/1`.

The design spec already promised this.  The standard catalog table in
`docs/superpowers/specs/2026-12-12-a2ui-el-design.md` says `List`
supports `explicitList`/`array` and `template`/`object`, a relative
`context-path` and `@index`.  R15 was therefore an unimplemented spec
promise, not a new feature request.

## 2. Why template instances are keyed by iterator path

A component id is unique in the component map, but a template renders
that one description once per array element.  Keying those appearances
by the bare id would collapse them: VUI reconciliation, field state and
lookups would all see one instance instead of three, and updates to one
item could not target it.

Relative bindings have the same problem.  The row carries
`{"path":"name"}`.  Resolved with no context it names `/name`, not
`/items/1/name`, so a data update at `/items/1/name` matches nothing and
the new value never appears.  The iterator path is therefore part of both
the instance key and the lookup context.

The measured behaviour, before and after (the probe in section 6 is the
current form of this script): before the fix, one component id produced
one appearance covering only the last item, and `updateDataModel` on
`/items/1/name` left the buffer showing `beta`; relative bindings for
`/items/1/name` returned `nil`.  On the current tree all three items
render, each instance has its own iterator context, and the update
reaches row 1.

Isolation is measured, not inferred: updating `/items/1/name` changes
row 1 to `BETA2` while rows 0 and 2 keep `alpha` and `gamma`.  Typing in
a field inside one row writes to that row's instance path; a sibling data
update leaves the field's VUI key, its value and point in place.

### The "resurrected components" claim is retracted (P5)

An earlier record listed "resurrected components" as a third symptom.
That claim is retracted.  Measurement shows `updateComponents` merges
by id and never deletes an absent component, so nothing can resurrect.
This is a corrected error, not a limitation.  P5 keeps checking it:
sending `updateComponents` without `row` leaves the component in the
tree.

## 3. The delivered keys

The instance key is `(ID CONTEXT CONTAINER-KEY)`: ID is the component id
string, CONTEXT is the iterator path or nil, and CONTAINER-KEY is the
instance key of the enclosing node or nil at the root.
`a2ui--instance-key` takes `(id &optional context container)` and
normalizes either a bare id or an existing key, so every entry point
accepts both.  Helpers `a2ui--instance-context` and
`a2ui--instance-container` read the second and third elements.  The root
static node is `(id nil nil)`; a non-root static node is
`(id nil CONTAINER-KEY)`, where CONTAINER-KEY is the key of its enclosing
node (the children `a` and `b` of `root` are keyed
`("a" nil ("root" nil nil))` and `("b" nil ("root" nil nil))`).

CONTAINER-KEY is what separates two different template containers that
share the same child id and array path: two `List`s both templated on
`{"componentId":"row","path":"/items"}` used to collide on one key, and
now each appearance gets its own instance key even across containers.

The VUI reconciliation key is
`(a2ui SURFACE-ID GENERATION INSTANCE-KEY)`, built by `a2ui--full-key`.
The surface component itself is keyed `(a2ui-surface SURFACE-ID
GENERATION)`; the generation counter lives on the connection and
increments whenever a surface id is recreated, so old component state is
not reused.  Inside a node, `a2ui--widget-key` appends a widget slot to
the node's full key, scoping fields and buttons to that instance.

The surface struct records two supporting maps:

- `a2ui--surface-rendered` holds every instance key rendered on the
  surface; `a2ui--referencing-instances` scans it to find which instances
  bindings answer a changed pointer.
- `a2ui--surface-templates` maps a template container's instance key to
  its resolved array path.

Both maps are cleared at the start of each `a2ui-surface` render and
rebuilt as the VUI tree renders.

## 4. The functions as delivered

The key and context run through these functions; the list replaces the
earlier coupled-change list and carries no line numbers, which drift.

Instance keys and lookup:

- `a2ui--instance-key` builds or normalizes the three-element key
  `(ID CONTEXT CONTAINER-KEY)` from an id, context and container.
- `a2ui--instance-context` and `a2ui--instance-container` read the
  iterator path and the container key.
- `a2ui--collect-bindings` records each binding as `(ptr . context)`,
  resolving the pointer against the instance context so relative
  bindings match the right item.
- `a2ui--referencing-instances` scans `a2ui--surface-rendered`, resolves
  each instance's bindings with its context, and returns the matching
  instance keys sorted by printed key.  A component with no recorded
  instance answers as its static key from `a2ui--instance-key`.
- `a2ui-bindings-referencing` keeps returning component ids and adds the
  ids of the matching instances.
- `a2ui--bound-path` resolves a relative binding against the instance
  context, which is what makes a field write target `/items/1/name`
  instead of `/name`.

Rendering:

- `a2ui--full-key` wraps a surface's id, generation and instance key as
  the VUI reconciliation key.
- `a2ui--widget-key` appends a widget slot to the current node's full
  key.
- `a2ui-render-child` computes the instance key from the child id,
  context path and parent node key, builds the full VUI key, records the
  instance in `a2ui--surface-rendered` and returns a keyed `a2ui-node`
  component.
- `a2ui-render-children` handles explicit children and templates.  For a
  template it resolves the array path once with `a2ui--resolve-path`,
  records it in `a2ui--surface-templates` for the container key, and
  builds each child context as `(concat (or resolved "") "/" index)`.
  `(concat (or resolved "") ...)` keeps a nil template path from
  producing the literal `"nil/0"`.
- `a2ui-surface` re-renders only when its revision changes and clears the
  rendered/template maps before rebuilding the body.
- `a2ui-node` binds the current node key, full key and context path
  around the registered renderer call.
- `a2ui--surface-at-point` in `a2ui.el` reads `(vui-key-at (point))` and
  extracts the surface id from the `(a2ui SURFACE-ID GENERATION
  INSTANCE-KEY)` key, falling back to the first surface for unkeyed
  chrome.

Surface revisions and writes:

- `a2ui--surface-touch` bumps a surface's revision; component and data
  changes call it so VUI re-renders the affected surface.
- `a2ui-write-value` sets a data-model value, touches the surface and
  requests a redraw through `a2ui--request-redraw-function`, which is
  wired to the VUI tick in `a2ui--request-redraw`.

## 5. Field state and sibling writes

Controlled fields read their value through the node helpers and write
through `a2ui-write-value`.  Because each node is keyed by its instance
key, a data update to one row changes that row's subtree and leaves a
sibling row's VUI field key, text and point untouched.  A Slider's
buttons close over the surface and context and write through the same
helper, so its readout updates without rebuilding a TextField bound to
the same path.

The tests that defend this are
`a2ui-widget-slider-repaints-readout-at-point`,
`a2ui-widget-slider-and-text-field-share-a-path`,
`a2ui-render-partial-redraw-keeps-field-live`,
`a2ui-widget-text-field-keeps-point-when-sibling-repaints`,
`a2ui-render-removed-field-keeps-editing-live`,
`a2ui-widget-text-field-is-controlled-from-model` and the template focus
test `a2ui-template-focus-survives-sibling-patch`.

## 6. How to check it

Save as `/tmp/doc-probe.el` and run
`emacs --batch -Q -L . -L "${VUI_DIR:-/tmp/vui-el}" -l /tmp/doc-probe.el`
from the repository root.  P2 reads the rendered-instance table by key: it
collects the keys whose car is `"row"`, sorts them by iterator path through
`a2ui--instance-context`, and prints each key's path and container (via
`a2ui--instance-container`).  A bare-id lookup would print one entry and
miss item 1.

```elisp
;;; doc-probe.el --- check the List template instance identity -*- lexical-binding: t -*-
(setq a2ui--render-synchronously t)
(require 'a2ui)

(let* ((conn (a2ui--make-connection
              :name "r15" :kind 'file :version "v1.0" :state 'ready))
       (buf (a2ui--buffer-create conn)))
  (cl-labels
      ((feed (json)
         (a2ui-apply-result
          conn (a2ui-handle-message conn (a2ui-json-parse json)))
         (with-current-buffer buf (a2ui--flush conn)))
       (body ()
         (with-current-buffer buf
           (buffer-substring-no-properties (point-min) (point-max))))
       (surface () (a2ui--surface-get conn "s"))
       (row-keys ()
         (let (result)
           (maphash (lambda (key _value)
                      (when (equal (car key) "row")
                        (push key result)))
                    (a2ui--surface-rendered (surface)))
           (sort result
                 (lambda (a b)
                   (let ((ca (a2ui--instance-context a))
                         (cb (a2ui--instance-context b)))
                     (or (string< (or ca "") (or cb ""))
                         (and (equal ca cb)
                              (string< (format "%S" a) (format "%S" b))))))))))
    (feed "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"root\":\"root\"}}")
    ;; Data first: the template renders from the array when components
    ;; arrive; a later data-only update is the interesting case.
    (feed "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items\",\"value\":[{\"name\":\"alpha\"},{\"name\":\"beta\"},{\"name\":\"gamma\"}]}}")
    (feed "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]}}")
    (let ((keys (row-keys)))
      (message "P1 three-instances-render: alpha=%s beta=%s gamma=%s"
               (if (string-match-p "alpha" (body)) "y" "n")
               (if (string-match-p "beta" (body)) "y" "n")
               (if (string-match-p "gamma" (body)) "y" "n"))
      (message "P2 rendered-for-row=%d paths=%S containers=%S"
               (length keys)
               (mapcar #'a2ui--instance-context keys)
               (mapcar #'a2ui--instance-container keys))
      (message "P2 full-key=%S" (a2ui--full-key (surface) (car keys))))
    (feed "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items/1/name\",\"value\":\"BETA2\"}}")
    (message "P3 after-updateDataModel(/items/1/name): BETA2=%s beta-still=%s"
             (if (string-match-p "BETA2" (body)) "yes" "NO")
             (if (string-match-p "beta" (body)) "yes" "no"))
    (message "P4 bindings-referencing(/items/1/name)=%S instances=%S"
             (a2ui-bindings-referencing (surface) "/items/1/name")
             (a2ui--referencing-instances (surface) "/items/1/name"))
    (feed "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}}]}}")
    (message "P5 updateComponents-without-row: row-still-in-tree=%s"
             (if (gethash "row" (a2ui--surface-components (surface))) "yes" "no"))))
```

Expected output, byte for byte:

```
P1 three-instances-render: alpha=y beta=y gamma=y
P2 rendered-for-row=3 paths=("/items/0" "/items/1" "/items/2") containers=(("list" nil ("root" nil nil)) ("list" nil ("root" nil nil)) ("list" nil ("root" nil nil)))
P2 full-key=(a2ui "s" 1 ("row" "/items/0" ("list" nil ("root" nil nil))))
P3 after-updateDataModel(/items/1/name): BETA2=yes beta-still=yes
P4 bindings-referencing(/items/1/name)=("row") instances=(("row" "/items/1" ("list" nil ("root" nil nil))))
P5 updateComponents-without-row: row-still-in-tree=yes
```

## 7. Delivered acceptance

The acceptance list is now the delivered record.  All of it holds on
the current tree.

1. P2 reports three rendered instances, one per iterator path, with the
   list instance key as the container.
2. P3 reports `BETA2=yes` and keeps the sibling values.
3. P4 reports the public id `("row")` and the instance
   `(("row" "/items/1" ("list" nil ("root" nil nil))))`.
4. The suite reports `Ran 288 tests, 288 results as expected, 0
   unexpected`, and `grep -c '^(ert-deftest' test/a2ui-test.el` is
   `288`.
5. The compile gate is clean, with zero warnings.
6. Nine ERT tests defend the invariant:
   - `a2ui-template-renders-per-item`
   - `a2ui-template-nested-relative-paths`
   - `a2ui-static-node-update-by-id`
   - `a2ui-template-data-update-patches-one-instance`
   - `a2ui-template-array-grow-shrink`
   - `a2ui-template-bindings-referencing-names-instance-child`
   - `a2ui-template-focus-survives-sibling-patch`
   - `a2ui-template-two-containers-share-template`
   - `a2ui-render-replacing-template-container`

## 8. Where the record lives

The execution plan is `.omo/plans/a2ui-r15-templates.md`, which the
repository's `.gitignore` excludes.  A tracked copy is
`docs/superpowers/plans/2026-12-13-a2ui-r15-templates.md`, and the
design spec is
`docs/superpowers/specs/2026-12-12-a2ui-el-design.md`.  This document
is the short tracked record of the measurement, the fix and the
tests.
