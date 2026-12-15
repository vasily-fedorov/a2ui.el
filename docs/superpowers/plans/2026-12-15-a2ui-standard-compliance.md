# Standard Compliance (P1-P8) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the eight A2UI v1.0 compliance and interoperability gaps recorded in `task.md` (P1-P8).

**Architecture:** Keep the existing layering: `a2ui-core.el` holds the protocol, data model, registry and shared helpers; `a2ui-transport-a2a.el` and `a2ui-transport-mcp.el` own their wire formats; `a2ui-widgets.el` and `a2ui-render.el` draw. Each fix extends those modules in place: a warning-level log entry for unknown envelopes, `v0.9.1` in capabilities, no `taskId` in outgoing A2A messages, wire-frame logging on both transports, JSON Patch for `ACTIVITY_DELTA`, a v1.0 renderer-function RPC registry and handler, and catalog-schema validation of component props.

**Tech Stack:** GNU Emacs 30.1+ Lisp (`cl-lib`, `seq`, `subr-x`, `json`, `widget`, `wid-edit`), `curl` subprocesses, ERT. No external packages.

**Spec:** `docs/superpowers/specs/2026-12-15-a2ui-standard-compliance-design.md`

## Global Constraints

- GNU Emacs 30.1 or newer; no new dependency; only external process is `curl`.
- JSON objects are string-keyed alists and arrays are vectors (`a2ui-json-parse` / `a2ui-json-serialize`); read and test them with `a2ui--jget` / `a2ui--jhas` / `a2ui--jobject-p`, never with `assq` on symbols.
- `a2ui-core.el` must not require or call rendering or transport code; render/transport may call core. Prove the layering with a standalone `a2ui-core.el` compile.
- Tests: `./test/run-tests.sh` takes an ERT regexp selector, never the symbol `t`; baseline is 240 tests and the finished plan has 261; cross-check `grep -c '^(ert-deftest' test/a2ui-test.el`.
- Compile gate (zero warnings, not merely zero errors): `emacs --batch -Q -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el`, then `rm -f *.elc test/*.elc`.
- `let` evaluates every initial value before binding; a binding that reads a sibling binding must use `let*` (AGENTS.md traps).
- No U+2014 em dashes in added prose or comments; comments only where the code cannot say it; docstring on every new defun.
- Do not commit untracked `task.md` or `tz.md`; do not push.
- Run `rm -f *.elc test/*.elc` before every test/compile run and after the compile gate.

---

### Task 1: P4 - advertise v0.9.1 in default client capabilities

**Files:**
- Modify: `a2ui-core.el` (`a2ui-get-client-capabilities`)
- Test: `test/a2ui-test.el` (`a2ui-client-capabilities-all-versions`)

**Interfaces:**
- Consumes: `a2ui-version-protocol-string`, `a2ui-version-protocol-strings` (already maps `"v0.9.1"` to `"v0.9.1"` and `"v1.0"` to `"1.0"`).
- Produces: unchanged signature `(a2ui-get-client-capabilities &optional version)`; default list grows to four keys.

- [ ] **Step 1: Update the failing expectation**

In `test/a2ui-test.el`, replace `a2ui-client-capabilities-all-versions` with:

```elisp
(ert-deftest a2ui-client-capabilities-all-versions ()
  ;; R31: the v1.0 entry is keyed by the wire string "1.0".
  (should (equal (sort (mapcar #'car (a2ui-get-client-capabilities)) #'string<)
                 '("1.0" "v0.8" "v0.9" "v0.9.1"))))
```

- [ ] **Step 2: Run the test and confirm it fails**

Run: `./test/run-tests.sh "a2ui-client-capabilities-all-versions"`
Expected: FAIL; the actual sorted list lacks `"v0.9.1"`.

- [ ] **Step 3: Implement the default version list**

In `a2ui-core.el`, in `a2ui-get-client-capabilities`, change

```elisp
    (versions (if version (list version) '("v0.8" "v0.9" "v1.0"))))
```

to

```elisp
    (versions (if version (list version) a2ui-known-versions)))
```

