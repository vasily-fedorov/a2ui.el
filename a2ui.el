;;; a2ui.el --- Native A2UI client for Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1") (vui "1.4.0"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; Entry point for the native A2UI client: interactive commands and
;; the public facade over the protocol core, renderer, widget catalog
;; and transports.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'pp)
(require 'a2ui-core)
(require 'a2ui-render)
(require 'a2ui-widgets)
(require 'a2ui-transport-a2a)
(require 'a2ui-transport-mcp)

(defconst a2ui-version "0.1.0"
  "Version of the a2ui.el package.")

;;;; File transport

(defun a2ui--feed-envelopes (connection envelopes)
  "Apply ENVELOPES, in order, to CONNECTION as a replayed stream.
A replayed stream has no wire, so the envelopes themselves are the
protocol log this connection can show."
  (dolist (envelope envelopes)
    (push (list (float-time) 'received (a2ui-json-serialize envelope))
          (a2ui--connection-log connection))
    (a2ui-apply-result
     connection
     (a2ui-handle-message connection envelope
                          (a2ui--connection-version connection)))))

(defun a2ui--feed-file-content (connection content &optional simulate source)
  "Feed the A2UI stream CONTENT into CONNECTION.
CONTENT is a JSON array of envelopes, newline-delimited JSON, or the
official example wrapper - a JSON object whose `messages' array holds
the envelopes and whose `name' and `description' are metadata.
JSONL is always fed incrementally, one character at a time.  A JSON
array is parsed whole unless SIMULATE is non-nil, in which case each
element is serialized and fed character by character through the
JSONL parser, so the streaming path gets the same exercise it gets
for JSONL.  SOURCE names the input in the error message.
When the content yields no envelope at all, log a TRANSPORT_ERROR and
signal a `user-error': a broken file must not look like a stream that
carried no messages."
  (let ((trimmed (string-trim content))
        (envelopes nil)
        (source (or source "content")))
    (cond
     ((string-prefix-p "[" trimmed)
      ;; A malformed array yields no envelopes rather than a raw JSON
      ;; error, so every unusable input fails the same named way.
      (let ((parsed (condition-case nil
                        (append (a2ui-json-parse trimmed) nil)
                      (error nil))))
        (setq parsed (seq-filter #'a2ui--jobject-p parsed))
        (if simulate
            ;; Serialize each element rather than slicing the array
            ;; text: the JSONL parser needs whole lines, and an element
            ;; may itself span any number of source bytes.
            (let ((state (a2ui--make-jsonl))
                  (text (concat (mapconcat #'a2ui-json-serialize parsed "\n")
                                "\n")))
              (dotimes (index (length text))
                (setq envelopes
                      (append envelopes
                              (a2ui-jsonl-feed
                               state (substring text index (1+ index)))))))
          (setq envelopes parsed))))
     (simulate
      (let ((state (a2ui--make-jsonl)))
        (dotimes (index (length content))
          (setq envelopes
                (append envelopes
                        (a2ui-jsonl-feed
                         state (substring content index (1+ index))))))))
     (t
      (setq envelopes (a2ui-jsonl-feed (a2ui--make-jsonl) content))))
    ;; A wrapper file opens with one JSON object, so JSONL yields it as
    ;; a single entry.  Unwrap its `messages' array: 129 of the 131
    ;; official examples use this shape, and reading it as one envelope
    ;; rendered nothing.  A file without a trailing newline leaves the
    ;; object in the JSONL buffer, so fall back to parsing it whole.
    (when (and (null envelopes)
               (string-prefix-p "{" trimmed))
      (let ((object (condition-case nil
                        (a2ui-json-parse trimmed)
                      (error nil))))
        (when object (setq envelopes (list object)))))
    (when (and (= (length envelopes) 1)
               (a2ui--jobject-p (car envelopes))
               (vectorp (a2ui--jget (car envelopes) "messages")))
      (setq envelopes (append (a2ui--jget (car envelopes) "messages") nil)))
    (if (null envelopes)
        (let ((message (format "a2ui: no A2UI messages in %s" source)))
          (a2ui--report-error connection "TRANSPORT_ERROR" message source)
          (user-error "%s" message))
      (a2ui--feed-envelopes connection envelopes)
      (a2ui--flush connection))))

;;;###autoload
(defun a2ui-render-file (file &optional simulate)
  "Render the A2UI stream in FILE in a new buffer.
FILE may hold a JSON array of envelopes, newline-delimited JSON, or
the official example wrapper - a JSON object with `name',
`description' and a `messages' array of envelopes.  JSONL is always
fed incrementally, one character at a time; a JSON array is parsed
whole unless SIMULATE is non-nil, in which case its elements go
through the same character-by-character parser.  Content that yields
no envelope at all signals a `user-error' and logs a TRANSPORT_ERROR
instead of leaving an empty buffer."
  (interactive "fA2UI stream file: \nP")
  (let* ((name (file-name-base file))
         (connection (a2ui--make-connection
                      :name name :kind 'file :version "v1.0" :state 'ready
                      :options (list :seen (make-hash-table :test #'equal)))))
    (setf (a2ui--connection-send connection)
          (lambda (&rest _) (user-error "This surface is read-only")))
    (a2ui--buffer-create connection)
    ;; An unusable file must not leave the empty buffer behind for the
    ;; user to mistake for a stream that carried no messages.
    (condition-case err
        (with-temp-buffer
          (insert-file-contents file)
          (a2ui--feed-file-content connection (buffer-string) simulate file))
      (error
       (when (buffer-live-p (a2ui--connection-buffer connection))
         (kill-buffer (a2ui--connection-buffer connection)))
       (signal (car err) (cdr err))))
    (unless noninteractive
      (pop-to-buffer (a2ui--connection-buffer connection)))
    connection))

;;;; Connections

(defun a2ui--connection-required ()
  "Return the current connection or signal a user error."
  (or a2ui--current-connection
      (user-error "No A2UI connection in this buffer")))

;;;###autoload
(defun a2ui-connect-a2a (url &optional version name)
  "Connect to the A2A server at URL and display its surfaces.
VERSION forces a protocol version; NAME names the buffer."
  (interactive "sA2A endpoint URL: \nsProtocol version (empty for auto): \nsBuffer name: ")
  (let* ((version (and (stringp version) (not (string-empty-p version)) version))
         (name (and (stringp name) (not (string-empty-p name)) name))
         (connection (a2ui-a2a-connect url version name)))
    (unless noninteractive
      (pop-to-buffer (a2ui--connection-buffer connection))
      (message "Connected to %s using %s" url
               (a2ui--connection-version connection)))
    connection))

;;;###autoload
(defun a2ui-connect-agui (url &optional version name)
  "Connect to the AG-UI endpoint at URL and display its surfaces.
AG-UI streams agent events; the A2UI surface arrives as an
`ACTIVITY_SNAPSHOT' activity of type `a2ui-surface' whose
`content.a2ui_operations' holds the envelopes.  CUSTOM events named
\"a2ui\" are accepted only as the legacy form.  It has no agent card,
so VERSION defaults to `a2ui-default-version'.  Use this for an
endpoint whose `/.well-known/agent-card.json' returns 404.  NAME names
the buffer."
  (interactive "sAG-UI endpoint URL: \nsProtocol version (empty for default): ")
  (let* ((version (and (stringp version) (not (string-empty-p version)) version))
         (connection (a2ui-a2a-connect url version name 'agui)))
    (unless noninteractive
      (pop-to-buffer (a2ui--connection-buffer connection))
      (message "Connected to %s over AG-UI" url))
    connection))

;;;###autoload
(defun a2ui-connect-mcp (target &optional name)
  "Connect to an MCP server.
TARGET is a URL or a shell-like command line for a stdio server.
NAME names the buffer."
  (interactive "sMCP URL or command: \nsBuffer name: ")
  (let* ((target (string-trim target))
         (connection (a2ui-mcp-connect
                      (if (string-match-p "\\`https?://" target)
                          target
                        (split-string-and-unquote target))
                      name)))
    (unless noninteractive
      (pop-to-buffer (a2ui--connection-buffer connection)))
    connection))

