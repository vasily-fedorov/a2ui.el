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

(provide 'a2ui-core)
;;; a2ui-core.el ends here
