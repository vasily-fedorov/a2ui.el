;;; a2ui-transport-mcp.el --- MCP transport for a2ui.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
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
  "Return non-nil when VALUE looks like an A2UI envelope."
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

(provide 'a2ui-transport-mcp)
;;; a2ui-transport-mcp.el ends here
