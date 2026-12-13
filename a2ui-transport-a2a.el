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

(defun a2ui-a2a-request (connection text &optional method)
  "Return the JSON-RPC request for TEXT over CONNECTION.
METHOD defaults to message/stream."
  (let* ((version (a2ui--connection-version connection))
         (message (a2ui--with-task-fields
                   connection
                   (list (cons "role" "user")
                         (cons "messageId" (format-time-string "%s%N"))
                         (cons "parts"
                               (vector (list (cons "kind" "text")
                                             (cons "text" text)))))))
         ;; R26: v0.9 servers read `a2uiClientCapabilities', v1.0 servers
         ;; read `a2uiRendererCapabilities' (measured against the real
         ;; A2UI e2e agent: the legacy key alone yields plain text and no
         ;; surface).  Send both; the value is version-keyed either way.
         (capabilities (a2ui-get-client-capabilities version))
         (metadata (list (cons "a2uiClientCapabilities" capabilities)
                         (cons "a2uiRendererCapabilities" capabilities))))
    (list (cons "jsonrpc" "2.0")
          (cons "id" (number-to-string (random 1000000)))
          (cons "method" (or method "message/stream"))
          (cons "params" (list (cons "message" message)
                               (cons "metadata" metadata))))))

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

(provide 'a2ui-transport-a2a)
;;; a2ui-transport-a2a.el ends here