(defun a2ui--connection-by-buffer (buffer)
  "Return the connection rendered in BUFFER, or nil."
  (and (buffer-live-p buffer)
       (buffer-local-value 'a2ui--current-connection buffer)))

;;;###autoload
(defun a2ui-disconnect ()
  "Close the A2UI connection of the current buffer.
The transport process is stored in `:process' by both transports, so
an A2A stream is stopped here too, not only an MCP server."
  (interactive)
  (let* ((connection (a2ui--connection-required))
         (process (plist-get (a2ui--connection-options connection) :process)))
    ;; Mark the connection closed first: the sentinel runs on the state
    ;; change and must not report a deliberate disconnect as a failure.
    (setf (a2ui--connection-state connection) 'closed)
    (when (process-live-p process)
      (delete-process process))
    (message "Disconnected %s" (a2ui--connection-name connection))))

;;;###autoload
(defun a2ui-send-message (text)
  "Send TEXT to the agent of the current connection."
  (interactive "sMessage: ")
  (let ((connection (a2ui--connection-required)))
    (unless (eq (a2ui--connection-kind connection) 'mcp)
      (a2ui-a2a-send-text connection text))
    (when (eq (a2ui--connection-kind connection) 'mcp)
      ;; R38: never invent a tool name.  A bound `:tool' gets the prompt
      ;; as its arguments; with no binding the message goes out as the
      ;; standard A2UI action notification, matching the action path.
      (let ((tool (a2ui--mcp-option connection :tool nil)))
        (if tool
            (a2ui-mcp-call connection "tools/call"
                           (list (cons "name" tool)
                                 (cons "arguments"
                                       (list (cons "prompt" text)))))
          (funcall (a2ui--mcp-option connection :send (lambda (_request) nil))
                   (list (cons "jsonrpc" "2.0")
                         (cons "method" "notifications/a2ui/action")
                         (cons "params"
                               (list (cons "action"
                                           (list (cons "name" "message")
                                                 (cons "context"
                                                       (list (cons "text" text)))))))))
        (a2ui--flush connection))))
    text))

(defun a2ui-show-log ()
  "Show the raw protocol log of the current connection."
  (interactive)
  (let* ((connection (a2ui--connection-required))
         (buffer (get-buffer-create
                  (format "*a2ui-log:%s*" (a2ui--connection-name connection)))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (entry (reverse (a2ui--connection-log connection)))
          (insert (format "%s %S %s\n" (nth 0 entry) (nth 1 entry)
                          (mapconcat #'identity (cddr entry) " "))))
        (special-mode)))
    (unless noninteractive (pop-to-buffer buffer))
    buffer))

(defun a2ui--surface-at-point ()
  "Return the surface rendered at point, or signal a user error.
Inspection commands run from the finished buffer, where
`a2ui--current-surface' is no longer bound, so the surface is found
through the instance recorded at point.  Text kept from an older
render may carry only the `a2ui-node' property, so a region whose
component id matches that is accepted as well."
  (let* ((connection (a2ui--connection-required))
         (key (get-text-property (point) 'a2ui-instance))
         (id (get-text-property (point) 'a2ui-node))
         (order (a2ui--connection-surface-order connection))
         (candidates (delq nil (mapcar (lambda (each)
                                         (a2ui--surface-get connection each))
                                       order)))
         (surface (or (and key
                           (seq-find (lambda (candidate)
                                       (gethash key
                                                (a2ui--surface-regions candidate)))
                                     candidates))
                      (and id
                           (seq-find
                            (lambda (candidate)
                              (let ((found nil))
                                (maphash (lambda (candidate-key _region)
                                           (when (equal (car candidate-key) id)
                                             (setq found t)))
                                         (a2ui--surface-regions candidate))
                                found))
                            candidates))
                      (a2ui--surface-get connection (car order)))))
    (or surface (user-error "No surface at point"))))

(defun a2ui-show-data-model ()
  "Show the data model of the surface at point."
  (interactive)
  (let* ((surface (a2ui--surface-at-point))
         (buffer (get-buffer-create
                  (format "*a2ui-data:%s*" (a2ui--surface-id surface)))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (pp-to-string (a2ui--surface-data surface)))
        (emacs-lisp-mode)))
    (unless noninteractive (pop-to-buffer buffer))
    buffer))

(defun a2ui-show-surface-json ()
  "Show the raw component definitions of the surface at point."
  (interactive)
  (let* ((surface (a2ui--surface-at-point))
         (buffer (get-buffer-create
                  (format "*a2ui-json:%s*" (a2ui--surface-id surface)))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (a2ui-json-serialize
                 (vconcat
                  (let (nodes)
                    (maphash (lambda (_id node) (push (a2ui--node-raw node) nodes))
                             (a2ui--surface-components surface))
                    (nreverse nodes)))))
        (js-mode)))
    (unless noninteractive (pop-to-buffer buffer))
    buffer))

;;;; Mode key bindings

(with-eval-after-load 'a2ui-render
  (define-key a2ui-mode-map (kbd "C-c C-c") #'a2ui-send-message)
  (define-key a2ui-mode-map (kbd "C-c C-l") #'a2ui-show-log)
  (define-key a2ui-mode-map (kbd "C-c C-d") #'a2ui-show-data-model)
  (define-key a2ui-mode-map (kbd "C-c C-v") #'a2ui-show-surface-json)
  (define-key a2ui-mode-map (kbd "C-c C-k") #'a2ui-disconnect))

(provide 'a2ui)
;;; a2ui.el ends here
