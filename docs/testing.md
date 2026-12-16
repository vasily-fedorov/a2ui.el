# Testing

Three layers, each answering a different question. Unit tests answer
"does this function do what the plan says"; byte compilation answers
"will this load without warnings in a clean Emacs"; the live stands
answer "does a real server render through this client", which is the
only one that has ever caught the integration defects in this package.

Everything below runs on GNU Emacs 29.4 or newer with `vui.el` 1.4.0,
`vui-modes.el` 0.1.0, the system `curl` binary, and no other third-party
Emacs packages.

## Unit tests

```sh
./test/run-tests.sh              # whole suite
./test/run-tests.sh "a2ui-mcp-"  # ERT selector: a regexp on test names
```

The runner is `test/run-tests.sh`; the suite is `test/a2ui-test.el` and
is entirely offline: it starts no process, binds no port and opens no
connection. The one deliberate exception is documented under
"Failure-path test" below: it targets a port with nothing listening, so
it exercises a failed transfer without needing a service.

The runner loads `vui.el` from `$VUI_DIR`, defaulting to `/tmp/vui-el`,
and `vui-modes.el` from `$VUI_MODES_DIR`, defaulting to
`../vui-modes.el`, and exits 1 with an error if either is missing. Point
them at your checkouts when they live elsewhere:

```sh
VUI_DIR=/path/to/vui-el VUI_MODES_DIR=/path/to/vui-modes.el ./test/run-tests.sh
```

**Do not pass `t` as the selector.** `ert-run-tests-batch-and-exit`
treats its argument as a selector, and the symbol `t` means "every test
whose name matches the regexp `t`", which silently drops every test
without a `t` in its name. The runner's no-argument path passes `t`
itself and is correct; the hazard is only when typing a selector by hand.

Verify the count two ways, because a stale `.elc` inflates it:

```sh
./test/run-tests.sh | grep '^Ran'
grep -c '^(ert-deftest' test/a2ui-test.el
```

The two numbers must agree. If the suite reports more tests than the
deftest count, delete `*.elc` in the repository root and in `test/` and
rerun.

VUI renders asynchronously by default after `vui-render-delay`; batch
tests set `a2ui--render-synchronously` and call `vui-flush-sync` before
asserting on buffer text.

**Template instance identity.** A `List` or `Row` template is keyed per
item by the instance key `(ID CONTEXT CONTAINER-KEY)`, and mounted in VUI
under `(a2ui SURFACE-ID GENERATION INSTANCE-KEY)`.
`a2ui-template-renders-per-item` proves one rendered instance per array
element keyed by the iterator path;
`a2ui-template-data-update-patches-one-instance` and
`a2ui-template-array-grow-shrink` prove that a data change repaints one
item, or the whole container when the array changes shape;
`a2ui-template-nested-relative-paths` proves the nested context;
`a2ui-template-bindings-referencing-names-instance-child` proves the
lookup; `a2ui-template-focus-survives-sibling-patch` proves the caret
and typed text survive a sibling repaint; and
`a2ui-static-node-update-by-id` proves the static path is unchanged. Two
more pin the container-aware key and replacement:
`a2ui-template-two-containers-share-template` proves two containers with
the same child id and array path do not collide, and
`a2ui-render-replacing-template-container` proves a replaced template
container drops its rows. VUI renderer and plugin contract coverage lives
in `a2ui-vui-*` and `a2ui-plugin-*`. The other recent groups cover v1.0
function RPC (`a2ui-call-renderer-function-*`,
`a2ui-agent-function-response-*`, `a2ui-a2a-response-request-shape`,
`a2ui-call-agent-function-*`, `a2ui-resolve-call-*`,
`a2ui-widget-button-function-call-*`, `a2ui-a2a-send-call-function-*`,
`a2ui-a2a-agui-*`, `a2ui-agui-*`, `a2ui-mcp-call-agent-function-*`),
RFC 6902 JSON Patch (`a2ui-json-patch-applies-rfc6902-operations`,
`a2ui-a2a-activity-delta-*`), schema validation
(`a2ui-validation-*`), mode widgets (`a2ui-widget-org-view-*`,
`a2ui-widget-diff-view-*`, `a2ui-widget-vui-modes-dependency`), and
frame logging (`a2ui-.*-logs-.*-frame`). The suite reports 327 tests,
and `grep -c '^(ert-deftest' test/a2ui-test.el` is 327.
`docs/templates.md` records the measurements.

