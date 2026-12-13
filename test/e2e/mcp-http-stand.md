# Streamable HTTP MCP stand

The recipe sample (`samples/community/mcp/a2ui-over-mcp-recipe`) speaks only
`stdio` and `sse` — its `--transport` choice has no HTTP-stream value — so
the client's Streamable HTTP path has never run against a real server.
`mcp-http-stand.py` fills that gap: it mounts the same two recipe tools on
the MCP SDK's Streamable HTTP session manager, which issues a session id at
`initialize` and requires it back on every later request.  That is the
exchange the client's `Mcp-Session-Id` / `MCP-Protocol-Version` work exists
for, and it is what this stand measures on the wire.

The stand uses the low-level `mcp.server.lowlevel.Server` like the sample
does, not `FastMCP`, so the tool names, the `_meta.ui` shape and the
resource URIs are the ones the client already handles; no client code is
changed to make the stand pass.

## Run it

```sh
cd /home/fvv/workspace/a2ui.el
uv run --with 'mcp<2' python test/e2e/mcp-http-stand.py --port 8770
```

It prints the bound URL on stdout and serves MCP at `POST /mcp`:

```
MCP Streamable HTTP stand listening at http://127.0.0.1:8770/mcp
```

`--host` (default `127.0.0.1`) and `--path` (default `/mcp`) are the other
options.  `mcp<2` is required: the session manager this stand mounts is the
1.x API.  Measured here: mcp 1.30.0, starlette 1.10.0, uvicorn 0.56.0.

The endpoint answers `406` to a bare `GET` with no `Accept` header.  That is
a live server refusing the request, not a dead port: `curl` exit 7 / HTTP
`000` is the connection-refused case to watch for.

## What it serves

Two tools, mirroring the recipe sample's tool names and `_meta`:

| Tool | `_meta.ui.resourceUri` | Result content |
|---|---|---|
| `get_recipe_form_a2ui` | `a2ui://recipe-form` | text `Initialized recipe form data.` plus an `EmbeddedResource` (`a2ui://recipe-form/data`) carrying one `updateDataModel` envelope for `recipe-form` |
| `get_recipe_a2ui` | `a2ui://recipe-card` | text `Generated custom recipe data.` plus an `EmbeddedResource` (`a2ui://recipe-card/data`) carrying one `updateDataModel` envelope for `recipe-card` |

`resources/read` serves both templates:

- `a2ui://recipe-form` — a `createSurface` envelope for `recipe-form`, then
  `updateComponents` with two `ChoicePicker`s and a `Button` whose action
  calls `get_recipe_a2ui`.
- `a2ui://recipe-card` — a `createSurface` envelope for `recipe-card`, then
  `updateComponents` with the card layout.

Both are `application/a2ui+json` and both are arrays of envelopes, exactly
as the recipe sample sends them.

## Verify it from Emacs

```elisp
(require 'a2ui)
(a2ui-mcp-connect "http://localhost:8770/mcp" "http-stand")
```

Then wait for the tools (`(a2ui--mcp-option conn :tools nil)` becomes
non-nil), call `get_recipe_form_a2ui`, and read `a2ui://recipe-form`.  The
client follows the `_meta.ui.resourceUri` link itself, so the call is
enough — a surface header `── [recipe-form] ──` and the two pickers should
appear.  Call `get_recipe_a2ui` next: that second call is the real proof the
session is reused, because it only succeeds if the client sends the id it
received from `initialize`.

Measured with `/tmp/stand5-probe.el` (see `docs/e2e-report.md` for the
pasted output): `tools=1`, `session-id` non-nil (32 hex characters),
`protocol="2025-06-18"`, `surfaces=("recipe-form")` after the first call and
`("recipe-form" "recipe-card")` after the second, a non-empty buffer and an
empty log.  Killing the stand and calling again reports
`TRANSPORT_ERROR` (`curl exited with 7`) instead of leaving the connection
busy.

## The two traps this stand exists for

1. **The endpoint needs `Mcp-Session-Id` after `initialize`.**  The session
   manager returns the id in the `Mcp-Session-Id` response header of the
   `initialize` reply; every later POST without it is answered
   `400 Bad Request: Missing session ID`.  A client that drops the header
   handshakes and then fails on its first real call.
2. **`resources/read` returns the templates under `contents`.**  The
   templates arrive in `result.contents[]`, each with `mimeType`
   `application/a2ui+json` and its envelope array in `text` — unlike a
   `tools/call` result, which carries them in `content[]`.  A client that
   only looks at `content` renders the data model and no components.

A third header the client now sends, `MCP-Protocol-Version`, is validated by
the same endpoint: a request carrying an unsupported version is answered
`400 Bad Request: Unsupported protocol version: …`.  The stand accepts
`2024-11-05`, `2025-03-26`, `2025-06-18` and `2025-11-25`.

## Stop it

`C-g`/`Ctrl-C` in the terminal that runs it.  Check that nothing is left:

```sh
pgrep -f 'mcp-http-stand' | wc -l   # 0
```

The stand writes no files.  It is a script, not an ERT test: the offline
suite never starts it.
