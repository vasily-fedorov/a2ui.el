;;; a2ui-transport-mcp.el --- MCP transport for a2ui.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.4") (vui "1.4.0") (vui-modes "0.1.0"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; Native MCP client over stdio or Streamable HTTP.  Performs the
;; standard handshake, advertises A2UI capabilities under
;; `capabilities.a2ui.clientCapabilities', calls tools and extracts A2UI
;; envelopes from tool results.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'a2ui-core)
(require 'a2ui-transport-a2a)

(defconst a2ui-mcp-meta-key "org.a2ui/ui"
  "Tool result metadata key that links a tool to an A2UI surface.")

(defconst a2ui-mcp-legacy-meta-key "ui"
  "Legacy metadata key for the same link.")

(defconst a2ui-mcp-default-protocol-version "2025-06-18"
  "MCP protocol version requested during initialize.")

(cl-defun a2ui-mcp-request (id method &optional (params nil params-p))
  "Return a JSON-RPC request with ID and METHOD.
When PARAMS is supplied it is emitted even if it is nil, because an
empty JSON object parses to nil and must still appear on the wire."
  (append (list (cons "jsonrpc" "2.0")
                (cons "id" id)
                (cons "method" method))
          (when params-p (list (cons "params" params)))))

(defun a2ui-mcp-initialize-request (connection)
  "Return the MCP initialize request for CONNECTION."
  (a2ui-mcp-request
   1 "initialize"
   (list (cons "protocolVersion" a2ui-mcp-default-protocol-version)
         ;; R35: the MCP A2UI binding reads a client's A2UI capabilities
         ;; from a top-level `a2ui' entry wrapping `clientCapabilities'
         ;; (verified against the a2ui-over-mcp recipe server's own
         ;; check, which looks in `capabilities.model_extra["a2ui"]
         ;; ["clientCapabilities"]').  Capabilities under `experimental'
         ;; are invisible to it.
         (cons "capabilities"
               (list (cons "a2ui"
                           (list (cons "clientCapabilities"
                                       (a2ui-get-client-capabilities
                                        (a2ui--connection-version connection)))))))
         (cons "clientInfo"
               (list (cons "name" "a2ui.el")
                     (cons "version" "0.1.0"))))))

(defun a2ui-mcp-initialized-notification ()
  "Return the notifications/initialized notification."
  (list (cons "jsonrpc" "2.0")
        (cons "method" "notifications/initialized")))

(defun a2ui-mcp-tools-list-request (id)
  "Return a tools/list request with ID."
  (a2ui-mcp-request id "tools/list" (a2ui-json-parse "{}")))

(defun a2ui-mcp-tool-call-request (id name arguments)
  "Return a tools/call request with ID for tool NAME and ARGUMENTS."
  (a2ui-mcp-request id "tools/call"
                    (list (cons "name" name)
                          (cons "arguments" (or arguments
                                                 (a2ui-json-parse "{}"))))))

(defun a2ui-mcp-a2ui-ui-meta (result)
  "Return the A2UI UI metadata of RESULT, or nil."
  (let ((meta (a2ui--jget result "_meta")))
    (or (a2ui--jget meta a2ui-mcp-meta-key)
        (a2ui--jget meta a2ui-mcp-legacy-meta-key))))

(defun a2ui-mcp-resource-uri (result)
  "Return the `a2ui://' resource URI referenced by RESULT, or nil.
The link is either the metadata value itself or, as the a2ui-over-mcp
recipe server sends it (R32), an object carrying `resourceUri' next to
a `mimeType'."
  (let* ((meta (a2ui-mcp-a2ui-ui-meta result))
         (uri (if (a2ui--jobject-p meta)
                  (a2ui--jget meta "resourceUri")
                meta)))
    (when (and (stringp uri) (string-prefix-p "a2ui://" uri))
      uri)))

(defun a2ui--mcp-envelope-p (value)
  "Return non-nil when VALUE is an A2UI envelope."
  (and (a2ui--jobject-p value)
       (seq-some (lambda (key) (a2ui--jhas value key)) a2ui--envelope-keys)))

