# Templates: instance identity (R15)

Status: fixed. The invariant is the three-element key
`(ID CONTEXT CONTAINER-KEY)`: ID is the component id string, CONTEXT
is the iterator path or nil, and CONTAINER-KEY is the key of the
enclosing node or nil at the root. Every rendered appearance of a
template component owns one region, and every lookup that has to reach
one item uses that key. This file began as the tracked record of a
measured defect; it now records the delivered fix, the numbers that
closed it, and the tests that keep it closed.

## 1. What a template is

A `List` or `Row` may carry its children as a template instead of a
static list: `{"componentId":"row","path":"/items"}`. One component
description is rendered once per element of the data array.
`a2ui--child-template` parses both the v0.8 `{"template":{...}}` form
and the v0.9+ `{"componentId":..., "path":...}` form.
`a2ui--render-children` (used by `List`) and
`a2ui--render-inline-children` (used by horizontal `List` and `Row`)
walk the array and call `a2ui-render-child` per index with a context
path like `/items/1`.

The design spec already promised this. The standard catalog table in
`docs/superpowers/specs/2026-12-12-a2ui-el-design.md` says `List`
supports `explicitList`/`array` and `template`/`object`, a relative
`context-path` and `@index`. R15 was therefore an unimplemented spec
promise, not a new feature request.

## 2. The measured symptoms, before and after

Reproduced against `catalogId "c"`, a `Column` -> `List` (template
`{"componentId":"row","path":"/items"}`, data `items` =
`[{name:"alpha"},{name:"beta"},{name:"gamma"}]`) -> `Text` child `row`
with `{"path":"name"}`. The probe in section 6 is the current form of
this script.

Before the fix, at `eb064c7`:

```
P1 three-instances-render: alpha=y beta=y gamma=y
P2 regions-for-row=ONE covers="gamma"
P3 after-updateDataModel(/items/1/name): BETA2=NO beta-still=yes
P4 bindings-referencing(/items/1/name)=nil
P5 updateComponents-without-row: row-still-in-tree=yes
```

On the current tree:

```
P1 three-instances-render: alpha=y beta=y gamma=y
P2 regions-for-row=3 paths=("/items/0" "/items/1" "/items/2") containers=(("list" nil ("root" nil nil)) ("list" nil ("root" nil nil)) ("list" nil ("root" nil nil))) covers=("alpha" "beta" "gamma")
P3 after-updateDataModel(/items/1/name): BETA2=yes beta-still=yes
P4 bindings-referencing(/items/1/name)=("row") instances=(("row" "/items/1" ("list" nil ("root" nil nil))))
P5 updateComponents-without-row: row-still-in-tree=yes
```

### The first render was already correct (P1)

All three items appeared. Rendering a template was not the defect.

### Regions collapsed on one id (P2)

`a2ui--render-node` ended with `(puthash id ...)` into the region
table. The same id was rendered three times, so the third write won
and the single recorded region covered the last instance only. Patching,
focus restore and repair by id therefore all targeted the last row;
the first and second instances never patched in place.

The node now records the key `(ID CONTEXT CONTAINER-KEY)` (the row's
container is the `List` instance `("list" nil ("root" nil nil))`), so
the same probe finds three keys and each region covers exactly its own
item: `/items/0` covers `alpha`, `/items/1` covers `beta`, `/items/2`
covers `gamma`.

### Relative bindings never matched (P3, P4)

The node carried `{"path":"name"}`. The old lookup called
`a2ui--collect-bindings` with a nil context, so the binding `name`
resolved to `/name`; comparing that against the absolute changed
pointer `/items/1/name` returned `nil`. Nothing was patched and the new
value never appeared.

The lookup now collects bindings with the instance path as context.
A change at `/items/1/name` names
`("row" "/items/1" ("list" nil ("root" nil nil)))`, the public lookup
still returns the component id `("row")`, and the buffer shows `BETA2`.

### Isolation was measured, not inferred

After the update to `/items/1/name`, the region markers of rows 0 and
2 were the same `eq` objects as before the update: neither row was
re-rendered. Row 1's text was exactly `"BETA2"`.

### Focus survived a sibling write

Typing `XY` in row 1 set `/items/1/name` to `"XYbeta"` and left
`/items/0/name` as `"alpha"`. A write to `/items/2/name` then left the
same field object in place, with its value `"XYbeta"`, point still in
row 1; typing continued to `"XYZbeta"`.

### The "resurrected components" claim is retracted (P5)

An earlier record listed "resurrected components" as a third symptom.
That claim is retracted. Measurement shows `updateComponents` merges
by id and never deletes an absent component, so nothing can resurrect.
This is a corrected error, not a limitation. P5 keeps checking it:
sending `updateComponents` without `row` leaves the component in the
tree.

## 3. The delivered key

