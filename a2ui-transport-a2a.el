;;; a2ui-transport-a2a.el --- A2A and SSE transport for a2ui.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; Native A2A client: JSON-RPC 2.0 over HTTP with Server-Sent Events.
;; Also accepts raw A2UI SSE and AG-UI CUSTOM events.  No wrapper
;; servers and no external SDKs; the system curl binary does the
;; streaming.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'a2ui-core)
(require 'a2ui-render)

(defgroup a2ui nil
  "Native A2UI client for Emacs."
  :group 'tools
  :prefix "a2ui-")

(defconst a2ui-a2a-mime-canonical "application/a2ui+json"
  "Canonical MIME type of an A2UI data part.")

(defconst a2ui-a2a-mime-legacy "application/json+a2ui"
  "Deprecated MIME type of an A2UI data part, still sent by servers.")

(defconst a2ui-a2a-agui-names '("a2ui" "a2ui.message" "a2ui.surface")
  "AG-UI CUSTOM event names that carry A2UI envelopes.")

(defvar a2ui-write-deprecated-mime nil
  "When non-nil, tag outgoing A2UI parts with the legacy MIME type.")

(defconst a2ui--envelope-keys
  '("createSurface" "updateComponents" "updateDataModel" "deleteSurface"
    "surfaceUpdate" "beginRendering" "dataModelUpdate"
    "callRendererFunction" "agentFunctionResponse"
    "action" "userAction" "error")
  "Keys that identify an A2UI envelope.")

(defun a2ui-a2a-agent-card-url (url)
  "Return the agent card URL for A2A endpoint URL."
  (concat (string-remove-suffix "/" url) "/.well-known/agent-card.json"))

(defun a2ui--object-seq (value)
  "Return VALUE as a list of JSON objects, or nil.
A JSON array arrives as a vector, but a malformed agent card or part
can carry an object or a scalar where an array belongs.  Keeping only
the objects means such input yields no entries instead of reaching
`a2ui--jget' with something that is not an object."
  (let ((items (cond ((vectorp value) (append value nil))
                     ((listp value) value)
                     (t nil))))
    (seq-filter #'a2ui--jobject-p items)))

(defun a2ui-a2a-choose-version (card &optional preferred)
  "Return the A2UI version advertised by CARD.
PREFERRED wins when the card advertises it; otherwise the highest
supported version wins."
  (let ((advertised
         (delq nil
               (mapcar (lambda (extension)
                         (a2ui-version-from-extension-uri
                          (a2ui--jget extension "uri")))
                       (a2ui--object-seq
                        (a2ui--jget (a2ui--jget card "capabilities")
                                    "extensions"))))))
    (cond
     ((and preferred (member preferred advertised)) preferred)
     ((null advertised) nil)
     (t (seq-find (lambda (version) (member version advertised))
                  a2ui-version-priority)))))

(defun a2ui-a2a-headers (connection)
  "Return the HTTP headers for CONNECTION.
`X-A2A-Extensions' is mandatory: without it a server silently falls
back to a text-only agent."
  (list (cons "Content-Type" "application/json")
        (cons "Accept" "application/json, text/event-stream")
        (cons "X-A2A-Extensions"
              (concat a2ui-extension-uri-prefix
                      (a2ui--connection-version connection)))))

(defun a2ui--with-task-fields (connection message)
  "Return MESSAGE extended with the task and context ids of CONNECTION."
  (let ((message message))
    (when (a2ui--connection-task-id connection)
      (setq message
            (append message
                    (list (cons "taskId"
                                (a2ui--connection-task-id connection))))))
    (when (a2ui--connection-context-id connection)
      (setq message
            (append message
                    (list (cons "contextId"
                                (a2ui--connection-context-id connection))))))
    message))

