> **Tracked copy.** This file is the committed copy of
> `.omo/plans/a2ui-r15-templates.md`. The `.omo/` directory is gitignored, so the
> original does not travel with a clone; this copy does. `$ulw-execute` reads the
> `.omo` file, not this one, so keep the two in step when the plan changes.

> Synced with the delivered tree after todo 7; `.omo/plans/a2ui-r15-templates.md`
> remains the source of truth for execution.

# a2ui-r15-templates - Work Plan

## TL;DR (For humans)

**Who this is for and what changes for them:** anyone who points `a2ui.el` at an agent that answers with a list built from a template (search results, an editable list, a settings form). Today such a list draws once and then silently stops following the model. After this work, changing one row updates that row and nothing else, adding or removing rows does the right thing, and the text you are typing in one row survives a refresh of another.

**What you'll get:** the renderer learns that one component description can appear many times, and remembers which appearance is which. The list also stops losing rows on refresh, nested lists bind to the right item, and the documentation that currently calls this a known limitation is corrected.

**Why this approach:** the renderer already carries the per-item path through rendering and already records, for every binding, which path it points at. The only thing missing is identity: regions, focus and the binding match are keyed by component id alone, so three appearances of the same id fight over one slot. We give every appearance a key, `(component-id . iterator-path)` (the delivered key is the three-element list `(ID CONTEXT CONTAINER-KEY)`; the two-element form is the historical design wording), and leave static surfaces on the same key with an empty path, so the ordinary case behaves exactly as before.

**What it will NOT do:** no transport change, no protocol change, no new dependency, no public API rename, no new widget, and no change to how component updates merge (removing a component from a payload still deletes nothing).

**Effort:** Large
**Risk:** Medium - the key change runs through the two behaviours earlier fixes paid for: text being typed in a field must survive, and a slider readout must repaint.
**Decisions to sanity-check:** the instance key is a cons, not a compound string (delivered as the three-element list `(ID CONTEXT CONTAINER-KEY)`, not a cons); focus keeps `a2ui-node` as the bare id and adds `a2ui-instance` for the key; the public binding lookup keeps returning ids while a new internal one returns keys; a changed path that equals or contains a template's array path repaints the whole container, everything deeper repaints one instance.

Your next move: approve and run this with `$ulw-execute`, or ask for a high-accuracy review first. Full execution detail follows below.

---

> TL;DR (machine): Large, Medium. Rekey regions/focus/patches from component id to the hardened three-part key (ID CONTEXT CONTAINER-KEY); resolved template paths; instance-aware binding match; container repaint on array change; docs corrected. 9 implementation todos + F1-F4.

## Scope

### Affected user and ideal state

**Affected user:** three, one defect.

1. A person using `a2ui.el` against an agent whose `List`/`Row` children come from a template (search results, an editable list, a settings form). Today the list renders once and then silently stops tracking the model; a later per-item update changes nothing on screen, and a refresh of one row can destroy text being typed in another.
2. An agent or server author implementing the A2UI spec's relative `context-path` inside a template. Their per-item update is accepted by the protocol and ignored by the renderer, so an editable list cannot be built against this client.
3. The maintainer and any future session: the invariant "one region per instance" must be written down and defended, and the two behaviours two earlier fixes paid for must survive the change.

| Row | Statement | Reason |
| --- | --- | --- |
| IS-1 | Every template instance owns its own region, identified by `(component-id . iterator-path)` (delivered key is the three-element list `(ID CONTEXT CONTAINER-KEY)`). | Only then can one item repaint without touching a sibling. |
| IS-2 | A relative binding resolves against its instance path, so a lookup on `/items/1/name` names the child of item 1. | Per-item updates are the entire point of a template. |
| IS-3 | A change to one item repaints exactly that instance; a change to the array itself repaints the container, and afterwards the region table holds exactly the instances that exist. | Growing or shrinking a list must not leave ghost rows, duplicated text, or a patch aimed at a deleted instance. |
| IS-4 | Focus and an in-progress edit in one instance survive a repaint of a different instance. | The design spec's focus requirement, and the reason `56dc977`/`9c8e917` exist. |
| IS-5 | Static (non-template) rendering is unchanged: same buffer text, same regions reachable by component id, same widget behaviour. | The overwhelming majority of surfaces never use a template. |
| IS-6 | A nested template resolves its child context from the resolved array path, not from the raw pointer. | A list inside a list has to bind to the right item. |
| IS-7 | The tracked docs stop calling this a known limitation, and the design spec's focus and data-index wording match the new identity. | A clone must not be told the defect is still open, nor find a spec that contradicts the code. |

| Row | Difference from today | Reason | Closed by |
| --- | --- | --- | --- |
| GAP-1 | `a2ui--render-node` writes `(puthash id ...)` into the region table, so N instances collapse to the last one (`a2ui-render.el:263`; measured: one region covering `gamma`). | Anything that patches, focuses or repairs by id hits the last instance only. | 1 |
| GAP-2 | `a2ui-bindings-referencing` collects bindings with a nil context (`a2ui-core.el:886`), so `name` becomes `/name` and never matches `/items/1/name`; `a2ui--patch-node` re-renders with nil context too (`a2ui-render.el:594`). | The changed path is known but the instance that binds it is not. | 2, 3 |
| GAP-3 | Nothing expands a changed component id to its instances, and nothing repaints the container when the array length changes; regions of removed instances stay in the table with markers dragged to the deletion boundary (`a2ui-render.el:577-597`). | A shrink leaves a stale region that later duplicates text. | 1, 3 |
| GAP-4 | `a2ui--save-focus` stores a bare component id (`a2ui-render.el:525-533`), so restore lands in the last instance. | The caret jumps out of the row being edited. | 1, 4 |
| GAP-5 | Both template walkers build the child context from the raw pointer (`a2ui-render.el:292`, `a2ui-widgets.el:134`). | A template nested in a list resolves to the wrong absolute path. | 2 |
| GAP-6 | `docs/templates.md` says "Status: documented, not fixed"; the spec keys focus by component id (design.md:301-305) and the data index by prefix pointer to id (:293). | A clone reads stale intent. | 5 |

### Must have

