# E2E report

Live stands measured on this machine: GNU Emacs 30.2, uv 0.11.14, the
A2UI upstream repository at `/tmp/a2ui-upstream`.  Every row below carries
the command that produced it and its output, pasted as it came out.  No
stand is marked passed without that output; where a stand could not run,
the row says SKIP and quotes the failure.

| Stand | Source | Command | Result | Notes |
|---|---|---|---|---|
| 1. Recorded streams | `catalogs/basic/{v0_9,v0_9_1,v1}/examples` (131 files) | replay script, `a2ui-render-file` | **PASS 131/131** | needs a one-line `messages` extraction, see below |
| 2. ADK restaurant agent | `samples/agent/adk/restaurant_finder` on :10002 | `env -u GEMINI_API_KEY timeout 60 uv run python __main__.py --port 10002` | **SKIP** | exits 1 before binding a port: `ERROR:__main__:Error: GEMINI_API_KEY environment variable not set and GOOGLE_GENAI_USE_VERTEXAI is not TRUE.` |
| 3. MCP server | `samples/community/mcp/a2ui-over-mcp-recipe` | `a2ui-connect-mcp` over stdio | **PASS** | `mcp<2` required; form and card both render |
| 4. Scripted E2E agent | `e2e/agents/python` on :10010 | `./test/e2e/run-a2a-stand.sh` | **PASS** | no API key needed; `root=nil` is correct for v1.0 |
| 5. MCP over Streamable HTTP | `test/e2e/mcp-http-stand.py` on :8770 | `a2ui-mcp-connect "http://localhost:8770/mcp"` | **PASS** | session id issued and reused; two calls on one session |
| 6. Scripted E2E agent re-check, 2026-12-15 | `/tmp/a2ui-upstream` absent | `A2UI_UPSTREAM=/tmp/a2ui-upstream ./test/e2e/run-a2a-stand.sh` | **SKIP** | `SKIP: scripted agent venv not found at /tmp/a2ui-upstream/.venv/bin/python` (exit 2) |

## Stand 1 — official example corpus

The spec calls this "direct replay of the official scenario files through
`a2ui-render-file`".  The files are **not** directly renderable: each one is
a wrapper object with the envelopes under `messages`.

```
$ jq -r 'keys|join(",")' catalogs/basic/*/examples/*.json | sort | uniq -c
      2 customComponents,description,messages,name
    129 description,messages,name
```

```
$ jq -r '.messages[].version // "none"' catalogs/basic/*/examples/*.json | sort | uniq -c
    126 1.0
    258 v0.9
```

Feeding a wrapper to the renderer straight renders nothing, as measured on
one file:

```
$ emacs --batch -Q -L . --eval '(progn (require (quote a2ui))
    (setq a2ui--render-synchronously t)
    (let* ((c (a2ui-render-file "/tmp/a2ui-upstream/catalogs/basic/v1/examples/login-form.json"))
           (b (a2ui--connection-buffer c)))
      (princ (format "wrapper-direct surfaces=%S bytes=%d\n"
                     (a2ui--connection-surface-order c)
                     (with-current-buffer b (buffer-size))))))'
wrapper-direct surfaces=nil bytes=0
EXIT=0
```

So the replay takes the one-line extraction `jq -c '.messages'` per file and
then goes through the normal renderer:

```sh
cd /tmp/a2ui-upstream
mkdir -p /tmp/stand1
for f in catalogs/basic/v0_9/examples/*.json \
         catalogs/basic/v0_9_1/examples/*.json \
         catalogs/basic/v1/examples/*.json; do
  jq -c '.messages' "$f" > "/tmp/stand1/$(echo "$f" | tr '/' '_')"
done
```

Each extracted stream is then rendered with `a2ui-render-file` on a fresh
connection, requiring both a created surface and more than 40 bytes of
rendered text.  The driver (saved as `/tmp/stand1-replay.el`):

