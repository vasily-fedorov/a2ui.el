;;; a2ui-transport-a2a.el --- A2A and SSE transport for a2ui.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.4") (vui "1.4.0") (vui-modes "0.1.0"))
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
(require 'auth-source)
(require 'url-parse)
(require 'a2ui-core)
(require 'a2ui-render)

(declare-function vui-stream-update-last "vui" (handle vnode))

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

(defconst a2ui-a2a-agui-surface-activity "a2ui-surface"
  "AG-UI activity type whose snapshots carry A2UI envelopes.")

(defcustom a2ui-authorization-header nil
  "Fallback value of the `Authorization' header sent to A2A and AG-UI servers.
Set it to a string such as \"Bearer <token>\".  It is consulted only
when neither a connection option nor `auth-source' supplies a secret;
see `a2ui--authorization' for the full order."
  :type '(choice (const :tag "None" nil) string)
  :group 'a2ui)

(defvar a2ui-write-deprecated-mime nil
  "When non-nil, tag outgoing A2UI parts with the legacy MIME type.")

(defconst a2ui--envelope-keys
  '("createSurface" "updateComponents" "updateDataModel" "deleteSurface"
    "surfaceUpdate" "beginRendering" "dataModelUpdate"
    "callRendererFunction" "agentFunctionResponse"
    "callAgentFunction" "rendererFunctionResponse"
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

(defun a2ui--connection-host-port (connection)
  "Return the (HOST . PORT) pair of CONNECTION, or nil.
A URL that does not parse, or carries no host, yields nil: the header
lookup must never break a send."
  (let ((url (a2ui--connection-url connection)))
    (when (and (stringp url) (not (string-empty-p url)))
      (condition-case nil
          (let* ((parsed (url-generic-parse-url url))
                 (host (url-host parsed)))
            (when (and (stringp host) (not (string-empty-p host)))
              (cons host (url-port parsed))))
        (error nil)))))

(defun a2ui--auth-entry-secret (entry)
  "Return the resolved secret of auth-source ENTRY, or nil.
ENTRY is normally the plist `auth-source-search' returns, where
:secret holds either a string or a function; the shorthand pair
\(:secret . VALUE) is accepted too, since it is a common stub.
The extraction is independent of `auth-info-password' and of the
`plist-get' representation of closures, which differ between
Emacs 29 and 30."
  (let ((raw (if (and (consp entry)
                      (eq (car entry) :secret)
                      (let ((value (cdr entry)))
                        (or (stringp value) (functionp value))))
                 (cdr entry)
               (condition-case nil
                   (plist-get entry :secret)
                 (error nil)))))
    (cond ((functionp raw)
           (let ((value (condition-case nil (funcall raw) (error nil))))
             (and (stringp value) value)))
          ((stringp raw) raw)
          (t nil))))

(defun a2ui--auth-source-secret (connection)
  "Return the `auth-source' secret for the host and port of CONNECTION.
Return nil when the URL has no host, when no entry matches, or when
the lookup fails; nothing is prompted for and no file is written."
  (let ((host-port (a2ui--connection-host-port connection)))
    (when host-port
      (let ((entry (car (condition-case nil
                            (auth-source-search :host (car host-port)
                                                :port (cdr host-port)
                                                :require nil :max 1)
                          (error nil)))))
        (when entry (a2ui--auth-entry-secret entry))))))

(defun a2ui--bearer (value)
  "Return VALUE as an `Authorization' header value, or nil.
A non-empty string that does not already start with \"Bearer \",
compared case-insensitively, is prefixed with one."
  (when (and (stringp value) (not (string-empty-p value)))
    (if (let ((case-fold-search t))
          (string-match-p "\\`bearer " value))
        value
      (concat "Bearer " value))))

(defun a2ui--authorization (connection)
  "Return the `Authorization' header value for CONNECTION, or nil.
The value is resolved in this order, stopping at the first hit: the
connection option `:authorization', an `auth-source' entry for the
host and port of the connection URL, then `a2ui-authorization-header'.
A secret without a leading \"Bearer \" is wrapped in one.  Only
`a2ui-a2a-headers' uses the result, so the secret never reaches the
connection log."
  (a2ui--bearer
   (or (plist-get (a2ui--connection-options connection) :authorization)
       (a2ui--auth-source-secret connection)
       a2ui-authorization-header)))

(defun a2ui-a2a-headers (connection)
  "Return the HTTP headers for CONNECTION.
`X-A2A-Extensions' is mandatory: without it a server silently falls
back to a text-only agent."
  (append
   (list (cons "Content-Type" "application/json")
         (cons "Accept" "application/json, text/event-stream"))
   ;; A hosted endpoint usually wants a bearer token; see
   ;; `a2ui--authorization' for where it comes from.
   (let ((auth (a2ui--authorization connection)))
     (when (and (stringp auth) (> (length auth) 0))
       (list (cons "Authorization" auth))))
   ;; AG-UI has no extension URI; sending one is noise at best.
   (when (eq (a2ui-a2a-protocol connection) 'a2a)
     (list (cons "X-A2A-Extensions"
                 (concat a2ui-extension-uri-prefix
                         (a2ui--connection-version connection)))))))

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

(defun a2ui-a2a-protocol (connection)
  "Return the wire protocol of CONNECTION: `a2a' or `agui'.
A2A wraps A2UI in JSON-RPC 2.0; AG-UI posts an agent run and streams
events, one of which is a CUSTOM event carrying the A2UI envelope."
  (or (plist-get (a2ui--connection-options connection) :protocol) 'a2a))

(defun a2ui--agui-run-id ()
  "Return a fresh AG-UI run id."
  (format "run-%s" (format-time-string "%s%N")))

(defconst a2ui--agui-history-limit 40
  "How many messages of an AG-UI dialog the client keeps and resends.")

(defun a2ui--agui-history (connection)
  "Return the AG-UI dialog history of CONNECTION, oldest message first."
  (plist-get (a2ui--connection-options connection) :agui-history))

(defun a2ui--agui-remember (connection message)
  "Append MESSAGE to the AG-UI dialog history of CONNECTION.
AG-UI carries the dialog in `messages': the client resends the whole
thread on every run, so the client, not the server, keeps it.  The list
is bounded so that a long dialog cannot grow the body without limit."
  (let* ((history (append (a2ui--agui-history connection) (list message)))
         (excess (- (length history) a2ui--agui-history-limit)))
    (when (> excess 0)
      (setq history (nthcdr excess history)))
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection)
                     :agui-history history))))

(defun a2ui--agui-user-message (content)
  "Return a fresh AG-UI user message carrying CONTENT."
  (list (cons "id" (format "m-%s" (format-time-string "%s%N")))
        (cons "role" "user")
        (cons "content" content)))

(defun a2ui--agui-body (connection content)
  "Return an AG-UI run body carrying CONTENT as the new user message.
The body is built for the protocol version and thread of CONNECTION.
The renderer capabilities travel in `forwardedProps', where an AG-UI
agent reads them; without them the run fails with RUN_ERROR.  Both
capability keys are sent for the same reason as in A2A.  `messages'
carries the whole dialog: the recorded history plus the new message."
  (let ((thread (or (a2ui--connection-context-id connection)
                    (format "a2ui-%s" (format-time-string "%s%N"))))
        (capabilities (a2ui-get-client-capabilities
                       (a2ui--connection-version connection))))
    (list (cons "threadId" thread)
          (cons "runId" (a2ui--agui-run-id))
          (cons "messages"
                (vconcat (a2ui--agui-history connection)
                         (vector (a2ui--agui-user-message content))))
          (cons "forwardedProps"
                (list (cons "a2uiRendererCapabilities" capabilities)
                      (cons "a2uiClientCapabilities" capabilities))))))

(defun a2ui--agui-note-answer (connection text &optional separate)
  "Add TEXT to the answer of the current AG-UI turn of CONNECTION.
TEXT is a streamed delta of one message unless SEPARATE is non-nil, in
which case it starts its own paragraph in the recorded answer."
  (when (and (stringp text) (not (string-empty-p text)))
    (let* ((options (a2ui--connection-options connection))
           (old (or (plist-get options :agui-answer) "")))
      (setf (a2ui--connection-options connection)
            (plist-put options :agui-answer
                       (cond
                        ((string-empty-p old) text)
                        (separate (concat old "\n" text))
                        (t (concat old text))))))))

(defun a2ui--agui-child-refs (node)
  "Return the child component ids of NODE in render order."
  (let* ((single (a2ui--node-prop node "child"))
         (single-id (and (consp single) (eq (car single) :lit)
                         (stringp (cadr single)) (cadr single)))
         (children (a2ui--child-ids node "children")))
    (append (when single-id (list single-id))
            (seq-filter #'stringp children))))

(defun a2ui--agui-surface-text (surface)
  "Return the literal text of the Text components of SURFACE.
A surface-only answer has no prose to resend, so its visible text is
what the dialog keeps as the assistant message."
  (let ((seen (make-hash-table :test #'equal))
        (lines nil)
        (budget 200))
    (cl-labels
        ((visit (id)
                (when (and (stringp id) (> budget 0)
                           (not (gethash id seen)))
                  (let ((node (gethash id (a2ui--surface-components surface))))
                    (when node
                      (puthash id t seen)
                      (setq budget (1- budget))
                      (when (equal (a2ui--node-type node) "Text")
                        (let ((text (a2ui-resolve-value
                                     (a2ui--node-prop node "text") nil surface)))
                          (when (and (stringp text)
                                     (not (string-blank-p text)))
                            (push text lines))))
                      (dolist (child (a2ui--agui-child-refs node))
                        (visit child)))))))
      (visit (a2ui--surface-effective-root surface)))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun a2ui--agui-finish-turn (connection)
  "Close the open AG-UI turn of CONNECTION by recording its answer.
The answer is the prose the agent streamed, or, when the agent replied
with a surface only, the text that surface renders.  Whatever was
rendered is the assistant message of the dialog, so the next run can
send it back in `messages'."
  (when (plist-get (a2ui--connection-options connection) :agui-answer-open)
    (let* ((prose (plist-get (a2ui--connection-options connection)
                             :agui-answer))
           (text (string-trim
                  (cond
                   ((and (stringp prose) (not (string-blank-p prose))) prose)
                   (t (mapconcat
                       (lambda (id)
                         (let* ((surface (a2ui--surface-get connection id))
                                (part (and surface
                                           (a2ui--agui-surface-text surface))))
                           (or part "")))
                       (a2ui--connection-surface-order connection)
                       "\n\n"))))))
      (unless (string-blank-p text)
        (a2ui--agui-remember connection
                             (list (cons "id" (format "a-%s" (format-time-string "%s%N")))
                                   (cons "role" "assistant")
                                   (cons "content" text))))
      (setf (a2ui--connection-options connection)
            (plist-put (plist-put (a2ui--connection-options connection)
                                  :agui-answer nil)
                       :agui-answer-open nil)))))

(defun a2ui--agui-abort-turn (connection)
  "Drop the open AG-UI turn of CONNECTION: a failed run leaves no trace.
The user message of the turn is removed from the history as well, so the
next run sends the dialog as it was before the failed attempt."
  (when (plist-get (a2ui--connection-options connection) :agui-answer-open)
    (let* ((history (a2ui--agui-history connection))
           (last (car (last history)))
           (history (if (and last (equal (a2ui--jget last "role") "user"))
                        (butlast history)
                      history)))
      (setf (a2ui--connection-options connection)
            (plist-put (plist-put (plist-put (a2ui--connection-options connection)
                                             :agui-history history)
                                  :agui-answer nil)
                       :agui-answer-open nil)))))

(defun a2ui--agui-open-turn (connection request)
  "Record the new user message of REQUEST and open the answer of CONNECTION."
  (let* ((messages (a2ui--jget request "messages"))
         (last (and (vectorp messages) (> (length messages) 0)
                    (aref messages (1- (length messages))))))
    (when last
      (a2ui--agui-remember connection last)))
  (setf (a2ui--connection-options connection)
        (plist-put (plist-put (a2ui--connection-options connection)
                              :agui-answer nil)
                   :agui-answer-open t)))

(defun a2ui-a2a-agui-request (connection text)
  "Return the AG-UI request body carrying TEXT over CONNECTION."
  (a2ui--agui-body connection text))

(defun a2ui-a2a-agui-action-request (connection envelope)
  "Return the AG-UI run body reporting ENVELOPE over CONNECTION.
The canonical AG-UI binding puts the action in
`forwardedProps.a2uiAction.userAction' and leaves `messages' empty:
an action is not conversation content.  The flat `a2uiAction' shape is
the server's legacy fallback, not something this client sends.
Sending the envelope as JSON-RPC, as this client once did, is rejected
with HTTP 400 by an AG-UI endpoint."
  (let ((thread (or (a2ui--connection-context-id connection)
                    (format "a2ui-%s" (format-time-string "%s%N"))))
        (capabilities (a2ui-get-client-capabilities
                       (a2ui--connection-version connection))))
    (list (cons "threadId" thread)
          (cons "runId" (a2ui--agui-run-id))
          (cons "messages" (vector))
          (cons "forwardedProps"
                (list (cons "a2uiRendererCapabilities" capabilities)
                      (cons "a2uiClientCapabilities" capabilities)
                      (cons "a2uiAction"
                            (list (cons "userAction"
                                        (a2ui--action-payload envelope)))))))))

(defun a2ui-a2a-agui-envelope-request (connection envelope)
  "Return the AG-UI run body carrying renderer-to-agent ENVELOPE.
Function RPC messages have no JSON-RPC side channel over AG-UI, so they
travel in `forwardedProps' with empty `messages'.  The canonical keys
carry the inner message body (`a2uiCallAgentFunction',
`a2uiRendererFunctionResponse'); the full envelope is also listed under
`a2ui' for AG-UI/A2UI middleware variants that read a list of envelopes."
  (let* ((thread (or (a2ui--connection-context-id connection)
                     (format "a2ui-%s" (format-time-string "%s%N"))))
         (capabilities (a2ui-get-client-capabilities
                        (a2ui--connection-version connection)))
         (call (a2ui--jget envelope "callAgentFunction"))
         (response (a2ui--jget envelope "rendererFunctionResponse"))
         (extra nil))
    (cond
     ((and call (a2ui--jobject-p call))
      (setq extra (list (cons "a2uiCallAgentFunction" call))))
     ((and response (a2ui--jobject-p response))
      (setq extra (list (cons "a2uiRendererFunctionResponse" response)))))
    (list (cons "threadId" thread)
          (cons "runId" (a2ui--agui-run-id))
          (cons "messages" (vector))
          (cons "forwardedProps"
                (append
                 (list (cons "a2uiRendererCapabilities" capabilities)
                       (cons "a2uiClientCapabilities" capabilities))
                 extra
                 (list (cons "a2ui" (vector envelope))))))))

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
Envelopes arrive in `status.message.parts', `artifact.parts' and
`message.parts', and can also be repeated in `artifacts[].parts' and
agent-role `history' messages of a Task result; duplicates are handled
by the caller."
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
    (dolist (artifact (a2ui--object-seq (a2ui--jget result "artifacts")))
      (setq parts (append parts
                          (a2ui--object-seq (a2ui--jget artifact "parts")))))
    (dolist (message (a2ui--object-seq (a2ui--jget result "history")))
      (when (equal (a2ui--jget message "role") "agent")
        (setq parts (append parts
                            (a2ui--object-seq (a2ui--jget message "parts"))))))
    (apply #'append (mapcar #'a2ui-a2a-part-envelopes parts))))

(defun a2ui-a2a-part-mime ()
  "Return the MIME type to use for outgoing A2UI parts."
  (if a2ui-write-deprecated-mime a2ui-a2a-mime-legacy a2ui-a2a-mime-canonical))

(defun a2ui--a2a-result-text (result)
  "Return the agent prose carried by an A2A RESULT, or nil.
The text parts of `status.message.parts', `artifact.parts',
`message.parts', `artifacts[].parts' and agent-role `history' messages
are concatenated in wire order.  Messages whose role is \"user\" are
skipped: the scripted agent echoes the prompt in the first status
update and Task history repeats the user message, and replaying it
would show the user's own sentence back as the agent's prose."
  (let ((part-lists nil)
        (texts nil))
    (dolist (message (list (a2ui--jget (a2ui--jget result "status") "message")
                           (a2ui--jget result "artifact")
                           (a2ui--jget result "message")))
      (unless (equal (a2ui--jget message "role") "user")
        (push (a2ui--object-seq (a2ui--jget message "parts")) part-lists)))
    (dolist (artifact (a2ui--object-seq (a2ui--jget result "artifacts")))
      (push (a2ui--object-seq (a2ui--jget artifact "parts")) part-lists))
    (dolist (message (a2ui--object-seq (a2ui--jget result "history")))
      (when (equal (a2ui--jget message "role") "agent")
        (push (a2ui--object-seq (a2ui--jget message "parts")) part-lists)))
    (dolist (parts (nreverse part-lists))
      (dolist (part parts)
        (let ((text (a2ui--jget part "text")))
          (when (and (equal (a2ui--jget part "kind") "text")
                     (stringp text)
                     (not (string-blank-p text)))
            (push text texts)))))
    (let ((joined (string-trim (apply #'concat (nreverse texts)))))
      (unless (string-empty-p joined) joined))))

(defun a2ui--a2a-show-result-text (connection result)
  "Append the prose of RESULT to the buffer of CONNECTION, once per turn.
A2A repeats a message: the same text arrives in a status update and
again in the final artifact, exactly as envelopes do, so a repeat
within one turn is dropped.  The list is cleared when a new turn is
sent, which keeps a deliberate repeat across turns visible."
  (let* ((text (a2ui--a2a-result-text result))
         (shown (plist-get (a2ui--connection-options connection) :text-shown)))
    (when (and text (not (member text shown)))
      (setf (a2ui--connection-options connection)
            (plist-put (a2ui--connection-options connection) :text-shown
                       (cons text shown)))
      (a2ui--insert-agent-text connection text)
      text)))

(defun a2ui-a2a-action-part (envelope)
  "Return the A2A data part carrying ENVELOPE."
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

(defun a2ui--a2a-chunk-grow (connection id _delta text extend)
  "Show DELTA of chunk message ID on CONNECTION as the built-up TEXT.
A chunk run has no END to wait for, so every delta reaches the buffer
at once; the run is one paragraph, so when EXTEND says this chunk
continues the message the previous one opened, the delta extends that
paragraph instead of starting a paragraph per chunk."
  (let* ((options (a2ui--connection-options connection))
         (live (and extend
                    (plist-get options :chunk-visible)
                    (equal (plist-get options :chunk-message) id)))
         (buffer (a2ui--connection-buffer connection)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (if live
            (vui-stream-update-last
             a2ui--stream
             (vui-text (string-trim text) :face 'a2ui-body))
          (a2ui--insert-agent-text connection text))))
    (setf (a2ui--connection-options connection)
          (plist-put (plist-put (a2ui--connection-options connection)
                                :chunk-message id)
                     :chunk-visible (and (not (string-blank-p text)) t)))))

(defun a2ui--a2a-text-event (connection payload)
  "Fold one AG-UI text-message PAYLOAD into the prose of CONNECTION.
TEXT_MESSAGE_START opens a buffer keyed by the event's messageId,
TEXT_MESSAGE_CONTENT appends its delta, and TEXT_MESSAGE_END flushes
the accumulated text through `a2ui--insert-agent-text'.  A CONTENT
whose START was lost opens the buffer itself, so a dropped first event
does not cost the reply.  TEXT_MESSAGE_CHUNK is AG-UI's shorthand for
a delta with no START/END pair: between a START and an END it is just
another delta, and on its own it is shown at once because no END will
ever arrive for it."
  (let* ((type (a2ui--jget payload "type"))
         (id (a2ui--jget payload "messageId"))
         (options (a2ui--connection-options connection))
         (state (plist-get options :text-buffer))
         (open (plist-get options :text-open))
         (same (and state (equal (car state) id))))
    (cond
     ((equal type "TEXT_MESSAGE_START")
      (setq state (cons id ""))
      (setq open t)
      (setf (a2ui--connection-options connection)
            (plist-put (a2ui--connection-options connection)
                       :chunk-visible nil)))
     ((equal type "TEXT_MESSAGE_CONTENT")
      (let ((delta (a2ui--jget payload "delta")))
        (setq state (cons id (concat (if same (cdr state) "")
                                     (if (stringp delta) delta ""))))))
     ((equal type "TEXT_MESSAGE_END")
      (when (and same (not (string-empty-p (cdr state))))
        (a2ui--insert-agent-text connection (cdr state))
        (a2ui--agui-note-answer connection (cdr state) t))
      (setq state nil)
      (setq open nil))
     ((equal type "TEXT_MESSAGE_CHUNK")
      ;; The shorthand: the chunk itself says the message continues, so
      ;; it is shown now, unless an explicit START still owes the flush.
      (let* ((delta (a2ui--jget payload "delta"))
             (extends (and same (equal (plist-get options :chunk-message) id))))
        (setq state (cons id (concat (if same (cdr state) "")
                                     (if (stringp delta) delta ""))))
        (unless (and open same)
          (a2ui--agui-note-answer connection (if (stringp delta) delta ""))
          (a2ui--a2a-chunk-grow connection id (if (stringp delta) delta "")
                                (cdr state) extends)))))
    (setf (a2ui--connection-options connection)
          (plist-put (plist-put (a2ui--connection-options connection)
                                :text-buffer state)
                     :text-open (and open t)))))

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
    ;; JSON false parses to `a2ui--false', not nil, so `eq' must be used.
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

(defun a2ui-a2a-event-envelopes (connection event)
  "Return the A2UI envelopes carried by one SSE EVENT.
The envelopes are those of CONNECTION."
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
        (let ((state (a2ui--jget (a2ui--jget result "status") "state")))
          (when (member state '("completed" "failed" "canceled" "rejected"))
            (setf (a2ui--connection-task-id connection) nil)))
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
     ;; Service CUSTOM events carry no surface: the agent's progress
     ;; text, a reset before a restored screen, or a rejected block.
     ;; They are applied here because their result is not an envelope.
     ((equal (a2ui--jget payload "type") "CUSTOM")
      (a2ui-apply-result
       connection
       (a2ui-handle-service-event connection
                                  (a2ui--jget payload "name")
                                  (a2ui--jget payload "value")))
      nil)
     ;; AG-UI delivers the measured demo's surfaces as activity
     ;; snapshots, not as CUSTOM events: the envelopes live in
     ;; `content.a2ui_operations'.  A foreign activity type is normal
     ;; traffic and is ignored without a diagnostic.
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
     ;; AG-UI run lifecycle.  The thread id must be captured or the next
     ;; turn starts a fresh conversation; a failed run must be reported
     ;; or the user sees an empty surface and no reason for it.
     ((equal (a2ui--jget payload "type") "RUN_STARTED")
      (let ((thread (a2ui--jget payload "threadId")))
        (when (stringp thread)
          (setf (a2ui--connection-context-id connection) thread)))
      ;; Progress text belongs to one run; a new turn starts clean.
      (setf (a2ui--connection-status connection) nil)
      nil)
     ;; A finished run needs no action of its own; the thread id was
     ;; captured at RUN_STARTED and surfaces are already applied.  The
     ;; progress text is cleared so the next turn starts clean.
     ((equal (a2ui--jget payload "type") "RUN_FINISHED")
      (setf (a2ui--connection-status connection) nil)
      (a2ui-apply-result connection (list :status nil))
      nil)
     ((equal (a2ui--jget payload "type") "RUN_ERROR")
      (a2ui--agui-abort-turn connection)
      (a2ui--report-error
       connection "RUN_ERROR"
       (or (a2ui--jget payload "message")
           (format "%s" (a2ui--jget payload "code")))
       'agent)
      nil)
     ;; AG-UI streams the agent's prose as text-message events.  They
     ;; are folded into the connection here and never look like an
     ;; envelope, so the render path stays the only place that writes
     ;; the buffer.
     ((member (a2ui--jget payload "type")
              '("TEXT_MESSAGE_START" "TEXT_MESSAGE_CONTENT" "TEXT_MESSAGE_END"
                "TEXT_MESSAGE_CHUNK"))
      (a2ui--a2a-text-event connection payload)
      nil)
     (t nil))))

(defun a2ui--a2a-event-result (event)
  "Return the JSON-RPC result carried by EVENT, or nil.
A payload that does not parse yields nil here; the envelope path
reports it once, so a duplicate diagnostic is not wanted."
  (let ((data (plist-get event :data)))
    (unless (or (null data) (string-blank-p data))
      (let ((payload (condition-case nil (a2ui-json-parse data) (error nil))))
        (a2ui--jget payload "result")))))

(defun a2ui-a2a-handle-event (connection event)
  "Apply one SSE EVENT received by CONNECTION."
  (let ((data (plist-get event :data)))
    (unless (or (null data) (string-blank-p data))
      (a2ui--log-frame connection 'received data)))
  (let ((result (a2ui--a2a-event-result event)))
    (when result
      (a2ui--a2a-show-result-text connection result)))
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
  "Return a message/send JSON-RPC request on CONNECTION.
The request carries ENVELOPE as its only part."
  (let* ((version (a2ui--connection-version connection))
         (message (a2ui--with-task-fields
                   connection
                   (list (cons "role" "user")
                         (cons "messageId" (format-time-string "%s%N"))
                         (cons "metadata"
                               (a2ui--capabilities-metadata version))
                         (cons "parts"
                               (vector (a2ui-a2a-action-part envelope)))))))
    (list (cons "jsonrpc" "2.0")
          (cons "id" (number-to-string (random 1000000)))
          (cons "method" "message/send")
          (cons "params" (list (cons "message" message))))))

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
  "Send rendererFunctionResponse ENVELOPE to the server of CONNECTION."
  (if (eq (a2ui-a2a-protocol connection) 'agui)
      (a2ui-a2a-send-envelope connection envelope)
    (let* ((body (a2ui-json-serialize
                  (a2ui-a2a-response-request connection envelope)))
           (file (make-temp-file "a2ui_a2a" nil ".json"))
           (coding-system-for-write 'utf-8-unix))
      (with-temp-file file (insert body))
      (a2ui--log-frame connection 'sent body)
      (a2ui--a2a-start-process connection file
                               (lambda (chunk)
                                 (a2ui-a2a-handle-chunk connection chunk))))))

(defun a2ui--a2a-buffer-text (buffer)
  "Return the text of BUFFER, or an empty string when it is gone."
  (if (buffer-live-p buffer)
      (with-current-buffer buffer
        (buffer-substring-no-properties (point-min) (point-max)))
    ""))

(defun a2ui--a2a-meaningful-reply-p (payload)
  "Return non-nil when PAYLOAD is a reply this client understands.
A JSON-RPC result or error, an A2UI envelope, or an AG-UI event type
qualifies.  Anything else — typically a server's error object such as
`{\"detail\": \"...\"}' — is a failure and must be reported, not
parsed into silence (a 401 and an empty turn looked identical)."
  (and (a2ui--jobject-p payload)
       (or (a2ui--jhas payload "result")
           (a2ui--jhas payload "error")
           (a2ui--jget payload "type")
           (seq-some (lambda (key) (a2ui--jhas payload key))
                     a2ui--envelope-keys))))

(defun a2ui--stderr-note (text)
  "Return the server's own diagnostics from TEXT.
Emacs appends a note of its own, \"Process NAME stderr finished\",
when a process with a stderr buffer exits; logging that made every
run look as though the server had complained."
  (string-trim
   (mapconcat #'identity
              (seq-remove (lambda (line)
                            (string-match-p "\\`Process .* stderr finished\\'" line))
                          (split-string (or text "") "\n"))
              "\n")))

(defun a2ui--a2a-finish (connection process body-file stdout stderr)
  "Finish the transfer of PROCESS on CONNECTION.
BODY-FILE is deleted and both process buffers are killed whatever the
outcome; STDOUT carries the parsed stream and STDERR the diagnostics.
Emacs reports a failed transfer as `exited abnormally with code N',
which never matched `finished', so the old sentinel left the
connection `busy' forever and leaked a buffer per request."
  (unwind-protect
      (let ((status (process-exit-status process))
            (note (a2ui--stderr-note (a2ui--a2a-buffer-text stderr))))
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
                    (if (and payload (a2ui--a2a-meaningful-reply-p payload))
                        (a2ui-a2a-handle-event
                         connection (list :event "message" :data raw))
                      (a2ui--report-error
                       connection "TRANSPORT_ERROR"
                       (let ((detail (and payload
                                          (a2ui--jget payload "detail"))))
                         (if (stringp detail) detail
                           (format "Unexpected non-SSE response: %s"
                                   (string-limit raw 200))))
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
               ;; A filter replaces the default insertion into :buffer, so the
           ;; raw bytes must be kept by hand: without this the body of a
           ;; 401/400 reply was invisible and the failure silent.
           :filter (lambda (_process chunk)
                     (when (buffer-live-p stdout)
                       (with-current-buffer stdout (insert chunk)))
                     (funcall handler chunk))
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
  (let ((file (make-temp-file "a2ui_a2a" nil ".json"))
        ;; A prompt in a non-ASCII language is normal; without an
        ;; explicit coding the write asks Emacs to choose one and signals
        ;; in batch, so such a prompt never reached the server.
        (coding-system-for-write 'utf-8-unix))
    (with-temp-file file
      (let* ((agui (eq (a2ui-a2a-protocol connection) 'agui))
             (request (if agui
                          (progn
                            (a2ui--agui-finish-turn connection)
                            (a2ui-a2a-agui-request connection text))
                        (a2ui-a2a-request connection text)))
             (body (a2ui-json-serialize request)))
        (when agui
          (a2ui--agui-open-turn connection request))
        (insert body)
        (a2ui--log-frame connection 'sent body)))
    ;; A new turn starts with a clean deduplication table.
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection)
                     :seen (make-hash-table :test #'equal)))
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection) :text-shown nil))
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection) :text-buffer nil))
    (setf (a2ui--connection-sse connection) (a2ui--make-sse))
    (a2ui--a2a-start-process connection file
                             (lambda (chunk)
                               (a2ui-a2a-handle-chunk connection chunk)))))

(defun a2ui-a2a-agui-request-for (connection envelope)
  "Return the AG-UI run body for ENVELOPE on CONNECTION."
  (if (or (a2ui--jhas envelope "action")
          (a2ui--jhas envelope "userAction"))
      (a2ui-a2a-agui-action-request connection envelope)
    (a2ui-a2a-agui-envelope-request connection envelope)))

(defun a2ui-a2a-send-envelope (connection envelope)
  "Send an A2UI ENVELOPE, such as a user action, to CONNECTION."
  (let ((file (make-temp-file "a2ui_a2a" nil ".json"))
        ;; A prompt in a non-ASCII language is normal; without an
        ;; explicit coding the write asks Emacs to choose one and signals
        ;; in batch, so such a prompt never reached the server.
        (coding-system-for-write 'utf-8-unix))
    (with-temp-file file
      (let* ((agui (eq (a2ui-a2a-protocol connection) 'agui))
             (request (if agui
                          (progn
                            (a2ui--agui-finish-turn connection)
                            (a2ui-a2a-agui-request-for connection envelope))
                        (if (or (a2ui--jhas envelope "callAgentFunction")
                                (a2ui--jhas envelope "rendererFunctionResponse"))
                            (a2ui-a2a-response-request connection envelope)
                          (a2ui-a2a-envelope-request connection envelope))))
             (body (a2ui-json-serialize request)))
        (when agui
          (a2ui--agui-open-turn connection request))
        (insert body)
        (a2ui--log-frame connection 'sent body)))
    (setf (a2ui--connection-sse connection) (a2ui--make-sse))
    ;; R45: a new turn starts with a clean deduplication table, as
    ;; `a2ui-a2a-send-text' does.  Duplicate envelopes are a within-turn
    ;; artifact of A2A results; carrying the table across turns drops a
    ;; repeated `deleteSurface' while still applying the changed
    ;; `createSurface', which then reports INTEGRITY_ERROR and loses the
    ;; update - measured on the second action turn of the demo lifecycle.
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection)
                     :seen (make-hash-table :test #'equal)))
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection) :text-shown nil))
    (setf (a2ui--connection-options connection)
          (plist-put (a2ui--connection-options connection) :text-buffer nil))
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

(defun a2ui-a2a-connect (url &optional version name protocol)
  "Connect to the server at URL and return the connection.
VERSION forces a protocol version; otherwise the agent card is
negotiated.  NAME names the buffer.  PROTOCOL is `a2a' (the default,
JSON-RPC over HTTP/SSE) or `agui' (an agent run whose CUSTOM events
carry the A2UI envelopes), which is what an endpoint without an agent
card speaks."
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
                      :options (list :seen (make-hash-table :test #'equal)
                                     :protocol (or protocol 'a2a)))))
    (setf (a2ui--connection-send connection)
          (lambda (envelope &optional _meta)
            (a2ui-a2a-send-envelope connection envelope)))
    (setf (a2ui--connection-call-sender connection)
          (lambda (envelope)
            (a2ui-a2a-send-envelope connection envelope)))
    (setf (a2ui--connection-response-sender connection)
          (lambda (envelope)
            (a2ui-a2a-send-renderer-response connection envelope)))
    (a2ui--buffer-create connection)
    connection))

(provide 'a2ui-transport-a2a)
;;; a2ui-transport-a2a.el ends here