- A single instance key used by regions, tags, focus, repair and patching; static nodes keep `cdr = nil`.
- `a2ui-node` still holds the bare component id; `a2ui-instance` holds the key.
- `a2ui--node-region` and `a2ui--patch-node` accept a key or a bare id string.
- Instance parents recorded during rendering, so ancestor repair and descendant purge are exact for nested templates.
- Container repaint on array grow/shrink, with purged stale instances.
- `a2ui-bindings-referencing` returns component ids, unchanged in type; a new internal function returns keys.
- Ten new ERT tests, one per behaviour above; TDD, each written red first.
- Docs and spec corrected, probe updated with new expected output.

### Must NOT have (guardrails, anti-slop, scope boundaries)

- No change to `a2ui-transport-a2a.el` or `a2ui-transport-mcp.el`.
- No change to the protocol handlers' return plists (`:dirty`, `:paths`, `:data-changed` stay exactly as they are).
- No new dependency, no package requirement bump, no rename of a public symbol, no change to `a2ui-bindings-referencing`'s return type.
- No "resurrection" semantics: `updateComponents` keeps merging by id and still deletes nothing.
- No new widget, no visual redesign, no change to `a2ui--surface-rendered` (dead field), no change to error rendering.
- No live A2A/AG-UI/MCP stand, no e2e script change, no CI file.
- No unrelated refactor while making the change; no reformatting of untouched lines.

## Verification strategy

> Zero human intervention - all verification is agent-executed.

- Test decision: **TDD**. Each implementation todo starts by writing its ERT test and running it to see it fail for the recorded reason (`P2`/`P3`/`P4`), then makes it pass. The suite is the only regression net for the two paid-for behaviours.
- Suite command (never pass a selector argument `t`; it is a regexp): `./test/run-tests.sh`. Baseline before this work: `Ran 230 tests, 230 results as expected`. After: 240.
- Count cross-check: `grep -c '^(ert-deftest' test/a2ui-test.el` must equal the suite's total.
- Compile gate: `emacs --batch -Q -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el` -> exit 0 with no output, then `rm -f *.elc test/*.elc`.
- Offline behaviour probe: the batch script in `docs/templates.md:121-164`, updated by todo 5, run as `emacs --batch -Q -L . -l /tmp/r15-probe.el`.
- Evidence: `.omo/evidence/task-<N>-a2ui-r15-templates.log` for each todo's command output; `.omo/evidence/task-5-a2ui-r15-templates.diff` for the docs change.

## Execution strategy

### Parallel execution waves

