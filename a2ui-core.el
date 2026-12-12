;;; a2ui-core.el --- A2UI protocol core  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; Protocol core for a native A2UI client: JSON helpers, RFC 6901 JSON
;; Pointers, the data model, version detection, IR normalization, the
;; component registry, the surface state machine and action envelopes.
;; No dependency on rendering or transports.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)

(defgroup a2ui nil
  "Native A2UI client for Emacs."
  :group 'tools
  :prefix "a2ui-")

;;; JSON representation
;;
;; Objects are alists with **string** keys, arrays are vectors, null
;; is `:null' and false is `:false', so JSON values survive a
;; parse/serialize round trip and stay distinguishable from nil.
;;
;; The primitives disagree with that convention: `json-parse-string'
;; interns keys as symbols, and `json-serialize' signals an error on a
;; string-keyed alist.  The two converters below bridge the gap, so
;; every other function in this package sees string keys only.

(defconst a2ui--null :null
  "Lisp sentinel for JSON null.")

(defconst a2ui--false :false
  "Lisp sentinel for JSON false.")

(defun a2ui--keys->strings (value)
  "Return VALUE with JSON object keys turned into strings."
  (cond
   ((vectorp value)
    (vconcat (mapcar #'a2ui--keys->strings (append value nil))))
   ((and (listp value) (consp (car-safe value)))
    (mapcar (lambda (cell)
              (cons (if (symbolp (car cell)) (symbol-name (car cell)) (car cell))
                    (a2ui--keys->strings (cdr cell))))
            value))
   (t value)))

(defun a2ui--strings->symbols (value)
  "Return VALUE with string JSON object keys turned into symbols.
`json-serialize' only accepts symbol keys in an alist."
  (cond
   ((vectorp value)
    (vconcat (mapcar #'a2ui--strings->symbols (append value nil))))
   ((and (listp value) (consp (car-safe value)))
    (mapcar (lambda (cell)
              (cons (if (stringp (car cell)) (intern (car cell)) (car cell))
                    (a2ui--strings->symbols (cdr cell))))
            value))
   (t value)))

(defun a2ui-json-parse (string)
  "Parse STRING as JSON.
Return objects as string-keyed alists, arrays as vectors, null as
`:null' and false as `:false'."
  (a2ui--keys->strings
   (json-parse-string string
                      :object-type 'alist
                      :array-type 'array
                      :null-object a2ui--null
                      :false-object a2ui--false)))

(defun a2ui-json-serialize (object)
  "Serialize OBJECT to a compact JSON string."
  (json-serialize (a2ui--strings->symbols object)
                  :null-object a2ui--null
                  :false-object a2ui--false))

(defun a2ui--jget (object key &optional default)
  "Return the value of KEY in OBJECT, an alist, or DEFAULT."
  (let ((cell (and (listp object) (assoc key object))))
    (if cell (cdr cell) default)))

(defun a2ui--jhas (object key)
  "Return non-nil when OBJECT, an alist, carries KEY."
  (and (listp object) (assoc key object) t))

(defun a2ui--jobject-p (value)
  "Return non-nil when VALUE represents a JSON object."
  (and (listp value)
       (cl-every (lambda (cell) (and (consp cell) (stringp (car cell))))
                 value)))

(defun a2ui--jarray-p (value)
  "Return non-nil when VALUE represents a JSON array."
  (vectorp value))

(defun a2ui--alist-remove (keys alist)
  "Return ALIST without the entries whose key is in KEYS."
  (seq-remove (lambda (cell) (member (car cell) keys)) alist))

;;; JSON Pointer (RFC 6901)

(defun a2ui--ptr-escape (token)
  "Escape TOKEN for use as a JSON Pointer reference token."
  (replace-regexp-in-string
   "/" "~1" (replace-regexp-in-string "~" "~0" token t t) t t))

(defun a2ui--ptr-unescape (token)
  "Unescape TOKEN from a JSON Pointer reference token."
  (replace-regexp-in-string
   "~0" "~" (replace-regexp-in-string "~1" "/" token t t) t t))

(defun a2ui--ptr-parse (pointer)
  "Split POINTER into unescaped tokens.
Return nil for the root pointers \"\", \"/\" and nil.  Signal an
error when POINTER does not begin with a slash."
  (cond
   ((null pointer) nil)
   ((equal pointer "") nil)
   ((equal pointer "/") nil)
   ((not (string-prefix-p "/" pointer))
    (error "Invalid JSON Pointer: %s" pointer))
   (t (mapcar #'a2ui--ptr-unescape (cdr (split-string pointer "/"))))))

(defun a2ui--ptr-tokens (pointer)
  "Return POINTER as a token list, accepting a token list unchanged."
  (if (stringp pointer) (a2ui--ptr-parse pointer) pointer))

(defun a2ui--ptr-index (token)
  "Return TOKEN as a canonical non-negative array index, or nil."
  (and (stringp token)
       (string-match-p "\\`\\(?:0\\|[1-9][0-9]*\\)\\'" token)
       (string-to-number token)))

(defun a2ui--ptr-get (data pointer &optional default)
  "Return the value at POINTER inside DATA, or DEFAULT."
  (let ((tokens (a2ui--ptr-tokens pointer))
        (node data)
        (found t))
    (while (and found tokens)
      (let ((token (car tokens)))
        (setq tokens (cdr tokens))
        (cond
         ((vectorp node)
          (let ((index (a2ui--ptr-index token)))
            (if (and index (< index (length node)))
                (setq node (aref node index))
              (setq found nil))))
         ((a2ui--jobject-p node)
          (let ((cell (assoc token node)))
            (if cell (setq node (cdr cell)) (setq found nil))))
         (t (setq found nil)))))
    (if found node default)))

(defun a2ui--ptr-set (data pointer value)
  "Return DATA with VALUE stored at POINTER, creating nodes as needed."
  (a2ui--ptr-set-tokens data (a2ui--ptr-tokens pointer) value))

(defun a2ui--ptr-set-tokens (node tokens value)
  "Return NODE with VALUE stored at TOKENS.
NODE is never mutated: a shallow `copy-sequence' would share the
entry cells with the caller, so new conses are built instead."
  (if (null tokens)
      value
    (let ((token (car tokens))
          (rest (cdr tokens)))
      (cond
       ((vectorp node)
        (let* ((length (length node))
               (index (if (equal token "-")
                          length
                        (or (a2ui--ptr-index token)
                            (error "Invalid array index: %s" token)))))
          (cond
           ((< index length)
            (let ((copy (copy-sequence node)))
              (aset copy index (a2ui--ptr-set-tokens (aref node index) rest value))
              copy))
           ((= index length)
            (vconcat node (vector (a2ui--ptr-set-tokens nil rest value))))
           (t
            (let ((grown (vconcat node (make-vector (- index length) a2ui--null))))
              (aset grown index (a2ui--ptr-set-tokens nil rest value))
              grown)))))
       ((null node)
        (list (cons token (a2ui--ptr-set-tokens nil rest value))))
       ((a2ui--jobject-p node)
        (let ((cell (assoc token node)))
          (if cell
              (mapcar (lambda (each)
                        (if (eq each cell)
                            (cons (car each)
                                  (a2ui--ptr-set-tokens (cdr each) rest value))
                          each))
                      node)
            (append node
                    (list (cons token (a2ui--ptr-set-tokens nil rest value)))))))
       (t
        (list (cons token (a2ui--ptr-set-tokens nil rest value))))))))

(defun a2ui--ptr-delete (data pointer)
  "Return DATA without the value at POINTER.
Deleting the root yields `a2ui--null'."
  (a2ui--ptr-delete-tokens data (a2ui--ptr-tokens pointer)))

(defun a2ui--ptr-delete-tokens (node tokens)
  "Return NODE without TOKENS.  NODE is never mutated."
  (if (null tokens)
      a2ui--null
    (let ((token (car tokens))
          (rest (cdr tokens)))
      (cond
       ((vectorp node)
        (let ((index (a2ui--ptr-index token)))
          (cond
           ((or (null index) (>= index (length node))) node)
           ((null rest)
            (vconcat (cl-subseq node 0 index) (cl-subseq node (1+ index))))
           (t
            (let ((copy (copy-sequence node)))
              (aset copy index (a2ui--ptr-delete-tokens (aref node index) rest))
              copy)))))
       ((a2ui--jobject-p node)
        (if (null rest)
            (seq-remove (lambda (cell) (equal (car cell) token)) node)
          (let ((cell (assoc token node)))
            (if (null cell)
                node
              (mapcar (lambda (each)
                        (if (eq each cell)
                            (cons (car each)
                                  (a2ui--ptr-delete-tokens (cdr each) rest))
                          each))
                      node)))))
       (t node)))))

;;; Data model operations
;;
;; v0.8 sends `dataModelUpdate' with an adjacency list of typed values
;; and a possibly relative path; v0.9+ sends `updateDataModel' with a
;; path and a plain JSON value, removing the key when the value is
;; absent or null.  Both normalize into (set PTR VALUE) and
;; (delete PTR) operations, and applying the same operations twice
;; must leave the model unchanged.

(defun a2ui--normalize-path (path)
  "Return PATH as an absolute JSON Pointer, or \"\" for the root.
v0.8 servers send relative paths such as \"user\"."
  (cond
   ((null path) "")
   ((equal path "") "")
   ((equal path "/") "")
   ((string-prefix-p "/" path) path)
   (t (concat "/" path))))

(defun a2ui--v08-value (item)
  "Return the typed value carried by the v0.8 adjacency list ITEM."
  (cond
   ((a2ui--jhas item "valueString") (a2ui--jget item "valueString"))
   ((a2ui--jhas item "valueNumber") (a2ui--jget item "valueNumber"))
   ((a2ui--jhas item "valueBoolean") (a2ui--jget item "valueBoolean"))
   ((a2ui--jhas item "valueMap")
    (a2ui--v08-contents->object (a2ui--jget item "valueMap")))
   (t a2ui--null)))

(defun a2ui--v08-contents->object (contents)
  "Convert the v0.8 adjacency list CONTENTS into an alist.
CONTENTS is a JSON array, so a vector; a list is accepted too."
  (let ((items (cond ((vectorp contents) (append contents nil))
                     ((listp contents) contents)
                     (t nil)))
        (result nil))
    (dolist (item items (nreverse result))
      (let ((key (a2ui--jget item "key")))
        (when key
          (push (cons key (a2ui--v08-value item)) result))))))

(defun a2ui--data-ops (version payload)
  "Return the data model operations described by PAYLOAD of VERSION."
  (if (equal version "v0.8")
      (let ((prefix (a2ui--normalize-path (a2ui--jget payload "path")))
            (contents (a2ui--jget payload "contents")))
        (mapcar (lambda (cell)
                  (list 'set
                        (concat prefix "/" (a2ui--ptr-escape (car cell)))
                        (cdr cell)))
                (a2ui--v08-contents->object (if (vectorp contents) contents []))))
    (let ((path (a2ui--normalize-path (a2ui--jget payload "path"))))
      (if (and (a2ui--jhas payload "value")
               (not (eq (a2ui--jget payload "value") a2ui--null)))
          (list (list 'set path (a2ui--jget payload "value")))
        (list (list 'delete path))))))

(defun a2ui--apply-ops (data ops)
  "Return DATA with OPS applied."
  (dolist (op ops data)
    (pcase (car op)
      ('set (setq data (a2ui--ptr-set data (nth 1 op) (nth 2 op))))
      ('delete (setq data (a2ui--ptr-delete data (nth 1 op))))
      (_ (error "Unknown data operation: %S" op)))))

;;; Protocol versions

(defconst a2ui-extension-uri-prefix "https://a2ui.org/a2a-extension/a2ui/"
  "Prefix of versioned A2UI A2A extension URIs.
The version string follows the trailing slash, so the full URI is
this prefix concatenated with \"v0.9\" and the like.")

(defconst a2ui-known-versions '("v0.8" "v0.9" "v0.9.1" "v1.0")
  "Protocol versions this client understands.")

(defconst a2ui-version-priority '("v1.0" "v0.9.1" "v0.9" "v0.8")
  "Preference order when a server advertises several versions.")

(defconst a2ui--v08-keys '("surfaceUpdate" "beginRendering" "dataModelUpdate")
  "Envelope keys that only exist in v0.8.")

(defconst a2ui--v09-keys '("createSurface" "updateComponents" "updateDataModel")
  "Envelope keys introduced in v0.9.")

(defconst a2ui--v10-keys '("callRendererFunction" "agentFunctionResponse")
  "Envelope keys introduced in v1.0.")

(defun a2ui-version-from-extension-uri (uri)
  "Return the protocol version encoded in extension URI, or nil."
  (when (and (stringp uri) (string-prefix-p a2ui-extension-uri-prefix uri))
    (a2ui-normalize-version
     (substring uri (length a2ui-extension-uri-prefix)))))

(defun a2ui-normalize-version (string)
  "Return STRING as a known version string, or nil."
  (when (stringp string)
    (let ((version (if (string-prefix-p "v" string) string (concat "v" string))))
      (and (member version a2ui-known-versions) version))))

(defun a2ui--has-at-key-p (value)
  "Return non-nil when VALUE contains an object key starting with @.
v1.0 reserves that namespace for system bindings and envelope keys."
  (cond
   ((vectorp value) (seq-some #'a2ui--has-at-key-p (append value nil)))
   ((a2ui--jobject-p value)
    (seq-some (lambda (cell)
                (or (string-prefix-p "@" (car cell))
                    (a2ui--has-at-key-p (cdr cell))))
              value))
   (t nil)))

(defun a2ui--v10-shape-p (message)
  "Return non-nil when MESSAGE uses v1.0 shapes.
The @ keys can sit deep inside a component, so the whole message is
scanned rather than only its top level."
  (or (seq-some (lambda (key) (a2ui--jhas message key)) a2ui--v10-keys)
      (a2ui--has-at-key-p message)))

(defun a2ui-detect-version (message &optional fallback)
  "Return the protocol version of MESSAGE, or FALLBACK.
The envelope `version' field wins, then the envelope shape."
  (let ((version (a2ui-normalize-version (a2ui--jget message "version")))
        (keys (and (listp message) (mapcar #'car message))))
    (or version
        (cond
         ((seq-some (lambda (key) (member key keys)) a2ui--v08-keys) "v0.8")
         ((a2ui--v10-shape-p message) "v1.0")
         ((seq-some (lambda (key) (member key keys)) a2ui--v09-keys)
          (or fallback "v0.9"))
         (t fallback)))))

;;; IR normalization
;;
;; A node is a plist (:id ID :type TYPE :props ALIST :raw ALIST).  A
;; property value is (:lit V), (:path PTR), (:call NAME ARGS) or
;; (:raw OBJ).  Component definitions from every dialect normalize to
;; this one shape.

(defun a2ui--normalize-value (version value)
  "Return VALUE normalized to an IR value form for VERSION."
  (ignore version)
  (cond
   ((a2ui--jobject-p value)
    (let ((path (or (a2ui--jget value "@path") (a2ui--jget value "path")))
          (call (or (a2ui--jget value "@call") (a2ui--jget value "call"))))
      (cond
       ((and (stringp path) (= 1 (length value))) (list :path path))
       ((stringp call) (list :call call (a2ui--jget value "args")))
       ((a2ui--jhas value "literalString")
        (list :lit (a2ui--jget value "literalString")))
       ((a2ui--jhas value "literalNumber")
        (list :lit (a2ui--jget value "literalNumber")))
       ((a2ui--jhas value "literalBoolean")
        (list :lit (a2ui--jget value "literalBoolean")))
       ((a2ui--jhas value "literalArray")
        (list :lit (a2ui--jget value "literalArray")))
       (t (list :raw value)))))
   ((vectorp value) (list :raw value))
   (t (list :lit value))))

(defun a2ui--normalize-props (version props)
  "Return PROPS with every value normalized for VERSION."
  (mapcar (lambda (cell)
            (cons (car cell) (a2ui--normalize-value version (cdr cell))))
          (if (a2ui--jobject-p props) props nil)))

(defun a2ui--normalize-component (version raw)
  "Return the IR node of RAW component definition written for VERSION."
  (let ((id (a2ui--jget raw "id"))
        (component (a2ui--jget raw "component"))
        (type nil)
        (props nil))
    (cond
     ((a2ui--jobject-p component)
      (setq type (car (car component)))
      (setq props (cdr (car component))))
     ((stringp component)
      (setq type component)
      (setq props (a2ui--alist-remove '("id" "component") raw)))
     (t
      (setq props raw)))
    (list :id id
          :type type
          :props (a2ui--normalize-props version props)
          :raw raw)))

(defun a2ui--node-id (node) (plist-get node :id))
(defun a2ui--node-type (node) (plist-get node :type))
(defun a2ui--node-props (node) (plist-get node :props))
(defun a2ui--node-raw (node) (plist-get node :raw))

(defun a2ui--node-prop (node key)
  "Return the normalized property KEY of NODE, or nil."
  (cdr (assoc key (a2ui--node-props node))))

(defun a2ui--unwrap-raw (value)
  "Return the payload of VALUE, unwrapping a raw form."
  (if (and (listp value) (eq (car value) :raw)) (cadr value) value))

(defun a2ui--child-ids (node prop)
  "Return static child ids of NODE stored under PROP.
Understands a bare array, {\"array\": [...]} and
{\"explicitList\": [...]}."
  (let* ((value (a2ui--unwrap-raw (a2ui--node-prop node prop)))
         (list (cond
                ((vectorp value) value)
                ((a2ui--jobject-p value)
                 (or (a2ui--jget value "array")
                     (a2ui--jget value "explicitList")))
                (t nil))))
    (and (vectorp list) (append list nil))))

(defun a2ui--child-template (node prop)
  "Return (COMPONENT-ID . PATH) when NODE uses a list template.
Understands v0.8 {\"template\": {...}} and v0.9+ {\"componentId\":
..., \"path\": ...}; returns nil for static children."
  (let ((value (a2ui--unwrap-raw (a2ui--node-prop node prop))))
    (when (a2ui--jobject-p value)
      (let ((template (a2ui--jget value "template")))
        (cond
         ;; A missing template reads as nil, which `a2ui--jobject-p'
         ;; also accepts (JSON {} parses to nil), so test it first.
         ((and template (a2ui--jobject-p template))
          (let ((id (a2ui--jget template "componentId"))
                (path (or (a2ui--jget template "dataBinding")
                          (a2ui--jget template "path"))))
            (and id (cons id path))))
         ((a2ui--jget value "componentId")
          (cons (a2ui--jget value "componentId") (a2ui--jget value "path"))))))))

(provide 'a2ui-core)
;;; a2ui-core.el ends here