- [ ] **Step 4: Run the test and the suite**

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 240 tests, 240 results as expected, 0 unexpected`.

- [ ] **Step 5: Commit**

```bash
git add a2ui-core.el test/a2ui-test.el
git commit -m "fix(core): advertise v0.9.1 in default client capabilities"
```

---

### Task 2: P2 - unknown envelope is a warning, not an error

**Files:**
- Modify: `a2ui-core.el` (add `a2ui--report-warning`; change `a2ui-handle-message` default branch)
- Test: `test/a2ui-test.el` (`a2ui-unknown-envelope-is-reported` rewritten)

**Interfaces:**
- Produces: `(a2ui--report-warning CONNECTION CODE MESSAGE)`; returns nil, appends `(TIME 'warning CODE MESSAGE)` to the connection log, never sets `last-error`, never calls `a2ui-on-error-functions`.

- [ ] **Step 1: Replace the existing test with the warning expectation**

Replace `a2ui-unknown-envelope-is-reported` with:

```elisp
(ert-deftest a2ui-unknown-envelope-is-reported ()
  (let* ((conn (a2ui-test--conn))
         (errors nil)
         (a2ui-on-error-functions
          (list (lambda (_conn plist) (push (plist-get plist :code) errors)))))
    (should (null (a2ui-handle-message conn (a2ui-json-parse "{\"somethingNew\":{}}"))))
    (should-not errors)
    (should-not (a2ui--connection-last-error conn))
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'warning))
      (should (equal (nth 2 entry) "UNKNOWN_MESSAGE")))))
```

- [ ] **Step 2: Run the test and confirm it fails**

Run: `./test/run-tests.sh "a2ui-unknown-envelope-is-reported"`
Expected: FAIL because the error hook is called and `last-error` is set.

- [ ] **Step 3: Add the warning helper**

In `a2ui-core.el`, immediately after `a2ui--report-error`, add:

```elisp
(defun a2ui--report-warning (connection code message)
  "Record a warning for CONNECTION in its log.
Unlike `a2ui--report-error' a warning never sets `last-error' and
never runs `a2ui-on-error-functions'."
  (when (a2ui--connection-p connection)
    (push (list (float-time) 'warning code message)
          (a2ui--connection-log connection)))
  nil)
```

- [ ] **Step 4: Make the unknown envelope a warning**

In `a2ui-handle-message`, replace the default branch

```elisp
      (_
       (a2ui--report-error connection "UNKNOWN_MESSAGE"
                           (format "Unknown A2UI envelope: %s"
                                   (string-join (mapcar #'car message) ", "))
                           'protocol)
       nil))))
```

with

```elisp
      (_
       (a2ui--report-warning connection "UNKNOWN_MESSAGE"
                             (format "Unknown A2UI envelope: %s"
                                     (string-join (mapcar #'car message) ", ")))
       nil))))
```

- [ ] **Step 5: Run the suite**

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 240 tests, 240 results as expected, 0 unexpected`.

- [ ] **Step 6: Commit**

```bash
git add a2ui-core.el test/a2ui-test.el
git commit -m "fix(core): report unknown envelopes as warnings, not errors"
```

---

### Task 3: P8 - A2A continuation after a terminal task

**Files:**
- Modify: `a2ui-transport-a2a.el` (`a2ui--with-task-fields`, `a2ui-a2a-event-envelopes`)
- Test: `test/a2ui-test.el` (two new tests)

**Interfaces:**
- Produces: `a2ui--with-task-fields` keeps adding `contextId` and never `taskId`; a terminal `result.status.state` in `completed`/`failed`/`canceled`/`rejected` sets `a2ui--connection-task-id` to nil.

- [ ] **Step 1: Write the failing tests**

Add to `test/a2ui-test.el` near the other A2A plumbing tests:

```elisp
(ert-deftest a2ui-a2a-with-task-fields-omits-task-id ()
  (let ((conn (a2ui-test--conn)))
    (setf (a2ui--connection-task-id conn) "t1")
    (setf (a2ui--connection-context-id conn) "c1")
    (let ((message (a2ui--with-task-fields conn (list (cons "role" "user")))))
      (should-not (a2ui--jget message "taskId"))
      (should (equal (a2ui--jget message "contextId") "c1")))))

(ert-deftest a2ui-a2a-terminal-status-clears-task-id ()
  (let* ((conn (a2ui-test--conn))
         (event (list :data
                      (concat "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":"
                              "{\"kind\":\"status-update\",\"taskId\":\"t1\",\"contextId\":\"c1\","
                              "\"status\":{\"state\":\"completed\",\"message\":{\"parts\":[]}}}}"))))
    (a2ui-a2a-event-envelopes conn event)
    (should (equal (a2ui--connection-context-id conn) "c1"))
    (should-not (a2ui--connection-task-id conn))))
```

- [ ] **Step 2: Run the tests and confirm they fail**

Run: `./test/run-tests.sh "a2ui-a2a-with-task-fields-omits-task-id\\|a2ui-a2a-terminal-status-clears-task-id"`
Expected: first fails on `taskId` present; second fails on `task-id` still `"t1"`.

- [ ] **Step 3: Stop sending taskId and clear it on terminal state**

In `a2ui-transport-a2a.el`, change `a2ui--with-task-fields` to only carry `contextId`:

```elisp
(defun a2ui--with-task-fields (connection message)
  "Return MESSAGE extended with the context id of CONNECTION.
A2A continuation after a terminal task must carry the same contextId
and no taskId: the server rejects a new message/send that names a
completed task."
  (let ((message message))
    (when (a2ui--connection-context-id connection)
      (setq message
            (append message
                    (list (cons "contextId"
                                (a2ui--connection-context-id connection))))))
    message))
```

In `a2ui-a2a-event-envelopes`, in the `((a2ui--jhas payload "result") ...)` branch, after setting task-id and context-id, add:

```elisp
        (let ((state (a2ui--jget (a2ui--jget result "status") "state")))
          (when (member state '("completed" "failed" "canceled" "rejected"))
            (setf (a2ui--connection-task-id connection) nil)))
```

- [ ] **Step 4: Run the suite**

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 242 tests, 242 results as expected, 0 unexpected`.

- [ ] **Step 5: Commit**

```bash
git add a2ui-transport-a2a.el test/a2ui-test.el
git commit -m "fix(a2a): drop taskId from message/send and clear it on terminal status"
```

---

### Task 4: P3 - log sent and received frames on A2A and AG-UI

**Files:**
- Modify: `a2ui-core.el` (add `a2ui--log-frame`)
- Modify: `a2ui-transport-a2a.el` (`a2ui-a2a-handle-event`, `a2ui-a2a-send-text`, `a2ui-a2a-send-envelope`)
- Test: `test/a2ui-test.el` (two new tests)

**Interfaces:**
- Produces: `(a2ui--log-frame CONNECTION KIND TEXT)`; log entry `(TIME KIND TEXT)` where KIND is `sent` or `received`. `a2ui-show-log` renders `TIME KIND TEXT` unchanged.

- [ ] **Step 1: Write the failing tests**

```elisp
(ert-deftest a2ui-a2a-handle-event-logs-received-frame ()
  (let* ((conn (a2ui-test--conn))
         (event (list :data "{\"type\":\"RUN_STARTED\",\"threadId\":\"x\"}")))
    (a2ui-a2a-handle-event conn event)
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'received))
      (should (equal (nth 2 entry) (plist-get event :data))))))

(ert-deftest a2ui-a2a-send-text-logs-sent-frame ()
  (let* ((conn (a2ui-test--conn))
         (captured nil))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (_connection file _handler)
                 (with-temp-buffer
                   (insert-file-contents file)
                   (setq captured (buffer-string)))
                 nil)))
      (a2ui-a2a-send-text conn "hi"))
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'sent))
      (should (equal (nth 2 entry) captured)))))
```

- [ ] **Step 2: Run the tests and confirm they fail**

Run: `./test/run-tests.sh "a2ui-a2a-handle-event-logs-received-frame\\|a2ui-a2a-send-text-logs-sent-frame"`
Expected: both fail because the log is nil.

- [ ] **Step 3: Add the logging helper and call it**

In `a2ui-core.el`, after `a2ui--report-warning`, add:

```elisp
(defun a2ui--log-frame (connection kind text)
  "Record a wire frame of KIND on CONNECTION.
KIND is `received' or `sent' and TEXT is the serialized frame."
  (when (and (a2ui--connection-p connection) (stringp text))
    (push (list (float-time) kind text)
          (a2ui--connection-log connection)))
  nil)
```

In `a2ui-a2a-handle-event`, before the existing body, add:

```elisp
  (let ((data (plist-get event :data)))
    (unless (or (null data) (string-blank-p data))
      (a2ui--log-frame connection 'received data)))
```

In `a2ui-a2a-send-text`, build the body once and log it:

```elisp
    (with-temp-file file
      (let ((body (a2ui-json-serialize
                   (if (eq (a2ui-a2a-protocol connection) 'agui)
                       (a2ui-a2a-agui-request connection text)
                     (a2ui-a2a-request connection text)))))
        (insert body)
        (a2ui--log-frame connection 'sent body)))
```

Do the same in `a2ui-a2a-send-envelope` around its `a2ui-json-serialize` call, logging `sent` with the same string written to the file.

Update the existing test `a2ui-a2a-activity-snapshot-ignores-foreign-types`: it asserts `(should-not (a2ui--connection-log conn))`, which is no longer true once every received frame is logged. Replace that assertion with one that checks the log carries no diagnostic for a foreign activity: the only entry is the `received` frame (no `error` or `warning` kind). Update its docstring to say "logs no diagnostic".

- [ ] **Step 4: Run the suite**

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 244 tests, 244 results as expected, 0 unexpected`.

- [ ] **Step 5: Commit**

```bash
git add a2ui-core.el a2ui-transport-a2a.el test/a2ui-test.el
git commit -m "fix(a2a): log sent and received wire frames in the protocol log"
```

---

### Task 5: P3 - log sent and received frames on MCP

**Files:**
- Modify: `a2ui-transport-mcp.el` (`a2ui-mcp-call`, `a2ui--mcp-notify`, `a2ui-mcp-dispatch`)
- Test: `test/a2ui-test.el` (two new tests)

**Interfaces:**
- Consumes: `a2ui--log-frame` from Task 4.
- Produces: each outgoing MCP request logs one `sent` entry; each incoming parsed MCP message logs one `received` entry.

- [ ] **Step 1: Write the failing tests**

```elisp
(ert-deftest a2ui-mcp-dispatch-logs-received-frame ()
  (let* ((conn (a2ui-test--mcp-conn))
         (object (a2ui-json-parse "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"ok\":true}}")))
    (a2ui-mcp-dispatch conn object)
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'received))
      (should (equal (nth 2 entry) (a2ui-json-serialize object))))))

(ert-deftest a2ui-mcp-call-logs-sent-frame ()
  (let* ((conn (a2ui-test--mcp-conn))
         (sent nil))
    (a2ui--mcp-set-option conn :send (lambda (request) (push request sent)))
    (a2ui-mcp-call conn "ping" (a2ui-json-parse "{}"))
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'sent))
      (should (equal (nth 2 entry) (a2ui-json-serialize (car sent)))))))
```

- [ ] **Step 2: Run the tests and confirm they fail**

Run: `./test/run-tests.sh "a2ui-mcp-dispatch-logs-received-frame\\|a2ui-mcp-call-logs-sent-frame"`
Expected: both fail because the log is nil.

- [ ] **Step 3: Log in the MCP call/notify/dispatch paths**

In `a2ui-mcp-dispatch`, at the beginning of the function (before `cond`), add:

```elisp
  (when object
    (a2ui--log-frame connection 'received (a2ui-json-serialize object)))
```

In `a2ui-mcp-call`, log the serialized request before sending it:

```elisp
    (let ((request (a2ui-mcp-request id method params)))
      (a2ui--log-frame connection 'sent (a2ui-json-serialize request))
      (a2ui--mcp-set-option connection :next-id next)
      ...)
```

(keep the rest of the function unchanged).

In `a2ui--mcp-notify`, add at the top of the function:

```elisp
  (a2ui--log-frame connection 'sent (a2ui-json-serialize notification))
```

- [ ] **Step 4: Run the suite**

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 246 tests, 246 results as expected, 0 unexpected`.

- [ ] **Step 5: Commit**

```bash
git add a2ui-transport-mcp.el test/a2ui-test.el
git commit -m "fix(mcp): log sent and received frames in the protocol log"
```

---

### Task 6: P7 - documentation and RUN_FINISHED

**Files:**
- Modify: `a2ui.el` (`a2ui-connect-agui` docstring)
- Modify: `a2ui-transport-a2a.el` (`a2ui-a2a-event-envelopes`: explicit `RUN_FINISHED`)
- Test: `test/a2ui-test.el` (extend `a2ui-a2a-event-envelopes-raw-and-agui`)

**Interfaces:**
- `a2ui-a2a-event-envelopes` returns nil for `RUN_STARTED`, `RUN_FINISHED`, and logs nothing for them.

- [ ] **Step 1: Extend the existing test**

In `a2ui-a2a-event-envelopes-raw-and-agui`, add:

```elisp
    (should-not (a2ui-a2a-event-envelopes
                 conn (list :data "{\"type\":\"RUN_FINISHED\"}")))
```

- [ ] **Step 2: Add the explicit branch**

In `a2ui-a2a-event-envelopes`, after the `RUN_STARTED` branch add:

```elisp
     ;; A finished run needs no action; the thread id was captured at
     ;; RUN_STARTED and surfaces are already applied.
     ((equal (a2ui--jget payload "type") "RUN_FINISHED")
      nil)
```

- [ ] **Step 3: Update the AG-UI constructor docstring**

In `a2ui.el`, change the first two sentences of `a2ui-connect-agui`'s docstring to say that AG-UI streams agent events, the A2UI surface arrives as an `ACTIVITY_SNAPSHOT` activity of type `a2ui-surface` whose `content.a2ui_operations` holds the envelopes, and `CUSTOM` (`name: "a2ui"`) is accepted only as the legacy form. Keep the 404 note and the interactive spec unchanged.

- [ ] **Step 4: Run the suite**

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 246 tests, 246 results as expected, 0 unexpected`.

- [ ] **Step 5: Commit**

```bash
git add a2ui.el a2ui-transport-a2a.el test/a2ui-test.el
git commit -m "docs(a2ui): document ACTIVITY_SNAPSHOT and handle RUN_FINISHED explicitly"
```

---

### Task 7: P6 - apply ACTIVITY_DELTA as JSON Patch

**Files:**
- Create: none
- Modify: `a2ui-core.el` (JSON Patch helpers)
- Modify: `a2ui-transport-a2a.el` (activity store, snapshot/delta, `a2ui-a2a-event-envelopes`)
- Test: `test/a2ui-test.el` (four new tests)

**Interfaces:**
- Produces:
  - `(a2ui--json-patch-apply DOCUMENT PATCH)` where PATCH is a vector of `{op,path,value,from}` objects; returns the patched document or signals an error.
  - activity store in connection options `:activities` (hash `messageId -> (list CONTENT)`, cons wrapper keeps an empty object distinct from absent).
  - `a2ui--a2a-snapshot-content (connection payload)` and `a2ui--a2a-delta-content (connection payload)`.

- [ ] **Step 1: Write the failing tests**

Add to `test/a2ui-test.el`:

```elisp
(ert-deftest a2ui-json-patch-applies-rfc6902-operations ()
  (let ((doc (a2ui-json-parse
              "{\"a\":{\"b\":1},\"items\":[{\"name\":\"x\"},{\"name\":\"y\"}]}")))
    (should (equal (a2ui--jget
                    (a2ui--json-patch-apply
                     doc
                     (a2ui-json-parse
                      "[{\"op\":\"add\",\"path\":\"/a/c\",\"value\":2},{\"op\":\"replace\",\"path\":\"/a/b\",\"value\":9},{\"op\":\"remove\",\"path\":\"/a/c\"}]"))
                    "a")
                   (a2ui-json-parse "{\"b\":9}")))
    (let ((patched (a2ui--json-patch-apply
                    doc
                    (a2ui-json-parse
                     "[{\"op\":\"add\",\"path\":\"/items/-\",\"value\":{\"name\":\"z\"}},{\"op\":\"copy\",\"from\":\"/a/b\",\"path\":\"/copied\"},{\"op\":\"move\",\"from\":\"/items/0\",\"path\":\"/items/1\"}]"))))
      (should (= (length (a2ui--jget patched "items")) 3))
      (should (equal (a2ui--jget patched "copied") 1))
      (should (equal (a2ui--jget (aref (a2ui--jget patched "items") 1) "name") "x")))
    (should-error (a2ui--json-patch-apply
                   doc
                   (a2ui-json-parse "[{\"op\":\"test\",\"path\":\"/a/b\",\"value\":5}]")))))

(ert-deftest a2ui-a2a-activity-delta-applies-patch ()
  (let* ((conn (a2ui-test--conn))
         (snapshot (list :data (concat
                                "{\"type\":\"ACTIVITY_SNAPSHOT\",\"messageId\":\"m1\","
                                "\"activityType\":\"a2ui-surface\",\"content\":{\"a2ui_operations\":["
                                "{\"version\":\"1.0\",\"deleteSurface\":{\"surfaceId\":\"s1\"}}]}}"
                                ))
         (delta (list :data (concat
                             "{\"type\":\"ACTIVITY_DELTA\",\"messageId\":\"m1\","
                             "\"activityType\":\"a2ui-surface\",\"patch\":["
                             "{\"op\":\"add\",\"path\":\"/a2ui_operations/-\",\"value\":"
                             "{\"version\":\"1.0\",\"deleteSurface\":{\"surfaceId\":\"s2\"}}}]}"))))
    (should (= (length (a2ui-a2a-event-envelopes conn snapshot)) 1))
    (let ((envelopes (a2ui-a2a-event-envelopes conn delta)))
      (should (= (length envelopes) 2))
      (should (equal (a2ui--jget (a2ui--jget (nth 1 envelopes) "deleteSurface")
                                 "surfaceId")
                     "s2")))))

(ert-deftest a2ui-a2a-activity-delta-unknown-message-warns ()
  (let* ((conn (a2ui-test--conn))
         (delta (list :data
                      "{\"type\":\"ACTIVITY_DELTA\",\"messageId\":\"nope\",\"activityType\":\"a2ui-surface\",\"patch\":[]}")))
    (should-not (a2ui-a2a-event-envelopes conn delta))
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'warning))
      (should (equal (nth 2 entry) "ACTIVITY_DELTA_UNKNOWN")))))

(ert-deftest a2ui-a2a-activity-delta-invalid-patch-warns ()
  (let* ((conn (a2ui-test--conn))
         (snapshot (list :data
                         "{\"type\":\"ACTIVITY_SNAPSHOT\",\"messageId\":\"m1\",\"activityType\":\"a2ui-surface\",\"content\":{\"a2ui_operations\":[]}}"))
         (delta (list :data
                      "{\"type\":\"ACTIVITY_DELTA\",\"messageId\":\"m1\",\"activityType\":\"a2ui-surface\",\"patch\":[{\"op\":\"bogus\",\"path\":\"/x\"}]}")))
    (a2ui-a2a-event-envelopes conn snapshot)
    (should-not (a2ui-a2a-event-envelopes conn delta))
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'warning))
      (should (equal (nth 2 entry) "ACTIVITY_DELTA_INVALID")))))
```

- [ ] **Step 2: Run the tests and confirm they fail**

Run: `./test/run-tests.sh "a2ui-json-patch-applies-rfc6902-operations\\|a2ui-a2a-activity-delta"`
Expected: FAIL with `void-function a2ui--json-patch-apply` and no envelopes for the delta.

- [ ] **Step 3: Implement JSON Patch helpers in `a2ui-core.el`**

Add near the JSON Pointer helpers (before `a2ui--resolve-path`):

```elisp
(defun a2ui--json-patch-lookup (document tokens)
  "Return (t . VALUE) for TOKENS in DOCUMENT, or nil when absent."
  (if (null tokens)
      (cons t document)
    (let ((token (car tokens))
          (rest (cdr tokens)))
      (cond
       ((vectorp document)
        (let ((index (a2ui--ptr-index token)))
          (and index (< index (length document))
               (a2ui--json-patch-lookup (aref document index) rest))))
       ((a2ui--jobject-p document)
        (let ((cell (assoc token document)))
          (and cell (a2ui--json-patch-lookup (cdr cell) rest))))
       (t nil)))))

(defun a2ui--json-patch-value (document tokens)
  "Return the value at TOKENS in DOCUMENT; signal when absent."
  (let ((found (a2ui--json-patch-lookup document tokens)))
    (unless found
      (error "JSON Patch: path not found: %S" tokens))
    (cdr found)))

(defun a2ui--json-patch-add (document tokens value)
  "Return DOCUMENT with VALUE added at TOKENS."
  (if (null tokens)
      value
    (let ((token (car tokens))
          (rest (cdr tokens)))
      (cond
       ((vectorp document)
        (let* ((length (length document))
               (index (if (equal token "-") length (a2ui--ptr-index token))))
          (unless (and index (<= index length))
            (error "JSON Patch: bad array index: %s" token))
          (if (null rest)
              (vconcat (cl-subseq document 0 index)
                       (vector value)
                       (cl-subseq document index))
            (let ((copy (copy-sequence document)))
              (aset copy index
                    (a2ui--json-patch-add (aref document index) rest value))
              copy))))
       ((a2ui--jobject-p document)
        (if (null rest)
            (let ((cell (assoc token document)))
              (if cell
                  (mapcar (lambda (each)
                            (if (eq each cell) (cons token value) each))
                          document)
                (append document (list (cons token value)))))
          (let ((cell (assoc token document)))
            (unless cell
              (error "JSON Patch: path not found: %s" token))
            (mapcar (lambda (each)
                      (if (eq each cell)
                          (cons token
                                (a2ui--json-patch-add (cdr each) rest value))
                        each))
                    document))))
       (t (error "JSON Patch: cannot add into %S" document))))))

(defun a2ui--json-patch-remove (document tokens)
  "Return DOCUMENT with the value at TOKENS removed."
  (if (null tokens)
      (error "JSON Patch: cannot remove the root")
    (let ((token (car tokens))
          (rest (cdr tokens)))
      (cond
       ((vectorp document)
        (let ((index (a2ui--ptr-index token)))
          (unless (and index (< index (length document)))
            (error "JSON Patch: path not found: %s" token))
          (if (null rest)
              (vconcat (cl-subseq document 0 index)
                       (cl-subseq document (1+ index)))
            (let ((copy (copy-sequence document)))
              (aset copy index
                    (a2ui--json-patch-remove (aref document index) rest))
              copy))))
       ((a2ui--jobject-p document)
        (let ((cell (assoc token document)))
          (unless cell
            (error "JSON Patch: path not found: %s" token))
          (if (null rest)
              (seq-remove (lambda (each) (eq each cell)) document)
            (mapcar (lambda (each)
                      (if (eq each cell)
                          (cons token
                                (a2ui--json-patch-remove (cdr each) rest))
                        each))
                    document))))
       (t (error "JSON Patch: cannot remove from %S" document))))))

(defun a2ui--json-patch-replace (document tokens value)
  "Return DOCUMENT with VALUE replacing the value at TOKENS."
  (if (null tokens)
      value
    (let ((token (car tokens))
          (rest (cdr tokens)))
      (cond
       ((vectorp document)
        (let ((index (a2ui--ptr-index token)))
          (unless (and index (< index (length document)))
            (error "JSON Patch: path not found: %s" token))
          (if (null rest)
              (let ((copy (copy-sequence document)))
                (aset copy index value)
                copy)
            (let ((copy (copy-sequence document)))
              (aset copy index
                    (a2ui--json-patch-replace (aref document index) rest value))
              copy))))
       ((a2ui--jobject-p document)
        (let ((cell (assoc token document)))
          (unless cell
            (error "JSON Patch: path not found: %s" token))
          (if (null rest)
              (mapcar (lambda (each)
                        (if (eq each cell) (cons token value) each))
                      document)
            (mapcar (lambda (each)
                      (if (eq each cell)
                          (cons token
                                (a2ui--json-patch-replace (cdr each) rest value))
                        each))
                    document))))
       (t (error "JSON Patch: cannot replace in %S" document))))))

(defun a2ui--json-patch-one (document operation)
  "Apply one RFC 6902 JSON Patch OPERATION to DOCUMENT."
  (let* ((op (a2ui--jget operation "op"))
         (path (a2ui--ptr-parse (a2ui--jget operation "path")))
         (value (a2ui--jget operation "value")))
    (cond
     ((equal op "add") (a2ui--json-patch-add document path value))
     ((equal op "remove") (a2ui--json-patch-remove document path))
     ((equal op "replace") (a2ui--json-patch-replace document path value))
     ((equal op "move")
      (let* ((from (a2ui--ptr-parse (a2ui--jget operation "from")))
             (moved (a2ui--json-patch-value document from))
             (without (a2ui--json-patch-remove document from)))
        (a2ui--json-patch-add without path moved)))
     ((equal op "copy")
      (let* ((from (a2ui--ptr-parse (a2ui--jget operation "from")))
             (copied (a2ui--json-patch-value document from)))
        (a2ui--json-patch-add document path copied)))
     ((equal op "test")
      (unless (equal (a2ui--json-patch-value document path) value)
        (error "JSON Patch: test failed at %S" path))
      document)
     (t (error "JSON Patch: unknown op %S" op)))))

(defun a2ui--json-patch-apply (document patch)
  "Apply RFC 6902 JSON PATCH array to DOCUMENT and return the result."
  (let ((doc document))
    (dolist (operation (append patch nil) doc)
      (setq doc (a2ui--json-patch-one doc operation)))))
```

- [ ] **Step 4: Store activity content and apply deltas in `a2ui-transport-a2a.el`**

Replace `a2ui--a2a-activity-applied-p` with the two functions below and update the `ACTIVITY_SNAPSHOT` / `ACTIVITY_DELTA` branches:

```elisp
(defun a2ui--a2a-activities (connection)
  "Return the activity store of CONNECTION, creating it."
  (let ((activities (plist-get (a2ui--connection-options connection)
                               :activities)))
    (unless (hash-table-p activities)
      (setq activities (make-hash-table :test #'equal))
      (setf (a2ui--connection-options connection)
            (plist-put (a2ui--connection-options connection)
                       :activities activities)))
    activities))

(defun a2ui--a2a-snapshot-content (connection payload)
  "Store and return the content of snapshot PAYLOAD, or nil when ignored.
AG-UI defaults `replace' to true; when it is false and `messageId'
was already applied, the snapshot is ignored."
  (let* ((id (a2ui--jget payload "messageId"))
         (replace (a2ui--jget payload "replace"))
         (activities (a2ui--a2a-activities connection))
         (content (a2ui--jget payload "content")))
    (unless (and (eq replace a2ui--false)
                 (stringp id)
                 (gethash id activities))
      (when (stringp id)
        (puthash id (list content) activities))
      content)))

(defun a2ui--a2a-delta-content (connection payload)
  "Apply the JSON Patch of ACTIVITY_DELTA PAYLOAD and return the content.
Return nil and log a warning when the delta cannot be applied."
  (let* ((id (a2ui--jget payload "messageId"))
         (activities (a2ui--a2a-activities connection))
         (slot (and (stringp id) (gethash id activities)))
         (patch (a2ui--jget payload "patch")))
    (cond
     ((null slot)
      (a2ui--report-warning connection "ACTIVITY_DELTA_UNKNOWN"
                            (format "ACTIVITY_DELTA for unknown messageId %s"
                                    id))
      nil)
     ((not (vectorp patch))
      (a2ui--report-warning connection "ACTIVITY_DELTA_INVALID"
                            (format "ACTIVITY_DELTA %s has no patch array" id))
      nil)
     (t
      (condition-case err
          (let ((updated (a2ui--json-patch-apply (car slot) patch)))
            (puthash id (list updated) activities)
            updated)
        (error
         (a2ui--report-warning connection "ACTIVITY_DELTA_INVALID"
                               (error-message-string err))
         nil))))))
```

Update the two event branches in `a2ui-a2a-event-envelopes`:

```elisp
     ((equal (a2ui--jget payload "type") "ACTIVITY_SNAPSHOT")
      (cond
       ((not (equal (a2ui--jget payload "activityType")
                    a2ui-a2a-agui-surface-activity))
        nil)
       (t
        (let ((operations (a2ui--jget
                           (a2ui--a2a-snapshot-content connection payload)
                           "a2ui_operations")))
          (when (vectorp operations)
            (seq-filter #'a2ui--jobject-p (append operations nil)))))))
     ((equal (a2ui--jget payload "type") "ACTIVITY_DELTA")
      (cond
       ((not (equal (a2ui--jget payload "activityType")
                    a2ui-a2a-agui-surface-activity))
        nil)
       (t
        (let ((operations (a2ui--jget
                           (a2ui--a2a-delta-content connection payload)
                           "a2ui_operations")))
          (when (vectorp operations)
            (seq-filter #'a2ui--jobject-p (append operations nil)))))))
```

Keep all other branches of `a2ui-a2a-event-envelopes` unchanged.

- [ ] **Step 5: Run the tests and the suite**

Run: `./test/run-tests.sh "a2ui-json-patch-applies-rfc6902-operations\\|a2ui-a2a-activity-delta"`
Expected: 3 tests pass.

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 250 tests, 250 results as expected, 0 unexpected`.

- [ ] **Step 6: Commit**

```bash
git add a2ui-core.el a2ui-transport-a2a.el test/a2ui-test.el
git commit -m "feat(a2ui): apply ACTIVITY_DELTA as RFC 6902 JSON Patch"
```

---

### Task 8: P1 - v1.0 renderer function RPC

**Files:**
- Modify: `a2ui-core.el` (connection slot `response-sender`; function registry; handlers; `a2ui-handle-message`)
- Modify: `a2ui-transport-a2a.el` (`a2ui-a2a-response-request`, `a2ui-a2a-send-renderer-response`, `a2ui-a2a-connect`)
- Modify: `a2ui-transport-mcp.el` (`a2ui-mcp-connect`)
- Test: `test/a2ui-test.el` (seven new tests)

**Interfaces:**
- Consumes: `a2ui--report-warning`, `a2ui--log-frame` from Tasks 2 and 4.
- Produces:
  - `(a2ui-register-function NAME FN &key catalog allowed-callers requires-user-activation)`, `(a2ui-unregister-function NAME &optional catalog)`.
  - `(a2ui--connection-response-sender connection)` struct slot (default nil).
  - `(a2ui--handle-call-renderer-function connection payload version)` and `(a2ui--handle-agent-function-response connection payload)`.
  - `(a2ui--resolve-call-args value context surface)`.
  - `(a2ui-a2a-response-request connection envelope)` and `(a2ui-a2a-send-renderer-response connection envelope)`.

- [ ] **Step 1: Write the failing tests**

Add to `test/a2ui-test.el`:

```elisp
(ert-deftest a2ui-call-renderer-function-sends-value-response ()
  (let* ((conn (a2ui-test--conn))
         (sent nil)
         (called nil)
         (catalog "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"))
    (unwind-protect
        (progn
          (a2ui-register-function
           "getScreenResolution"
           (lambda (args _context _surface)
             (setq called args)
             (vector 1920 1080))
           :catalog catalog
           :allowed-callers "rendererOrAgent")
          (setf (a2ui--connection-response-sender conn)
                (lambda (envelope) (push envelope sent)))
          (a2ui-handle-message
           conn
           (a2ui-json-parse
            "{\"callRendererFunction\":{\"functionCallId\":\"fc1\",\"callFunction\":{\"@call\":\"getScreenResolution\",\"catalogId\":\"https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json\",\"args\":{\"screenIndex\":0}}}}"))
          (should (equal (a2ui--jget called "screenIndex") 0))
          (should (= (length sent) 1))
          (should (equal (a2ui--jget (car sent) "version") "1.0"))
          (let* ((response (a2ui--jget (car sent) "rendererFunctionResponse"))
                 (value (a2ui--jget response "value")))
            (should (equal (a2ui--jget response "functionCallId") "fc1"))
            (should (= (aref value 0) 1920)))
          (should-not (a2ui--connection-last-error conn)))
      (a2ui-unregister-function "getScreenResolution" catalog))))

(ert-deftest a2ui-call-renderer-function-rejects-renderer-only ()
  (let* ((conn (a2ui-test--conn))
         (sent nil)
         (called nil)
         (catalog "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"))
    (unwind-protect
        (progn
          (a2ui-register-function
           "validateLocal"
           (lambda (&rest _) (setq called t) "ok")
           :catalog catalog
           :allowed-callers "rendererOnly")
          (setf (a2ui--connection-response-sender conn)
                (lambda (envelope) (push envelope sent)))
          (a2ui-handle-message
           conn
           (a2ui-json-parse
            "{\"callRendererFunction\":{\"functionCallId\":\"fc1\",\"callFunction\":{\"@call\":\"validateLocal\",\"catalogId\":\"https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json\"}}}"))
          (should-not called)
          (let* ((response (a2ui--jget (car sent) "rendererFunctionResponse"))
                 (error (a2ui--jget response "error")))
            (should (equal (a2ui--jget error "code") "INVALID_FUNCTION_CALL"))))
      (a2ui-unregister-function "validateLocal" catalog))))

(ert-deftest a2ui-call-renderer-function-rejects-bad-catalog ()
  (let* ((conn (a2ui-test--conn))
         (sent nil))
    (setf (a2ui--connection-response-sender conn)
          (lambda (envelope) (push envelope sent)))
    (a2ui-handle-message
     conn
     (a2ui-json-parse
      "{\"callRendererFunction\":{\"functionCallId\":\"fc1\",\"callFunction\":{\"@call\":\"getScreenResolution\"}}}"))
    (let* ((response (a2ui--jget (car sent) "rendererFunctionResponse"))
           (error (a2ui--jget response "error")))
      (should (equal (a2ui--jget error "code") "INVALID_FUNCTION_CALL")))))

(ert-deftest a2ui-call-renderer-function-without-response-channel-warns ()
  (let* ((conn (a2ui-test--conn))
         (called nil)
         (catalog "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"))
    (unwind-protect
        (progn
          (a2ui-register-function
           "getScreenResolution"
           (lambda (&rest _) (setq called t) "x")
           :catalog catalog
           :allowed-callers "rendererOrAgent")
          (a2ui-handle-message
           conn
           (a2ui-json-parse
            "{\"callRendererFunction\":{\"functionCallId\":\"fc1\",\"callFunction\":{\"@call\":\"getScreenResolution\",\"catalogId\":\"https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json\"}}}"))
          (should-not called)
          (should-not (a2ui--connection-last-error conn))
          (let ((entry (car (a2ui--connection-log conn))))
            (should (equal (nth 1 entry) 'warning))))
      (a2ui-unregister-function "getScreenResolution" catalog))))

(ert-deftest a2ui-agent-function-response-resolves-pending ()
  (let* ((conn (a2ui-test--conn))
         (pending (make-hash-table :test #'equal))
         (seen nil))
    (setf (a2ui--connection-options conn)
          (plist-put (a2ui--connection-options conn)
                     :pending-agent-calls pending))
    (puthash "fc9" (lambda (payload) (setq seen payload)) pending)
    (a2ui-handle-message
     conn
     (a2ui-json-parse
      "{\"agentFunctionResponse\":{\"functionCallId\":\"fc9\",\"value\":{\"valid\":true}}}"))
    (should seen)
    (should (equal (a2ui--jget (a2ui--jget seen "value") "valid") t))
    (should-not (gethash "fc9" pending))))

(ert-deftest a2ui-agent-function-response-unknown-id-warns ()
  (let ((conn (a2ui-test--conn)))
    (a2ui-handle-message
     conn
     (a2ui-json-parse
      "{\"agentFunctionResponse\":{\"functionCallId\":\"nope\",\"error\":{\"code\":\"X\",\"message\":\"y\"}}}"))
    (should-not (a2ui--connection-last-error conn))
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'warning)))))

(ert-deftest a2ui-a2a-response-request-shape ()
  (let* ((conn (a2ui-test--conn))
         (envelope (a2ui-json-parse
                    "{\"rendererFunctionResponse\":{\"functionCallId\":\"fc1\",\"value\":\"ok\"}}"))
         (request (a2ui-a2a-response-request conn envelope))
         (parts (a2ui--jget (a2ui--jget (a2ui--jget request "params") "message")
                            "parts")))
    (should (equal (a2ui--jget request "method") "message/send"))
    (should (= (length parts) 1))
    (let ((part (aref parts 0)))
      (should (equal (a2ui--jget part "kind") "data"))
      (should (equal (a2ui--jget (aref (a2ui--jget part "data") 0)
                                 "rendererFunctionResponse")
                     (a2ui--jget envelope "rendererFunctionResponse"))))))
```

- [ ] **Step 2: Run the tests and confirm they fail**

Run: `./test/run-tests.sh "a2ui-call-renderer-function\\|a2ui-agent-function-response\\|a2ui-a2a-response-request-shape"`
Expected: FAIL with `void-function a2ui-register-function` / `a2ui--connection-response-sender` / unknown message warnings.

- [ ] **Step 3: Add the response-sender slot and function registry to `a2ui-core.el`**

In `cl-defstruct (a2ui--connection ...)`, after `(send nil)` add:

```elisp
  (response-sender nil)
```

Near the component registry (before `a2ui-get-client-capabilities` or after `a2ui--inline-catalogs`), add:

```elisp
(defvar a2ui--function-registry (make-hash-table :test #'equal)
  "Function handlers keyed by (CATALOG . NAME).")

(defconst a2ui--standard-function-metadata
  '("required" "regex" "length" "numeric" "email" "formatString"
    "formatNumber" "formatCurrency" "formatDate" "pluralize"
    "openUrl" "and" "or" "not")
  "Names of functions defined by the standard basic catalog.")

(defun a2ui--standard-catalog-id-p (catalog)
  "Return non-nil when CATALOG is a standard catalog id."
  (and (stringp catalog)
       (seq-some (lambda (cell) (equal catalog (cdr cell)))
                 a2ui-standard-catalog-ids)))

(cl-defun a2ui-register-function (name fn &key catalog
                                       (allowed-callers "rendererOnly")
                                       requires-user-activation)
  "Register function NAME with handler FN under CATALOG.
FN is called as (FN ARGS CONTEXT SURFACE) and returns a JSON value.
ALLOWED-CALLERS is \"rendererOnly\", \"agentOnly\" or
\"rendererOrAgent\"; REQUIRES-USER-ACTIVATION blocks agent calls."
  (let* ((catalog (or catalog
                      (cdr (assoc "v1.0" a2ui-standard-catalog-ids))))
         (key (cons catalog name)))
    (puthash key (list :handler fn
                       :allowed-callers allowed-callers
                       :requires-user-activation requires-user-activation)
             a2ui--function-registry)
    name))

(defun a2ui-unregister-function (name &optional catalog)
  "Remove function NAME from CATALOG."
  (remhash (cons (or catalog
                     (cdr (assoc "v1.0" a2ui-standard-catalog-ids)))
                 name)
           a2ui--function-registry))

(defun a2ui--function-definition (name catalog)
  "Return the registration plist of NAME in CATALOG, or nil."
  (or (gethash (cons catalog name) a2ui--function-registry)
      (when (and (a2ui--standard-catalog-id-p catalog)
                 (member name a2ui--standard-function-metadata))
        (list :handler nil
              :allowed-callers "rendererOnly"
              :requires-user-activation (equal name "openUrl")))))
```

Then add the RPC handler helpers after `a2ui-dispatch-action` (before the streaming parsers):

```elisp
(defun a2ui--resolve-call-args (value context surface)
  "Resolve dynamic values nested in JSON VALUE for CONTEXT and SURFACE."
  (cond
   ((vectorp value)
    (vconcat (mapcar (lambda (each)
                       (a2ui--resolve-call-args each context surface))
                     (append value nil))))
   ((a2ui--jobject-p value)
    (let* ((version (or (and surface (a2ui--surface-version surface)) "v1.0"))
           (form (a2ui--normalize-value version value)))
      (if (memq (car form) '(:path :call))
          (a2ui-resolve-value form context surface)
        (mapcar (lambda (cell)
                  (cons (car cell)
                        (a2ui--resolve-call-args (cdr cell) context surface)))
                value))))
   (t value)))

(defun a2ui--renderer-function-error (call-id code message)
  "Return a rendererFunctionResponse body with ERROR for CALL-ID."
  (list (cons "functionCallId" call-id)
        (cons "error" (list (cons "code" code)
                            (cons "message" message)))))

(defun a2ui--renderer-response-envelope (body)
  "Return the v1.0 envelope carrying rendererFunctionResponse BODY."
  (list (cons "version" "1.0")
        (cons "rendererFunctionResponse" body)))

(defun a2ui--send-renderer-function-response (connection body)
  "Send rendererFunctionResponse BODY on CONNECTION."
  (let ((sender (a2ui--connection-response-sender connection)))
    (when sender
      (funcall sender (a2ui--renderer-response-envelope body)))))

(defun a2ui--call-renderer-function-body (connection payload _version)
  "Return the rendererFunctionResponse body for callRendererFunction PAYLOAD."
  (let* ((call-id (a2ui--jget payload "functionCallId"))
         (call (a2ui--jget payload "callFunction"))
         (name (a2ui--jget call "@call"))
         (catalog (a2ui--jget call "catalogId"))
         (surface-id (a2ui--jget payload "surfaceId"))
         (surface (and (stringp surface-id)
                       (a2ui--surface-get connection surface-id))))
    (cond
     ((not (a2ui--jhas call "@call"))
      (a2ui--renderer-function-error call-id "INVALID_FUNCTION_CALL"
                                     "callFunction.@call is missing"))
     ((not (stringp name))
      (a2ui--renderer-function-error call-id "INVALID_FUNCTION_CALL"
                                     "callFunction.@call is not a string"))
     ((not (a2ui--jhas call "catalogId"))
      (a2ui--renderer-function-error call-id "INVALID_FUNCTION_CALL"
                                     "callFunction.catalogId is missing"))
     ((not (stringp catalog))
      (a2ui--renderer-function-error call-id "INVALID_FUNCTION_CALL"
                                     "callFunction.catalogId is not a string"))
     ((and (stringp surface-id) (null surface))
      (a2ui--renderer-function-error call-id "INVALID_FUNCTION_CALL"
                                     (format "Unknown surface %s" surface-id)))
     (t
      (let ((definition (a2ui--function-definition name catalog)))
        (cond
         ((null definition)
          (a2ui--renderer-function-error
           call-id "INVALID_FUNCTION_CALL"
           (format "Function %s is not registered in catalog %s" name catalog)))
         ((not (member (plist-get definition :allowed-callers)
                       '("agentOnly" "rendererOrAgent")))
          (a2ui--renderer-function-error
           call-id "INVALID_FUNCTION_CALL"
           (format "Function %s cannot be called by agent (allowedCallers is %s)"
                   name (plist-get definition :allowed-callers))))
         ((plist-get definition :requires-user-activation)
          (a2ui--renderer-function-error
           call-id "INVALID_FUNCTION_CALL"
           (format "Function %s requires user activation" name)))
         ((null (plist-get definition :handler))
          (a2ui--renderer-function-error
           call-id "INVALID_FUNCTION_CALL"
           (format "Function %s has no local implementation" name)))
         (t
          (condition-case err
              (let* ((surface (and (stringp surface-id) surface))
                     (args (a2ui--resolve-call-args
                            (a2ui--jget call "args") nil surface))
                     (value (funcall (plist-get definition :handler)
                                     args nil surface)))
                (list (cons "functionCallId" call-id)
                      (cons "value" value)))
            (error
             (a2ui--renderer-function-error
              call-id "EXECUTION_ERROR" (error-message-string err)))))))))))

(defun a2ui--handle-call-renderer-function (connection payload version)
  "Handle a callRendererFunction PAYLOAD on CONNECTION.
VERSION is the negotiated protocol version."
  (let ((call-id (a2ui--jget payload "functionCallId")))
    (cond
     ((not (stringp call-id))
      (a2ui--report-warning connection "INVALID_FUNCTION_CALL"
                            "callRendererFunction without functionCallId")
      nil)
     ((null (a2ui--connection-response-sender connection))
      (a2ui--report-warning
       connection "RENDERER_FUNCTION_UNAVAILABLE"
       (format "No rendererFunctionResponse channel on %s; %s not executed"
               (a2ui--connection-kind connection) call-id))
      nil)
     (t
      (let ((body (a2ui--call-renderer-function-body connection payload version)))
        (a2ui--send-renderer-function-response connection body)
        body)))))

(defun a2ui--handle-agent-function-response (connection payload)
  "Resolve the pending renderer-initiated call named by PAYLOAD."
  (let ((call-id (a2ui--jget payload "functionCallId"))
        (pending (plist-get (a2ui--connection-options connection)
                            :pending-agent-calls)))
    (cond
     ((not (stringp call-id))
      (a2ui--report-warning connection "INVALID_FUNCTION_RESPONSE"
                            "agentFunctionResponse without functionCallId")
      nil)
     ((and (not (a2ui--jhas payload "value"))
           (not (a2ui--jhas payload "error")))
      (a2ui--report-warning connection "INVALID_FUNCTION_RESPONSE"
                            (format "agentFunctionResponse %s has neither value nor error"
                                    call-id))
      nil)
     ((and (hash-table-p pending) (gethash call-id pending))
      (let ((callback (gethash call-id pending)))
        (remhash call-id pending)
        (funcall callback payload)
        payload))
     (t
      (a2ui--report-warning connection "INVALID_FUNCTION_RESPONSE"
                            (format "No pending call for %s" call-id))
      nil))))
```

- [ ] **Step 4: Dispatch the two envelopes in `a2ui-handle-message`**

In the `cond` that builds `envelope`, before the default, add:

```elisp
     ((a2ui--jhas message "callRendererFunction")
      (setq envelope (cons 'call-renderer-function
                           (a2ui--jget message "callRendererFunction"))))
     ((a2ui--jhas message "agentFunctionResponse")
      (setq envelope (cons 'agent-function-response
                           (a2ui--jget message "agentFunctionResponse"))))
```

In the `pcase` on `(car envelope)`, add before the default branch:

```elisp
      ('call-renderer-function
       (a2ui--handle-call-renderer-function connection (cdr envelope) version))
      ('agent-function-response
       (a2ui--handle-agent-function-response connection (cdr envelope)))
```

- [ ] **Step 5: Add the A2A response sender and wire it in `a2ui-a2a-connect`**

In `a2ui-transport-a2a.el`, after `a2ui-a2a-envelope-request`, add:

```elisp
(defun a2ui-a2a-response-part (envelope)
  "Return the A2A DataPart carrying rendererFunctionResponse ENVELOPE."
  (list (cons "kind" "data")
        (cons "metadata" (list (cons "mimeType" (a2ui-a2a-part-mime))))
        (cons "data" (vector envelope))))

(defun a2ui-a2a-response-request (connection envelope)
  "Return a message/send request carrying ENVELOPE on CONNECTION."
  (let* ((version (a2ui--connection-version connection))
         (message (a2ui--with-task-fields
                   connection
                   (list (cons "role" "user")
                         (cons "messageId" (format-time-string "%s%N"))
                         (cons "metadata"
                               (a2ui--capabilities-metadata version))
                         (cons "parts"
                               (vector (a2ui-a2a-response-part envelope)))))))
    (list (cons "jsonrpc" "2.0")
          (cons "id" (number-to-string (random 1000000)))
          (cons "method" "message/send")
          (cons "params" (list (cons "message" message))))))

(defun a2ui-a2a-send-renderer-response (connection envelope)
  "Send rendererFunctionResponse ENVELOPE to the A2A server of CONNECTION."
  (let* ((body (a2ui-json-serialize
                (a2ui-a2a-response-request connection envelope)))
         (file (make-temp-file "a2ui_a2a" nil ".json"))
         (coding-system-for-write 'utf-8-unix))
    (with-temp-file file (insert body))
    (a2ui--log-frame connection 'sent body)
    (a2ui--a2a-start-process connection file
                             (lambda (chunk)
                               (a2ui-a2a-handle-chunk connection chunk)))))
```

In `a2ui-a2a-connect`, after setting `a2ui--connection-send`, add:

```elisp
    (when (eq (or protocol 'a2a) 'a2a)
      (setf (a2ui--connection-response-sender connection)
            (lambda (envelope)
              (a2ui-a2a-send-renderer-response connection envelope))))
```

- [ ] **Step 6: Add the MCP response sender in `a2ui-mcp-connect`**

After setting `a2ui--connection-send` in `a2ui-mcp-connect`, add:

```elisp
    (setf (a2ui--connection-response-sender connection)
          (lambda (envelope)
            (a2ui-mcp-call
             connection "tools/call"
             (list (cons "name" "a2ui_function_response")
                   (cons "arguments"
                         (a2ui--jget envelope "rendererFunctionResponse"))))))
```

- [ ] **Step 7: Run the tests and the suite**

Run: `./test/run-tests.sh "a2ui-call-renderer-function\\|a2ui-agent-function-response\\|a2ui-a2a-response-request-shape"`
Expected: all 7 pass.

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 257 tests, 257 results as expected, 0 unexpected`.

- [ ] **Step 8: Commit**

```bash
git add a2ui-core.el a2ui-transport-a2a.el a2ui-transport-mcp.el test/a2ui-test.el
git commit -m "feat(a2ui): handle v1.0 rendererFunctionResponse RPC"
```

---

### Task 9: P5 - validate component props against catalog schemas

**Files:**
- Modify: `a2ui-core.el` (schema table, validation, surface slot `validation-errors`)
- Modify: `a2ui-render.el` (`a2ui--render-surface` clears errors; `a2ui--render-node` renders invalid chrome)
- Test: `test/a2ui-test.el` (four new tests)

**Interfaces:**
- Consumes: `a2ui--component-schema` standard table + `:schema` from `a2ui-register-component`.
- Produces:
  - `a2ui--standard-component-schemas` defconst (version -> ((type . (:required (...) :types (...)))))
  - `(a2ui--schema-compact SCHEMA)` returns `(:required ... :types ...)`.
  - `(a2ui--node-validation-errors surface node)` returns a list of strings.
  - `(a2ui--surface-validation-errors surface)` hash id -> error strings; slot added to `a2ui--surface`.
  - `(a2ui--handle-call-renderer-function ...)` irrelevant here; `a2ui--report-validation-errors (connection surface ids)` reports `VALIDATION_ERROR` per invalid id.
  - Renderer chrome: `⟪invalid: <id> (<type>): <reason>⟫`.

- [ ] **Step 1: Add the compact schema table to `a2ui-core.el`**

Insert this defconst after `a2ui-standard-catalog-ids` (before `a2ui--registry`). The table was derived from the official catalogs `specification/v0_8/json/standard_catalog_definition.json`, `catalogs/basic/v0_9/catalog.json` (same as v0_9_1), and `catalogs/basic/v1/catalog.json`; keys are strings so `assoc` works on parsed JSON values.

```elisp
(defconst a2ui--standard-component-schemas
  '(("v0.8"
    ("Text" . (:required ("text") :types (("text" . "object") ("usageHint" . "string"))))
    ("Image" . (:required ("url") :types (("url" . "object") ("altText" . "object") ("fit" . "string") ("usageHint" . "string"))))
    ("Icon" . (:required ("name") :types (("name" . "object"))))
    ("Video" . (:required ("url") :types (("url" . "object"))))
    ("AudioPlayer" . (:required ("url") :types (("url" . "object") ("description" . "object"))))
    ("Row" . (:required ("children") :types (("children" . "object") ("distribution" . "string") ("alignment" . "string"))))
    ("Column" . (:required ("children") :types (("children" . "object") ("distribution" . "string") ("alignment" . "string"))))
    ("List" . (:required ("children") :types (("children" . "object") ("direction" . "string") ("alignment" . "string"))))
    ("Card" . (:required ("child") :types (("child" . "string"))))
    ("Tabs" . (:required ("tabItems") :types (("tabItems" . "array"))))
    ("Divider" . (:required () :types (("axis" . "string"))))
    ("Modal" . (:required ("entryPointChild" "contentChild") :types (("entryPointChild" . "string") ("contentChild" . "string"))))
    ("Button" . (:required ("child" "action") :types (("child" . "string") ("primary" . "boolean") ("action" . "object"))))
    ("CheckBox" . (:required ("label" "value") :types (("label" . "object") ("value" . "object"))))
    ("TextField" . (:required ("label") :types (("label" . "object") ("text" . "object") ("textFieldType" . "string") ("validationRegexp" . "string"))))
    ("DateTimeInput" . (:required ("value") :types (("value" . "object") ("enableDate" . "boolean") ("enableTime" . "boolean"))))
    ("MultipleChoice" . (:required ("selections" "options") :types (("selections" . "object") ("options" . "array") ("maxAllowedSelections" . "integer") ("variant" . "string") ("filterable" . "boolean"))))
    ("Slider" . (:required ("value") :types (("label" . "object") ("value" . "object") ("minValue" . "number") ("maxValue" . "number")))))
   ("v0.9"
    ("Text" . (:required ("text") :types (("text" . ("object" "string")) ("variant" . "string"))))
    ("Image" . (:required ("url") :types (("url" . ("object" "string")) ("description" . ("object" "string")) ("fit" . "string") ("variant" . "string"))))
    ("Icon" . (:required ("name") :types (("name" . ("object" "string")))))
    ("Video" . (:required ("url") :types (("url" . ("object" "string")))))
    ("AudioPlayer" . (:required ("url") :types (("url" . ("object" "string")) ("description" . ("object" "string")))))
    ("Row" . (:required ("children") :types (("justify" . "string") ("align" . "string"))))
    ("Column" . (:required ("children") :types (("justify" . "string") ("align" . "string"))))
    ("List" . (:required ("children") :types (("direction" . "string") ("align" . "string") ("listStyle" . "string"))))
    ("Card" . (:required ("child") :types ()))
    ("Tabs" . (:required ("tabs") :types (("tabs" . "array"))))
    ("Modal" . (:required ("trigger" "content") :types ()))
    ("Divider" . (:required () :types (("axis" . "string"))))
    ("Button" . (:required ("child" "action") :types (("variant" . "string"))))
    ("TextField" . (:required ("label") :types (("label" . ("object" "string")) ("value" . ("object" "string")) ("variant" . "string") ("validationRegexp" . "string"))))
    ("CheckBox" . (:required ("label" "value") :types (("label" . ("object" "string")) ("value" . ("object" "boolean")))))
    ("ChoicePicker" . (:required ("options" "value") :types (("label" . ("object" "string")) ("variant" . "string") ("options" . "array") ("value" . ("object" "array")) ("displayStyle" . "string") ("filterable" . "boolean"))))
    ("Slider" . (:required ("value" "max") :types (("label" . ("object" "string")) ("min" . "number") ("max" . "number") ("value" . ("object" "number")))))
    ("DateTimeInput" . (:required ("value") :types (("value" . ("object" "string")) ("enableDate" . "boolean") ("enableTime" . "boolean") ("label" . ("object" "string"))))))
   ("v1.0"
    ("Text" . (:required ("text") :types (("text" . ("object" "string")) ("variant" . "string"))))
    ("Image" . (:required ("url") :types (("url" . ("object" "string")) ("description" . ("object" "string")) ("fit" . "string") ("variant" . "string"))))
    ("Icon" . (:required ("name") :types (("name" . ("object" "string")))))
    ("Video" . (:required ("url") :types (("url" . ("object" "string")) ("posterUrl" . ("object" "string")))))
    ("AudioPlayer" . (:required ("url") :types (("url" . ("object" "string")) ("description" . ("object" "string")))))
    ("Row" . (:required ("children") :types (("justify" . "string") ("align" . "string"))))
    ("Column" . (:required ("children") :types (("justify" . "string") ("align" . "string"))))
    ("List" . (:required ("children") :types (("direction" . "string") ("align" . "string"))))
    ("Card" . (:required ("child") :types ()))
    ("Tabs" . (:required ("tabs") :types (("tabs" . "array"))))
    ("Modal" . (:required ("trigger" "content") :types ()))
    ("Divider" . (:required () :types (("axis" . "string"))))
    ("Button" . (:required ("child" "action") :types (("variant" . "string"))))
    ("TextField" . (:required ("label" "value") :types (("label" . ("object" "string")) ("value" . ("object" "string")) ("placeholder" . ("object" "string")) ("variant" . "string"))))
    ("CheckBox" . (:required ("label" "value") :types (("label" . ("object" "string")) ("value" . ("object" "boolean")))))
    ("ChoicePicker" . (:required ("options" "value") :types (("label" . ("object" "string")) ("variant" . "string") ("options" . "array") ("value" . ("object" "array")) ("displayStyle" . "string") ("filterable" . "boolean"))))
    ("Slider" . (:required ("value" "max") :types (("label" . ("object" "string")) ("min" . "number") ("max" . "number") ("value" . ("object" "number")) ("steps" . "integer"))))
    ("DateTimeInput" . (:required ("value") :types (("value" . ("object" "string")) ("enableDate" . "boolean") ("enableTime" . "boolean") ("label" . ("object" "string")))))))
  "Compact required/type schemas of the standard basic catalog per version.")
```

- [ ] **Step 2: Write the four failing tests**

```elisp
(ert-deftest a2ui-validation-reports-missing-required-prop ()
  (let* ((conn (a2ui-test--conn))
         (buffer (a2ui--buffer-create conn)))
    (setq a2ui--render-synchronously t)
    (a2ui-test--apply
     conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"root\":\"root\"}}")
    (a2ui-test--apply
     conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\"}]}}")
    (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                   "VALIDATION_ERROR"))
    (with-current-buffer buffer
      (should (string-match-p "invalid: root (Text)" (buffer-string))))))

(ert-deftest a2ui-validation-reports-wrong-type ()
  (let* ((conn (a2ui-test--conn))
         (buffer (a2ui--buffer-create conn)))
    (setq a2ui--render-synchronously t)
    (a2ui-test--apply
     conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"root\":\"root\"}}")
    (a2ui-test--apply
     conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":123}]}}")
    (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                   "VALIDATION_ERROR"))
    (with-current-buffer buffer
      (should (string-match-p "invalid: root (Text)" (buffer-string))))))

(ert-deftest a2ui-validation-skips-dynamic-values ()
  (let* ((conn (a2ui-test--conn)))
    (setq a2ui--render-synchronously t)
    (a2ui-test--apply
     conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"root\":\"root\"}}")
    (a2ui-test--apply
     conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":{\"path\":\"/x\"}}]}}")
    (should-not (a2ui--connection-last-error conn))))

(ert-deftest a2ui-validation-uses-extension-schema ()
  (let* ((conn (a2ui-test--conn)))
    (unwind-protect
        (progn
          (a2ui-register-component
           "Custom" (lambda (&rest _) nil) :catalog "customcat"
           :schema (a2ui-json-parse
                    "{\"type\":\"object\",\"required\":[\"label\"],\"properties\":{\"label\":{\"type\":\"string\"}}}"))
          (setq a2ui--render-synchronously t)
          (a2ui-test--apply
           conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"customcat\",\"root\":\"root\"}}")
          (a2ui-test--apply
           conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Custom\"}]}}")
          (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                         "VALIDATION_ERROR")))
      (a2ui-unregister-component "Custom" "customcat"))))
```

- [ ] **Step 3: Run the tests and confirm they fail**

Run: `./test/run-tests.sh "a2ui-validation-"`
Expected: FAIL because no validation exists.

- [ ] **Step 4: Add the surface slot and validation helpers to `a2ui-core.el`**

In `cl-defstruct (a2ui--surface ...)`, add:

```elisp
  (validation-errors (make-hash-table :test #'equal))
```

After the standard schema defconst, add:

```elisp
(defun a2ui--standard-schema-version (version)
  "Return the schema table key for VERSION."
  (cond ((equal version "v0.9.1") "v0.9")
        ((member version '("v0.8" "v0.9" "v1.0")) version)
        (t "v1.0")))

(defun a2ui--schema-compact (schema)
  "Return (:required ... :types ...) compacted from JSON schema SCHEMA."
  (when (a2ui--jobject-p schema)
    (list
     :required (append (a2ui--jget schema "required") nil)
     :types (mapcar
             (lambda (cell)
               (let ((type (a2ui--jget (cdr cell) "type")))
                 (cons (car cell)
                       (cond ((stringp type) type)
                             ((vectorp type) (append type nil))
                             (t nil)))))
             (a2ui--jget schema "properties")))))

(defun a2ui--component-schema (surface type)
  "Return the compact schema plist for component TYPE on SURFACE."
  (let* ((version (a2ui--standard-schema-version
                   (a2ui--surface-version surface)))
         (standard (cdr (assoc type
                               (cdr (assoc version
                                           a2ui--standard-component-schemas))))))
    (or standard
        (let ((schema (seq-some
                       (lambda (catalog)
                         (plist-get (gethash (cons catalog type) a2ui--registry)
                                    :schema))
                       (list (a2ui--surface-catalog-id surface)
                             a2ui-catalog-extensions
                             a2ui-catalog-standard))))
          (and schema (a2ui--schema-compact schema))))))

(defun a2ui--literal-value (form)
  "Return the literal payload of normalized FORM, or `dynamic'."
  (cond
   ((eq (car-safe form) :lit) (nth 1 form))
   ((eq (car-safe form) :raw)
    (let ((raw (nth 1 form)))
      (if (and (a2ui--jobject-p raw)
               (or (a2ui--jhas raw "@path") (a2ui--jhas raw "path")
                   (a2ui--jhas raw "@call") (a2ui--jhas raw "call")
                   (a2ui--jhas raw "literalString")
                   (a2ui--jhas raw "literalNumber")
                   (a2ui--jhas raw "literalBoolean")))
          'dynamic
        raw)))
   (t 'dynamic)))

(defun a2ui--json-type (value)
  "Return the JSON type name of VALUE."
  (cond ((stringp value) "string")
        ((integerp value) "integer")
        ((floatp value) "number")
        ((or (eq value t) (eq value a2ui--false)) "boolean")
        ((eq value a2ui--null) "null")
        ((vectorp value) "array")
        ((and (listp value) (a2ui--jobject-p value)) "object")
        (t nil)))

(defun a2ui--json-type-matches-p (value expected)
  "Return non-nil when VALUE matches EXPECTED JSON type name or list."
  (let ((actual (a2ui--json-type value)))
    (cond
     ((stringp expected)
      (or (equal actual expected)
          (and (equal expected "number")
               (member actual '("integer" "number")))))
     ((listp expected)
      (seq-some (lambda (name) (a2ui--json-type-matches-p value name))
                expected))
     (t t))))

(defun a2ui--node-validation-errors (surface node)
  "Return the validation messages for NODE on SURFACE.
v0.8 schemas describe wire wrapper objects that the IR unwraps
(`literalString' -> a literal), so for v0.8 only `required' is
checked; v0.9 and v1.0 also check literal types."
  (let* ((schema (a2ui--component-schema surface (a2ui--node-type node)))
         (props (a2ui--node-props node))
         (errors nil))
    (dolist (name (plist-get schema :required))
      (unless (assoc name props)
        (push (format "missing required property %s" name) errors)))
    (unless (equal (a2ui--surface-version surface) "v0.8")
      (dolist (cell (plist-get schema :types))
        (let* ((name (car cell))
               (expected (cdr cell))
               (form (cdr (assoc name props))))
          (when form
            (let ((literal (a2ui--literal-value form)))
              (unless (eq literal 'dynamic)
                (unless (a2ui--json-type-matches-p literal expected)
                  (push (format "property %s has type %s, expected %s"
                                name (or (a2ui--json-type literal) "unknown")
                                (if (listp expected)
                                    (string-join expected " or ")
                                  expected))
                        errors))))))))
    (nreverse errors)))

(defun a2ui--report-validation-errors (connection surface ids)
  "Report validation errors of IDS on SURFACE to CONNECTION."
  (dolist (id ids)
    (let ((errors (gethash id (a2ui--surface-validation-errors surface))))
      (when errors
        (a2ui--report-error connection "VALIDATION_ERROR"
                            (format "Component %s: %s" id
                                    (string-join errors "; "))
                            'validation)))))
```

In `a2ui--surface-set-components`, after `(puthash id node (a2ui--surface-components surface))` add:

```elisp
          (let ((errors (a2ui--node-validation-errors surface node)))
            (if errors
                (puthash id errors (a2ui--surface-validation-errors surface))
              (remhash id (a2ui--surface-validation-errors surface))))
```

In `a2ui--handle-update-components`, capture the changed list and report:

```elisp
  (let* ((id (a2ui--jget payload "surfaceId"))
         (surface (a2ui--surface-ensure connection id version))
         (changed (a2ui--surface-set-components
                   surface (a2ui--jget payload "components") version)))
    (a2ui--report-validation-errors connection surface changed)
    (list :surface surface :dirty changed)))
```

In `a2ui--handle-create-surface`, capture the changed list from `a2ui--surface-set-components` and call `a2ui--report-validation-errors` before the `(list :surface surface :redraw id)`.

- [ ] **Step 5: Render invalid components in `a2ui-render.el`**

Do NOT clear `validation-errors` in `a2ui--render-surface`: the errors are computed when components arrive and must survive a redraw so the invalid chrome stays visible.

In `a2ui--render-node`, inside the `cond` after the `(null node)` branch and before the renderer dispatch, add:

```elisp
     ((gethash (car key) (a2ui--surface-validation-errors surface))
      (let ((errors (gethash (car key)
                             (a2ui--surface-validation-errors surface))))
        (a2ui--insert-chrome
         (format "⟪invalid: %s (%s): %s⟫" (car key) (a2ui--node-type node)
                 (string-join errors "; "))
         'help-echo (string-join errors "; "))))
```

- [ ] **Step 6: Run the tests and the suite**

Run: `./test/run-tests.sh "a2ui-validation-"`
Expected: 4 tests pass.

Run: `rm -f *.elc test/*.elc; ./test/run-tests.sh`
Expected: `Ran 261 tests, 261 results as expected, 0 unexpected`.

If an existing test fails because its fixture omits a required prop or has a wrong literal type, add the missing prop to that fixture (do not weaken validation and do not change unrelated assertions). Known fixtures that need a schema-required prop under the default v0.9 surface version while keeping the old prop the widget reads: `Slider` fixtures carry `maxValue` and need `"max"` added too (the widget still reads `maxValue`); the `ChoicePicker` options-only fixture needs `"value": []`; the empty-TextField typing fixture needs `"label": ""`.

- [ ] **Step 7: Commit**

```bash
git add a2ui-core.el a2ui-render.el test/a2ui-test.el
git commit -m "feat(a2ui): validate component props against catalog schemas"
```

---

### Task 10: P7 - sync design spec, README and test counts

**Files:**
- Modify: `docs/superpowers/specs/2026-12-12-a2ui-el-design.md`
- Modify: `README.org`
- Modify: `docs/testing.md`
- Modify: `AGENTS.md`

- [ ] **Step 1: Update the design spec**

In `docs/superpowers/specs/2026-12-12-a2ui-el-design.md`:
- Lines 193-194 (`callRendererFunction` / `agentFunctionResponse`): state the real behaviour: registry `a2ui-register-function` with `allowed-callers`/`requires-user-activation`, catalogId checks, `rendererFunctionResponse` sent over A2A DataPart and MCP `a2ui_function_response`, AG-UI/file fail closed with a warning; `agentFunctionResponse` resolves pending renderer-initiated calls; `callAgentFunction` outgoing is not implemented (documented limitation).
- Line 207 (`Неизвестный конверт`): keep "предупреждение в лог соединения, не ошибка" and add that `last-error` is not set.
- Add/adjust the A2A section (lines ~404, ~417): `params.message = {role, messageId, parts, contextId?}` (no `taskId`), terminal task clears `taskId`, and frames are logged.
- Add short subsections or sentences for: schema validation (`VALIDATION_ERROR`, `⟪invalid: ...⟫`), `ACTIVITY_DELTA` JSON Patch, `ACTIVITY_SNAPSHOT` activity store, `RUN_FINISHED`.

- [ ] **Step 2: Update README and testing docs**

In `README.org` add a Compatibility note (keep existing `=...=` markup): templates were covered earlier; add one sentence about v1.0 function RPC, schema validation and frame logging. In `docs/testing.md` update the test count from 240 to 261 and mention the new test groups (functions RPC, JSON Patch, validation, logging). In `AGENTS.md:30` change `240 tests` to `261 tests`.

- [ ] **Step 3: Run the final gates**

Run:

```bash
rm -f *.elc test/*.elc
./test/run-tests.sh 2>&1 | tail -3
grep -c '^(ert-deftest' test/a2ui-test.el
emacs --batch -Q -L . --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui.el a2ui-core.el a2ui-render.el \
     a2ui-widgets.el a2ui-transport-a2a.el a2ui-transport-mcp.el
rm -f *.elc test/*.elc
emacs --batch -Q -L . --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile a2ui-core.el
rm -f *.elc test/*.elc
```

Expected: `Ran 261 tests, 261 results as expected, 0 unexpected`; `grep -c` prints `261`; both compiles exit 0 with no output; no `.elc` left.

- [ ] **Step 4: Commit**

```bash
git add docs/superpowers/specs/2026-12-12-a2ui-el-design.md README.org docs/testing.md AGENTS.md
git commit -m "docs: align design spec and test counts with P1-P8 implementation"
```

---

## Final verification

- [x] `rm -f *.elc test/*.elc; ./test/run-tests.sh` -> `Ran 261 tests, 261 results as expected, 0 unexpected`
- [x] `grep -c '^(ert-deftest' test/a2ui-test.el` equals the suite total (261)
- [x] compile gate (six files) and standalone `a2ui-core.el` compile exit 0 with no warnings
- [x] `git status --short` shows only intended modified files plus untracked `task.md` and `tz.md` (neither staged)
- [x] Live e2e per `task.md` (when a stand is available): A2A against official `a2ui-e2e-agent` (`login_form_action.yaml`: text turn and `sign_in` both pass, `LAST-ERROR: nil`, two entries in `/e2e/log`), AG-UI against `hermes-a2ui-adapter` (`pending=nil`, filled `root`/`catalog` after adapter fix, non-empty `a2ui-show-log`); record honest results (SKIP with the failure message if a stand is unavailable)

Live results (2026-12-15, committed tree `a2b6dbf`):
- A2A `login_form_action`: PASS. Connected `version=v1.0`; text turn rendered surface `login` (7 components); `sign_in` envelope sent with `context.email = ada@example.com`; second turn `LAST-ERROR: nil`; two entries in `/e2e/log` (turn 0 and turn 1); after the Task-shape fix the buffer shows `Welcome back!` and `Signed in as ada@example.com.` and no `RUN_ERROR`.
- AG-UI `hermes-a2ui-adapter`: SKIP. The endpoint at `http://127.0.0.1:8090/awp` was not serving the scripted agent: the run ended with `LAST-ERROR: (:code "RUN_ERROR" :message "All connection attempts failed" :source agent)`. The surface still rendered from the earlier text turn (6 components, `pending=nil`, `root=nil`), but the confirmation after `submit` could not be verified live.
- Frame log: non-empty on the live A2A run (`sent` and `received` entries present in `a2ui--connection-log`), completing P3.

- [x] Final-gate fix: read A2A Task results that carry `artifacts` (array) and `history`
  Live stand finding (2026-12-15, `login_form_action.yaml` turn `sign_in`): the agent returns an A2A Task whose confirmation `updateComponents` sits in `result.artifacts[0].parts` and whose prose sits in `result.history` (agent role), while `a2ui-a2a-result-envelopes` and `a2ui--a2a-result-text` read only singular `result.artifact` / `result.message` / `result.status.message`. Result: `LAST-ERROR: nil` and the confirmation never renders. Fix both functions to also read `result.artifacts` (each `parts`) and `result.history` agent-role messages (skip `role: "user"` so the user's action envelope is never fed back into `a2ui-handle-message`); keep dedup via `:seen`. Add ERT tests for a Task-shaped result; verify live against the stand; no new dependency, core layout unchanged. Landed as `a2b6dbf`, verified live (see above).