The key is `(ID CONTEXT CONTAINER-KEY)`: ID is the component id string,
CONTEXT is the iterator path or nil, and CONTAINER-KEY is the key of
the enclosing node or nil at the root. `a2ui--instance-key` takes
`(id &optional context container)` and normalizes either a bare id or
an existing key, so every entry point accepts both. Helpers
`a2ui--instance-context` and `a2ui--instance-container` read the
second and third elements. The root static node is `(id nil nil)`; a
non-root static node is `(id nil CONTAINER-KEY)`, where CONTAINER-KEY is
the key of its enclosing node (the children `a` and `b` of `root` are
keyed `("a" nil ("root" nil nil))` and `("b" nil ("root" nil nil))`).
Either way the ordinary, non-template surface stays reachable by bare
id exactly as before.

CONTAINER-KEY is what separates two different template containers that
share the same child id and array path: two `List`s both templated on
`{"componentId":"row","path":"/items"}` used to collide on one region
key, and now each appearance gets its own region even across
containers.

Two text properties carry the identity:

- `a2ui-node` holds the bare component id. It is unchanged, and code
  that only needs a component id keeps working.
- `a2ui-instance` holds the instance key.

`a2ui--tag-node` walks the node span by `next-single-property-change`
on `a2ui-node` and writes both properties over the same spans. It
writes `a2ui-instance` only where `a2ui-node` is absent; putting the
key over the whole `start`..`end` range would overwrite an inner
node's key with its parent's and break focus, slider repaint and
typed-text protection.

The surface struct records two supporting maps:

- `instance-parents` maps an instance key to its parent's key, which
  makes ancestor repair and descendant purge exact for nested
  templates.
- `templates` maps a container key to its resolved array path, which
  is what the container-repaint rule consults.

## 4. The functions as delivered

The key runs through these functions; the list replaces the earlier
coupled-change list and carries no line numbers, which drift.

Normalization and tagging:

- `a2ui--instance-key` builds or normalizes the three-element key
  `(ID CONTEXT CONTAINER-KEY)` from an id, context and container.
- `a2ui--instance-context` and `a2ui--instance-container` read the
  iterator path and the container key.
- `a2ui--tag-node` writes `a2ui-node` and `a2ui-instance` in lockstep.

Rendering:

- `a2ui--render-node` computes the key, records the parent, renders
  under the key, tags with `(id key)` and stores the region under the
  key.
- `a2ui--render-children` resolves the array path once, records it in
  `templates` for the container, and builds each child context from
  the resolved path. `(concat (or resolved "") ...)` keeps a nil
  template path from producing the literal `"nil/0"`.
- `a2ui--render-inline-children` does the same for the inline widget
  path.

Regions, focus and patching:

- `a2ui--resolve-instance` maps a bare id to the first rendered
  instance by smallest start and then full key text; a recorded exact
  key wins.
- `a2ui--node-region` looks a region up by key, accepting a bare id.
- `a2ui--save-focus` reads `a2ui-instance` at point (then
  `a2ui-node`), falls back to the smallest recorded region containing
  point, ignores regions with dead markers, and returns `(key . offset)`.
- `a2ui--restore-focus` looks the region up by key and restores the
  offset clamped to the region end.
- `a2ui--instance-ancestors` normalizes its cycle seed and walks
  `instance-parents` nearest first, stopping on a cycle.
- `a2ui--repair-region-ends` grows the instance's own region and its
  ancestors' ends after a patch.
- `a2ui--purge-descendant-instances` normalizes its key and forgets
  every instance below a patched key from `regions`,
  `instance-parents` and `templates`; a removed item leaves no phantom
  behind.
- `a2ui--patch-node` accepts a key or a bare id, deletes the recorded
  region, resets widget state, clears the patched key from `templates`,
  purges descendants, re-binds the container as its parent and
  re-renders the node at that key.
- `a2ui--instance-keys`, `a2ui--dirty-instance-keys`,
  `a2ui--instance-ancestor-p`, `a2ui--instance-roots` and
  `a2ui--instance-keys-by-region` expand dirty ids to keys, drop keys
  that have an ancestor in the same set, and order the survivors by
  region start with full-key tie-breaks.
- `a2ui--template-containers` adds a container key when a changed path
  is equal to or an ancestor of that template's array path.

Matching and widget lookup:

- `a2ui--referencing-instances` returns instance keys whose bindings
  answer a pointer, resolving relative bindings against the instance
  path, with full-key tie-breaks.
- `a2ui-bindings-referencing` keeps returning component ids and adds
  the ids of the matching instances, using `a2ui--binding-matches-p`.
- `a2ui--collect-bindings` records each binding as `(ptr . context)`,
  which is what makes the relative match possible.
- `a2ui--node-containing-point` returns the instance key at point,
  with the smallest-region fallback.
- `a2ui--write-path` iterates the matching instances and skips the
  active key unless a force names it; the force comparison is
  normalized, plus a bare-string branch.
- `a2ui--bound-path` resolves a relative binding against the instance
  context.
- `a2ui--surface-at-point` finds a surface through `a2ui-instance`,
  with a bare-id region-scan fallback.

## 5. Why the two earlier fixes still hold