```elisp
(add-to-list 'load-path "/home/fvv/workspace/a2ui.el")
(require 'a2ui)
(setq a2ui--render-synchronously t)
(let ((files (sort (directory-files "/tmp/stand1" t "\\.json\\'") #'string<))
      (ok 0) (fail 0))
  (dolist (file files)
    (let* ((conn (condition-case err
                     (a2ui-render-file file)
                   (error (princ (format "ERR %s %S\n" (file-name-nondirectory file) err)) nil)))
           (surfaces (and conn (a2ui--connection-surface-order conn)))
           (buffer (and conn (a2ui--connection-buffer conn)))
           (bytes (and (buffer-live-p buffer)
                       (with-current-buffer buffer (buffer-size)))))
      (if (and surfaces (> (or bytes 0) 40))
          (setq ok (1+ ok))
        (setq fail (1+ fail))
        (princ (format "FAIL %s surfaces=%S bytes=%S\n"
                       (file-name-nondirectory file) surfaces bytes)))))
  (princ (format "TOTAL=%d OK=%d FAIL=%d\n" (length files) ok fail)))
```

```
$ emacs --batch -Q -L . -l /tmp/stand1-replay.el
TOTAL=131 OK=131 FAIL=0
EXIT=0
```

That covers all three published bundles and both envelope dialects
(`v0.9` x258, `1.0` x126) in one run, with no mode switch.  The replay
script sorts `/tmp/stand1/*.json` and drives `a2ui-render-file` over each,
so the extracted file names do not matter; the 131 total, 131 successes and
0 failures are the measured result.

## Stand 2 — ADK restaurant_finder

```sh
cd /tmp/a2ui-upstream/samples/agent/adk/restaurant_finder
env -u GEMINI_API_KEY timeout 60 uv run python __main__.py --port 10002
```

```
$ env -u GEMINI_API_KEY timeout 60 uv run python __main__.py --port 10002 >/tmp/stand2.out 2>/tmp/stand2.err
$ echo "EXIT=$?"
EXIT=1
$ cat /tmp/stand2.out
$ cat /tmp/stand2.err
ERROR:__main__:Error: GEMINI_API_KEY environment variable not set and GOOGLE_GENAI_USE_VERTEXAI is not TRUE.
$ curl -s -o /dev/null -w '%{http_code}\n' --max-time 3 http://localhost:10002/.well-known/agent-card.json
000
$ ss -ltn | grep 10002 || echo "nothing listening on 10002"
nothing listening on 10002
```

The agent raises before it binds a port, so nothing can connect to it: the
card request above fails at the socket level (curl exit 7, HTTP `000`).  The
repository holds no key (its `.env.example` only shows
`GEMINI_API_KEY=your_gemini_api_key_here`), and `GOOGLE_GENAI_USE_VERTEXAI`
is unset on this machine.  This is a SKIP, not a pass and not a vague "needs
a backend": the stand never reached the A2A level.  The ADK scenario it
exists to exercise (restaurant List -> button -> `userAction` -> booking
form with text and date-time inputs -> confirm) therefore remains
unexercised here; only Stand 4's scripted agent covers the A2A wire path.

## Stand 3 — MCP recipe server

Procedure and its traps: `test/e2e/mcp-stand.md`.  The server needs MCP SDK
1.x; the workspace environment ships 2.3.0, which dies at import:

```
$ uv run python -m server --transport stdio </dev/null
EXIT=1
  File ".../a2ui-over-mcp-recipe/server.py", line 102, in main
    @app.list_resources()
     ^^^^^^^^^^^^^^^^^^
AttributeError: 'Server' object has no attribute 'list_resources'
$ uv run python -c 'import importlib.metadata as m; print(m.version("mcp"))'
2.3.0
```

With `--with mcp<2` the same server handshakes:

```
$ printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"probe","version":"0"}}}' |
    uv run --with 'mcp<2' python -m server --transport stdio
{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"experimental":{},"resources":{"subscribe":false,"listChanged":false},"tools":{"listChanged":false}},"serverInfo":{"name":"a2ui-mcp-recipe-demo","version":"1.30.0"}}}
```

Through our client over stdio, the two-stage flow and the error path,
driven by `/tmp/stand3-probe.el`:

```elisp
(add-to-list 'load-path "/home/fvv/workspace/a2ui.el")
(require 'a2ui)
(setq a2ui--render-synchronously t)
(defun stand-wait (pred seconds)
  (let ((deadline (+ (float-time) seconds)))
    (while (and (< (float-time) deadline) (not (funcall pred)))
      (accept-process-output nil 0.2))))
(let* ((dir "/tmp/a2ui-upstream/samples/community/mcp/a2ui-over-mcp-recipe")
       (command (list "uv" "run" "--directory" dir "--with" "mcp<2"
                      "python" "-m" "server" "--transport" "stdio"))
       (conn (a2ui-mcp-connect command "mcp-stand"))
       (buffer (a2ui--connection-buffer conn)))
  (stand-wait (lambda () (a2ui--mcp-option conn :tools nil)) 60)
  (princ (format "protocol=%S tools=%d\n"
                 (a2ui--mcp-option conn :protocol-version nil)
                 (length (a2ui--mcp-option conn :tools nil))))
  (a2ui-mcp-call conn "tools/call"
                 (list (cons "name" "get_recipe_form_a2ui")
                       (cons "arguments" (a2ui-json-parse "{}"))))
  (stand-wait (lambda () (a2ui--connection-surface-order conn)) 60)
  (a2ui--flush conn)
  (princ (format "form surfaces=%S bytes=%d\n"
                 (a2ui--connection-surface-order conn)
                 (with-current-buffer buffer (buffer-size))))
  (princ (format "form render: %s\n"
                 (string-trim
                  (replace-regexp-in-string
                   "[ \t\n]+" " "
                   (with-current-buffer buffer (buffer-string))))))
  (a2ui-mcp-call conn "tools/call"
                 (list (cons "name" "get_recipe_a2ui")
                       (cons "arguments"
                             (a2ui-json-parse
                              "{\"cookingStyle\":[\"Grilled\"],\"protein\":[\"Chicken\"]}"))))
  (stand-wait (lambda () (>= (length (a2ui--connection-surface-order conn)) 2)) 60)
  (a2ui--flush conn)
  (princ (format "card surfaces=%S bytes=%d\n"
                 (a2ui--connection-surface-order conn)
                 (with-current-buffer buffer (buffer-size))))
  (princ (format "card render: %s\n"
                 (string-trim
                  (replace-regexp-in-string
                   "[ \t\n]+" " "
                   (with-current-buffer buffer (buffer-string))))))
  ;; Unknown tool must be REPORTED, not silently ignored (R38).
  (a2ui-mcp-call conn "tools/call"
                 (list (cons "name" "no_such_tool")
                       (cons "arguments" (a2ui-json-parse "{}"))))
  (stand-wait (lambda () (a2ui--connection-last-error conn)) 30)
  (princ (format "unknown-tool last-error=%S\n"
                 (let ((err (a2ui--connection-last-error conn)))
                   (and err (plist-get err :code)))))
  (princ (format "log tail=%S\n"
                 (mapcar (lambda (entry) (nth 1 entry))
                         (seq-take (a2ui--connection-log conn) 4)))))
```

```
$ emacs --batch -Q -L . -l /tmp/stand3-probe.el
protocol="2025-06-18" tools=1
form surfaces=("recipe-form") bytes=278
form render: ── [recipe-form] ── ╭────────────────────────────────────────────────────────────────────────────╮ │ Customize Your Recipe Cooking style: Grilled Protein Type: Chicken [Get Recipe] ╰────────────────────────────────────────────────────────────────────────────╯
card surfaces=("recipe-form" "recipe-card") bytes=675
card render: ── [recipe-form] ── ╭────────────────────────────────────────────────────────────────────────────╮ │ Customize Your Recipe Cooking style: Grilled Protein Type: Chicken [Get Recipe] ╰────────────────────────────────────────────────────────────────────────────╯ ── [recipe-card] ── ╭────────────────────────────────────────────────────────────────────────────╮ │ image: Zesty Herb Grilled Chicken Breast Zesty Herb Grilled Chicken Breast icon: star 4.8 (2,458 reviews) icon: calendarToday 10 min prep icon: shoppingCart 12 min cook Serves 2 ╰────────────────────────────────────────────────────────────────────────────╯
unknown-tool last-error="TOOL_ERROR"
log tail=(error)
EXIT=0
```

