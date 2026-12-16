# AGENTS.md

Instructions for anyone, human or agent, working in this repository.

## What this is

`a2ui.el` is a native A2UI client and renderer for GNU Emacs 29.4+: it
connects directly to A2A servers (JSON-RPC over HTTP/SSE), AG-UI
endpoints, and MCP servers (stdio, Streamable HTTP), and renders the
generative interfaces they send through VUI.  No wrapper servers; the
only external process is `curl`.

## Environment

- GNU Emacs **29.4 or newer** is required (this machine has 30.2; Ubuntu 24.04's
  stock 29.3 is below this floor). Native JSON is used when available; Emacs 29.x
  builds without it fall back to `json.el`. Run the suite and compile gate on
  both 29.4 and 30.x when touching JSON or auth-source.
- `vui.el` **1.4.0** is a `Package-Requires` dependency. Batch tests and the
  compile gate load it from a checkout at `$VUI_DIR` (default
  `/tmp/vui-el`); set `VUI_DIR` to your own checkout if it lives elsewhere.
- `vui-modes.el` **0.1.0** is a `Package-Requires` dependency. Batch tests
  and the compile gate load it from a checkout at `$VUI_MODES_DIR` (default
  `../vui-modes.el`); set `VUI_MODES_DIR` to your own checkout if it lives
  elsewhere.
- `curl` must be on `PATH`; the transports spawn it.
- `origin` is `https://github.com/vasily-fedorov/a2ui.el` and the
  public branch is `main`. Committing locally is fine; pushing publishes
  immediately, so push only when asked.

## Commands

All commands run from the repository root.

```sh
# Unit tests (322 tests, offline, no process or socket except the one
# documented closed-port failure test).  The runner defaults VUI_DIR
# to /tmp/vui-el.
./test/run-tests.sh

# One group: the argument is an ERT selector, a regexp on test names.
./test/run-tests.sh "a2ui-mcp-"

# Compilation gate: zero warnings, not merely zero errors.
VUI_DIR="${VUI_DIR:-/tmp/vui-el}"
VUI_MODES_DIR="${VUI_MODES_DIR:-../vui-modes.el}"
emacs --batch -Q -L . -L "$VUI_DIR" -L "$VUI_MODES_DIR" \
  --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
```

Verify the test count two ways; a stale `.elc` inflates it:

```sh
./test/run-tests.sh | grep '^Ran'
grep -c '^(ert-deftest' test/a2ui-test.el
```

Both numbers must agree. If the suite reports more, delete `*.elc` in the
root and in `test/` and rerun.

### Traps that have cost real time

- **Never type `t` as the test selector.** `ert-run-tests-batch-and-exit`
  treats the argument as a regexp against test names, so `t` silently drops
  every test whose name lacks a "t". The runner's own no-argument path
  passes `t` and is correct; the hazard is only a hand-typed selector.
- **Always delete `.elc` after the compile gate**, otherwise the suite
  loads compiled files and the counts drift.
- **Native `json-parse-string` interns keys as symbols and
  `json-serialize` rejects string keys.** All callers must go through
  `a2ui-json-parse`, `a2ui-json-serialize`, and `a2ui-json-embed`, which
  preserve the string-key boundary and handle the `json.el` fallback.
  `a2ui-json-serialize` may return unibyte on Emacs 30.x or multibyte on
  Emacs 29.x, so use `a2ui-json-embed` for nested JSON.
- **`let` initialises all values before binding**, so callbacks that close
  over each other need `let*`.
- **An A2A Task result carries its parts in `result.artifacts[].parts` and
  its prose in `result.history` (agent role); `result.artifact` and
  `result.status.message` are the streaming shapes.** The result helpers
  read both; keep them in step when editing the result path.
- **VUI renders asynchronously by default** after `vui-render-delay`.
  Batch tests set `a2ui--render-synchronously` and call `vui-flush-sync`
  (also triggered by the synchronous paths) before asserting on buffer
  text; otherwise the render has not run yet.

## Live stands

`docs/testing.md` is the guide; `docs/e2e-report.md` holds the measured
results. The short version:

```sh
# A2A: a scripted agent, no API key, deterministic.
git clone --depth 1 https://github.com/a2ui-project/a2ui.git /tmp/a2ui-upstream
cd /tmp/a2ui-upstream && uv sync --package a2ui-e2e-agent
cd - && A2UI_UPSTREAM=/tmp/a2ui-upstream ./test/e2e/run-a2a-stand.sh

# AG-UI: any endpoint that has no agent card.  The surface arrives as an
# ACTIVITY_SNAPSHOT event whose activityType is a2ui-surface and whose
# content.a2ui_operations array holds the envelopes; a legacy CUSTOM event
# named a2ui is still read.  It needs a bearer token for the hosted demo.
#   (setq a2ui-authorization-header "Bearer <token>")
#   (a2ui-connect-agui "https://example.test/awp")

# MCP: the recipe sample over stdio (mcp 1.x; the workspace lock has 2.x).
cd /tmp/a2ui-upstream/samples/community/mcp/a2ui-over-mcp-recipe
uv run --with 'mcp<2' python -m server --transport stdio
```

`root=nil` in the A2A stand output is correct for protocol 1.0 - do not
"fix" it.

## Boundaries

- **Documentation lives in `docs/`** (`testing.md`, `e2e-report.md`, and
  `docs/superpowers/{specs,plans}/` for the design and the task plan).
  Scratch work belongs in `.superpowers/sdd/`, which is self-ignoring (its
  own `.gitignore` contains `*`), and is not a deliverable. Do not commit
  drafts.
- **Never record a stand as passed without its pasted command output.** A
  truthful SKIP with the failure message is the deliverable; a fabricated
  PASS is not. `docs/e2e-report.md` records one SKIP (`restaurant_finder`
  needs `GEMINI_API_KEY`) for exactly this reason.
- **Comment only where the code cannot say it.** This package carries a
  handful of `R<n>` comments; each marks a defect that was measured against
  a real server and would otherwise be reintroduced by a well-meaning
  "cleanup". Read them before simplifying a line that looks redundant.
- Commit per logical change with a message in the existing style
  (`feat(area): …`, `fix(area): …`, `docs: …`, `test(e2e): …`).
- Do not reformat or restructure unrelated code while fixing a defect, and
  do not add a new dependency: the package targets Emacs built-ins,
  `vui.el` 1.4.0, `vui-modes.el` 0.1.0, and `curl`.

## Where to look

| Task | File |
|---|---|
| how to install, connect and use it | `README.org` |
| protocol messages, version detection, data model, registry | `a2ui-core.el` |
| surfaces, VUI tree, keyed components, focus | `a2ui-render.el` |
| a widget's appearance or behaviour | `a2ui-widgets.el` |
| A2A and AG-UI wire format, SSE framing, capabilities metadata | `a2ui-transport-a2a.el` |
| MCP handshake, tool calls, resource templates | `a2ui-transport-mcp.el` |
| user-facing commands and key bindings | `a2ui.el` |
| how to test, and what is not covered | `docs/testing.md` |
| what was measured end to end | `docs/e2e-report.md` |
| why a list template keys vnodes by iterator path | `docs/templates.md` |
| v1.0 renderer functions, schema validation, JSON Patch, frame logging | `docs/superpowers/specs/2026-12-15-a2ui-standard-compliance-design.md` |