- Wave 1: **1** (the key itself; everything else reads it).
- Wave 2: **2** and **4** in parallel (both need only todo 1; different files).
- Wave 3: **3** (needs 1 and 2: it consumes the recorded array paths and instance keys).
- Wave 4: **5** (needs 3, because the document's measurements and probe output only exist once the behaviour has landed).
- Wave 5: **6** (after todo 5; hardens the key and instance bookkeeping).
- Wave 6: **7** (needs 6; documentation and tracked plan sync after the F1/F4 review).
- Wave 7: **9** (needs 1-7; core/render layering, checkdoc and the remaining wording).
- Wave 8: **8** (needs 1-7 and 9; dead-marker test, in-place patch assertions and plan totals).
- Then the final verification wave.

### Dependency matrix

| Todo | Depends on | Blocks | Can parallelize with |
| --- | --- | --- | --- |
| 1 | - | 2, 3, 4, 5 | - |
| 2 | 1 | 3 | 4 |
| 3 | 1, 2 | 5 | - |
| 4 | 1 | - | 2 |
| 5 | 3 | - | - |
| 6 | 5 | 7 | - |
| 7 | 6 | 9 | - |
| 8 | 1-7, 9 | the final verification wave | - |
| 9 | 1-7 | 8 | - |
| F1 | 1-9 | - | F2, F3, F4 |
| F2 | 1-9 | - | F1, F3, F4 |
| F3 | 1-9 | - | F1, F2, F4 |
| F4 | 1-9 | - | F1, F2, F3 |

## Todos

> Implementation + Test = ONE todo. Never separate.

- [x] 1. Rekey the renderer from component id to instance key, with instance parents, descendant purge and key-aware focus
  What to do:
  (a) Add two slots to the `a2ui--surface` struct (`a2ui-core.el:504-517`), after `regions`:
  `(instance-parents (make-hash-table :test #'equal))` and
  `(templates (make-hash-table :test #'equal))`.
  (b) In `a2ui-render.el`, above `a2ui--tag-node` (`:214`): `a2ui--instance-key (id &optional context)` returning `(cons id context)`, and returning ID unchanged when ID is already a cons whose car is a string (idempotent normalization). Add `defvar a2ui--current-instance nil` ("instance key of the node being rendered") and `defvar a2ui--instance-parent nil` ("instance key of its parent").
  (c) `a2ui--tag-node (start end id instance)`: inside the existing loop, for the same spans that carried no `a2ui-node`, also `(put-text-property position next 'a2ui-instance instance)`; keep tagging `a2ui-node` with the bare id. The loop walks by `next-single-property-change` on `a2ui-node`, so the two properties stay in lockstep and a nested child keeps its own instance key. Do NOT put `a2ui-instance` over the whole START..END range: that overwrites an inner node's key with its parent's and silently breaks focus, slider repaint and typed-text protection.
  (d) `a2ui--render-node` (`:225-264`): compute `key` from `id` and `context-path`; when `a2ui--instance-parent` is non-nil, `(puthash key a2ui--instance-parent (a2ui--surface-instance-parents surface))`; bind both dynamic vars around the renderer call and around the trailing tag/record block so children see this node as their parent and this key as the instance; `puthash key` instead of `puthash id` at `:263`; tag with `(id key)`.
  (e) `a2ui--node-region (surface instance)` (`:516-523`): normalize through `a2ui--instance-key` so a bare id string still finds `(id . nil)`.
  (f) `a2ui--save-focus` (`:525-533`): read the instance key from the `a2ui-instance` property at point, falling back to the smallest region containing point; return `(key . offset)`.
  (g) `a2ui--restore-focus` (`:535-544`): look the region up by key.
  (h) Replace `a2ui--surface-ancestors` (`:546-557`) with `a2ui--instance-ancestors (surface key)`: walk `instance-parents` nearest first, stopping on a cycle. Delete the old function - its only caller is repair - and keep `a2ui--surface-parents` (`:478-494`) untouched, because `a2ui--dirty-roots` still needs the component-level map.
  (i) `a2ui--repair-region-ends (surface key new-end)` (`:559-575`): normalize the key, then iterate `(cons key (a2ui--instance-ancestors surface key))`; keep the nil-marker-counts-as-deficit behaviour and the section growth.
  (j) New `a2ui--purge-descendant-instances (surface key)`: remove from `regions` every key whose instance ancestry contains KEY (never KEY itself), and remove those same keys from `instance-parents` and `templates`. Without the second removal a purged key stays in the parent map and a later ancestor walk or purge chases a phantom. This is the only place descendant bookkeeping is cleaned.
  (k) `a2ui--patch-node (surface instance)` (`:577-597`): normalize the argument; on a recorded region, delete it, `a2ui--widget-reset`, purge descendants, re-render via `(a2ui--render-node a2ui--current-connection surface (car key) (cdr key))`, `widget-setup`, repair by key. Keep the "no region -> redraw whole surface" fallback.
  (l) Add `a2ui--instance-keys (surface ids)`: every key in the region table whose car is a member of IDS, ordered by region start so the result is deterministic.
  (m) `a2ui--render-surface` (`:295-317`): `clrhash` the two new slots next to `:300-301`.
  Must NOT do: do not change what text is inserted, do not alter `a2ui--surface-rendered`, do not reorder the existing `puthash` semantics for static nodes (a static node must still be reachable as `(id . nil)` and as the bare string). The original brief also said: do not touch widget code.
  AMENDMENT (recorded AFTER commit `66983a9`, not before it): that widget prohibition was superseded because `a2ui--write-path` compares `(a2ui-bindings-referencing ...)` ids against `a2ui--node-containing-point`, and once regions are keyed by instance that comparison stops matching and rebuilds the field being edited. Measured on a clone of `66983a9` with only its `a2ui-widgets.el` hunk reverted to `eb064c7`: `Ran 232 tests, 231 results as expected, 1 unexpected`; the single failure was `a2ui-widget-text-field-keeps-typed-text-when-sibling-writes` (not 16 - the other failures of the interrupted run were the `let`-versus-`let*` free variable in `a2ui--instance-ancestors`). The landed change normalizes both sides of that comparison through `a2ui--instance-key` in `a2ui-widgets.el` (13 changed lines: 9 insertions, 4 deletions, comment included). Todo 4 replaced that fold with the key-returning iterator, so it was a bridge. The contemporaneous record is `.omo/ulw-execute/ledger-a2ui-r15-templates-3.jsonl`.
  Closes: GAP-1, GAP-3 (purge half), GAP-4
  Parallelization: Wave 1 | Blocked by: none | Blocks: 2, 3, 4, 5
  References: `a2ui-render.el:214-223` (tag-node), `:225-264` (render-node), `:295-317` (render-surface reset), `:496-575` (parents, dirty roots, ancestors, repair), `:577-597` (patch), `:420-444` (dispatch, read only here), `a2ui-core.el:504-517` (struct), `docs/templates.md:43-57` (the recorded collapse), `test/a2ui-test.el:805-830` (dirty region patch), `:901-935` (ancestor repair), `:1053-1067` (repair with a hand-stored region)
  Acceptance criteria (agent-executable): two new ERT tests exist and pass: `a2ui-template-instance-regions` (three items -> three region keys `("row" . "/items/0")`, `("/items/1")`, `("/items/2")`, each region's text covering exactly its own item) and `a2ui-static-region-addressable-by-id` (`(a2ui--node-region surface "b")` and `(a2ui--patch-node surface "b")` still work on a non-template surface). Run `./test/run-tests.sh "a2ui-template-instance-regions\\|a2ui-static-region-addressable-by-id"`. Before the fix the first test fails with one region for `"row"`; capture that red run. Mechanical edits to existing tests, and ONLY these: `test/a2ui-test.el:1062` stores the region under the canonical key `(cons "root" nil)` instead of the string `"root"`; `test/a2ui-test.el:1953` expects `(cons "root" nil)` from `a2ui--node-containing-point`. `:819`, `:1889` and `:1053-1067`'s repair call keep passing unchanged because `a2ui--node-region`, `a2ui--patch-node` and `a2ui--repair-region-ends` normalize a bare id. `:715-744`, `:1802`, `:1921` keep passing because `a2ui-node` still holds the bare id.
  QA scenarios: happy - `./test/run-tests.sh` full suite 230 -> 232 minimum, zero unexpected. failure - after the change, temporarily monkeypatch `a2ui--instance-key` to return the bare id and confirm `a2ui-template-instance-regions` fails again (proves the test binds the key, not the text); revert. Evidence `.omo/evidence/task-1-a2ui-r15-templates.log`
  Commit: Y | `refactor(render): key regions, focus and patching by component instance`
  Recommended task executor category: deep-high - correctness is argued from an invariant (one region per instance) across five coupled functions; a wrong key silently regresses field editing.

- [x] 2. Build template child paths from the resolved array path and record each container's array path
  What to do:
  (a) `a2ui--render-children` (`a2ui-render.el:275-293`): compute `(resolved (a2ui--resolve-path pointer context-path))` once, use it for the `a2ui--ptr-get` lookup, build each child context as `(concat (or resolved "") "/" (number-to-string index))`, and `(puthash a2ui--current-instance resolved (a2ui--surface-templates surface))` for the container being rendered. When `a2ui--current-instance` is nil (defensive; a renderer called outside `a2ui--render-node`), skip the put. The `(or resolved "")` is load-bearing: `a2ui--child-template` returns `(cons id path)` with PATH possibly nil (`a2ui-core.el:494-500`), and `(format "%s/%d" nil 0)` yields the literal `"nil/0"`, a path that resolves nowhere.
  (b) `a2ui--render-inline-children` (`a2ui-widgets.el:109-135`): the identical change at `:125-135`, including the nil-path case.
  Must NOT do: do not change spacing, indentation, the `(empty list)` placeholder, or the static-id branch of either function.
  Closes: GAP-5
  Parallelization: Wave 2 | Blocked by: 1 | Blocks: 3
  References: `a2ui-render.el:275-293`, `a2ui-widgets.el:109-135`, `a2ui-widgets.el:171-178` (vertical `List`), `:143-146` (`Row`), `a2ui-core.el:768-776` (`a2ui--resolve-path` semantics: absolute wins, relative appends), `:483-500` (`a2ui--child-template`)
  Acceptance criteria (agent-executable): new ERT `a2ui-template-nested-relative-paths` passes: data `{"outer":[{"name":"A","inner":[{"name":"A1"}]}],"..."}`, components `List` -> template `{"componentId":"row","path":"/outer"}`, `row` = `Column` with a `List` child templated on `{"componentId":"cell","path":"inner"}`, `cell` = `Text {"path":"name"}`; the buffer contains `A1` and the region key for `"cell"` is `("cell" . "/outer/0/inner/0")`. Also `a2ui--surface-templates` maps the outer container key to `/outer` and the inner container key to `/outer/0/inner`.
  QA scenarios: happy - `./test/run-tests.sh "a2ui-template-nested-relative-paths"` passes; `./test/run-tests.sh` shows 233 expected. failure - assert the region key is NOT `("cell" . "inner/0")` and NOT `("cell" . "/outer/0/inner/0/0")`; on the unfixed code the child context is `inner/0`, which resolves under `/` and renders no value, so `A1` is absent - record that red run first. Evidence `.omo/evidence/task-2-a2ui-r15-templates.log`
  Commit: Y | `fix(render): resolve nested template paths from the array path`
  Recommended task executor category: deep-low - two symmetric functions, the rule is stated, the failure is observed directly.

- [x] 3. Match changed pointers to instances and repaint a template container when its array changes
  What to do:
  (a) `a2ui-core.el`, near `a2ui-bindings-referencing` (`:878-895`): new `a2ui--referencing-instances (surface pointer)` returning a list of instance keys. For every key in `(a2ui--surface-regions surface)` (plus `(id . nil)` for components with no recorded instance), collect that component's bindings with the key's cdr as context via `(a2ui--collect-bindings (a2ui--node-props node) (cdr key) nil)` and keep the key when any binding path equals POINTER, sits below it, or POINTER is `""`/`"/"`. Order by region start, then by component id for the nil-context entries.
  (b) `a2ui-bindings-referencing`: keep the existing id-level pass and text, then add the ids of every key returned by (a), deduplicated, preserving the existing order for the id-level results. Return type stays a list of strings.
  (c) `a2ui-render.el:420-444` (`a2ui--apply-result-now`): build ONE key list from three sources - instance keys of the dirty component ids (via `a2ui--instance-keys`), the keys from (a) for every `:paths` entry when `:data-changed`, and the container keys from (d) - then collapse that whole union once with a new `a2ui--instance-roots (surface keys)` (drop any key that has an instance ancestor inside the set, mirroring `a2ui--has-dirty-ancestor`), then patch each surviving key. Collapsing the union rather than each source separately is load-bearing: a container key is the instance ancestor of its own row instances, so patching the container first purges those rows and a following patch of a purged key falls into `a2ui--patch-node`'s no-region branch and redraws the entire surface, losing focus. Sort the surviving keys by region start so patch order is deterministic.
  (d) Container repaint: for every `(container-key . array-path)` in `(a2ui--surface-templates surface)`, add CONTAINER-KEY to the key list when a changed path X satisfies `(or (equal x "") (equal x "/") (equal x array-path) (string-prefix-p (concat x "/") array-path))`. A path strictly below `array-path` must NOT add it. Note there is no append operation in the protocol to worry about: `a2ui--data-ops` (`a2ui-core.el:304-318`) emits only whole-path `set` and `delete` ops, so a grow arrives as `set "/items" [..]`, which this rule catches.
  Must NOT do: do not change `a2ui--handle-update-data`'s plist (`a2ui-core.el:689-698`), do not change `a2ui--dirty-roots`'s id-level contract, do not make a data change fall back to a full redraw, do not add container repaint for paths below the array path.
  Closes: GAP-2, GAP-3
  Parallelization: Wave 3 | Blocked by: 1, 2 | Blocks: 5
  References: `a2ui-core.el:853-876` (collect-bindings pairs), `:878-895` (the match to extend), `a2ui-render.el:420-444` (dispatch), `:496-514` (dirty roots/ancestor), `a2ui-render.el:559-575` (repair), `a2ui-core.el:689-698` (`:paths`), `docs/templates.md:59-71`, `test/a2ui-test.el:481-490` (public id contract), `:834-843` (dirty roots by id), `:867-885` (data update patches bound nodes)
  Acceptance criteria (agent-executable): three new ERT tests pass - `a2ui-template-data-update-patches-one-instance` (update `/items/1/name` -> `BETA2` present, `alpha`/`gamma` intact, and a `a2ui-probe` text property placed on row 0 before the update still present), `a2ui-template-array-grow-shrink` (grow to four -> four regions and the new text; shrink to two -> exactly two regions, `how-many` of the row text equals two, no stale text, and a following `/items/1/name` update still lands), `a2ui-template-bindings-referencing-names-instance-child` (`a2ui--referencing-instances` on `/items/1/name` yields `("row" . "/items/1")`; `a2ui-bindings-referencing` yields `'("row")`). Plus the existing `a2ui-bindings-referencing` test (`:481`) still passes unchanged.
  QA scenarios: happy - `./test/run-tests.sh` 233 -> 236, zero unexpected; the batch probe from `docs/templates.md:121-164` (unmodified) now prints `BETA2=yes`. failure - after a shrink to two rows, assert `(gethash (cons "row" "/items/2") regions)` is nil and that the buffer holds no `gamma`; if the purge is removed, `a2ui-template-array-grow-shrink` fails with duplicated row text - capture that run as the failure evidence. Evidence `.omo/evidence/task-3-a2ui-r15-templates.log`
  Commit: Y | `feat(render): match data changes to template instances and repaint containers on shape change`
  Recommended task executor category: deep-high - the dispatch rule (instance match versus container repaint) is a trade-off with no in-repo precedent, and getting it wrong is silent.

- [x] 4. Carry the instance key through widget lookups, write-path skipping and the facade
  What to do:
  (a) `a2ui--node-containing-point` (`a2ui-widgets.el:503-519`): return the instance key - first the `a2ui-instance` text property at point, else the smallest region containing point (now a key map).
  (b) `a2ui--write-path (path value surface &optional force)` (`:521-539`): iterate `(a2ui--referencing-instances surface path)`; patch a key when it is not `active` and when `(or (null force) (equal key force) (and (stringp force) (equal (car key) force)))`. Keep the marker save/restore and the `a2ui-set-data-value` guard exactly as they are.
  (c) Slider (`:755-760`, `:770-775`): pass `a2ui--current-instance` as FORCE instead of `(a2ui--node-id node)`. Do the same for every other `a2ui--write-path` caller that passes a force argument; callers with no force argument are unchanged.
  (d) `a2ui.el:263-279` (`a2ui--surface-at-point`): read the `a2ui-instance` property to get a key, then `(gethash key regions)`; fall back to any region key whose car equals the `a2ui-node` id, then to the first surface in order.
  Must NOT do: do not change what `a2ui-node` stores, do not remove the region-scan fallback (it is the `9c8e917` fix), do not make `a2ui--write-path` repaint the active instance, do not change widget key bindings.
  Closes: GAP-4 (widget half)
  Parallelization: Wave 2 | Blocked by: 1 | Blocks: none
  References: `a2ui-widgets.el:503-519`, `:521-539`, `:744-776` (slider), other `a2ui--write-path` callers at `:580`, `:592`, `:615`, `:687`, `:717`, `:821`, `a2ui.el:263-279`, `test/a2ui-test.el:1899-1935` (typed text survives a sibling write), `:1937-1953` (node-containing-point fallback), `:1785-1812` (slider readout at point), `:1825-1865` (slider and field share a path)
  Acceptance criteria (agent-executable): new ERT `a2ui-template-focus-survives-sibling-patch` passes: three template rows each a `TextField` bound to `{"path":"name"}`; focus row 1, type `abc`, then patch row 2; the typed text stays in the row 1 field, point stays inside row 1, and row 2 shows its new value. `a2ui-widget-text-field-keeps-typed-text-when-sibling-writes` still passes, and `a2ui-widget-node-containing-point-falls-back-to-regions` passes with the `(cons "root" nil)` expectation that todo 1 already applied - do not re-edit it here.
  QA scenarios: happy - `./test/run-tests.sh` 236 -> 237, zero unexpected. failure - with `a2ui--write-path` changed to ignore the active key, `a2ui-template-focus-survives-sibling-patch` fails because the field is rebuilt and `widget-value` no longer holds `abc`; capture that run, then restore. Evidence `.omo/evidence/task-4-a2ui-r15-templates.log`
  Commit: Y | `fix(widgets): keep the edited instance when a sibling repaints`
  Recommended task executor category: deep-low - the mechanism is already there; the work is plumbing one key through four call sites.

- [x] 5. Correct the tracked record, the spec and the three cross-references
  What to do:
  (a) `docs/templates.md`: change the status line (`:3-5`) to state the defect is fixed and name the invariant `(component-id . iterator-path)`; rewrite §2 in the past tense with the before and after measurements; replace §3 with the delivered key; replace §4's coupled-function list with the functions as they now are and their new roles, dropping the now-stale line numbers the file cites; replace §5 with why the two earlier fixes still hold and which tests defend them; update the §6 probe so P2 reads the region table by key (`(gethash (cons "row" "/items/2") ...)` and a count of `"row"` keys) instead of `(gethash "row" ...)`, and so it prints the instance match alongside the public id lookup; replace §7's acceptance list with the delivered one, naming the new tests. Every `file:line` citation in the file is re-derived from the post-fix tree, not carried over.
  (b) `docs/superpowers/specs/2026-12-12-a2ui-el-design.md`: §6.3 (`:299-305`) keys focus by `(surfaceId, component instance, offset)` and names both text properties; §6.2 (`:292-294`) says the reverse index is prefix pointer to instance, and records the container-repaint rule.
  (c) Rewrite the three places that currently assert the limitation, rather than merely checking them for accuracy: `AGENTS.md:126` row becomes "why a list or tab template keys regions by instance | `docs/templates.md`"; `README.org:181-185`'s compatibility bullet becomes a statement that templates follow per-item updates while keeping the file's `=...=` markup and its heading count; `docs/testing.md`'s "Templates inside `List`/`Tabs`. Instances are not patched in place" bullet becomes a covered bullet naming the new tests.
  (d) Publish the tracked plan copy: `cp .omo/plans/a2ui-r15-templates.md docs/superpowers/plans/2026-12-13-a2ui-r15-templates.md`, then prepend the four-line note that marks it as the tracked copy of the `.omo` artifact and names which one `$ulw-execute` reads. This step exists because `.omo/` is gitignored and the planner write boundary forbids writing under `docs/`; without it the plan does not travel with a clone. The file is committed in step 5's commit.
  Must NOT do: no em dashes; do not invent measurements - every number in the doc must come from a command in this session; keep the retraction note about "resurrected components" (it is still true); do not touch `docs/e2e-report.md` or `docs/manual-qa.md`; do not commit any token or credential.
  Closes: GAP-6, IS-7
  Parallelization: Wave 4 | Blocked by: 3 (numbers only exist after it lands) | Blocks: none
  References: `docs/templates.md:1-192`, `docs/superpowers/specs/2026-12-12-a2ui-el-design.md:292-305`, `AGENTS.md:120-127`, `README.org:176-190`, `docs/testing.md:220-232`, `AGENTS.md` Boundaries (docs live in `docs/`)
  Acceptance criteria (agent-executable): the updated probe, run as `emacs --batch -Q -L . -l /tmp/r15-probe.el`, prints three region keys rather than one, `BETA2=yes`, and the id lookup `("row")`; the pasted expected output in the doc matches that run byte for byte; `git ls-files docs/superpowers/plans | grep a2ui-r15-templates` is non-empty (the tracked plan copy landed); `git grep -n "documented, not fixed" -- docs ':!docs/superpowers/plans'` returns nothing (the exclusion is required because the tracked plan itself quotes the phrase as the gap it closes); `git grep -c "a2ui-instance" -- docs` is non-zero; `emacs --batch -Q --eval '(progn (require (quote org)) (find-file "README.org") (org-mode) (princ (length (org-element-map (org-element-parse-buffer) (quote headline) (function identity)))))'` still prints 11.
  QA scenarios: happy - probe output equals the documented block; `./test/run-tests.sh` still 237. failure - grep for any U+2014 em dash (`grep -nP '\x{2014}' docs/templates.md`) returns nothing, and grep for a stale claim (`git grep -n "not patched in place" -- docs ':!docs/superpowers/plans'`) returns nothing; a hit fails the todo. Evidence `.omo/evidence/task-5-a2ui-r15-templates.diff`
  Commit: Y | `docs: record template instance identity as fixed`
  Recommended task executor category: writing - prose and spec tables only; the numbers are supplied.

- [x] 6. Harden instance identity after the F1/F2/F4 review: container-aware key, stale-template clear, focus/cycle/determinism guards, normalization and slider style
  What to do: the F2 review found must-fix defects in the landed keying. Adopt a container-aware instance key `(list ID CONTEXT CONTAINER-KEY)` (ID = component id, CONTEXT = iterator path or nil, CONTAINER-KEY = the enclosing node's key or nil at the root), with helpers `a2ui--instance-context` and `a2ui--instance-container`; in `a2ui--render-node` the container is the dynamic `a2ui--instance-parent`; in `a2ui--patch-node` bind `a2ui--instance-parent` to the key's container around the re-render. This removes the collision where two template containers sharing a child id and array path collapse to one region. Alongside: `a2ui--patch-node` must `remhash` the patched key from `templates` before re-rendering (stale container record when a List becomes a Column); purge candidates from all three tables; normalize the `a2ui--instance-ancestors` cycle seed and the key in `a2ui--purge-descendant-instances`; guard `a2ui--save-focus` against regions whose markers have no position (it signals `wrong-type-argument number-or-marker-p`); add deterministic full-key tie-breaks to `a2ui--instance-keys`, `a2ui--instance-keys-by-region` and `a2ui--referencing-instances`; route `(cons id nil)` fallbacks through `a2ui--instance-key`; make `a2ui-bindings-referencing` use `a2ui--binding-matches-p`; simplify the force comparison in `a2ui--write-path` to a normalized comparison plus the bare-string branch; have the Slider close over `a2ui--current-instance`; fix the one-space `:action` indentation in the Slider. Update every test that builds a key literal and add three ERT tests (two containers share a template; patching a List to a Column clears its template record; save-focus ignores a dead-marker region).
  Closes: F2 findings; complements GAP-1, GAP-3, GAP-4
  Parallelization: Blocked by: none (after todo 5) | Blocks: 7
  References: `a2ui-render.el:214-286`, `:555-772`, `a2ui-core.el:892-935`, `a2ui-widgets.el:536-566`, `:756-806`, `test/a2ui-test.el:1955-2120`, F2 audit findings (transcript in `.omo/ulw-execute/ledger-a2ui-r15-templates-8.jsonl`)
  Acceptance criteria (agent-executable): `./test/run-tests.sh` -> `Ran 240 tests, 240 results as expected, 0 unexpected`; `grep -c '^(ert-deftest' test/a2ui-test.el` -> 240; `emacs --batch -Q -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile ...` exit 0 with no output; the two-container test proves 4 row regions and that `/items/1/name` updates both containers.
  Commit: Y | `fix(render): identify instances by container and harden instance bookkeeping`
  Recommended task executor category: deep-low - the design is fixed by this row's text; the work is careful plumbing across four files.

- [x] 7. Correct the documentation, the design spec, the tracked plan copy and the plan evidence after the F1/F4 review
  What to do: (a) stop claiming `Tabs` supports templates in `docs/templates.md:12`, `README.org:182`, `docs/testing.md:42` (only `List`/`Row` do); (b) make spec 6.2/6.3 match the delivered key shape and the real `a2ui--restore-focus` behaviour (key-only region lookup, offset clamped to the region, no widget search or nearest-previous fallback); (c) update `docs/templates.md` for the container-aware key, the new probe output and the 240-test count, and the three earlier `Tabs`/count occurrences; (d) update `AGENTS.md:30` from 222 to 240 tests; (e) in the plan: restore the original todo-1 "do not touch widget code" constraint next to the AMENDMENT, correct the amendment's measured failure count to the real 1 (`a2ui-widget-text-field-keeps-typed-text-when-sibling-writes`), scope the grep acceptance criteria to exclude `docs/superpowers/plans` (keep the plan copy honest), remove the literal em dash from the copied plan, and sync the tracked copy `docs/superpowers/plans/2026-12-13-a2ui-r15-templates.md` to the updated `.omo/plans/a2ui-r15-templates.md`; (f) create the three missing evidence artifacts `.omo/evidence/task-1-a2ui-r15-templates.log`, `.omo/evidence/task-2-a2ui-r15-templates.log`, `.omo/evidence/task-5-a2ui-r15-templates.diff` from the session record and `git show aaccde1`.
  Closes: F1 findings 1-3, 5-6; F4 IS-7; the IS-7 acceptance
  Parallelization: Blocked by: 6 | Blocks: F1-F4 re-review
  References: `docs/templates.md`, `README.org:180-186`, `docs/testing.md:40-52`, `docs/superpowers/specs/2026-12-12-a2ui-el-design.md:296-322`, `AGENTS.md:30`, `AGENTS.md:126`, `.omo/plans/a2ui-r15-templates.md`, `.omo/evidence/`
  Acceptance criteria (agent-executable): the doc probe extracted from `docs/templates.md` prints the documented block byte for byte; `git grep -n "documented, not fixed" -- docs ':!docs/superpowers/plans'` returns nothing; `git grep -n "not patched in place" -- docs ':!docs/superpowers/plans'` returns nothing; `git grep -n "Tabs" -- docs/templates.md README.org docs/testing.md | grep -i template` returns nothing falsely claiming Tabs templates; README headings are still 11; suite still 240; the three evidence files exist and are non-empty.
  Commit: Y | `docs: align the tracked record with the delivered key and fix the review findings`
  Recommended task executor category: writing - prose and plan sync only.

- [x] 8. Make the dead-marker focus test real (red-first on aaccde1), strengthen the patch tests against a full-redraw fallback, and fix the plan's stale totals
  What to do: F1 round 2 returned CHANGES-REQUESTED with one blocking finding and three non-blocking ones.
  (a) BLOCKING: `a2ui-save-focus-ignores-dead-marker-region` (test/a2ui-test.el around 2259) does not reach the guard it is named for: point sits in a live region, the ghost entries have nil markers and are skipped by `(and start end ...)`, so the test passes on code with the guard removed and on `aaccde1` (before the fix). Rewrite it so the region stored under the instance key AT POINT has dead markers: replace that region's cons with `(cons dead-marker dead-marker)` (dead markers via a killed buffer as the test already does), keep point inside the live text so the property lookup resolves to that key. Then on `aaccde1`'s `a2ui--save-focus` the maphash branch subtracts `(marker-position (cdr region))` = nil and signals `wrong-type-argument number-or-marker-p`; on HEAD the guard sets `region` to nil and the function returns a key or nil without signalling. Prove the red run by extracting this single test form into a temp file and running it against a `git archive aaccde1` tree; paste that failure.
  (b) F1 finding 2: add an in-place assertion to the tests that claim patch semantics and currently also pass if `a2ui--patch-node` redraws the whole surface. Specifically: `a2ui-template-instance-regions` and `a2ui-template-two-containers-share-template` capture the region marker pair of row 0 (both containers) BEFORE an `updateDataModel` on `/items/1/name` and assert the same `eq` cons object after; `a2ui-static-region-addressable-by-id` captures node `a`'s region before `(a2ui--patch-node surface "b")` and asserts it is the same `eq` object after; `a2ui-patch-clears-stale-template-record` adds a static Text sibling and stamps an `a2ui-probe` text property on it before the List->Column update and asserts the property survives. Do not add new tests; keep the count at 240.
  (c) F1 finding 3: fix the stale totals in the plan and in the tracked copy: TL;DR machine line ("5 implementation todos in 4 waves" -> 8 implementation todos), Must have "Seven new ERT tests" -> "Ten new ERT tests", Verification "After: 237" -> "After: 240", F1 row text "diff review of the five commits" -> "eight commits", Commit strategy "Five commits, one per todo" -> the eight commits actually landed (66983a9, d1bdc00, 771c87e, 90767e5, aaccde1, 20b6e25, c312a43, and this row's commit), and the Execution strategy waves and dependency matrix must list todos 1-8 truthfully. Then sync `docs/superpowers/plans/2026-12-13-a2ui-r15-templates.md` (keep its 5-line "Tracked copy." preamble; `diff <(tail -n +9 docs/.../plan.md) .omo/plans/...` must be empty) and mark row 8 `[x]` before the copy.
  (d) F1 finding 4 (non-blocking): c312a43 also turned pre-existing em dashes into hyphens in a handful of untouched lines of AGENTS.md, README.org and docs/testing.md. Accept it as punctuation-only and note that decision in this row; do not revert.
  Must NOT do: do not edit any product `.el` file (a2ui*.el) - this row is tests and plan text only; do not weaken or remove an assertion; keep the count at 240; never stage `tz.md`; no new U+2014 em dash.
  Closes: F1 round-2 findings 1-3 (and records 4 as accepted)
  Parallelization: Wave 8 | Blocked by: 1-7, 9 | Blocks: the final verification wave
  References: `test/a2ui-test.el:1955-2300`, `a2ui-render.el:568-604` (save-focus), `.omo/evidence/verify-F1-a2ui-r15-templates.md`, `.omo/plans/a2ui-r15-templates.md`, `docs/superpowers/plans/2026-12-13-a2ui-r15-templates.md`
  Acceptance criteria (agent-executable): `rm -f *.elc test/*.elc; ./test/run-tests.sh 2>&1 | tail -3` -> `Ran 240 tests, 240 results as expected, 0 unexpected`; `grep -c '^(ert-deftest' test/a2ui-test.el` = 240; the rewritten dead-marker test fails on an aaccde1 tree and passes at HEAD; under a temporary mutation of `a2ui--patch-node` to `a2ui--redraw-surface`, the four strengthened tests now fail; compile gate silent; `diff <(tail -n +9 docs/superpowers/plans/2026-12-13-a2ui-r15-templates.md) .omo/plans/a2ui-r15-templates.md` empty.
  Commit: Y | `fix(test): make the dead-marker focus test real and pin in-place patching`
  Recommended task executor category: deep-low - precise test surgery with a red-run proof on an archived commit.

- [x] 9. Restore the core/render layering, fix the checkdoc complaint and the remaining docs/spec wording that contradicts the delivered three-part key
  What to do: F2 and F4 round 2 returned CHANGES-REQUESTED with these items.
  (a) F2 must-fix 1: `a2ui-core.el` now calls `a2ui--instance-context` and `a2ui--instance-key`, which are defined in `a2ui-render.el`. Core has no require on rendering and its Commentary promises "No dependency on rendering or transports". Prove with `emacs --batch -Q -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile a2ui-core.el` -> "the function 'a2ui--instance-key' is not known to be defined". Fix by MOVING `a2ui--instance-key`, `a2ui--instance-context` and `a2ui--instance-container` from `a2ui-render.el` into `a2ui-core.el` near `a2ui--referencing-instances` (render already requires core, so render keeps calling them). Then a standalone core compile must exit 0, and `a2ui-render.el a2ui-core.el` in either order must compile clean.
  (b) F2 must-fix 2: checkdoc warns `a2ui-render.el:215: Argument 'container' should appear (as CONTAINER) in the doc string` for `a2ui--instance-key`. Rewrite its docstring so CONTAINER appears as an argument name (e.g. "Return the instance key of component ID at CONTEXT and optionally CONTAINER.") while keeping the `(ID CONTEXT CONTAINER-KEY)` description. checkdoc must be silent on all four product files after this change.
  (c) F2 optional but cheap correctness: `a2ui--resolve-instance`'s direct-key branch accepts a key whose start marker has a position but whose end marker is dead, while `a2ui--node-region` rejects that pair; require both marker positions in the direct branch so a live sibling of the same bare id can be chosen. Also `a2ui--patch-node` resolves the instance twice; pass the resolved key through instead.
  (d) F2 optional test hygiene: `a2ui-test--key-for` (test/a2ui-test.el around 1971) is indented one space too deep; `emacs-lisp-mode` `indent-region` changes only that line.
  (e) F4 finding: docs/templates.md section 3 says "A static node is `(id nil nil)`" and the design spec 6.2 says the same; the code keys a NON-root static node `(id nil CONTAINER-KEY)` (probe: `("a" nil ("root" nil nil))`). Correct both documents: only the root is `(id nil nil)`, and describe the container part. Add one assertion in `a2ui-static-region-addressable-by-id` that the non-root `b` key's container equals the root key.
  (f) F4 finding: design spec section 4 "Structures" (around lines 129-131) still shows `regions ; hash component-id -> (start . end)` and a `focus` slot that the delivered `a2ui--surface` struct does not have. Correct that struct block to match `a2ui-core.el:504-517`: `regions` keyed by the three-element instance key, no `focus` slot, `instance-parents` and `templates` slots listed.
  (g) F4 optional bookkeeping: the plan TL;DR / decision line still says the key is a cons `(component-id . iterator-path)`; note there that the delivered key is the three-element `(ID CONTEXT CONTAINER-KEY)` (leave the historical todo bodies intact). Sync the tracked copy after editing the plan.
  Must NOT do: do not change behaviour of any function beyond the layering move and item (c); do not weaken or drop a test; keep the count at 240; never stage `tz.md`; no new U+2014 em dash; do not touch transports or protocol handler plists.
  Closes: F2 round-2 must-fix 1-2; F4 round-2 follow-up rows 8-10
  Parallelization: Wave 7 | Blocked by: 1-7 | Blocks: 8
  References: `a2ui-core.el:1-30` and `:875-935`, `a2ui-render.el:214-235` and `:568-600`, `docs/templates.md:110-125`, `docs/superpowers/specs/2026-12-12-a2ui-el-design.md:120-140` and `:290-310`, `.omo/evidence/verify-F2-a2ui-r15-templates.md`, `.omo/evidence/verify-F4-a2ui-r15-templates.md`
  Acceptance criteria (agent-executable): `rm -f *.elc test/*.elc; emacs --batch -Q -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile a2ui-core.el` exit 0, no output; the six-file compile gate exit 0, no output; `checkdoc` silent on a2ui.el, a2ui-core.el, a2ui-render.el, a2ui-widgets.el; `./test/run-tests.sh 2>&1 | tail -3` -> `Ran 240 tests, 240 results as expected, 0 unexpected`; `grep -n "Tabs" docs/templates.md` still no template claim; `diff <(tail -n +9 docs/superpowers/plans/2026-12-13-a2ui-r15-templates.md) .omo/plans/a2ui-r15-templates.md` empty.
  Commit: Y | `refactor(core): move the instance key helpers into core and align the remaining wording`
  Recommended task executor category: deep-low - a small move plus doc correction with compile-order proof.

## Final verification wave

> Runs in parallel after ALL todos. ALL must APPROVE. Surface results and wait for the user's explicit okay before declaring complete.
- [ ] F1. Plan compliance audit
- [ ] F2. Code quality review
- [ ] F3. Real manual QA
- [ ] F4. Ideal-state fidelity

F1: every todo row is `[x]`, every Must NOT have was respected (diff review of all nine commits: no transport file, no new dependency, no public rename, no plist change), and the suite/compile gate output is pasted from this session.
F2: zero byte-compile warnings, `a2ui--surface-ancestors` is gone (todo 1 replaced it) with no dangling caller, `a2ui--surface-parents` is still used by `a2ui--dirty-roots`, no duplicated key normalization, checkdoc silent on the new functions, and the `R<n>` comments in touched regions intact.
F3: run the probe and the suite on the committed tree; open a real Emacs, `a2ui-connect-file` or the file stand with a three-row editable template, type in row 1, patch row 2 from a second buffer, confirm the caret and text survive; record the exact commands and output.
F4: walk IS-1..IS-7 one by one against the delivered behaviour and the named test; a shortfall becomes new `- [ ] N.` rows, never a note.

## Commit strategy

Nine commits, one per todo, in plan order, each with its test in the same commit and the suite green:
1. `66983a9` `refactor(render): key regions, focus and patching by component instance`
2. `d1bdc00` `fix(render): resolve nested template paths from the array path`
3. `771c87e` `feat(render): match data changes to template instances and repaint containers on shape change`
4. `90767e5` `fix(widgets): keep the edited instance when a sibling repaints`
5. `aaccde1` `docs: record template instance identity as fixed` - includes `docs/templates.md`, the spec edits, the three cross-references and the tracked plan copy.
6. `20b6e25` `fix(render): identify instances by container and harden instance bookkeeping`
7. `c312a43` `docs: align the tracked record with the delivered key and fix the review findings`
8. row 9: `8f64dd1` `refactor(core): move the instance key helpers into core and align the remaining wording`
9. row 8: this row's commit: `fix(test): make the dead-marker focus test real and pin in-place patching`

F1 finding 4: the punctuation-only em-dash-to-hyphen change in untouched lines of `AGENTS.md`, `README.org` and `docs/testing.md` made by `c312a43` is accepted and not reverted.

Rules: stage only the files a todo touches; never `git add -A`; delete every `.elc` before committing (the suite inflates from stale compiled files); do not push - the maintainer publishes. If a commit's gate fails, fix forward in the same commit, never with a follow-up "oops" commit.

## Success criteria

> One row per IS row. The plan is complete only when every IS row has a delivering todo and a proving QA scenario; F4 checks the delivered behavior against these rows 1:1, and a shortfall becomes new `- [ ] N.` rows, never a note.

| IS | Delivering todo(s) | Proving QA scenario | Evidence |
| --- | --- | --- | --- |
| IS-1 | 1 | `a2ui-template-instance-regions`: three keys, each covering its own item | `.omo/evidence/task-1-a2ui-r15-templates.log` |
| IS-2 | 2, 3 | `a2ui-template-bindings-referencing-names-instance-child` | `.omo/evidence/task-3-a2ui-r15-templates.log` |
| IS-3 | 1, 3 | `a2ui-template-array-grow-shrink` plus `a2ui-template-data-update-patches-one-instance` | `.omo/evidence/task-3-a2ui-r15-templates.log` |
| IS-4 | 1, 4 | `a2ui-template-focus-survives-sibling-patch` | `.omo/evidence/task-4-a2ui-r15-templates.log` |
| IS-5 | 1, 4 | `a2ui-static-region-addressable-by-id` plus the whole pre-existing suite unchanged | `.omo/evidence/task-1-a2ui-r15-templates.log` |
| IS-6 | 2 | `a2ui-template-nested-relative-paths` | `.omo/evidence/task-2-a2ui-r15-templates.log` |
| IS-7 | 5 | the updated probe output equals the documented block; `git grep "documented, not fixed" -- docs ':!docs/superpowers/plans'` is empty | `.omo/evidence/task-5-a2ui-r15-templates.diff` |