Data models after the calls:

```
$ emacs --batch -Q -L . -l /tmp/stand3-log.el
form data-model=(("cookingStyle" . ["Grilled"]) ("protein" . ["Chicken"]))
form components=7
card data-model keys=("image" "title" "rating" "reviewCount" "prepTime" "cookTime" "servings")
card components=17
EXIT=0
```

The exact command line documented in `mcp-stand.md`, run through
`a2ui-connect-mcp` (note: the requirement must be unquoted, because the
client splits argv itself and never involves a shell):

```elisp
(add-to-list 'load-path "/home/fvv/workspace/a2ui.el")
(require 'a2ui)
(setq a2ui--render-synchronously t)
(defun sw (pred seconds)
  (let ((d (+ (float-time) seconds)))
    (while (and (< (float-time) d) (not (funcall pred)))
      (accept-process-output nil 0.2))))
(let* ((conn (a2ui-connect-mcp
              "uv run --directory /tmp/a2ui-upstream/samples/community/mcp/a2ui-over-mcp-recipe --with mcp<2 python -m server --transport stdio"
              "mcp-stand-doc")))
  (sw (lambda () (a2ui--mcp-option conn :tools nil)) 90)
  (princ (format "doc-cmd protocol=%S tools=%d state=%S\n"
                 (a2ui--mcp-option conn :protocol-version nil)
                 (length (a2ui--mcp-option conn :tools nil))
                 (a2ui--connection-state conn)))
  (a2ui-mcp-call conn "tools/call"
                 (list (cons "name" "get_recipe_form_a2ui")
                       (cons "arguments" (a2ui-json-parse "{}"))))
  (sw (lambda () (a2ui--connection-surface-order conn)) 90)
  (a2ui--flush conn)
  (princ (format "doc-cmd surfaces=%S bytes=%d\n"
                 (a2ui--connection-surface-order conn)
                 (with-current-buffer (a2ui--connection-buffer conn) (buffer-size))))
  (let ((log (with-current-buffer (a2ui--connection-buffer conn) (a2ui-show-log))))
    (princ (format "doc-cmd show-log bytes=%d\n" (with-current-buffer log (buffer-size)))))
  (a2ui-mcp-call conn "tools/call"
                 (list (cons "name" "no_such_tool")
                       (cons "arguments" (a2ui-json-parse "{}"))))
  (sw (lambda () (a2ui--connection-last-error conn)) 30)
  (let ((log (with-current-buffer (a2ui--connection-buffer conn) (a2ui-show-log))))
    (princ (format "doc-cmd show-log after-error=%S\n"
                   (with-current-buffer log (buffer-string)))))
  (delete-process (plist-get (a2ui--connection-options conn) :process)))
```

```
$ emacs --batch -Q -L . -l /tmp/stand3-doc.el
doc-cmd protocol="2025-06-18" tools=1 state=ready
doc-cmd surfaces=("recipe-form") bytes=278
doc-cmd show-log bytes=0
doc-cmd show-log after-error="1797152753.7290823 error TOOL_ERROR Unknown tool: no_such_tool
"
EXIT=0
```

Two honest limits:

- The server's `--transport` accepts only `stdio` and `sse`
  (`click.Choice(["stdio", "sse"])`); it has no Streamable HTTP endpoint.
  Only the stdio path was exercised, which is also our client's live MCP
  path.
- `C-c C-l` (the protocol log) records server notifications, stderr and
  errors — not the request/response handshake.  It is empty (0 bytes) after
  a clean handshake and tool call, and shows the `TOOL_ERROR` entry after
  the failed call.  The handshake is evidenced by the raw `initialize`
  exchange above, not by the log.  The spec's "log shows initialize /
  notifications/initialized / tools/call traffic" expectation is therefore
  met over the wire but not visible in that buffer; recorded as observed,
  not claimed as met.

## Stand 4 — scripted E2E agent

