# MCP stand

The MCP stand uses a real server from the A2UI repository:
`samples/community/mcp/a2ui-over-mcp-recipe`.  Everything below was run on
this machine (GNU Emacs 30.2, uv 0.11.14); the commands are the ones that
actually work, and the failure modes are the ones that were actually hit.

## 1. Check out the upstream repository

The recipe server resolves `a2ui-agent-sdk` from its uv workspace, so a
checkout of only the sample directory cannot be installed.  A plain
`--depth 1` clone of the whole repository is the simplest thing that works:

```sh
git clone --depth 1 https://github.com/a2ui-project/a2ui.git /tmp/a2ui-upstream
cd /tmp/a2ui-upstream
uv sync --package a2ui-mcp-recipe-demo
```

A sparse checkout of just the sample is **not** enough — the checkout
succeeds, but any `uv run`/`uv sync` inside it fails because the workspace
members the server depends on are absent:

```sh
git clone --depth 1 https://github.com/a2ui-project/a2ui.git /tmp/a2ui-narrow
cd /tmp/a2ui-narrow
git sparse-checkout set samples/community/mcp/a2ui-over-mcp-recipe
uv sync --package a2ui-mcp-recipe-demo
```

```
  × Failed to build `a2ui-mcp-recipe-demo @ file:///tmp/.../a2ui-over-mcp-recipe`
  ├─▶ Failed to parse entry: `a2ui-agent-sdk`
  ╰─▶ `a2ui-agent-sdk` references a workspace in `tool.uv.sources` (e.g.,
      `a2ui-agent-sdk = { workspace = true }`), but is not a workspace member
```

To keep a sparse checkout, add every workspace member, e.g.

```sh
git sparse-checkout set samples/community/mcp/a2ui-over-mcp-recipe python \
  e2e/agents/python conformance eval tools/build_catalog tools/decision_adapters \
  samples/agent/adk samples/community/mcp samples/community/agent/adk \
  samples/community/macros
```

which makes `uv sync --package a2ui-mcp-recipe-demo` resolve.

`uv sync --package ...` is the targeted form; a workspace-wide
`uv sync --all-packages` on a full clone also installs (242 packages,
measured exit 0) but pulls the toolchain for every sample, and on a partial
checkout it fails for the same missing-workspace-member reason.  Measured
even with every member above except `tools/`:

```
  × Failed to build `a2ui-decision-playground @ file:///tmp/.../decision_playground`
  ├─▶ Failed to parse entry: `a2ui-decision-adapters`
  ╰─▶ `a2ui-decision-adapters` references a workspace in `tool.uv.sources`
      (e.g., `a2ui-decision-adapters = { workspace = true }`), but is not a
      workspace member
```

That is a *missing checkout*, not a broken repository: the member is
declared at `tools/decision_adapters` in the root `pyproject.toml`, and a
full clone resolves it fine.

## 2. Start the server over stdio — pin `mcp<2`

The server needs MCP SDK 1.x.  With the `mcp` 2.x that the workspace
environment ships (2.3.0 measured), it dies at import time before it
reads a single message:

```
$ uv run python -m server --transport stdio
  File ".../a2ui-over-mcp-recipe/server.py", line 102, in main
    @app.list_resources()
     ^^^^^^^^^^^^^^^^^^
AttributeError: 'Server' object has no attribute 'list_resources'
```

The working invocation is:

```sh
uv run --with 'mcp<2' python -m server --transport stdio
```

which answers a JSON-RPC `initialize` with:

```json
{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"experimental":{},"resources":{"subscribe":false,"listChanged":false},"tools":{"listChanged":false}},"serverInfo":{"name":"a2ui-mcp-recipe-demo","version":"1.30.0"}}}
```

Transport support: the server's `--transport` option is
`click.Choice(["stdio", "sse"])`; there is no Streamable HTTP endpoint.
Our client's live MCP path is **stdio** — that is what was exercised.
`--bypass-verification` defaults to true on this sample, so the capability
check does not reject a client that does not advertise the exact v0.9
catalog id.

## 3. Connect from Emacs

```elisp
(require 'a2ui)
(a2ui-connect-mcp
 "uv run --directory /tmp/a2ui-upstream/samples/community/mcp/a2ui-over-mcp-recipe --with mcp<2 python -m server --transport stdio")
```

Do **not** quote the requirement constraint.  `a2ui-connect-mcp` splits the
string with `split-string-and-unquote` and hands the result to
`make-process` as argv — there is no shell, so `'mcp<2'` arrives as the
literal six characters `'mcp<2'` with its quotes, `uv` treats it as an
unknown package spec, and the connection comes up with zero tools and no
error (measured: `protocol=nil tools=0 state=ready`).  Writing
`--with mcp<2` unquoted works.

## 4. Verify

- the buffer appears with a surface header `── [recipe-form] ──` (`C-c C-v`
  shows the raw components);
- `C-c C-d` shows the data model after the first tool result;
- an unknown tool name is reported as `TOOL_ERROR` instead of failing
  silently (R38).

Measured with this procedure (see `docs/e2e-report.md` for the pasted
output): form and card both render, and a call to `no_such_tool` sets
`last-error` to `TOOL_ERROR`.

Note on `C-c C-l`: this client's protocol log records server
notifications, stderr and errors, not the request/response handshake
traffic.  After a clean handshake and tool call it is empty (0 bytes
measured); after the unknown-tool call it shows the `error` entry.  The
handshake itself was verified over the wire with the raw JSON-RPC
`initialize` exchange above, not through the log.