(defun a2ui--capabilities-metadata (version)
  "Return the renderer capabilities metadata for VERSION.
The A2UI-over-A2A extension reads capabilities from the MESSAGE
metadata, not from the JSON-RPC params (R30: measured against the real
A2UI e2e agent - with the capabilities only on `params.metadata' the
server answers plain text and never sends a surface).  Both keys are
present because v0.9 servers read `a2uiClientCapabilities' and v1.0
servers read `a2uiRendererCapabilities' (R26); the value is
version-keyed either way."
  (let ((capabilities (a2ui-get-client-capabilities version)))
    (list (cons "a2uiClientCapabilities" capabilities)
          (cons "a2uiRendererCapabilities" capabilities))))

(defun a2ui-a2a-request (connection text &optional method)
  "Return the JSON-RPC request for TEXT over CONNECTION.
METHOD defaults to message/stream."
  (let* ((version (a2ui--connection-version connection))
         (message (a2ui--with-task-fields
                   connection
                   (list (cons "role" "user")
                         (cons "messageId" (format-time-string "%s%N"))
                         (cons "metadata"
                               (a2ui--capabilities-metadata version))
                         (cons "parts"
                               (vector (list (cons "kind" "text")
                                             (cons "text" text))))))))
    (list (cons "jsonrpc" "2.0")
          (cons "id" (number-to-string (random 1000000)))
          (cons "method" (or method "message/stream"))
          (cons "params" (list (cons "message" message))))))

(defun a2ui-a2ui-part-p (part)
  "Return non-nil when PART carries A2UI content."
  (let* ((metadata (a2ui--jget part "metadata"))
         (mime (or (a2ui--jget metadata "mimeType")
                   (a2ui--jget part "mediaType")))
         (data (a2ui--jget part "data")))
    (or (and (stringp mime)
             (member mime (list a2ui-a2a-mime-canonical a2ui-a2a-mime-legacy)))
        (and (a2ui--jobject-p data)
             (seq-some (lambda (key) (a2ui--jhas data key)) a2ui--envelope-keys)))))

(defun a2ui-a2a-part-envelopes (part)
  "Return the A2UI envelopes carried by A2A PART."
  (when (a2ui-a2ui-part-p part)
    (let ((data (a2ui--jget part "data")))
      (cond
       ((vectorp data) (a2ui--object-seq data))
       ((a2ui--jobject-p data) (list data))
       (t nil)))))

(defun a2ui-a2a-result-envelopes (result)
  "Return the A2UI envelopes carried by an A2A RESULT object.
Envelopes arrive in `status.message.parts' while streaming and again
in `artifact.parts'; duplicates are handled by the caller."
  (let ((parts nil))
    (let ((message (a2ui--jget (a2ui--jget result "status") "message")))
      (setq parts (append parts
                          (a2ui--object-seq (a2ui--jget message "parts")))))
    (let ((artifact (a2ui--jget result "artifact")))
      (setq parts (append parts
                          (a2ui--object-seq (a2ui--jget artifact "parts")))))
    (let ((message (a2ui--jget result "message")))
      (setq parts (append parts
                          (a2ui--object-seq (a2ui--jget message "parts")))))
    (apply #'append (mapcar #'a2ui-a2a-part-envelopes parts))))

(defun a2ui-a2a-part-mime ()
  "Return the MIME type to use for outgoing A2UI parts."
  (if a2ui-write-deprecated-mime a2ui-a2a-mime-legacy a2ui-a2a-mime-canonical))

(defun a2ui-a2a-action-part (connection envelope)
  "Return the A2A data part carrying ENVELOPE over CONNECTION."
  (ignore connection)
  (list (cons "kind" "data")
        (cons "metadata" (list (cons "mimeType" (a2ui-a2a-part-mime))))
        (cons "data" envelope)))

;;;; Streaming plumbing

(defun a2ui-a2a-curl-args (connection body-file)
  "Return the curl arguments posting BODY-FILE to CONNECTION."
  (append (list "-sS" "-N" "--no-buffer" "--http1.1" "-X" "POST")
          (mapcan (lambda (header)
                    (list "-H" (format "%s: %s" (car header) (cdr header))))
                  (a2ui-a2a-headers connection))
          (list "--data-binary" (concat "@" body-file)
                (a2ui--connection-url connection))))

(defun a2ui--a2a-seen-p (connection envelope)
  "Return non-nil when ENVELOPE was already applied on CONNECTION.
Servers repeat envelopes in status updates and again in the final
artifact, so the stream must be deduplicated per turn.  The copies
are `equal' but not `eq' and carry no envelope id, so the serialized
form is the only reliable key."
  (let* ((options (a2ui--connection-options connection))
         (seen (plist-get options :seen))
         (key (a2ui-json-serialize envelope)))
    (unless seen
      (setq seen (make-hash-table :test #'equal))
      (setf (a2ui--connection-options connection)
            (plist-put (a2ui--connection-options connection) :seen seen)))
    (if (gethash key seen)
        t
      (puthash key t seen)
      nil)))

(defun a2ui-a2a-event-envelopes (connection event)
  "Return the A2UI envelopes carried by one SSE EVENT."
  (let* ((data (plist-get event :data))
         (blank (or (null data) (string-blank-p data)))
         (payload (unless blank
                    (condition-case nil
                        (a2ui-json-parse data)
                      (error nil)))))
    (cond
     (blank nil)
     ((null payload)
      (a2ui--report-error connection "PARSE_ERROR"
                          (format "Bad SSE payload: %s" data)
                          'transport)
      nil)
     ((a2ui--jhas payload "error")
      (a2ui--report-error
       connection "RPC_ERROR"
       (format "%s" (a2ui--jget (a2ui--jget payload "error") "message"))
       'transport)
      nil)
     ((a2ui--jhas payload "result")
      (let* ((result (a2ui--jget payload "result"))
             (task-id (a2ui--jget result "taskId"))
             (context-id (a2ui--jget result "contextId")))
        (when task-id
          (setf (a2ui--connection-task-id connection) task-id))
        (when context-id
          (setf (a2ui--connection-context-id connection) context-id))
        (a2ui-a2a-result-envelopes result)))
     ((seq-some (lambda (key) (a2ui--jhas payload key)) a2ui--envelope-keys)
      (list payload))
     ((and (equal (a2ui--jget payload "type") "CUSTOM")
           (member (a2ui--jget payload "name") a2ui-a2a-agui-names))
      (let ((value (a2ui--jget payload "value")))
        (cond
         ((vectorp value) (append value nil))
         ((a2ui--jobject-p value) (list value))
         (t nil))))
     (t nil))))

(defun a2ui-a2a-handle-event (connection event)
  "Apply one SSE EVENT received by CONNECTION."
  (dolist (envelope (a2ui-a2a-event-envelopes connection event))
    (unless (a2ui--a2a-seen-p connection envelope)
      (a2ui-apply-result
       connection
       (a2ui-handle-message connection envelope
                            (a2ui--connection-version connection))))))

(defun a2ui-a2a-handle-chunk (connection chunk)
  "Feed CHUNK of the SSE stream of CONNECTION."
  (unless (a2ui--connection-sse connection)
    (setf (a2ui--connection-sse connection) (a2ui--make-sse)))
  (dolist (event (a2ui-sse-feed (a2ui--connection-sse connection) chunk))
    (a2ui-a2a-handle-event connection event)))

(defun a2ui-a2a-envelope-request (connection envelope)
  "Return a message/send JSON-RPC request carrying ENVELOPE."
  (let* ((version (a2ui--connection-version connection))
         (message (a2ui--with-task-fields
                   connection
                   (list (cons "role" "user")
                         (cons "messageId" (format-time-string "%s%N"))
                         (cons "metadata"
                               (a2ui--capabilities-metadata version))
                         (cons "parts"
                               (vector (a2ui-a2a-action-part
                                        connection envelope)))))))
    (list (cons "jsonrpc" "2.0")
          (cons "id" (number-to-string (random 1000000)))
          (cons "method" "message/send")
          (cons "params" (list (cons "message" message))))))

(defun a2ui--a2a-buffer-text (buffer)
  "Return the text of BUFFER, or an empty string when it is gone."
  (if (buffer-live-p buffer)
      (with-current-buffer buffer
        (buffer-substring-no-properties (point-min) (point-max)))
    ""))

(defun a2ui--a2a-finish (connection process body-file stdout stderr)
  "Finish the transfer of PROCESS on CONNECTION.
BODY-FILE is deleted and both process buffers are killed whatever the
outcome; STDOUT carries the parsed stream and STDERR the diagnostics.
Emacs reports a failed transfer as `exited abnormally with code N',
which never matched `finished', so the old sentinel left the
connection `busy' forever and leaked a buffer per request."
  (unwind-protect
      (let ((status (process-exit-status process))
            (note (string-trim (a2ui--a2a-buffer-text stderr))))
        (when (> (length note) 0)
          (push (list (float-time) 'stderr note)
                (a2ui--connection-log connection)))
        (if (a2ui--curl-succeeded-p status)
            (progn
              ;; R28: curl can exit before the final blank line of the
              ;; last SSE event arrives, which would silently drop it.
              ;; Complete whatever the parser still holds, then flush.
              (let ((state (a2ui--connection-sse connection)))
                (when state
                  (dolist (event (a2ui-sse-finish state))
                    (a2ui-a2a-handle-event connection event))))
              ;; I2: curl exits 0 on a 4xx/5xx, and a non-SSE body
              ;; produces no event at all, so the failure used to be
              ;; silent.  A JSON body is a legitimate single reply; any
              ;; other body is the server's error text and is reported.
              (let ((raw (string-trim
                          (a2ui--a2a-buffer-text stdout))))
                (when (and (> (length raw) 0)
                           (not (a2ui--sse-body-p raw)))
                  (let ((payload (condition-case nil
                                     (a2ui-json-parse raw)
                                   (error nil))))
                    (if payload
                        (a2ui-a2a-handle-event
                         connection (list :event "message" :data raw))
                      (a2ui--report-error
                       connection "TRANSPORT_ERROR"
                       (format "Unexpected non-SSE response: %s"
                               (string-limit raw 200))
                       'transport))))))
          ;; An explicit `a2ui-disconnect' kills the process on
          ;; purpose; that is not a transport failure.
          (unless (eq (a2ui--connection-state connection) 'closed)
            (a2ui--report-error
             connection "TRANSPORT_ERROR"
             (cond
              ((> (length note) 0) note)
              ((numberp status) (format "curl exited with %d" status))
              (t "curl was killed by a signal"))
             'transport))))
    (when (file-exists-p body-file) (delete-file body-file))
    ;; Clear the handle before the buffers die, so a later
    ;; `a2ui-disconnect' sees a dead transfer rather than a stale one.
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection) :process nil))
    (dolist (buffer (list stdout stderr))
      (when (buffer-live-p buffer) (kill-buffer buffer)))
    (unless (eq (a2ui--connection-state connection) 'closed)
      (setf (a2ui--connection-state connection) 'ready))
    (a2ui--flush connection)))

(defun a2ui--a2a-start-process (connection body-file handler)
  "Run curl for BODY-FILE on CONNECTION, feeding output to HANDLER.
Return the started process; it is also stored in the connection
options so `a2ui-disconnect' and the sentinel can reach it."
  (let* ((stdout (generate-new-buffer " *a2ui-a2a-out*"))
         (stderr (generate-new-buffer " *a2ui-a2a-err*"))
         (command (append (list "curl") (a2ui-a2a-curl-args connection body-file)))
         ;; Emacs reports `exit' and then `closed' for one process, so
         ;; the finish must run exactly once.
         (done nil)
         (process nil))
    (setf (a2ui--connection-state connection) 'busy)
    (condition-case nil
        (setq process
              (make-process
               :name "a2ui-a2a"
               :buffer stdout
               :stderr stderr
               :noquery t
               :coding 'utf-8-unix
               :command command
               :filter (lambda (_process chunk) (funcall handler chunk))
               :sentinel
               (lambda (process _event)
                 (when (and (not done)
                            (memq (process-status process)
                                  '(exit signal closed)))
                   (setq done t)
                   (a2ui--a2a-finish connection process body-file
                                     stdout stderr)))))
      (file-missing
       ;; A missing curl aborted after the body file was written, so
       ;; clean up here instead of leaving the file and a raw error.
       (a2ui--report-error connection "TRANSPORT_ERROR"
                           "curl is not on PATH" 'transport)
       (when (file-exists-p body-file) (delete-file body-file))
       (dolist (buffer (list stdout stderr))
         (when (buffer-live-p buffer) (kill-buffer buffer)))
       (unless (eq (a2ui--connection-state connection) 'closed)
         (setf (a2ui--connection-state connection) 'ready))))
    (when process
      (plist-put (a2ui--connection-options connection) :process process))
    process))

(defun a2ui-a2a-send-text (connection text)
  "Send a user TEXT message to the A2A server of CONNECTION."
  (let ((file (make-temp-file "a2ui_a2a" nil ".json")))
    (with-temp-file file
      (insert (a2ui-json-serialize (a2ui-a2a-request connection text))))
    ;; A new turn starts with a clean deduplication table.
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection)
                     :seen (make-hash-table :test #'equal)))
    (setf (a2ui--connection-sse connection) (a2ui--make-sse))
    (a2ui--a2a-start-process connection file
                             (lambda (chunk)
                               (a2ui-a2a-handle-chunk connection chunk)))))

(defun a2ui-a2a-send-envelope (connection envelope)
  "Send an A2UI ENVELOPE, such as a user action, to CONNECTION."
  (let ((file (make-temp-file "a2ui_a2a" nil ".json")))
    (with-temp-file file
      (insert (a2ui-json-serialize
               (a2ui-a2a-envelope-request connection envelope))))
    (setf (a2ui--connection-sse connection) (a2ui--make-sse))
    (a2ui--a2a-start-process connection file
                             (lambda (chunk)
                               (a2ui-a2a-handle-chunk connection chunk)))))

(defun a2ui-a2a-fetch-card (url)
  "Fetch and parse the agent card published at URL, or return nil."
  (let ((buffer (generate-new-buffer " *a2ui-card*")))
  (unwind-protect
        (when (zerop (call-process "curl" nil buffer nil
                                   "-sS" "--max-time" "10"
                                   (a2ui-a2a-agent-card-url url)))
          (with-current-buffer buffer
            (condition-case nil
                (a2ui-json-parse (buffer-string))
              (error nil))))
      (kill-buffer buffer))))

(defun a2ui-a2a-connect (url &optional version name)
  "Connect to the A2A server at URL and return the connection.
VERSION forces a protocol version; otherwise the agent card is
negotiated.  NAME names the buffer."
  (let* ((card (a2ui-a2a-fetch-card url))
         (chosen (or (a2ui-normalize-version version)
                     (a2ui-a2a-choose-version card)
                     (a2ui-normalize-version a2ui-default-version)
                     "v1.0"))
         (label (or name
                    (a2ui--jget card "name")
                    url))
         (connection (a2ui--make-connection
                      :name (if (stringp label) label url)
                      :kind 'a2a
                      :version chosen
                      :url url
                      :state 'ready
                      :options (list :seen (make-hash-table :test #'equal)))))
    (setf (a2ui--connection-send connection)
          (lambda (envelope &optional _meta)
            (a2ui-a2a-send-envelope connection envelope)))
    (a2ui--buffer-create connection)
    connection))

(provide 'a2ui-transport-a2a)
;;; a2ui-transport-a2a.el ends here