```
$ A2UI_UPSTREAM=/tmp/a2ui-upstream ./test/e2e/run-a2a-stand.sh >/tmp/stand4.out 2>/tmp/stand4.err
$ echo "EXIT=$?"
EXIT=0
$ cat /tmp/stand4.out
applied=1 surfaces=1 root=nil buffer-bytes=291
$ cat /tmp/stand4.err
$ ss -ltn | grep 10010 || echo "none"
none
```

(The empty stderr and the closed port confirm the script cleans up the
server it started.)

Its SKIP path, with the venv missing:

```
$ A2UI_UPSTREAM=/nonexistent ./test/e2e/run-a2a-stand.sh; echo "EXIT=$?"
SKIP: scripted agent venv not found at /nonexistent/.venv/bin/python
EXIT=2
```

The card that endpoint serves, probed on a separate instance (the script
only checks that the card answers):

```
$ $A2UI_UPSTREAM/.venv/bin/python -m a2ui_e2e_agent --port 10012 --format direct_json &
$ curl -s --noproxy '*' http://localhost:10012/.well-known/agent-card.json | jq -c '{name,protocolVersion,url,capabilities}'
{"name":"A2UI E2E Test Agent","protocolVersion":"0.3.0","url":"http://localhost:10012","capabilities":{"extensions":[{"description":"Provides agent driven UI using the A2UI JSON format.","params":{"supportedCatalogIds":["https://a2ui.org/specification/v0_9/catalogs/basic/catalog.json"]},"uri":"https://a2ui.org/a2a-extension/a2ui/v0.9"},{"description":"Provides agent driven UI using the A2UI JSON format.","params":{"supportedCatalogIds":["https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"]},"uri":"https://a2ui.org/a2a-extension/a2ui/v1.0"}],"streaming":true}}
```

The card is what makes version negotiation possible without a forced
version: the agent advertises both the v0.9 and the v1.0 A2UI extension.

No API key is involved: the agent replays `conformance/e2e` scenarios with a
scripted model.  (`10012` above is a separate probe instance; the stand
script starts its own server on 10010, and that is the run quoted first.)

`applied=1 surfaces=1` is the pass criterion the check keys its exit status
on.  **`root=nil` is correct, not a failure.**  `createSurface` for v1.0
carries `components`; the root slot is only set by the v0.8 `beginRendering`
form.  The surface still renders (268 bytes of surface); the stand reports
291 bytes in total, because 23 of those are the agent's prose paragraph
`\nPlease sign in below.\n` that the agent-text feature now renders.

Cross-version, same code path, no mode switch — a hand-written v0.8 stream
(`surfaceUpdate` with the nested `{"Text": {...}}` dialect plus
`beginRendering`):

```elisp
(add-to-list 'load-path "/home/fvv/workspace/a2ui.el")
(require 'a2ui)
(setq a2ui--render-synchronously t)
(let* ((conn (a2ui--make-connection :name "v08" :kind 'file :version "v0.8"
                                    :state 'ready
                                    :options (list :seen (make-hash-table :test #'equal))))
       (stream (concat
                "{\"surfaceUpdate\":{\"surfaceId\":\"v08\",\"components\":["
                "{\"id\":\"root\",\"component\":{\"Column\":{\"children\":{\"explicitList\":[\"title\"]}}}},"
                "{\"id\":\"title\",\"component\":{\"Text\":{\"text\":{\"literalString\":\"v0.8 dialect\"},\"usageHint\":\"h2\"}}}"
                "]}}\n"
                "{\"beginRendering\":{\"surfaceId\":\"v08\",\"root\":\"root\"}}\n")))
  (setf (a2ui--connection-send conn) (lambda (&rest _) nil))
  (a2ui--buffer-create conn)
  (a2ui--feed-file-content conn stream)
  (let ((b (a2ui--connection-buffer conn)))
    (princ (format "v0.8 surfaces=%S root=%S bytes=%d\n"
                   (a2ui--connection-surface-order conn)
                   (a2ui--surface-root (a2ui--surface-get conn "v08"))
                   (with-current-buffer b (buffer-size))))))
```

Extracting that block verbatim to `/tmp/v08dir/block.el` and running it:

```
$ emacs --batch -Q -L . -l /tmp/v08dir/block.el
v0.8 surfaces=("v08") root="root" bytes=27
EXIT=0
```

