# Templates: known limitation (R15)

Status: documented, not fixed. This file is the tracked record of a
measured defect, kept self-contained so a clone can continue the work
without the private notes that produced it.

## 1. What a template is

A `List` (or `Tabs`) may carry its children as a template instead of a
static list: `{"componentId":"row","path":"/items"}`. One component
description is rendered once per element of the data array.
`a2ui--child-template` (`a2ui-core.el:483`) parses both the v0.8
`{"template":{...}}` form and the v0.9+ `{"componentId":...,
"path":...}` form. `a2ui--render-children` (`a2ui-render.el:275`)
walks the array and calls `a2ui-render-child` per index with a context
path like `/items/1`.

The design spec already promises this.
`docs/superpowers/specs/2026-12-12-a2ui-el-design.md:316` says `List`
supports "`explicitList`/`array` и `template`/`object`; относительный
`context-path`, `@index`". R15 is therefore an unimplemented spec
promise, not a new feature request.

## 2. The measured symptoms

Reproduced against `catalogId "c"`, a `Column` → `List` (template
`{"componentId":"row","path":"/items"}`, data `items` =
`[{name:"alpha"},{name:"beta"},{name:"gamma"}]`) → `Text` child `row`
with `{"path":"name"}`:

```
P1 three-instances-render: alpha=y beta=y gamma=y
P2 regions-for-row=ONE covers="gamma"
P3 after-updateDataModel(/items/1/name): BETA2=NO beta-still=yes
P4 bindings-referencing(/items/1/name)=nil
P5 updateComponents-without-row: row-still-in-tree=yes
```

### First render is correct (P1)

All three items appear. Rendering a template is not the defect.

### Regions collapse (P2)

`a2ui--render-node` ends with

```elisp
(puthash id (cons start end) (a2ui--surface-regions surface))
```

(`a2ui-render.el:263`). The same id is rendered three times, so the
third write wins and the single recorded region covers the **last**
instance only. Consequently `a2ui--patch-node`
(`a2ui-render.el:577`), `a2ui--node-region` (`a2ui-render.el:516`) and
focus save/restore (`a2ui-render.el:525`, `a2ui-render.el:535`) all
target the last row. The first and second instances never patch in
place.

### Relative bindings never match (P3, P4)

The node carries `{"path":"name"}`. `a2ui-bindings-referencing`
(`a2ui-core.el:878`) compares the **absolute** changed pointer
`/items/1/name` against the literal binding strings, so it returns
`nil`. Nothing is patched and the new value never appears.

`a2ui--collect-bindings` (`a2ui-core.el:853`) accepts a context path
and can resolve a relative pointer against it. The lookup in
`a2ui-bindings-referencing`, however, calls it with a `nil` context
path (`a2ui-core.el:886`), so `name` resolves to `/name` and still
never equals `/items/1/name`. The iterator path of the instance is not
available at that point.

### The "resurrected components" claim is retracted (P5)

An earlier record listed "resurrected components" as a third symptom.
That claim is retracted. Measurement shows `updateComponents` merges
by id and never deletes an absent component, so nothing can resurrect.
This is a corrected error, not a limitation.

## 3. The missing concept

Both real symptoms are the same gap: an **instance identity** of
`(component-id, iterator path)`. Today an id alone keys the region
table and the binding match.

## 4. The change surface

These functions are coupled and must change together:

- `a2ui--render-node` (`a2ui-render.el:225`, region write at
  `a2ui-render.el:263`)
- `a2ui--render-children` (`a2ui-render.el:275`)
- `a2ui--node-region` (`a2ui-render.el:516`)
- `a2ui--patch-node` (`a2ui-render.el:577`)
- `a2ui--save-focus` (`a2ui-render.el:525`)
- `a2ui--restore-focus` (`a2ui-render.el:535`)
- `a2ui--dirty-roots` (`a2ui-render.el:507`)
- `a2ui--has-dirty-ancestor` (`a2ui-render.el:496`)
- `a2ui-bindings-referencing` (`a2ui-core.el:878`)
- binding collection with context (`a2ui--collect-bindings`,
  `a2ui-core.el:853`)

## 5. The risk, named

Two earlier fixes are at stake, and a naive change regresses them:
`56dc977` ("delete dead field overlays and scope the slider refresh")
and `9c8e917` ("find the edited field from the recorded regions"). A
wrong key makes `a2ui--write-path` (`a2ui-widgets.el:521`) stop
recognising the active node, which rebuilds a field the user is typing
in.

Any fix must keep the existing slider and TextField tests green, and
must add an explicit test for "type in a field inside a list, then
patch a sibling".

## 6. How to reproduce

Save as `r15-probe.el` and run `emacs --batch -Q -L . -l r15-probe.el`
from the repository root.

```elisp
;;; r15-probe.el --- reproduce the List template symptoms -*- lexical-binding: t -*-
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
       (surface () (a2ui--surface-get conn "s")))
    (feed "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"root\":\"root\"}}")
    ;; Data first: the template renders from the array when components
    ;; arrive; a later data-only update is the failing case.
    (feed "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items\",\"value\":[{\"name\":\"alpha\"},{\"name\":\"beta\"},{\"name\":\"gamma\"}]}}")
    (feed "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]}}")
    (let* ((region (gethash "row" (a2ui--surface-regions (surface))))
           (covered (and region
                         (with-current-buffer buf
                           (string-trim
                            (buffer-substring-no-properties
                             (car region) (cdr region)))))))
      (message "P1 three-instances-render: alpha=%s beta=%s gamma=%s"
               (if (string-match-p "alpha" (body)) "y" "n")
               (if (string-match-p "beta" (body)) "y" "n")
               (if (string-match-p "gamma" (body)) "y" "n"))
      (message "P2 regions-for-row=%s covers=%S"
               (if region "ONE" "NONE") covered))
    (feed "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items/1/name\",\"value\":\"BETA2\"}}")
    (message "P3 after-updateDataModel(/items/1/name): BETA2=%s beta-still=%s"
             (if (string-match-p "BETA2" (body)) "yes" "NO")
             (if (string-match-p "beta" (body)) "yes" "no"))
    (message "P4 bindings-referencing(/items/1/name)=%S"
             (a2ui-bindings-referencing (surface) "/items/1/name"))
    (feed "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}}]}}")
    (message "P5 updateComponents-without-row: row-still-in-tree=%s"
             (if (gethash "row" (a2ui--surface-components (surface))) "yes" "no"))))
```

Expected output on the unfixed code:

```
P1 three-instances-render: alpha=y beta=y gamma=y
P2 regions-for-row=ONE covers="gamma"
P3 after-updateDataModel(/items/1/name): BETA2=NO beta-still=yes
P4 bindings-referencing(/items/1/name)=nil
P5 updateComponents-without-row: row-still-in-tree=yes
```

## 7. Acceptance for a fix

A fix is complete when all four hold:

1. The probe's P2 shows a region per instance, not one region covering
   `"gamma"`.
2. The probe's P3 shows `BETA2=yes`.
3. The probe's P4 names the child for `/items/1/name`.
4. The full suite and the compile gate stay clean, and the slider,
   TextField and focus tests still pass.

## 8. Where the private record lives

The SDD plan and its measurement ledger are in `.omo/`, which this
repository's `.gitignore` excludes. They exist only on the machine
that produced them and are absent from a clone. This document is the
tracked record of everything needed to continue the work.