## Byte-compilation gate

```sh
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"
emacs --batch -Q -L . -L "$VUI_DIR" -L "$VUI_MODES_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

The gate also needs `vui.el` on the load path through `VUI_DIR` (default
`/tmp/vui-el`) and `vui-modes.el` through `VUI_MODES_DIR` (default
`../vui-modes.el`). Exit status 0 with no output is the pass condition: the
target is zero warnings, not zero errors. Delete the `.elc` files
afterwards so the test runner always loads source.

## Live stands

`test/e2e/` holds the runnable checks and `docs/e2e-report.md` holds
what was measured, one row per stand with the command and its output.
No stand is recorded as passed without that output.

### Stand A: scripted A2A agent (no API key)

An agent that replays a recorded scenario instead of calling a model, so
it needs no credentials and is deterministic.

```sh
git clone --depth 1 https://github.com/a2ui-project/a2ui.git /tmp/a2ui-upstream
cd /tmp/a2ui-upstream && uv sync --package a2ui-e2e-agent
cd - && A2UI_UPSTREAM=/tmp/a2ui-upstream ./test/e2e/run-a2a-stand.sh
```

`uv sync --all-packages` does not work on that repository (a workspace
member fails to resolve); sync the one package. The script exits 2 when
the venv is missing and 1 when the server does not start, so it is safe
in CI as a documented skip.

Expected output shape, and what it means:

```
applied=1 surfaces=1 root=nil buffer-bytes=<rendered size>
```

The stable fields are `applied=1 surfaces=1 root=nil`. `applied=1` proves
exactly one A2UI envelope was applied even though the server sends the
same envelope twice (once inside `status.message.parts`, once inside
`artifact.parts`). `root=nil` is correct for protocol 1.0:
`createSurface` carries its components directly, and the surface's `root`
slot is only filled by the v0.8 `beginRendering` form. Do not read
`root=nil` as a failure. `buffer-bytes` is the rendered buffer size and
must be re-measured on the next live run; the earlier value of 268
predates the VUI migration and is historical, not a current expectation.

Set `PORT=…` to move off 10010.

### Stand B: MCP server over stdio

The recipe sample renders a form and then a card, and its action path
reports an unknown tool as an error rather than failing silently. See
`test/e2e/mcp-stand.md` for the procedure; the short version:

```sh
cd /tmp/a2ui-upstream/samples/community/mcp/a2ui-over-mcp-recipe
uv run --with 'mcp<2' python -m server --transport stdio
```

Two constraints that cost real debugging time:

- the sample needs `mcp` 1.x; with `mcp` 2.x it dies at import with
  `'Server' object has no attribute 'list_resources'`;
- it speaks `stdio` or `sse`, **not** Streamable HTTP, so the live MCP
  path is stdio. `--transport sse` is a different protocol
  (`GET /sse` plus `POST /messages/`) and is not what this client speaks.

### Stand D: AG-UI endpoint

An AG-UI server has no agent card: it accepts a run and streams events,
and the surface arrives in an `ACTIVITY_SNAPSHOT` event whose
`activityType` is `a2ui-surface`. Its A2UI envelopes travel in
`content.a2ui_operations`, a JSON array in application order (a
`deleteSurface` then a `createSurface` for the same id on every re-show),
with `messageId` `a2ui-surface-<surfaceId>` and `replace` true. The legacy
`CUSTOM` event named `a2ui` is still read for older servers, but neither
the reference binding nor the demo server emits it now. Connect with
`a2ui-connect-agui` (there is no version to negotiate), and set
`a2ui-authorization-header` when the endpoint wants a bearer token.

What to expect, and the two traps:

- capabilities must travel in `forwardedProps`; without them the run ends
  with `RUN_ERROR` and no UI;
- the envelopes arrive as operations inside one snapshot's
  `a2ui_operations`, not as `updateComponents` and `updateDataModel`
  events of their own, so a surface can be legitimately empty when the
  agent sends data-model operations only; that is the agent's choice, not
  a client bug;
- a `401` is a JSON body, not SSE, so it is reported as
  `TRANSPORT_ERROR` with the server's `detail` text rather than silently
  rendering nothing.

A successful run prints the surface id and a populated buffer, for
example `Crop Barley` / `Area 5 ha` for a field-card prompt.

To prove the auth path without committing a secret, point
`auth-sources` at a throwaway file for one run and leave
`a2ui-authorization-header` nil:

```elisp
(let ((file "/tmp/a2ui-test.authinfo"))
  (with-temp-file file
    (insert "machine a2ui-demo.example.test password <token>\n"))
  (set-file-modes file #o600)          ; replace <token> first
  (unwind-protect
      (let ((auth-sources (list file))
            (a2ui-authorization-header nil))
        (a2ui-connect-agui "https://a2ui-demo.example.test/awp")
        (a2ui-send-message "hello"))
    (delete-file file)))
```

The transport searches by the host and port of the URL (443 for https)
and wraps a bare secret in `Bearer ` itself.  Only a live endpoint that
accepts the token renders a surface in the connection buffer; a dead
host, or a 401, ends in `TRANSPORT_ERROR` in the log and `last-error`,
which is the expected outcome, not a rendering bug.  The file is
deleted on both paths.

### Stand C: official example corpus

Every file under `catalogs/basic/{v0_9,v0_9_1,v1}/examples` is a
**wrapper** object, `{"name": …, "description": …, "messages": […]}`,
whose `messages` array holds the A2UI envelopes. `a2ui-render-file`
accepts that wrapper shape directly; if you extract the array yourself,
feed the array instead. All 131 files render.

## Failure-path test

`a2ui-a2a-send-text` against `http://127.0.0.1:9` (nothing listening) is
an ERT test. It asserts the failure contract rather than the happy path:

- the connection returns to `ready`, never staying in `busy`;
- a `TRANSPORT_ERROR` reaches the connection log and `last-error`;
- no `*a2ui-a2a-*` scratch buffer survives.

The test waits on the state change with a bounded `accept-process-output`
loop; it does not sleep for a fixed time.

## Agent text

The prose an agent sends has its own unit coverage, separate from the
surface tests. `a2ui-render-agent-text-appended` proves a paragraph lands
after the surfaces and that a second turn appends rather than rewrites;
`a2ui-render-agent-text-ignores-blank` proves nil, empty and whitespace
input leave the buffer untouched; `a2ui-a2a-result-text-extraction`
proves the A2A text parts are concatenated and the user-role echo is
skipped; `a2ui-agui-text-message-accumulates` proves the AG-UI
`TEXT_MESSAGE_CONTENT` deltas fold into one paragraph.
`a2ui-render-refresh-preserves-agent-text` proves that a surface refresh
or `a2ui-render-connection` redraw leaves the `vui-stream` transcript
text in the buffer.

To see the text itself rather than the stand's one-line summary, run the
scripted agent (`"$A2UI_UPSTREAM/.venv/bin/python" -m a2ui_e2e_agent
--port 10010 --format direct_json`) and connect from an interactive Emacs
with `a2ui-connect-a2a "http://localhost:10010"`. Send the login prompt:
the scenario opens with "Please sign in below." before the form envelope,
so that sentence appears below the rendered form, and `g` keeps it.

The text section is buffer text, not a surface, so `C-c C-d` shows only
the data model of the surface at point and never includes the prose.

## What the tests do not cover

- **Interactive behaviour.** ERT can activate VUI controls and edit VUI
  fields in batch mode, but real typing, mouse use and window resizing
  are verified by hand. Field state survives a sibling write (see the
  slider/TextField tests), which is the part that used to break.
- **Real interactive minibuffer input** for `ChoicePicker`/`vui-select`
  needs a user; the unit tests stub `completing-read` to assert the
  selection writes the data model.
- **Streamable HTTP for MCP.** No server here offers it; the code path is
  exercised by unit tests over synthesized bodies only.
- **v0.10.** It does not exist upstream: `specification/versions.json`
  lists v1.0 (current), v0.9.1, v0.9 and v0.8 (deprecated). The v0.8
  dialect is covered by a hand-written stream because
  `catalogs/basic/v0_8` no longer exists.
- **The ADK `restaurant_finder` stand.** It exits before binding a port
  without `GEMINI_API_KEY`; `docs/e2e-report.md` records it as SKIP with
  the message it printed.