It renders as well: with `buffer-string` printed instead, the same stream
gave `v0.8 render: ── [v08] ── v0.8 dialect` (an earlier, longer probe).

## Stand 5 - MCP over Streamable HTTP

Procedure and its traps: `test/e2e/mcp-http-stand.md`.  Stand 3 could only
reach the recipe sample over stdio: its `--transport` choice has no HTTP
stream value, so the client's Streamable HTTP path had never run against a
real server.  `test/e2e/mcp-http-stand.py` mounts the same two recipe tools
on the MCP SDK's `StreamableHTTPSessionManager` (mcp 1.30.0), which issues a
session id at `initialize` and requires it back afterwards - the exchange
the client's session-id work exists for.  No `.el` file was changed to make
it pass.

The whole run is one script (`/tmp/stand5-run.sh`); its output follows
verbatim.

```
$ sh /tmp/stand5-run.sh
$ curl -s -o /dev/null -w '%{http_code}' http://localhost:8770/mcp
406

$ cat /tmp/mcphttp.out
MCP Streamable HTTP stand listening at http://127.0.0.1:8770/mcp

$ curl initialize  (headers of interest)
HTTP/1.1 200 OK
mcp-session-id (grouped in fours):
2289 294d ca21 4e70 9ee2 a917 4018 5f48

$ POST notifications/initialized with no Mcp-Session-Id
{"jsonrpc":"2.0","id":"server-error","error":{"code":-32600,"message":"Bad Request: Missing session ID"}}
status=400

$ POST with Mcp-Session-Id, unsupported MCP-Protocol-Version
{"jsonrpc":"2.0","id":"server-error","error":{"code":-32600,"message":"Bad Request: Unsupported protocol version: 1999-01-01. Supported versions: 2024-11-05, 2025-03-26, 2025-06-18, 2025-11-25"}}
status=400

$ POST with Mcp-Session-Id and MCP-Protocol-Version: 2025-06-18
status=202

$ emacs --batch -Q -L . -l /tmp/stand5-probe.el
session-id=148d 30e2 ab11 46b3 bdb0 82be c7de b8ff length=32
protocol="2025-06-18" tools=1 state=ready
wait-1=17
call-1 surfaces=("recipe-form") bytes=278
wait-2=296
call-2 surfaces=("recipe-form" "recipe-card") bytes=551
render=── [recipe-form] ── ╭────────────────────────────────────────────────────────────────────────────╮ │ Customize Your Recipe Cooking style: Grilled Protein Type: Chicken [Get Recipe] ╰────────────────────────────────────────────────────────────────────────────╯ ── [recipe-card] ── ╭────────────────────────────────────────────────────────────────────────────╮ │ Zesty Herb Grilled Chicken Breast 4.8 (2,458 reviews) 10 min prep 12 min cook ╰────────────────────────────────────────────────────────────────────────────╯
session-id-after-two-calls=148d 30e2 ab11 46b3 bdb0 82be c7de b8ff
log-before-kill bytes=0
wait-after-kill=(:code "TRANSPORT_ERROR" :message "curl exited with 7" :source transport)
after-kill last-error="TRANSPORT_ERROR" state=ready
log-entries=((error "TRANSPORT_ERROR"))
EXIT=0

$ pgrep -f 'mcp-http-stand[.]py' | wc -l
0
$ curl -s -o /dev/null -w '%{http_code}' http://localhost:8770/mcp
000
```

`406` on a headerless `GET` is the live endpoint refusing it; the `000`
after the kill is the closed port, which is what tells the two apart.

What the client shows, measured: the endpoint answered `initialize` with a
session id (32 hex characters) and the negotiated protocol version
`2025-06-18`; the client carried both back, so the *second* tool call on the
same connection succeeded and created a second surface.
`call-1 surfaces=("recipe-form")`, `call-2 surfaces=("recipe-form"
"recipe-card")` with 551 rendered bytes, both surfaces with real text rather
than only a header, and the session id unchanged across the two calls.