`56dc977` ("delete dead field overlays and scope the slider refresh")
paid for two behaviours. First, patching a node that contains a live
field must delete the destroyed field's overlay stub, or the next
`widget-setup` inverts the fresh field's markers. That reset is
unchanged. Second, the Slider's force must name one node, not every
node bound to the shared path, or the TextField being edited is
rebuilt. The force is now an instance key that the Slider closes over
at render time, because its `:action` runs at click time when
`a2ui--current-instance` is no longer bound; `a2ui--write-path`
compares key to key and repaints only that instance.

The tests that defend this are
`a2ui-widget-slider-repaints-readout-at-point`,
`a2ui-widget-slider-and-text-field-share-a-path`,
`a2ui-render-patch-keeps-field-markers-ordered` and the new
`a2ui-template-focus-survives-sibling-patch`.

`9c8e917` ("find the edited field from the recorded regions") added
the smallest-region fallback because typed characters carry no
`a2ui-node` property while the caret sits in them. The fallback is
still there in `a2ui--node-containing-point`, now over a key-indexed
region table, and `a2ui--surface-at-point` keeps its bare-id scan for
text left from an older render.

The tests that defend this are
`a2ui-widget-text-field-keeps-typed-text-when-sibling-writes`,
`a2ui-widget-node-containing-point-falls-back-to-regions` (which now
expects `(a2ui--instance-key "root")`, the three-element static key
`("root" nil nil)`) and the template focus test above.

## 6. How to check it

Save as `/tmp/doc-probe.el` and run
`emacs --batch -Q -L . -l /tmp/doc-probe.el` from the repository
root. P2 reads the region table by key: it collects the keys whose car
is `"row"`, sorts them by iterator path through
`a2ui--instance-context`, and prints each key's path, container (via
`a2ui--instance-container`) and covered text. A bare-id lookup would
print `NONE`, which is what the old probe did.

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
           (maphash (lambda (key _region)
                      (when (equal (car key) "row")
                        (push key result)))
                    (a2ui--surface-regions (surface)))
           (sort result
                 (lambda (a b)
                   (let ((ca (a2ui--instance-context a))
                         (cb (a2ui--instance-context b)))
                     (or (string< (or ca "") (or cb ""))
                         (and (equal ca cb)
                              (string< (format "%S" a) (format "%S" b)))))))))
       (covers (keys)
         (mapcar (lambda (key)
                   (let ((region (gethash key (a2ui--surface-regions (surface)))))
                     (with-current-buffer buf
                       (string-trim
                        (buffer-substring-no-properties
                         (car region) (cdr region))))))
                 keys)))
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
      (message "P2 regions-for-row=%d paths=%S containers=%S covers=%S"
               (length keys)
               (mapcar #'a2ui--instance-context keys)
               (mapcar #'a2ui--instance-container keys)
               (covers keys)))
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
P2 regions-for-row=3 paths=("/items/0" "/items/1" "/items/2") containers=(("list" nil ("root" nil nil)) ("list" nil ("root" nil nil)) ("list" nil ("root" nil nil))) covers=("alpha" "beta" "gamma")
P3 after-updateDataModel(/items/1/name): BETA2=yes beta-still=yes
P4 bindings-referencing(/items/1/name)=("row") instances=(("row" "/items/1" ("list" nil ("root" nil nil))))
P5 updateComponents-without-row: row-still-in-tree=yes
```

## 7. Delivered acceptance

The acceptance list is now the delivered record. All of it holds on
the current tree.

1. P2 reports three regions, one per instance, each covering exactly
   its own item.
2. P3 reports `BETA2=yes`.
3. P4 reports the public id `("row")` and the instance
   `(("row" "/items/1" ("list" nil ("root" nil nil))))`.
4. The suite reports `Ran 240 tests, 240 results as expected, 0
   unexpected`, and `grep -c '^(ert-deftest' test/a2ui-test.el` is
   `240`. The baseline before this work was 230.
5. The compile gate is clean, with zero warnings.
6. Ten new ERT tests defend the invariant:
   - `a2ui-template-instance-regions`
   - `a2ui-static-region-addressable-by-id`
   - `a2ui-template-nested-relative-paths`
   - `a2ui-template-data-update-patches-one-instance`
   - `a2ui-template-array-grow-shrink`
   - `a2ui-template-bindings-referencing-names-instance-child`
   - `a2ui-template-focus-survives-sibling-patch`
   - `a2ui-template-two-containers-share-template`
   - `a2ui-patch-clears-stale-template-record`
   - `a2ui-save-focus-ignores-dead-marker-region`

## 8. Where the record lives

The execution plan is `.omo/plans/a2ui-r15-templates.md`, which the
repository's `.gitignore` excludes. A tracked copy is
`docs/superpowers/plans/2026-12-13-a2ui-r15-templates.md`, and the
design spec is
`docs/superpowers/specs/2026-12-12-a2ui-el-design.md`. This document
is the short tracked record of the measurement, the fix and the
tests.