(defun a2ui--mcp-envelopes-from-value (value)
  "Return envelopes carried by VALUE, which may be an array or object."
  (cond
   ((vectorp value) (seq-filter #'a2ui--mcp-envelope-p (append value nil)))
   ((a2ui--mcp-envelope-p value) (list value))
   (t nil)))

(defun a2ui-mcp-extract-envelopes (result)
  "Return the A2UI envelopes carried by an MCP tool RESULT."
  (let ((envelopes nil))
    ;; 1. _meta link, either inline envelopes or a resource URI.
    (let ((meta (a2ui-mcp-a2ui-ui-meta result)))
      (setq envelopes
            (append envelopes (a2ui--mcp-envelopes-from-value meta))))
    ;; 2. resource blocks tagged with an A2UI MIME type.  A tool
    ;;    result carries them in `content'; a `resources/read' result
    ;;    carries the same blocks in `contents' (R33), which is how the
    ;;    presentation templates arrive.
    (dolist (item (append (a2ui--jget result "content")
                          (append (a2ui--jget result "contents") nil)))
      (let* ((resource (a2ui--jget item "resource"))
             (mime (or (a2ui--jget resource "mimeType")
                       (a2ui--jget item "mimeType")))
             (text (or (a2ui--jget resource "text")
                       (a2ui--jget item "text"))))
        (when (and (stringp mime)
                   (member mime (list a2ui-a2a-mime-canonical
                                      a2ui-a2a-mime-legacy))
                   (stringp text))
          (let ((parsed (condition-case nil (a2ui-json-parse text) (error nil))))
            (setq envelopes
                  (append envelopes (a2ui--mcp-envelopes-from-value parsed)))))))
    ;; 3. structuredContent written by a renderer-friendly server.
    (setq envelopes
          (append envelopes
                  (a2ui--mcp-envelopes-from-value
                   (a2ui--jget result "structuredContent"))))
    (delete-dups envelopes)
    envelopes))

;;;; Wiring

(defun a2ui--mcp-option (connection key &optional default)
  "Return option KEY of CONNECTION, or DEFAULT."
  (let ((value (plist-get (a2ui--connection-options connection) key)))
    (if value value default)))

(defun a2ui--mcp-set-option (connection key value)
  "Set option KEY of CONNECTION to VALUE."
  (setf (a2ui--connection-options connection)
        (plist-put (a2ui--connection-options connection) key value)))

(defun a2ui-mcp-call (connection method params &optional callback)
  "Send METHOD with PARAMS on CONNECTION and register CALLBACK.
Return the request id.  An id already awaiting a reply is skipped, so
a reset counter cannot overwrite a live callback."
  (let* ((next (1+ (or (a2ui--mcp-option connection :next-id 0))))
         (id next)
         (pending (a2ui--mcp-option connection :pending
                                    (make-hash-table :test #'equal))))
    (while (gethash id pending)
      (setq id (1+ id)))
    (setq next id)
    (let ((request (a2ui-mcp-request id method params)))
      (a2ui--log-frame connection 'sent (a2ui-json-serialize request))
      (a2ui--mcp-set-option connection :next-id next)
      (a2ui--mcp-set-option connection :pending pending)
      (when callback
        (puthash id callback pending))
      (funcall (a2ui--mcp-option connection :send
                                 (lambda (_request) nil))
               request)
      id)))

(defun a2ui-mcp-read-resource (connection uri &optional callback)
  "Read the MCP resource URI over CONNECTION.
CALLBACK receives the resource text."
  (a2ui-mcp-call
   connection "resources/read"
   (list (cons "uri" uri))
   (lambda (result)
     (let* ((contents (a2ui--jget result "contents"))
            (first (and (vectorp contents) (> (length contents) 0)
                        (aref contents 0)))
            (text (a2ui--jget first "text")))
       (when callback (funcall callback text))))))

(defun a2ui-mcp-handle-result (connection result)
  "Render the A2UI envelopes carried by an MCP tool RESULT.
The result belongs to CONNECTION."
  ;; R38: a failed tool call arrives as a RESULT with `isError' set,
  ;; not as a JSON-RPC error, so without this the failure is silent.
  ;; JSON false parses to `:false', which is truthy in Lisp; only a
  ;; literal `t' is the error flag, or every successful call reports.
  (when (eq (a2ui--jget result "isError") t)
    (a2ui--report-error
     connection "TOOL_ERROR"
     (string-trim
      (mapconcat (lambda (item) (or (a2ui--jget item "text") ""))
                 (append (a2ui--jget result "content") nil) " "))
     'agent))
  (let ((uri (a2ui-mcp-resource-uri result)))
    (when uri
      (a2ui-mcp-read-resource
       connection uri
       (lambda (text)
         (let ((parsed (condition-case nil (a2ui-json-parse text) (error nil))))
           (dolist (envelope (a2ui--mcp-envelopes-from-value parsed))
             (a2ui-apply-result
              connection
              (a2ui-handle-message connection envelope
                                   (a2ui--connection-version connection)))))))))
  (dolist (envelope (a2ui-mcp-extract-envelopes result))
    (a2ui-apply-result
     connection
     (a2ui-handle-message connection envelope
                          (a2ui--connection-version connection)))))

(defun a2ui-mcp-dispatch (connection object)
  "Handle one JSON-RPC message OBJECT received by CONNECTION."
  (when object
    (a2ui--log-frame connection 'received (a2ui-json-serialize object)))
  (cond
   ((null object) nil)
   ((a2ui--jhas object "error")
    (a2ui--report-error connection "RPC_ERROR"
                        (format "%s" (a2ui--jget (a2ui--jget object "error") "message"))
                        'transport))
   ((a2ui--jhas object "id")
    (let* ((id (a2ui--jget object "id"))
           (result (a2ui--jget object "result"))
           (pending (a2ui--mcp-option connection :pending nil))
           (callback (and pending (gethash id pending))))
      (if callback
          (progn
            (remhash id pending)
            (funcall callback result))
        ;; Uncorrelated results are tool output meant for the renderer.
        (a2ui-mcp-handle-result connection result))))
   ((a2ui--jhas object "method")
    ;; Server-initiated request or notification.  Nothing to do for
    ;; the one notification the protocol defines; log the rest.
    (unless (equal (a2ui--jget object "method") "notifications/a2ui/action")
      (push (list (float-time) 'notification (a2ui--jget object "method"))
            (a2ui--connection-log connection)))
    nil))
  object)

(defun a2ui-mcp-handle-line (connection line)
  "Dispatch one LINE of the MCP stream of CONNECTION."
  (unless (string-blank-p line)
    (let ((object (condition-case nil (a2ui-json-parse line) (error nil))))
      (if object
          (a2ui-mcp-dispatch connection object)
        (a2ui--report-error connection "PARSE_ERROR"
                            (format "Bad MCP line: %s" line)
                            'transport)))))

(defun a2ui--mcp-send-stdio (connection request)
  "Write REQUEST to the stdio process of CONNECTION."
  (let ((process (a2ui--mcp-option connection :process nil)))
    (when (process-live-p process)
      (process-send-string process (concat (a2ui-json-serialize request) "\n")))))

(defun a2ui--mcp-session-id-from-headers (headers)
  "Return the `Mcp-Session-Id' value of dumped HTTP HEADERS, or nil.
HTTP header names are case-insensitive and a dumped block holds one
`Name: value' pair per line, so the match folds case and is anchored
to a whole line."
  (let ((case-fold-search t)
        (value nil))
    (when (stringp headers)
      (dolist (line (split-string headers "\n" t))
        (unless value
          (when (string-match
                 "\\`[ \t]*mcp-session-id:[ \t]*\\(.*?\\)[ \t\r]*\\'" line)
            (setq value (match-string 1 line))))))
    (and value (not (string-empty-p value)) value)))

(defun a2ui--mcp-capture-session-id (connection header-file)
  "Record the session id dumped into HEADER-FILE on CONNECTION.
A server without session state sends no header, which is not an
error, and the absence leaves a previously known id alone."
  (let ((id (a2ui--mcp-session-id-from-headers
             (when (file-readable-p header-file)
               (with-temp-buffer
                 (insert-file-contents header-file)
                 (buffer-string))))))
    (when id
      (a2ui--mcp-set-option connection :session-id id))
    id))

(defun a2ui--mcp-protocol-headers (connection)
  "Return the header arguments CONNECTION's session state requires.
Only a known session id and a negotiated protocol version are sent;
before the initialize reply both are unknown and the request carries
neither, as the spec requires of initialize itself."
  (let ((session-id (a2ui--mcp-option connection :session-id nil))
        (version (a2ui--mcp-option connection :protocol-version nil)))
    (append
     (when (stringp session-id)
       (list "-H" (concat "Mcp-Session-Id: " session-id)))
     (when (stringp version)
       (list "-H" (concat "MCP-Protocol-Version: " version))))))

(defun a2ui--mcp-curl-args (connection body-file)
  "Return the curl arguments posting BODY-FILE to CONNECTION.
The value is a plist (:args ARGS :header-file FILE): ARGS is the curl
command line, and FILE receives the response headers, so the caller
can read the session id and then delete it with the body."
  (let* ((url (a2ui--mcp-option connection :url nil))
         (header-file (concat body-file ".headers")))
    (list :args (append (list "-sS" "--http1.1" "-X" "POST"
                              "-H" "Content-Type: application/json"
                              "-H" "Accept: application/json, text/event-stream"
                              "--dump-header" header-file)
                        (a2ui--mcp-protocol-headers connection)
                        (list "--data-binary" (concat "@" body-file)
                              url))
          :header-file header-file)))

(defun a2ui--mcp-buffer-text (buffer)
  "Return the whole text of BUFFER, or an empty string when it is gone."
  (if (buffer-live-p buffer)
      (with-current-buffer buffer (buffer-string))
    ""))

(defun a2ui--mcp-drain-output (process buffer)
  "Return the whole output PROCESS wrote into BUFFER (R36).
Emacs may run a `finished' sentinel before the process's last bytes
have been inserted into BUFFER, so reading it there can lose the tail
of a large reply.  Wait until the process is dead, accept whatever the
pipe still holds, and only then read the buffer; the caller checks
that the body is whole before parsing it, so a short read is reported
instead of rendered."
  (while (process-live-p process)
    (accept-process-output process 0.1))
  ;; The status is final now; this moves any bytes left in the pipe.
  (accept-process-output process 0.05)
  (a2ui--mcp-buffer-text buffer))

(defun a2ui--mcp-http-valid-p (body)
  "Return non-nil when BODY is a whole response.
A JSON body is whole when it parses; an SSE body when it ends on a
complete line.  Any SSE field opens a body - `id:' and a `:' comment
are as legal as `data:' - so the detector uses the shared
`a2ui--sse-body-p' instead of matching only the fields this client
happens to send.  A body that fails this test was cut short, so it is
reported instead of parsed into a silent partial result (R36)."
  (and (> (length body) 0)
       (if (a2ui--sse-body-p body)
           (string-suffix-p "\n" body)
         (condition-case nil (progn (a2ui-json-parse body) t) (error nil)))))

(defun a2ui--mcp-http-handle (connection body)
  "Parse the whole BODY of an HTTP response of CONNECTION."
  (if (a2ui--sse-body-p body)
      ;; R34: a one-shot HTTP body can end without the blank line that
      ;; closes its last event, so flush the parser the same way the
      ;; A2A sentinel does.
      (let ((state (a2ui--make-sse)))
        (dolist (each (append (a2ui-sse-feed state body)
                              (a2ui-sse-finish state)))
          (a2ui-mcp-handle-line connection (plist-get each :data))))
    (dolist (line (split-string body "\n"))
      (a2ui-mcp-handle-line connection line))))

(defun a2ui--mcp-http-finish (connection process file stdout header-file)
  "Finish the HTTP transfer of PROCESS on CONNECTION.
FILE and HEADER-FILE are deleted and STDOUT killed whatever the
outcome; a non-zero curl exit is a transport error, not a quiet empty
reply."
  (unwind-protect
      (let ((status (process-exit-status process)))
        (if (a2ui--curl-succeeded-p status)
            (let ((body (a2ui--mcp-drain-output process stdout)))
              ;; The session id is only known from a reply's headers, so
              ;; it is recorded before the body is dispatched - the
              ;; initialized notification and every later call need it.
              (a2ui--mcp-capture-session-id connection header-file)
              (cond
               ((zerop (length body)) nil)
               ((a2ui--mcp-http-valid-p body)
                (a2ui--mcp-http-handle connection body))
               (t
                ;; A truncated body must not be mistaken for a short one.
                (a2ui--report-error
                 connection "TRUNCATED_RESPONSE"
                 (format "Incomplete HTTP response (%d bytes)" (length body))
                 'transport))))
          (unless (eq (a2ui--connection-state connection) 'closed)
            (a2ui--report-error
             connection "TRANSPORT_ERROR"
             (if (numberp status)
                 (format "curl exited with %d" status)
               "curl was killed by a signal")
             'transport))))
    (when (file-exists-p file) (delete-file file))
    (when (file-exists-p header-file) (delete-file header-file))
    (when (buffer-live-p stdout) (kill-buffer stdout))
    (a2ui--flush connection)))

(defun a2ui--mcp-send-http (connection request)
  "Send REQUEST to the Streamable HTTP endpoint of CONNECTION."
  (let* ((file (make-temp-file "a2ui_mcp" nil ".json"))
         (header-file nil)
         (stdout (generate-new-buffer " *a2ui-mcp-out*"))
         ;; A non-ASCII argument must not make the write ask Emacs for a
         ;; coding system (it signals in batch).
         (coding-system-for-write 'utf-8-unix)
         ;; Emacs reports `exit' and then `closed' for one process, so
         ;; the finish must run exactly once.
         (done nil)
         (process nil))
    (with-temp-file file
      (insert (a2ui-json-serialize request)))
    (condition-case nil
        (let ((curl (a2ui--mcp-curl-args connection file)))
          (setq header-file (plist-get curl :header-file))
          (setq process
                (make-process
                 :name "a2ui_mcp"
                 :buffer stdout
                 :noquery t
                 :coding 'utf-8-unix
                 :command (append (list "curl") (plist-get curl :args))
                 :sentinel
                 (lambda (process _event)
                   (when (and (not done)
                              (memq (process-status process)
                                    '(exit signal closed)))
                     (setq done t)
                     (a2ui--mcp-http-finish connection process file stdout
                                            header-file))))))
      (file-missing
       ;; The body file already exists when curl cannot be started, so
       ;; clean up rather than surfacing a raw `file-missing'.
       (a2ui--report-error connection "TRANSPORT_ERROR"
                           "curl is not on PATH" 'transport)
       (when (file-exists-p file) (delete-file file))
       (when (and header-file (file-exists-p header-file))
         (delete-file header-file))
       (when (buffer-live-p stdout) (kill-buffer stdout))
       (unless (eq (a2ui--connection-state connection) 'closed)
         (setf (a2ui--connection-state connection) 'ready))))
    process))

(defun a2ui--mcp-notify (connection notification)
  "Send NOTIFICATION on CONNECTION without expecting a reply.
A notification has no id, so no result can ever answer it: nothing is
registered in `:pending'.  The stdio path writes the line to the
process; the HTTP path starts a detached curl whose only job is to
deliver the body and release the scratch file and buffer, so no
pending entry and no waiting callback are created."
  (a2ui--log-frame connection 'sent (a2ui-json-serialize notification))
  (if (a2ui--mcp-option connection :process nil)
      (a2ui--mcp-send-stdio connection notification)
    (a2ui--mcp-send-notification-http connection notification)))

(defun a2ui--mcp-send-notification-http (connection notification)
  "Deliver NOTIFICATION to the HTTP endpoint of CONNECTION, fire-and-forget.
The reply, an empty 202, is never read, so no `:pending' entry is
created.  FILE and STDOUT are released by the sentinel as soon as curl
exits; a failed spawn releases them here."
  (let* ((file (make-temp-file "a2ui_mcp" nil ".json"))
         (stdout (generate-new-buffer " *a2ui-mcp-note*"))
         (coding-system-for-write 'utf-8-unix)
         (curl (a2ui--mcp-curl-args connection file))
         (header-file (plist-get curl :header-file)))
    (with-temp-file file
      (insert (a2ui-json-serialize notification)))
    (condition-case nil
        (make-process
         :name "a2ui_mcp_note"
         :buffer stdout
         :noquery t
         :coding 'utf-8-unix
         :command (append (list "curl") (plist-get curl :args))
         :sentinel
         (lambda (process _event)
           (when (memq (process-status process) '(exit signal closed))
             (when (file-exists-p file) (delete-file file))
             (when (file-exists-p header-file) (delete-file header-file))
             (when (buffer-live-p stdout) (kill-buffer stdout)))))
      (file-missing
       (when (file-exists-p file) (delete-file file))
       (when (buffer-live-p stdout) (kill-buffer stdout))))))

(defun a2ui--mcp-handshake (connection)
  "Run the MCP handshake on CONNECTION."
  (a2ui-mcp-call
   connection "initialize"
   (a2ui--jget (a2ui-mcp-initialize-request connection) "params")
   (lambda (result)
     (let ((version (a2ui--jget result "protocolVersion")))
       (when (stringp version)
         (a2ui--mcp-set-option connection :protocol-version version)))
     (a2ui--mcp-notify connection (a2ui-mcp-initialized-notification))
     (a2ui-mcp-call
      connection "tools/list" (a2ui-json-parse "{}")
      (lambda (tools)
        (a2ui--mcp-set-option connection :tools tools))))))

(defun a2ui--mcp-start-stdio (connection command)
  "Start COMMAND as a stdio MCP server for CONNECTION."
  (let* ((stderr (generate-new-buffer " *a2ui-mcp-err*"))
         (process
          (make-process
           :name "a2ui-mcp"
           :command command
           :connection-type 'pipe
           :coding 'utf-8-unix
           :noquery t
           :stderr stderr
           :filter
           (lambda (_process chunk)
             (unless (a2ui--mcp-option connection :jsonl nil)
               (a2ui--mcp-set-option connection :jsonl (a2ui--make-jsonl)))
             (dolist (object (a2ui-jsonl-feed
                              (a2ui--mcp-option connection :jsonl) chunk))
               (a2ui-mcp-dispatch connection object)))
           :sentinel
           ;; I3: a dead stdio server used to leave the connection
           ;; `ready' with its pending callbacks orphaned, so every
           ;; later call returned as if it had been sent.
           (lambda (process _event)
             (when (memq (process-status process) '(exit signal closed))
               (when (buffer-live-p stderr)
                 (let ((text (string-trim (a2ui--mcp-buffer-text stderr))))
                   (when (> (length text) 0)
                     (push (list (float-time) 'stderr text)
                           (a2ui--connection-log connection))))
                 (kill-buffer stderr))
               ;; An explicit `a2ui-disconnect' kills the server on
               ;; purpose; that is not a transport failure.
               (unless (eq (a2ui--connection-state connection) 'closed)
                 (a2ui--mcp-set-option connection :pending
                                       (make-hash-table :test #'equal))
                 (setf (a2ui--connection-state connection) 'closed)
                 (a2ui--report-error connection "TRANSPORT_ERROR"
                                     "MCP stdio server exited" 'transport)))))))
    (a2ui--mcp-set-option connection :process process)
    (a2ui--mcp-set-option connection :send
                          (lambda (request)
                            (a2ui--mcp-send-stdio connection request)))
    process))

(defun a2ui--mcp-action-payload (envelope)
  "Return the payload of ENVELOPE for an MCP tool call.
A tool takes the action or error object itself, not the envelope that
wraps it: the recipe server's `action' tool reads `arguments.name' and
`arguments.context' (R38, measured)."
  (a2ui--action-payload envelope))

(defun a2ui--mcp-send-envelope (connection envelope)
  "Send renderer-to-agent ENVELOPE over MCP CONNECTION.
Function calls use the reserved `a2ui_call_function' tool and
renderer responses the reserved `a2ui_function_response' tool; actions
keep the `:tool' option or the notification fallback."
  (cond
   ((a2ui--jhas envelope "callAgentFunction")
    (let ((body (a2ui--jget envelope "callAgentFunction")))
      (a2ui-mcp-call
       connection "tools/call"
       (list (cons "name" "a2ui_call_function")
             (cons "arguments" body))
       (lambda (result)
         (a2ui-mcp-handle-result connection result)))))
   ((a2ui--jhas envelope "rendererFunctionResponse")
    (a2ui-mcp-call
     connection "tools/call"
     (list (cons "name" "a2ui_function_response")
           (cons "arguments" (a2ui--jget envelope "rendererFunctionResponse")))))
   (t
    (let ((tool (a2ui--mcp-option connection :tool nil)))
      (if tool
          (a2ui-mcp-call
           connection "tools/call"
           (list (cons "name" tool)
                 (cons "arguments" (a2ui--mcp-action-payload envelope))))
        (funcall (a2ui--mcp-option connection :send (lambda (_request) nil))
                 (list (cons "jsonrpc" "2.0")
                       (cons "method" "notifications/a2ui/action")
                       (cons "params" envelope))))))))

(defun a2ui--mcp-action-sender (connection)
  "Return the `a2ui--connection-send' function for CONNECTION.
With a `:tool' option the action travels as a `tools/call' of that
tool; without one it is a `notifications/a2ui/action' notification
carrying the envelope, as the design specifies.  An earlier revision
invented a tool name instead, which the recipe server answered with a
silent `Unknown tool' result (R38)."
  (lambda (envelope &optional _meta)
    (a2ui--mcp-send-envelope connection envelope)))

(defun a2ui-mcp-connect (command-or-url &optional name)
  "Connect to an MCP server and return the connection.
COMMAND-OR-URL is a list (program and arguments) for a stdio server
or a URL string for a Streamable HTTP server.  NAME names the
connection."
  (let ((connection (a2ui--make-connection
                     :name (or name "mcp")
                     :kind 'mcp
                     :version (or (a2ui-normalize-version a2ui-default-version)
                                  "v1.0")
                     :state 'connecting
                     :options (list :pending (make-hash-table :test #'equal)
                                    :seen (make-hash-table :test #'equal)
                                    :next-id 0))))
    (if (stringp command-or-url)
        (progn
          (a2ui--mcp-set-option connection :url command-or-url)
          (a2ui--mcp-set-option connection :send
                                (lambda (request)
                                  (a2ui--mcp-send-http connection request))))
      (a2ui--mcp-start-stdio connection command-or-url))
    (setf (a2ui--connection-send connection)
          (a2ui--mcp-action-sender connection))
    (setf (a2ui--connection-call-sender connection)
          (lambda (envelope)
            (a2ui--mcp-send-envelope connection envelope)))
    (setf (a2ui--connection-response-sender connection)
          (lambda (envelope)
            (a2ui-mcp-call
             connection "tools/call"
             (list (cons "name" "a2ui_function_response")
                   (cons "arguments"
                         (a2ui--jget envelope "rendererFunctionResponse"))))))
    (a2ui--buffer-create connection)
    (a2ui--mcp-handshake connection)
    (setf (a2ui--connection-state connection) 'ready)
    connection))

(provide 'a2ui-transport-mcp)
;;; a2ui-transport-mcp.el ends here