The raw `curl` receipts above show the session rules independently of our
client: a POST without `Mcp-Session-Id` is `400 Bad Request: Missing session
ID`, an unsupported `MCP-Protocol-Version` is `400 Bad Request: Unsupported
protocol version`, and the negotiated pair is accepted with `202`.

The negative check is inside the same run: the probe stops the stand and
issues one more tool call, which sets `last-error` to `TRANSPORT_ERROR`
(`curl exited with 7`) after the bounded wait instead of hanging.  The log
was empty (0 bytes) before the kill and holds exactly one `error` entry
after it.

Two limits, stated rather than glossed: this stand is our own script, not
the upstream sample, because that sample has no Streamable HTTP transport;
and the `render=` line is a single long line in the raw output, kept that
way here rather than rewrapped.

## Stand 6 — 2026-12-15 re-check (SKIP)

Checked on 2026-12-15 against commit `0a1d4cf` while finishing the VUI
migration documentation.  `/tmp/a2ui-upstream` no longer exists on this
machine, so the documented A2A stand cannot start and its venv is
missing:

```
$ ls -ld /tmp/a2ui-upstream
ls: cannot access '/tmp/a2ui-upstream': No such file or directory
$ A2UI_UPSTREAM=/tmp/a2ui-upstream ./test/e2e/run-a2a-stand.sh
SKIP: scripted agent venv not found at /tmp/a2ui-upstream/.venv/bin/python
$ echo "EXIT=$?"
EXIT=2
```

No stand was rerun after the VUI migration; the rows above are the
earlier measurements and are not claimed as re-measured here.

## Where the spec and upstream disagree

The specification text this project was written against names things that do
not exist upstream.  Stated plainly rather than papered over:

- **Protocol `v0.10`.**  Upstream's `specification/versions.json` lists only
  v1.0 (current), v0.9.1, v0.9 and v0.8 (deprecated).  `v0_10` appears
  nowhere in the repository (`grep -rl v0_10 . | wc -l` → 0).  There is no
  v0.10 to test against; v1.0 is what the stands above exercised.
- **Java `springa2ui` stand.**  Not part of the upstream repository
  (`grep -ril springa2ui . | wc -l` → 0) and not built here.  That stand was
  not run.
- **`specification/examples`.**  That directory does not exist; the example
  corpus lives in `catalogs/basic/{v0_9,v0_9_1,v1}/examples`.
- **v0.8 example corpus.**  `catalogs/basic/v0_8` is gone — `git ls-tree
  HEAD catalogs/basic/` lists only `v0_9`, `v0_9_1`, `v1`.  The v0.8
  evidence above is a hand-written stream in the documented v0.8 dialect, not
  an official sample.

Consequently the spec's Stand 4 claim ("v0.8 and v0.10 without switching
modes") is met only in the client-side cross-version sense (v0.8 stream
above, v0.9 and v1.0 through stands 1 and 4); its named external servers do
not exist here and were not tested.

## Suite state

These stands are scripts, not ERT tests; the suite did not change.

```
$ ./test/run-tests.sh
Ran 175 tests, 175 results as expected, 0 unexpected (2026-12-13 09:10:09+0000, 0.406578 sec)
SUITE_EXIT=0

$ grep -c '^(ert-deftest' test/a2ui-test.el
175

$ emacs --batch -Q -L . --eval '(setq byte-compile-error-on-warn t)' \
    -f batch-byte-compile a2ui-core.el a2ui-render.el a2ui-widgets.el \
    a2ui-transport-a2a.el a2ui-transport-mcp.el a2ui.el >/tmp/compile.out 2>&1
COMPILE_EXIT=0
OUTPUT_BYTES=0
```

The six files compile clean with warnings promoted to errors; the scratch
`.elc` files were deleted afterwards.

## Known environment limits

- The ADK restaurant agent needs an LLM backend.  Point it at a Gemini
  compatible endpoint with `GEMINI_API_KEY`, `GOOGLE_GEMINI_BASE_URL` and
  `MODEL_NAME`.  Without a key it exits before binding a port (Stand 2).
- The MCP recipe server needs MCP SDK 1.x and a checkout that includes its
  uv workspace members; see `mcp-stand.md`.
- Java stands are out of scope: the reference Java server is not in the
  upstream repository.
