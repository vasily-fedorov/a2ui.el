```markdown
# a2ui.el — native A2UI client for GNU Emacs

A2UI (Agent-to-User Interface) renders generative interfaces from a JSON
stream.  `a2ui.el` connects Emacs directly to A2UI servers over A2A
(HTTP/SSE) or MCP (stdio / Streamable HTTP) and renders surfaces with
`widget.el`.  No wrapper servers, no external Emacs packages; the only
external process is `curl`.

## Requirements

- GNU Emacs 30.1 or newer (built with native JSON; the standard Ubuntu
  package is 29.x and will not do)
- the system `curl` binary

## File layout

| File | Purpose |
|---|---|
| `a2ui-core.el` | protocol core: surfaces, data model, registry, actions |
| `a2ui-render.el` | buffer, `a2ui-mode`, regions, diffing, focus |
| `a2ui-widgets.el` | standard catalog and `a2ui-extensions` |
| `a2ui-transport-a2a.el` | A2A JSON-RPC over HTTP/SSE, raw and AG-UI SSE |
| `a2ui-transport-mcp.el` | MCP over stdio and Streamable HTTP |
| `a2ui.el` | commands |

`a2ui-render.el` is the one addition to the file list in the original
specification: it keeps the widget catalog separate from the buffer
plumbing.

## Connecting

```elisp
(require 'a2ui)

;; A2A endpoint; the version is negotiated from the agent card.
(a2ui-connect-a2a "http://localhost:10002")

;; Force a version.
(a2ui-connect-a2a "http://localhost:10010" "v0.9.1")

;; MCP over stdio.
(a2ui-connect-mcp "uv run --directory /path/to/server python -m server")

;; MCP over Streamable HTTP.
(a2ui-connect-mcp "http://localhost:8080/mcp")

;; Replay a recorded stream (JSON array or JSONL).
(a2ui-render-file "~/streams/login.jsonl")
```

## Keys

| Key | Command |
|---|---|
| `TAB` / `S-TAB` | next / previous widget |
| `RET` | activate widget; commit a field |
| `g` | redraw |
| `q` | bury buffer |
| `C-c C-c` | send a message to the agent |
| `C-c C-l` | protocol log |
| `C-c C-d` | data model of the surface |
| `C-c C-v` | raw component JSON |
| `C-c C-k` | disconnect |

## Writing a widget package

```elisp
(require 'a2ui)

(defun my-widget-render (comp-def context-path surface)
  "Render COMP-DEF; CONTEXT-PATH is the enclosing list path."
  (a2ui--insert-chrome "my widget: ")
  (a2ui--insert-chrome
   (format "%s" (a2ui-resolve-value
                 (a2ui--node-prop comp-def "title") context-path surface))))

(a2ui-register-component "MyWidget" #'my-widget-render
                         :catalog "my-catalog"
                         :schema '((type . "object")
                                   (properties . ((title . ((type . "string")))))))

;; Advertise it to servers.
(a2ui-get-client-capabilities "v1.0")
```

Components registered with a schema appear in `inlineCatalogs`; servers
that declare `acceptsInlineCatalogs` can then use them.

## Compatibility notes

- v0.8 (deprecated), v0.9 / v0.9.1 (previous) and v1.0 (current) are
  all accepted, with automatic dialect detection.
- `X-A2A-Extensions` is always sent; without it servers silently fall
  back to a text-only agent.
- Both `application/a2ui+json` and the deprecated
  `application/json+a2ui` MIME types are read;
  `a2ui-write-deprecated-mime` switches the outbound type.
- `Badge`, `Progress` and `CodeBlock` are extensions, not part of the
  standard catalog.

## Tests

```sh
./test/run-tests.sh            # whole suite
./test/run-tests.sh "a2ui-ptr" # one group
```

## License

Apache-2.0.
