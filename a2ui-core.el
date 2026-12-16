;;; a2ui-core.el --- A2UI protocol core  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.4") (vui "1.4.0") (vui-modes "0.1.0"))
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

(defcustom a2ui-default-version "auto"
  "Protocol version to use when the server advertises none.
\"auto\" negotiates from the agent card; otherwise one of \"v0.8\",
\"v0.9\", \"v0.9.1\" or \"v1.0\"."
  :type '(choice (const "auto") string)
  :group 'a2ui)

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

(defun a2ui--native-json-p ()
  "Return non-nil when native JSON parser and serializer are available."
  (and (fboundp 'json-parse-string)
       (fboundp 'json-serialize)))

(defun a2ui-json-embed (object)
  "Return OBJECT as a multibyte JSON string, safe to embed in JSON.
`a2ui-json-serialize' returns a unibyte UTF-8 string on Emacs 30.1+
and a multibyte string on Emacs 29.x or the `json.el' fallback.
`json-serialize' refuses a unibyte non-ASCII string as a JSON value
(\"json-value-p\"), so decode the unibyte form first; the multibyte
form is already safe.  Either way the result is multibyte and safe
to embed."
  (let ((json (a2ui-json-serialize object)))
    (if (multibyte-string-p json)
        json
      (decode-coding-string json 'utf-8))))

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
  (if (a2ui--native-json-p)
      (a2ui--keys->strings
       (json-parse-string string
                          :object-type 'alist
                          :array-type 'array
                          :null-object a2ui--null
                          :false-object a2ui--false))
    (let ((json-object-type 'alist)
          (json-array-type 'vector)
          (json-key-type 'string)
          (json-null a2ui--null)
          (json-false a2ui--false))
      (json-read-from-string string))))

(defun a2ui-json-serialize (object)
  "Serialize OBJECT to a compact JSON string."
  (if (a2ui--native-json-p)
      (json-serialize (a2ui--strings->symbols object)
                      :null-object a2ui--null
                      :false-object a2ui--false)
    (let ((json-null a2ui--null)
          (json-false a2ui--false)
          (json-encoding-pretty-print nil)
          (json-encoding-separator ","))
      (json-encode object))))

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

;;; JSON Patch (RFC 6902)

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
      (let ((from (a2ui--ptr-parse (a2ui--jget operation "from"))))
        (cond
         ((equal from path) document)
         ((and (< (length from) (length path))
               (equal from (cl-subseq path 0 (length from))))
          (error "JSON Patch: cannot move a value into its own child"))
         (t
          (let* ((moved (a2ui--json-patch-value document from))
                 (without (a2ui--json-patch-remove document from)))
            (a2ui--json-patch-add without path moved))))))
     ((equal op "copy")
      (let* ((from (a2ui--ptr-parse (a2ui--jget operation "from")))
             (copied (a2ui--json-patch-value document from)))
        (a2ui--json-patch-add document path copied)))
     ((equal op "test")
      (unless (a2ui--json-equal (a2ui--json-patch-value document path) value)
        (error "JSON Patch: test failed at %S" path))
      document)
     (t (error "JSON Patch: unknown op %S" op)))))

(defun a2ui--json-equal (left right)
  "Return non-nil when JSON values LEFT and RIGHT are semantically equal.
Objects compare by key set and values regardless of member order, and
numbers compare numerically, as RFC 6902 requires for \"test\"."
  (cond
   ((and (numberp left) (numberp right))
    (= left right))
   ((and (vectorp left) (vectorp right))
    (and (= (length left) (length right))
         (let ((index 0)
               (same t))
           (while (and same (< index (length left)))
             (unless (a2ui--json-equal (aref left index) (aref right index))
               (setq same nil))
             (setq index (1+ index)))
           same)))
   ((and (a2ui--jobject-p left) (a2ui--jobject-p right))
    (and (= (length left) (length right))
         (cl-every (lambda (cell)
                     (let ((other (assoc (car cell) right)))
                       (and other
                            (a2ui--json-equal (cdr cell) (cdr other)))))
                   left)))
   (t (equal left right))))

(defun a2ui--json-patch-apply (document patch)
  "Apply RFC 6902 JSON PATCH array to DOCUMENT and return the result."
  (let ((doc document))
    (dolist (operation (append patch nil) doc)
      (setq doc (a2ui--json-patch-one doc operation)))))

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

(defconst a2ui--v10-keys '("callRendererFunction" "agentFunctionResponse"
                           "callAgentFunction" "rendererFunctionResponse")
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
  "Return non-nil when VALUE can hold an @ key somewhere inside.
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
  "Return non-nil when MESSAGE has v1.0 shapes.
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
       ((stringp call)
        (let ((catalog (a2ui--jget value "catalogId")))
          (append (list :call call (a2ui--jget value "args"))
                  (when (stringp catalog) (list catalog)))))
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

(defun a2ui--node-id (node)
  "Return the id of NODE."
  (plist-get node :id))
(defun a2ui--node-type (node)
  "Return the component type of NODE."
  (plist-get node :type))
(defun a2ui--node-props (node)
  "Return the property alist of NODE."
  (plist-get node :props))
(defun a2ui--node-raw (node)
  "Return the raw JSON value of NODE."
  (plist-get node :raw))

(defun a2ui--node-prop (node key)
  "Return the normalized property KEY of NODE, or nil."
  (cdr (assoc key (a2ui--node-props node))))

(defun a2ui--unwrap-raw (value)
  "Return the payload of VALUE, unwrapping a raw form."
  (if (and (listp value) (eq (car value) :raw)) (cadr value) value))

(defun a2ui--child-ids (node prop)
  "Return static child ids of NODE stored under PROP.
PROP names the property that holds the children.  Understands a
bare array, {\"array\": [...]} and {\"explicitList\": [...]}."
  (let* ((value (a2ui--unwrap-raw (a2ui--node-prop node prop)))
         (list (cond
                ((vectorp value) value)
                ((a2ui--jobject-p value)
                 (or (a2ui--jget value "array")
                     (a2ui--jget value "explicitList")))
                (t nil))))
    (and (vectorp list) (append list nil))))

(defun a2ui--child-template (node prop)
  "Return (COMPONENT-ID . PATH) when NODE has a list template.
PROP names the property that holds the children.  Understands v0.8
{\"template\": {...}} and v0.9+ {\"componentId\": ..., \"path\": ...};
returns nil for static children."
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

;;; Session state

(cl-defstruct (a2ui--surface (:constructor a2ui--make-surface))
  "One A2UI surface."
  (id nil)
  (version "v1.0")
  (catalog-id nil)
  (send-data-model nil)
  (components (make-hash-table :test #'equal))
  (root nil)
  (data nil)
  (templates (make-hash-table :test #'equal))
  (rendered (make-hash-table :test #'equal))
  (render-errors (make-hash-table :test #'equal))
  (validation-errors (make-hash-table :test #'equal))
  (agent-calls (make-hash-table :test #'equal))
  (pending nil)
  (generation 0)
  (revision 0))

(cl-defstruct (a2ui--connection (:constructor a2ui--make-connection))
  "One client connection and everything rendered from it."
  (name "a2ui")
  (kind 'a2a)
  (version "v1.0")
  (url nil)
  (buffer nil)
  (surfaces (make-hash-table :test #'equal))
  (surface-order nil)
  (send nil)
  (response-sender nil)
  (call-sender nil)
  (state 'connecting)
  (task-id nil)
  (context-id nil)
  (status nil)
  (mcp nil)
  (log nil)
  (options nil)
  (last-error nil)
  (sse nil)
  (pending nil)
  (timer nil))

(defvar a2ui-on-error-functions nil
  "Functions called as (CONNECTION PLIST) on protocol or transport errors.
PLIST holds :code, :message and :source.")

(defvar a2ui--current-connection nil
  "Connection whose buffer is current; buffer-local in the UI.")

(defvar a2ui--current-surface nil
  "Surface being rendered; buffer-local in the UI.")

(defun a2ui--surface-next-generation (connection id)
  "Return the next generation integer for surface ID on CONNECTION.
The counter lives in the connection options, so every surface created
for an id gets its own generation and a recreated surface never
shares the previous one."
  (let* ((options (a2ui--connection-options connection))
         (generations (plist-get options :generations)))
    (unless (hash-table-p generations)
      (setq generations (make-hash-table :test #'equal))
      (setf (a2ui--connection-options connection)
            (plist-put options :generations generations)))
    (let ((next (1+ (or (gethash id generations) 0))))
      (puthash id next generations)
      next)))

(defun a2ui--report-error (connection code message &optional source)
  "Report CODE and MESSAGE for CONNECTION originating at SOURCE.
Always calls `a2ui-on-error-functions' and, when CONNECTION is a
real connection, records the error in its log."
  (let ((plist (list :code code :message message :source source)))
    (when (a2ui--connection-p connection)
      (setf (a2ui--connection-last-error connection) plist)
      (push (list (float-time) 'error code message)
            (a2ui--connection-log connection)))
    (run-hook-with-args 'a2ui-on-error-functions connection plist)
    plist))

(defun a2ui--report-warning (connection code message)
  "Record a warning for CONNECTION in its log.
Unlike `a2ui--report-error' a warning never sets `last-error' and
never runs `a2ui-on-error-functions'."
  (when (a2ui--connection-p connection)
    (push (list (float-time) 'warning code message)
          (a2ui--connection-log connection)))
  nil)

(defun a2ui--log-frame (connection kind text)
  "Record a wire frame of KIND on CONNECTION.
KIND is `received' or `sent' and TEXT is the serialized frame."
  (when (and (a2ui--connection-p connection) (stringp text))
    (push (list (float-time) kind text)
          (a2ui--connection-log connection)))
  nil)

(defconst a2ui--service-event-names '("tool_progress" "status" "retry")
  "AG-UI CUSTOM events that carry progress text, not a surface.")

(defun a2ui--status-text (value)
  "Return the human-readable text of a service event VALUE.
Servers differ: some send a bare string, some a `text' field, some
only the tool name.  Return nil when there is nothing to show."
  (cond
   ((stringp value) value)
   ((a2ui--jobject-p value)
    (let ((text (or (a2ui--jget value "text")
                    (a2ui--jget value "message"))))
      (or (and (stringp text) text)
          (let ((tool (a2ui--jget value "tool")))
            (and (stringp tool) tool)))))
   (t nil)))

(defun a2ui-handle-service-event (connection name value)
  "Handle a non-envelope CUSTOM event NAME with VALUE on CONNECTION.
Return a result for `a2ui-apply-result', or nil when NAME is not a
service event.  `a2ui_reset' drops every surface so a screen restored
from a checkpoint cannot leave stale components behind; `a2ui_error'
reports a block the server refused to validate; the rest is progress
text that belongs in the mode line, not in the buffer."
  (cond
   ((equal name "a2ui_reset")
    (clrhash (a2ui--connection-surfaces connection))
    (setf (a2ui--connection-surface-order connection) nil)
    (setf (a2ui--connection-status connection) nil)
    (list :reset t))
   ((equal name "a2ui_error")
    (a2ui--report-error connection
                        (or (let ((code (a2ui--jget value "code")))
                              (and (stringp code) code))
                            "A2UI_ERROR")
                        (or (let ((text (a2ui--status-text value)))
                              (and text (format "%s" text)))
                            "block rejected by the server")
                        'a2ui)
    (list :errors t))
   ((member name a2ui--service-event-names)
    (let ((text (a2ui--status-text value)))
      (setf (a2ui--connection-status connection) text)
      (list :status text)))
   (t nil)))


(defun a2ui--connection-live-p (connection)
  "Return non-nil when CONNECTION can still receive messages."
  (and connection
       (not (eq (a2ui--connection-state connection) 'closed))))

(defconst a2ui--root-id "root"
  "Id of the component that mounts as the surface root.
v0.8 names it in `beginRendering'; v0.9+ only requires a component
with this id, so the renderer falls back to it.")

(defun a2ui--surface-effective-root (surface)
  "Return the id of the root component of SURFACE, or nil."
  (or (a2ui--surface-root surface)
      (and (gethash a2ui--root-id (a2ui--surface-components surface))
           a2ui--root-id)))

(defun a2ui--surface-get (connection id)
  "Return the surface ID of CONNECTION, or nil."
  (gethash id (a2ui--connection-surfaces connection)))

(defun a2ui--surface-ensure (connection id &optional version)
  "Return the surface ID of CONNECTION, creating it when missing.
A surface created this way is marked pending, because a later
createSurface may still arrive."
  (or (a2ui--surface-get connection id)
      (let ((surface (a2ui--make-surface
                      :id id
                      :pending t
                      :generation (a2ui--surface-next-generation connection id)
                      :version (or version
                                   (a2ui--connection-version connection)))))
        (puthash id surface (a2ui--connection-surfaces connection))
        (setf (a2ui--connection-surface-order connection)
              (append (a2ui--connection-surface-order connection) (list id)))
        surface)))

(defun a2ui--surface-touch (surface)
  "Bump SURFACE revision so its VUI subtree renders again.
Return the new revision."
  (setf (a2ui--surface-revision surface)
        (1+ (or (a2ui--surface-revision surface) 0)))
  (a2ui--surface-revision surface))

(defun a2ui--surface-sample (surface)
  "Return a hash of component id to (TYPE . PROPS) for SURFACE."
  (let ((sample (make-hash-table :test #'equal)))
    (maphash (lambda (id node)
               (puthash id (cons (a2ui--node-type node)
                                 (a2ui--node-props node))
                        sample))
             (a2ui--surface-components surface))
    sample))

(defun a2ui--forget-render-errors (surface ids)
  "Forget render errors of SURFACE for changed component IDS."
  (let ((table (a2ui--surface-render-errors surface))
        (keys nil))
    (when (hash-table-p table)
      (maphash (lambda (key _value)
                 (when (or (member key ids)
                           (and (consp key) (member (car key) ids)))
                   (push key keys)))
               table)
      (dolist (key keys)
        (remhash key table)))))

(defun a2ui--surface-set-components (surface components version)
  "Merge COMPONENTS of VERSION into SURFACE.
Return the ids whose type or properties changed."
  (let ((before (a2ui--surface-sample surface))
        (changed nil))
    (dolist (raw (append components nil))
      (let* ((node (a2ui--normalize-component version raw))
             (id (a2ui--node-id node)))
        (when id
          (puthash id node (a2ui--surface-components surface))
          (let ((errors (a2ui--node-validation-errors surface node)))
            (if errors
                (puthash id errors (a2ui--surface-validation-errors surface))
              (remhash id (a2ui--surface-validation-errors surface))))
          (unless (equal (gethash id before)
                         (cons (a2ui--node-type node) (a2ui--node-props node)))
            (push id changed)))))
    (let ((result (nreverse changed)))
      (when result
        (a2ui--forget-render-errors surface result)
        (a2ui--surface-touch surface))
      result)))

(defun a2ui--surface-apply-ops (surface ops)
  "Apply data OPS to SURFACE; return non-nil when the data changed."
  (let ((old (a2ui--surface-data surface))
        (new (a2ui--apply-ops (a2ui--surface-data surface) ops)))
    (if (equal old new)
        nil
      (setf (a2ui--surface-data surface) new)
      (a2ui--surface-touch surface)
      t)))

(defun a2ui--handle-create-surface (connection payload version)
  "Handle createSurface (v0.9+) or beginRendering (v0.8) PAYLOAD.
CONNECTION is the connection the PAYLOAD arrived on."
  (let* ((id (a2ui--jget payload "surfaceId"))
         (existing (a2ui--surface-get connection id)))
    (cond
     ((and existing (not (a2ui--surface-pending existing)))
      (a2ui--report-error connection "INTEGRITY_ERROR"
                          (format "Surface %s already exists" id)
                          'create-surface)
      nil)
     (t
      (let ((surface (a2ui--surface-ensure connection id version)))
        (setf (a2ui--surface-pending surface) nil)
        (setf (a2ui--surface-version surface) version)
        (when (a2ui--jhas payload "catalogId")
          (setf (a2ui--surface-catalog-id surface)
                (a2ui--jget payload "catalogId")))
        (when (a2ui--jhas payload "sendDataModel")
          (setf (a2ui--surface-send-data-model surface)
                (a2ui--jget payload "sendDataModel")))
        (when (a2ui--jhas payload "root")
          (setf (a2ui--surface-root surface) (a2ui--jget payload "root")))
        ;; v1.0 may carry the whole surface in one message; data first.
        (when (a2ui--jhas payload "dataModel")
          (a2ui--surface-apply-ops
           surface (list (list 'set "" (a2ui--jget payload "dataModel")))))
        (when (a2ui--jhas payload "components")
          (let ((changed (a2ui--surface-set-components
                          surface (a2ui--jget payload "components") version)))
            (a2ui--report-validation-errors connection surface changed)))
        (a2ui--surface-touch surface)
        (list :surface surface :redraw id))))))

(defun a2ui--handle-update-components (connection payload version)
  "Handle updateComponents (v0.9+) or surfaceUpdate (v0.8) PAYLOAD.
CONNECTION is the connection the PAYLOAD arrived on."
  (let* ((id (a2ui--jget payload "surfaceId"))
         (surface (a2ui--surface-ensure connection id version))
         (changed (a2ui--surface-set-components
                   surface (a2ui--jget payload "components") version)))
    (a2ui--report-validation-errors connection surface changed)
    (list :surface surface :dirty changed)))

(defun a2ui--handle-update-data (connection payload version)
  "Handle dataModelUpdate (v0.8) or updateDataModel (v0.9+) PAYLOAD.
CONNECTION is the connection the PAYLOAD arrived on."
  (let* ((id (a2ui--jget payload "surfaceId"))
         (surface (a2ui--surface-ensure connection id version))
         (ops (a2ui--data-ops version payload))
         (changed (a2ui--surface-apply-ops surface ops)))
    (list :surface surface
          :data-changed changed
          :paths (mapcar #'cadr ops))))

(defun a2ui--handle-delete-surface (connection payload)
  "Handle deleteSurface PAYLOAD on CONNECTION.
Recreating a surface with the same id gets a new generation, so old
component state is not reused."
  (let ((id (a2ui--jget payload "surfaceId")))
    (remhash id (a2ui--connection-surfaces connection))
    (setf (a2ui--connection-surface-order connection)
          (seq-remove (lambda (each) (equal each id))
                      (a2ui--connection-surface-order connection)))
    (list :removed id :redraw id)))

(defun a2ui-handle-message (connection message &optional transport-version)
  "Apply MESSAGE received by CONNECTION.
TRANSPORT-VERSION is the version negotiated with the server.  Return
a plist with :surface, :dirty the changed component ids (they are not
patched directly), :redraw the surface id to redraw, :data-changed
and :removed."
  (let ((version (or (a2ui-detect-version message transport-version)
                     (a2ui--connection-version connection)))
        (envelope nil))
    (cond
     ((a2ui--jhas message "createSurface")
      (setq envelope (cons 'create-surface (a2ui--jget message "createSurface"))))
     ((a2ui--jhas message "beginRendering")
      (setq envelope (cons 'create-surface (a2ui--jget message "beginRendering"))))
     ((a2ui--jhas message "updateComponents")
      (setq envelope (cons 'update-components
                           (a2ui--jget message "updateComponents"))))
     ((a2ui--jhas message "surfaceUpdate")
      (setq envelope (cons 'update-components (a2ui--jget message "surfaceUpdate"))))
     ((a2ui--jhas message "updateDataModel")
      (setq envelope (cons 'update-data (a2ui--jget message "updateDataModel"))))
     ((a2ui--jhas message "dataModelUpdate")
      (setq envelope (cons 'update-data (a2ui--jget message "dataModelUpdate"))))
     ((a2ui--jhas message "deleteSurface")
      (setq envelope (cons 'delete-surface (a2ui--jget message "deleteSurface"))))
     ((a2ui--jhas message "callRendererFunction")
      (setq envelope (cons 'call-renderer-function
                           (a2ui--jget message "callRendererFunction"))))
     ((a2ui--jhas message "agentFunctionResponse")
      (setq envelope (cons 'agent-function-response
                           (a2ui--jget message "agentFunctionResponse")))))
    (pcase (car envelope)
      ('create-surface
       (a2ui--handle-create-surface connection (cdr envelope) version))
      ('update-components
       (a2ui--handle-update-components connection (cdr envelope) version))
      ('update-data
       (a2ui--handle-update-data connection (cdr envelope) version))
      ('delete-surface
       (a2ui--handle-delete-surface connection (cdr envelope)))
      ('call-renderer-function
       (a2ui--handle-call-renderer-function connection (cdr envelope) version))
      ('agent-function-response
       (a2ui--handle-agent-function-response connection (cdr envelope)))
      (_
       (a2ui--report-warning connection "UNKNOWN_MESSAGE"
                             (format "Unknown A2UI envelope: %s"
                                     (string-join (mapcar #'car message) ", ")))
       nil))))

;;; Value resolution

(defun a2ui--surface-current ()
  "Return the surface being rendered, or signal an error."
  (or a2ui--current-surface
      (error "No A2UI surface is current")))

(defun a2ui--resolve-path (pointer context-path)
  "Resolve POINTER against CONTEXT-PATH.
Absolute pointers win; relative ones are appended to the context,
which is what list iterators rely on."
  (cond
   ((null pointer) nil)
   ((string-prefix-p "/" pointer) pointer)
   ((null context-path) (concat "/" pointer))
   (t (concat context-path "/" pointer))))

(defun a2ui--resolve-call (name args context-path surface &optional catalog)
  "Resolve the function call NAME with ARGS in CONTEXT-PATH and SURFACE.
CATALOG is the explicit catalogId of the call, or nil."
  (pcase name
    ((or "@index" "index")
     (let ((match (and (stringp context-path)
                       (string-match "/\\([0-9]+\\)\\'" context-path))))
       (and match (string-to-number (match-string 1 context-path)))))
    ("required"
     (let ((value (a2ui-resolve-value (a2ui--jget args "value")
                                      context-path surface)))
       (and (not (null value))
            (not (equal value ""))
            (not (eq value a2ui--null))
            t)))
    ("email"
     (let ((value (a2ui-resolve-value (a2ui--jget args "value")
                                      context-path surface)))
       (and (stringp value)
            (string-match-p "\\`[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+\\'"
                            value)
            t)))
    ((or "length" "@length")
     (let ((value (a2ui-resolve-value (a2ui--jget args "value")
                                      context-path surface)))
       (cond ((stringp value) (length value))
             ((vectorp value) (length value))
             ((listp value) (length value))
             (t 0))))
    ("regex"
     (let ((value (a2ui-resolve-value (a2ui--jget args "value")
                                      context-path surface))
           (pattern (a2ui-resolve-value (a2ui--jget args "pattern")
                                        context-path surface)))
       (and (stringp value) (stringp pattern)
            (string-match-p pattern value)
            t)))
    ("not"
     (not (a2ui-resolve-value (a2ui--jget args "value") context-path surface)))
    ("and"
     (cl-every (lambda (arg) (a2ui-resolve-value arg context-path surface))
               (append (a2ui--jget args "values") nil)))
    ("or"
     (cl-some (lambda (arg) (a2ui-resolve-value arg context-path surface))
              (append (a2ui--jget args "values") nil)))
    (_
     (a2ui--resolve-unknown-call name args context-path surface catalog))))

(defun a2ui--resolve-unknown-call (name args context-path surface catalog)
  "Resolve a function call not handled by the built-in functions.
NAME, ARGS, CONTEXT-PATH, SURFACE and CATALOG are the call parts.  A
local implementation runs immediately; otherwise a v1.0 agent function
is routed through `callAgentFunction` and its cached value is returned
once it settles."
  (let* ((connection a2ui--current-connection)
         (catalog (or catalog
                      (and surface (a2ui--surface-catalog-id surface))
                      (cdr (assoc "v1.0" a2ui-standard-catalog-ids))))
         (definition (and (stringp name)
                          (a2ui--function-definition name catalog))))
    (cond
     ((string-prefix-p "@" (or name ""))
      (a2ui--report-error connection "UNKNOWN_FUNCTION"
                          (format "Unknown A2UI function: %s" name)
                          'function)
      nil)
     ((and definition (plist-get definition :handler))
      (a2ui--invoke-function-definition
       connection name definition
       (a2ui--resolve-call-args args context-path surface)
       context-path surface nil))
     ((and connection (a2ui--can-route-agent-call-p connection surface))
      (a2ui--resolve-agent-call connection name args catalog
                                context-path surface))
     (t
      (a2ui--report-error connection "UNKNOWN_FUNCTION"
                          (format "Unknown A2UI function: %s" name)
                          'function)
      nil))))

(defun a2ui-resolve-value (value &optional context-path surface)
  "Resolve VALUE to a Lisp value.
VALUE may be an IR value form or a raw JSON value.  CONTEXT-PATH is
the enclosing iterator path and SURFACE the surface holding the
data model.  An object with a `valid' key resolves through that
flag, which is what DynamicBoolean coercion requires."
  (let* ((surface (or surface a2ui--current-surface))
         (form (if (and (consp value) (keywordp (car value))) value
                 (a2ui--normalize-value
                  (or (and surface (a2ui--surface-version surface)) "v1.0")
                  value)))
         (result
          (pcase (car form)
            (:lit (nth 1 form))
            (:path (and surface
                        (a2ui--ptr-get
                         (a2ui--surface-data surface)
                         (a2ui--resolve-path (nth 1 form) context-path))))
            (:call (a2ui--resolve-call (nth 1 form) (nth 2 form)
                                       context-path surface (nth 3 form)))
            (_ (nth 1 form)))))
    (if (and (a2ui--jobject-p result) (a2ui--jhas result "valid"))
        (a2ui--jget result "valid")
      result)))

(defun a2ui-node-prop (node prop)
  "Return the normalized property PROP of NODE, or nil."
  (a2ui--node-prop node prop))

(defun a2ui-node-value (node prop &optional context-path surface)
  "Resolve PROP of NODE against CONTEXT-PATH and SURFACE."
  (a2ui-resolve-value (a2ui-node-prop node prop) context-path
                      (or surface a2ui--current-surface)))

(defun a2ui-node-string (node prop &optional context-path surface)
  "Resolve PROP of NODE to a string, or nil when it is absent."
  (let ((value (a2ui-node-value node prop context-path surface)))
    (cond ((null value) nil)
          ((stringp value) value)
          ((eq value t) "true")
          ((eq value a2ui--false) "false")
          ((eq value a2ui--null) "")
          ((vectorp value)
           (mapconcat (lambda (each) (format "%s" each))
                      (append value nil) ", "))
          ((listp value) (a2ui-json-serialize value))
          (t (format "%s" value)))))

(defun a2ui--collect-bindings (value context-path into)
  "Return INTO extended with the path bindings of VALUE.
Each binding is a (PTR . CONTEXT-PATH) pair.  The accumulator is
returned rather than mutated through the parameter, because a
callee's parameter is a fresh binding and mutation would not reach
the caller."
  (cond
   ((and (consp value) (keywordp (car value)))
    (pcase (car value)
      (:path (cons (cons (a2ui--resolve-path (nth 1 value) context-path)
                         context-path)
                   into))
      (:call (a2ui--collect-bindings (nth 2 value) context-path into))
      (_ into)))
   ((a2ui--jobject-p value)
    (dolist (cell value into)
      (setq into (a2ui--collect-bindings (cdr cell) context-path into))))
   ((vectorp value)
    ;; A RESULT form in `dotimes' makes the byte compiler report the
    ;; loop variable as unused, so return through a `progn' instead.
    (dotimes (index (length value))
      (setq into (a2ui--collect-bindings (aref value index) context-path into)))
    into)
   (t into)))

(defun a2ui--instance-key (id &optional context container)
  "Return the instance key of component ID at CONTEXT and optionally CONTAINER.
A key is (ID CONTEXT CONTAINER-KEY), where ID is the component id,
CONTEXT is the iterator path or nil, and CONTAINER-KEY is the key of
the enclosing node or nil at the root.  ID may already be a key,
which is then returned unchanged; every entry point normalizes
through here."
  (if (and (consp id) (stringp (car id)))
      id
    (list id context container)))

(defun a2ui--instance-context (key)
  "Return the iterator path of instance KEY, or nil."
  (nth 1 key))

(defun a2ui--instance-container (key)
  "Return the container key of instance KEY, or nil."
  (nth 2 key))

(defun a2ui--binding-matches-p (pointer path)
  "Return non-nil when a binding on PATH answers a change at POINTER.
A binding below POINTER also matches, and POINTER at the root
matches every binding, which is what a whole-model update means."
  (or (member pointer '("" "/"))
      (equal path pointer)
      (and (stringp path)
           (string-prefix-p (concat pointer "/") path))))

(defun a2ui--referencing-instances (surface pointer)
  "Return the instance keys of SURFACE whose bindings answer POINTER.
A key is (COMPONENT-ID CONTEXT CONTAINER-KEY) and a relative binding
is resolved against CONTEXT, so the `name' binding of the instance at
`/items/1' answers a change at `/items/1/name'.  Rendered instances
come from `a2ui--surface-rendered'; a component with no recorded
instance answers as its static key from `a2ui--instance-key', so a
surface that was never rendered still names its matches.  The result
is sorted by the printed key for deterministic order."
  (let ((components (a2ui--surface-components surface))
        (rendered (a2ui--surface-rendered surface))
        (rendered-ids (make-hash-table :test #'equal))
        (matched nil))
    (maphash
     (lambda (key _value)
       (puthash (car key) t rendered-ids)
       (let ((bindings
              (a2ui--collect-bindings
               (a2ui--node-props (gethash (car key) components))
               (a2ui--instance-context key) nil)))
         (when (seq-some (lambda (binding)
                           (a2ui--binding-matches-p pointer (car binding)))
                         bindings)
           (push key matched))))
     rendered)
    (maphash
     (lambda (id node)
       (unless (gethash id rendered-ids)
         (let ((bindings (a2ui--collect-bindings (a2ui--node-props node) nil nil)))
           (when (seq-some (lambda (binding)
                             (a2ui--binding-matches-p pointer (car binding)))
                           bindings)
             (push (a2ui--instance-key id) matched)))))
     components)
    (sort (seq-uniq matched)
          (lambda (a b)
            (string< (format "%S" a) (format "%S" b))))))

(defun a2ui-bindings-referencing (surface pointer)
  "Return component ids of SURFACE whose properties bind to POINTER.
A binding below POINTER also matches, so updating \"/user\" refreshes
a component bound to \"/user/name\".  A relative binding inside a
template matches through the iterator path of its instance."
  (let ((result nil))
    (maphash
     (lambda (id node)
       (let ((bindings (a2ui--collect-bindings (a2ui--node-props node) nil nil)))
         (when (seq-some
                (lambda (binding)
                  (a2ui--binding-matches-p pointer (car binding)))
                bindings)
           (push id result))))
     (a2ui--surface-components surface))
    (seq-uniq (append (nreverse result)
                      (mapcar #'car (a2ui--referencing-instances
                                     surface pointer))))))

(defun a2ui-set-data-value (path value &optional surface)
  "Set VALUE at PATH in the SURFACE data model.
Return non-nil when the data model changed.  SURFACE defaults to the
surface being rendered."
  (let* ((surface (or surface (a2ui--surface-current)))
         (old (a2ui--surface-data surface))
         (new (a2ui--ptr-set old path value)))
    (unless (equal old new)
      (setf (a2ui--surface-data surface) new)
      t)))

(defvar a2ui--request-redraw-function #'ignore
  "Function called with SURFACE after a value write changed the model.")

(defun a2ui-write-value (path value &optional surface)
  "Set VALUE at PATH on SURFACE and request a redraw when it changed.
Return non-nil when the data model changed.  SURFACE defaults to the
surface being rendered.  The redraw hook is called with SURFACE as an
informational argument; the VUI renderer redraws the connection buffer
\(the current buffer in normal UI use)."
  (let ((surface (or surface (a2ui--surface-current))))
    (when (a2ui-set-data-value path value surface)
      (a2ui--surface-touch surface)
      (funcall a2ui--request-redraw-function surface)
      t)))

;;; Component registry (Plugin API)

(defvar a2ui-catalog-standard "standard"
  "Name of the built-in component catalog.")

(defvar a2ui-catalog-extensions "a2ui-extensions"
  "Name of the catalog holding non-standard extensions such as Badge.")

(defvar a2ui-standard-catalog-ids
  '(("v0.8" . "https://a2ui.org/specification/v0_8/standard_catalog_definition.json")
    ("v0.9" . "https://a2ui.org/specification/v0_9/catalogs/basic/catalog.json")
    ("v0.9.1" . "https://a2ui.org/specification/v0_9/catalogs/basic/catalog.json")
    ("v1.0" . "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"))
  "Standard catalog id per protocol version.")

(defvar a2ui--registry (make-hash-table :test #'equal)
  "Component renderers keyed by (CATALOG . NAME).")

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
     ((null expected) t)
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
\(`literalString' -> a literal), so for v0.8 only `required' is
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

(cl-defun a2ui-register-component (name render-fn &key catalog (override t) schema)
  "Register RENDER-FN as the renderer for component NAME.
RENDER-FN is called as (RENDER-FN COMP-DEF CONTEXT-PATH SURFACE) and
returns a VUI vnode, a list of vnodes, or nil; it does not insert into
the current buffer.  CATALOG defaults to \"standard\".  With OVERRIDE
nil an already registered component is not replaced and an error is
signalled.  SCHEMA is an optional JSON schema used to advertise the
component in inline catalogs."
  (let* ((catalog (or catalog a2ui-catalog-standard))
         (key (cons catalog name))
         (existing (gethash key a2ui--registry)))
    (when (and existing (null override))
      (error "Component %s in catalog %s is already registered" name catalog))
    (puthash key (list :render render-fn :schema schema) a2ui--registry)
    name))

(defun a2ui-unregister-component (name &optional catalog)
  "Remove component NAME from CATALOG, or from the standard catalog."
  (remhash (cons (or catalog a2ui-catalog-standard) name) a2ui--registry))

(defun a2ui-list-components (&optional catalog)
  "Return the sorted component names registered in CATALOG."
  (let ((catalog (or catalog a2ui-catalog-standard))
        (names nil))
    (maphash (lambda (key _value)
               (when (equal (car key) catalog)
                 (push (cdr key) names)))
             a2ui--registry)
    (sort names #'string<)))

(defun a2ui--component-renderer (name &optional catalogs)
  "Return the renderer registered for NAME in CATALOGS, or nil.
The standard catalog is always tried last."
  (seq-some (lambda (catalog)
              (plist-get (gethash (cons catalog name) a2ui--registry) :render))
            (append catalogs (list a2ui-catalog-standard))))

(defun a2ui--inline-catalog-names ()
  "Return sorted names of non-standard catalogs that carry schemas."
  (let ((names nil))
    (maphash (lambda (key value)
               (when (and (plist-get value :schema)
                          (not (equal (car key) a2ui-catalog-standard)))
                 (cl-pushnew (car key) names :test #'equal)))
             a2ui--registry)
    (sort names #'string<)))

(defun a2ui--inline-catalogs ()
  "Return inline catalog definitions for every non-standard catalog."
  (vconcat
   (mapcar
    (lambda (catalog)
      (let ((components nil))
        (maphash (lambda (key value)
                   (when (and (equal (car key) catalog)
                              (plist-get value :schema))
                     (push (cons (cdr key) (plist-get value :schema)) components)))
                 a2ui--registry)
        (list (cons "catalogId" catalog)
              (cons "components" (nreverse components)))))
    (a2ui--inline-catalog-names))))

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

(defconst a2ui-version-protocol-strings
  '(("v0.8" . "v0.8")
    ("v0.9" . "v0.9")
    ("v0.9.1" . "v0.9.1")
    ("v1.0" . "1.0"))
  "Wire protocol version string for each internal version.
The v0.x versions are written with their \"v\" prefix, but v1.0 is
written \"1.0\" (R31: measured against the real server - a \"v1.0\"
capabilities entry is silently ignored and the server answers plain
text, while a \"1.0\" entry produces surfaces).")

(defun a2ui-version-protocol-string (version)
  "Return VERSION as the protocol version string used on the wire."
  (or (cdr (assoc version a2ui-version-protocol-strings))
      version))

(defun a2ui-get-client-capabilities (&optional version)
  "Return the clientCapabilities object to advertise to a server.
VERSION limits the result to that version; by default every
supported version is present.  The object is keyed by the protocol
version string and carries `supportedCatalogIds' and `inlineCatalogs'."
  (let ((versions (if version (list version) a2ui-known-versions)))
    (mapcar
     (lambda (each)
       (let ((ids (delq nil (list (cdr (assoc each a2ui-standard-catalog-ids))
                                 nil))))
         (cons (a2ui-version-protocol-string each)
               (list (cons "supportedCatalogIds"
                           (vconcat (append ids (a2ui--inline-catalog-names))))
                     (cons "inlineCatalogs" (a2ui--inline-catalogs))))))
     versions)))

;;; Actions

(defvar a2ui-local-action-functions nil
  "Alist of action name to a function called as (FN SURFACE CONTEXT).
Actions listed here run locally and are not sent to the server.")

(defun a2ui-format-timestamp ()
  "Return the current UTC time as an ISO 8601 string with a Z suffix."
  (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t))

(defun a2ui--resolve-context-value (value context-path surface)
  "Resolve a context VALUE against CONTEXT-PATH and SURFACE.
The value may be a path binding or a literal."
  (if (and (a2ui--jobject-p value)
           (or (a2ui--jhas value "path") (a2ui--jhas value "@path")))
      (a2ui-resolve-value (a2ui--normalize-value "v0.9" value)
                          context-path surface)
    value))

(defun a2ui--action-context (raw context-path surface)
  "Normalize the component action context RAW into an object.
v0.8 uses an array of {key, value}; v0.9+ uses an object.  Both
resolve path bindings against CONTEXT-PATH and SURFACE."
  (cond
   ((null raw) nil)
   ((vectorp raw)
    (mapcar (lambda (item)
              (cons (a2ui--jget item "key")
                    (a2ui--resolve-context-value (a2ui--jget item "value")
                                                 context-path surface)))
            (append raw nil)))
   ((a2ui--jobject-p raw)
    (mapcar (lambda (cell)
              (cons (car cell)
                    (a2ui--resolve-context-value (cdr cell) context-path surface)))
            raw))
   (t nil)))

(defun a2ui--action-payload (envelope)
  "Return the action object carried by ENVELOPE.
v0.8 wraps it in `userAction', v0.9+ in `action', and an error report
in `error'; a bare envelope is returned unchanged."
  (or (a2ui--jget envelope "action")
      (a2ui--jget envelope "userAction")
      (a2ui--jget envelope "error")
      envelope))

(defun a2ui--action-envelope (version payload)
  "Return the wire envelope for ACTION PAYLOAD of VERSION.
v0.8 sends `userAction'; v0.9 and v1.0 send `action'."
  (let ((body (list (cons "name" (a2ui--jget payload "name"))
                    (cons "surfaceId" (a2ui--jget payload "surfaceId"))
                    (cons "sourceComponentId" (a2ui--jget payload "sourceComponentId"))
                    (cons "timestamp" (or (a2ui--jget payload "timestamp")
                                          (a2ui-format-timestamp)))
                    (cons "context" (or (a2ui--jget payload "context") nil)))))
    (list (cons (if (equal version "v0.8") "userAction" "action") body))))

(defun a2ui-dispatch-action (source-id action-name &optional action-context)
  "Dispatch ACTION-NAME from component SOURCE-ID.
ACTION-CONTEXT is the raw component context.  Returns the sent
envelope, or nil when the action ran locally.  A local action is
looked up in `a2ui-local-action-functions' first."
  (let* ((connection a2ui--current-connection)
         (surface a2ui--current-surface)
         (local (assoc action-name a2ui-local-action-functions))
         (context (a2ui--action-context
                   action-context nil (or surface (a2ui--surface-current)))))
    (if local
        (progn
          (funcall (cdr local) surface context)
          nil)
      (let* ((payload (list (cons "name" action-name)
                            (cons "surfaceId" (a2ui--surface-id surface))
                            (cons "sourceComponentId" source-id)
                            (cons "context" context)))
             (envelope (a2ui--action-envelope
                        (a2ui--surface-version surface) payload))
             (send (a2ui--connection-send connection)))
        (when send
          (funcall send envelope))
        envelope))))

(defun a2ui--resolve-call-args (value context surface)
  "Resolve dynamic values nested in JSON VALUE for CONTEXT and SURFACE."
  (cond
   ((vectorp value)
    (vconcat (mapcar (lambda (each)
                       (a2ui--resolve-call-args each context surface))
                     (append value nil))))
   ((and (consp value) (keywordp (car value)))
    (if (memq (car value) '(:path :call))
        (a2ui-resolve-value value context surface)
      value))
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

;;; Outgoing agent function calls

(defvar a2ui--function-call-counter 0
  "Counter used to make generated `functionCallId' values unique.")

(defun a2ui--next-function-call-id ()
  "Return a fresh `functionCallId' for a renderer-initiated call."
  (setq a2ui--function-call-counter (1+ a2ui--function-call-counter))
  (format "call-%s-%d" (format-time-string "%s%N")
          a2ui--function-call-counter))

(defun a2ui--pending-agent-calls (connection &optional create)
  "Return the pending agent call table of CONNECTION.
With CREATE non-nil create and store the table when it is missing."
  (let ((pending (plist-get (a2ui--connection-options connection)
                            :pending-agent-calls)))
    (when (and (null pending) create)
      (setq pending (make-hash-table :test #'equal))
      (setf (a2ui--connection-options connection)
            (plist-put (a2ui--connection-options connection)
                       :pending-agent-calls pending)))
    pending))

(defun a2ui--can-send-agent-function-p (connection)
  "Return non-nil when CONNECTION can send a `callAgentFunction'."
  (and connection
       (not (eq (a2ui--connection-kind connection) 'file))
       (or (a2ui--connection-call-sender connection)
           (a2ui--connection-send connection))
       t))

(defun a2ui--can-route-agent-call-p (connection surface)
  "Return non-nil when calls on SURFACE may be routed to the agent."
  (and surface
       (a2ui--can-send-agent-function-p connection)))

(defun a2ui--function-catalog-id (surface &optional catalog)
  "Return the catalogId for a function call on SURFACE.
CATALOG wins; otherwise the surface catalog or the v1.0 basic catalog."
  (or catalog
      (and surface (a2ui--surface-catalog-id surface))
      (cdr (assoc "v1.0" a2ui-standard-catalog-ids))))

(defun a2ui--agent-function-envelope (surface-id call-id call-function)
  "Return the v1.0 `callAgentFunction' envelope for CALL-FUNCTION."
  (list (cons "version" "1.0")
        (cons "callAgentFunction"
              (list (cons "surfaceId" surface-id)
                    (cons "functionCallId" call-id)
                    (cons "callFunction" call-function)))))

(defun a2ui--function-call-body (name args catalog)
  "Return a `callFunction' object for NAME, ARGS and CATALOG."
  (append (list (cons "@call" name))
          (when (and (stringp catalog) (not (string-empty-p catalog)))
            (list (cons "catalogId" catalog)))
          (when args
            (list (cons "args" args)))))

(defun a2ui--call-agent-options (rest)
  "Return a plist of options parsed from REST.
REST is either a keyword plist or the positional tail
ARGS [SURFACE [CALLBACK [CATALOG]]]."
  (if (or (null rest) (not (keywordp (car rest))))
      (let* ((first (car rest))
             (surface-first (and (a2ui--surface-p first) first))
             (items rest)
             (args (if surface-first (nth 1 items) (nth 0 items)))
             (surface (if surface-first (nth 0 items) (nth 1 items)))
             (callback (nth 2 items))
             (catalog (nth 3 items)))
        ;; (NAME ARGS CALLBACK) with the current surface is also accepted.
        (when (and (null surface-first) (functionp surface) (null callback))
          (setq callback surface surface nil catalog nil))
        (append (when args (list :args args))
                (when surface (list :surface surface))
                (when callback (list :callback callback))
                (when catalog (list :catalog catalog))))
    (let ((options nil)
          (items rest))
      (while items
        (let ((key (car items))
              (value (cadr items)))
          (unless (keywordp key)
            (error "Invalid callAgentFunction option: %S" key))
          (setq options (plist-put options key value)
                items (cddr items))))
      options)))

(defun a2ui--resolve-surface-option (connection option)
  "Return the surface named by OPTION on CONNECTION, or nil."
  (cond
   ((a2ui--surface-p option) option)
   ((stringp option) (and connection (a2ui--surface-get connection option)))
   (t nil)))

(defun a2ui-call-agent-function (name &rest rest)
  "Call agent function NAME and return the sent envelope, or nil.
REST is either a keyword plist or positional
ARGS [SURFACE [CALLBACK [CATALOG]]].  Keyword keys are `:args',
`:surface' (a surface or its id), `:surface-id', `:catalog',
`:catalog-id', `:connection', `:callback', `:function-call-id' and
`:context'.  The call is routed through the connection's
`call-sender' (or `send'), and CALLBACK receives the matching
`agentFunctionResponse' payload when it arrives."
  (let* ((swapped (and (a2ui--surface-p name)
                       (stringp (car rest))
                       (cons (car rest) (cons name (cdr rest)))))
         (name (if swapped (car swapped) name))
         (rest (if swapped (cdr swapped) rest))
         (options (a2ui--call-agent-options rest))
         (connection (or (plist-get options :connection)
                         a2ui--current-connection))
         (surface-option (or (plist-get options :surface)
                             (plist-get options :surface-id)))
         (surface (or (a2ui--resolve-surface-option connection surface-option)
                      (and (null surface-option)
                           (a2ui--surface-p a2ui--current-surface)
                           a2ui--current-surface)
                      (and (stringp surface-option)
                           (a2ui--surface-p a2ui--current-surface)
                           (equal (a2ui--surface-id a2ui--current-surface)
                                  surface-option)
                           a2ui--current-surface)))
         (surface-id (cond
                      ((stringp surface-option) surface-option)
                      (surface (a2ui--surface-id surface))
                      ((a2ui--surface-p a2ui--current-surface)
                       (a2ui--surface-id a2ui--current-surface))))
         (catalog (a2ui--function-catalog-id
                   surface
                   (or (plist-get options :catalog)
                       (plist-get options :catalog-id))))
         (args (let ((raw (plist-get options :args)))
                 (if (and surface raw)
                     (a2ui--resolve-call-args
                      raw (plist-get options :context) surface)
                   raw)))
         (call-id (or (plist-get options :function-call-id)
                      (a2ui--next-function-call-id)))
         (callback (or (plist-get options :callback) #'ignore))
         (sender (and connection
                      (or (a2ui--connection-call-sender connection)
                          (unless (eq (a2ui--connection-kind connection) 'file)
                            (a2ui--connection-send connection))))))
    (cond
     ((not (stringp name))
      (a2ui--report-warning connection "INVALID_FUNCTION_CALL"
                            "callAgentFunction without a function name")
      nil)
     ((null connection)
      (a2ui--report-error nil "TRANSPORT_ERROR"
                          "No A2UI connection for callAgentFunction"
                          'transport)
      nil)
     ((not (stringp surface-id))
      (a2ui--report-warning connection "INVALID_FUNCTION_CALL"
                            "callAgentFunction without surfaceId")
      nil)
     ((null sender)
      (a2ui--report-warning
       connection "AGENT_FUNCTION_UNAVAILABLE"
       (format "No callAgentFunction channel on %s; %s not sent"
               (a2ui--connection-kind connection) call-id))
      nil)
     (t
      (let* ((pending (a2ui--pending-agent-calls connection t))
             (envelope (a2ui--agent-function-envelope
                        surface-id call-id
                        (a2ui--function-call-body name args catalog))))
        (if (gethash call-id pending)
            (progn
              (a2ui--report-warning connection "DUPLICATE_FUNCTION_CALL"
                                    (format "A call with functionCallId %s is already pending"
                                            call-id))
              nil)
          (puthash call-id callback pending)
          (condition-case err
              (progn
                (funcall sender envelope)
                envelope)
            (error
             (remhash call-id pending)
             (a2ui--report-error connection "TRANSPORT_ERROR"
                                 (error-message-string err) 'transport)
             nil))))))))

(defun a2ui--invoke-function-definition (connection name definition args
                                          context-path surface
                                          &optional user-activated)
  "Invoke local function DEFINITION for NAME with resolved ARGS.
CONTEXT-PATH and SURFACE scope evaluation.  USER-ACTIVATED allows
functions with `requires-user-activation'; `agentOnly' functions are
never callable from the renderer."
  (let ((allowed (plist-get definition :allowed-callers))
        (handler (plist-get definition :handler)))
    (cond
     ((equal allowed "agentOnly")
      (a2ui--report-error connection "EXPRESSION_ERROR"
                          (format "Function %s cannot be called by the renderer"
                                  name)
                          'function)
      nil)
     ((and (plist-get definition :requires-user-activation)
           (not user-activated))
      (a2ui--report-error connection "EXPRESSION_ERROR"
                          (format "Function %s requires user activation" name)
                          'function)
      nil)
     ((null handler)
      nil)
     (t
      (condition-case err
          (funcall handler args context-path surface)
        (error
         (a2ui--report-error connection "EXECUTION_ERROR"
                             (error-message-string err) 'function)
         nil))))))

(defun a2ui--report-agent-function-error (connection name payload)
  "Report an agent function error PAYLOAD for function NAME on CONNECTION."
  (let* ((error (a2ui--jget payload "error"))
         (code (a2ui--jget error "code"))
         (message (a2ui--jget error "message"))
         (call-id (a2ui--jget payload "functionCallId")))
    (a2ui--report-error
     connection "EXPRESSION_ERROR"
     (format "Agent function %s failed%s: %s"
             name
             (if (stringp call-id) (format " (%s)" call-id) "")
             (if (stringp message) message
               (if (stringp code) code "error")))
     'function)))

(defun a2ui--agent-call-redraw (connection surface)
  "Redraw SURFACE of CONNECTION after an agent function answer."
  (when (a2ui--surface-p surface)
    (a2ui--surface-touch surface)
    (if (fboundp 'a2ui-apply-result)
        (a2ui-apply-result connection
                           (list :surface surface
                                 :redraw (a2ui--surface-id surface)))
      (funcall a2ui--request-redraw-function surface))))

(defun a2ui--resolve-agent-call (connection name args catalog
                                  context-path surface)
  "Route an unimplemented function call to the agent and return cached value.
NAME, ARGS, CATALOG, CONTEXT-PATH and SURFACE describe the call.
The first evaluation sends `callAgentFunction' and returns nil; a
later render returns the settled value from the surface cache."
  (let* ((resolved (condition-case err
                       (a2ui--resolve-call-args args context-path surface)
                     (error
                      (a2ui--report-error connection "EXPRESSION_ERROR"
                                          (error-message-string err)
                                          'function)
                      'a2ui--args-failed)))
         (cache (a2ui--surface-agent-calls surface)))
    (unless (eq resolved 'a2ui--args-failed)
      (unless (hash-table-p cache)
        (setq cache (make-hash-table :test #'equal))
        (setf (a2ui--surface-agent-calls surface) cache))
      (let* ((canonical (condition-case nil
                            (if (null resolved) "{}"
                              (a2ui-json-serialize resolved))
                          (error nil)))
             (key (list (a2ui--surface-id surface) catalog name canonical))
             (entry (gethash key cache)))
        (cond
         ((and entry (eq (plist-get entry :state) 'done))
          (plist-get entry :value))
         (entry
          nil)
         ((null canonical)
          (a2ui--report-error connection "EXPRESSION_ERROR"
                              (format "Arguments of %s are not valid JSON" name)
                              'function)
          nil)
         (t
          (puthash key (list :state 'pending) cache)
          (let ((sent
                 (a2ui-call-agent-function
                  name
                  :args resolved
                  :surface surface
                  :catalog catalog
                  :connection connection
                  :callback
                  (lambda (payload)
                    (let ((current (gethash key cache))
                          (live (a2ui--surface-get
                                 connection (a2ui--surface-id surface))))
                      (when (and (or (null live) (eq live surface))
                                 current
                                 (eq (plist-get current :state) 'pending))
                        (if (a2ui--jhas payload "error")
                            (progn
                              (puthash key (list :state 'error
                                                 :error payload)
                                       cache)
                              (a2ui--report-agent-function-error
                               connection name payload))
                          (puthash key
                                   (list :state 'done
                                         :value (a2ui--jget payload "value"))
                                   cache))
                        (a2ui--agent-call-redraw connection surface)))))))
            (unless sent
              (puthash key (list :state 'error) cache)))
          nil))))))

;;; Streaming parsers
;;
;; The transport contract requires message framing and incremental
;; delivery.  Both parsers keep their own buffer, so input can be
;; split at any position, including inside a line or a multi-byte
;; character (the process coding system decodes characters before
;; they reach these functions).

(cl-defstruct (a2ui--sse (:constructor a2ui--make-sse))
  (buffer "")
  (event nil)
  (data nil)
  (id nil))

(defun a2ui--sse-reset (state)
  "Clear the pending fields of STATE."
  (setf (a2ui--sse-event state) nil
        (a2ui--sse-data state) nil
        (a2ui--sse-id state) nil))

(defun a2ui--sse-dispatch (state)
  "Return the pending event of STATE as a plist, or nil."
  (when (or (a2ui--sse-data state) (a2ui--sse-event state))
    (prog1 (list :event (or (a2ui--sse-event state) "message")
                 :data (mapconcat #'identity (nreverse (a2ui--sse-data state)) "\n")
                 :id (a2ui--sse-id state))
      (a2ui--sse-reset state))))

(defun a2ui--sse-line (state line)
  "Handle one complete SSE LINE of STATE.
Return a plist when the line completes an event."
  (cond
   ((equal line "")
    (a2ui--sse-dispatch state))
   ((string-prefix-p ":" line)
    ;; Comment, including the keep-alive pings real servers send.
    nil)
   ((string-match "\\`\\([^:]*\\)\\(?::\\(.*\\)\\)?\\'" line)
    (let ((field (match-string 1 line))
          (value (or (match-string 2 line) "")))
      (when (string-prefix-p " " value)
        (setq value (substring value 1)))
      (pcase field
        ("event" (setf (a2ui--sse-event state) value))
        ("data" (push value (a2ui--sse-data state)))
        ;; An empty id clears the field rather than storing "".
        ("id" (setf (a2ui--sse-id state) (unless (equal value "") value)))
        ("retry" nil))
      nil))))

(defun a2ui-sse-feed (state chunk)
  "Feed CHUNK into SSE STATE.
Return the list of events completed by CHUNK."
  (setf (a2ui--sse-buffer state) (concat (a2ui--sse-buffer state) chunk))
  (let ((events nil)
        (done nil))
    (while (not done)
      (let ((newline (string-search "\n" (a2ui--sse-buffer state))))
        (if (null newline)
            (setq done t)
          (let ((line (substring (a2ui--sse-buffer state) 0 newline)))
            (setf (a2ui--sse-buffer state)
                  (substring (a2ui--sse-buffer state) (1+ newline)))
            (when (string-suffix-p "\r" line)
              (setq line (substring line 0 -1)))
            (let ((event (a2ui--sse-line state line)))
              (when event (push event events)))))))
    (nreverse events)))

(defun a2ui-sse-finish (state)
  "Dispatch the event left in SSE STATE at end of stream.
The final line is completed even when the stream ends without the
blank line that normally closes an event, so a connection cut at
any point still yields its last event with every field it carried."
  (let ((trailing (a2ui--sse-buffer state)))
    (setf (a2ui--sse-buffer state) "")
    (when (string-suffix-p "\r" trailing)
      (setq trailing (substring trailing 0 -1)))
    (let ((event (when (not (equal trailing ""))
                   (a2ui--sse-line state trailing))))
      (append (when event (list event))
              (let ((pending (a2ui--sse-dispatch state)))
                (when pending (list pending)))))))

(defconst a2ui--sse-field-pattern
  "^[ \t]*\\(?:data\\|event\\|id\\|retry\\):"
  "Regexp matching the first line of an SSE body.
Every field name the parser understands is accepted, because a legal
stream may open with any of them; a body that only matched `data:'
lost every reply that started with `id:' or a `:' comment.")

(defun a2ui--sse-body-p (body)
  "Return non-nil when BODY is a Server-Sent Events body.
Any line that opens with an SSE field counts, so a body starting with
`id:', `retry:' or a `:' comment is recognized like one starting with
`data:'.  A body without such a line is not SSE, whatever else it
holds."
  (and (stringp body)
       (string-match-p a2ui--sse-field-pattern body)
       t))

(defun a2ui--curl-succeeded-p (status)
  "Return non-nil when curl exit STATUS means success.
Anything but a number equal to zero - a signal, a missing status, a
non-zero exit - is a failed transfer, which used to be invisible
because only the `finished' sentinel event was handled."
  (and (numberp status) (zerop status)))

(cl-defstruct (a2ui--jsonl (:constructor a2ui--make-jsonl))
  (buffer ""))

(defun a2ui-jsonl-feed (state chunk)
  "Feed CHUNK into JSONL STATE and return the JSON objects completed.
Blank lines are skipped, and so is a line that is not a JSON object
or does not parse: one malformed line must not cost the caller the
well-formed lines that follow it in the same chunk."
  (setf (a2ui--jsonl-buffer state) (concat (a2ui--jsonl-buffer state) chunk))
  (let ((objects nil)
        (done nil))
    (while (not done)
      (let ((newline (string-search "\n" (a2ui--jsonl-buffer state))))
        (if (null newline)
            (setq done t)
          (let ((line (substring (a2ui--jsonl-buffer state) 0 newline)))
            (setf (a2ui--jsonl-buffer state)
                  (substring (a2ui--jsonl-buffer state) (1+ newline)))
            (when (string-suffix-p "\r" line)
              (setq line (substring line 0 -1)))
            (let ((trimmed (string-trim line)))
              ;; Only an object is a protocol message; anything else
              ;; (a number, a string, a stray log line) is skipped.
              (when (string-prefix-p "{" trimmed)
                (let ((object (condition-case nil
                                  (a2ui-json-parse trimmed)
                                (error 'a2ui--malformed))))
                  (unless (eq object 'a2ui--malformed)
                    (push object objects)))))))))
    (nreverse objects)))

(provide 'a2ui-core)
;;; a2ui-core.el ends here
