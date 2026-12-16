;;; a2ui-test.el --- Tests for a2ui.el  -*- lexical-binding: t; -*-

;;; Commentary:

;; ERT suite for the A2UI client. No network access, no timers.

;;; Code:

(require 'ert)
(require 'a2ui-core)
(require 'a2ui-render)
(require 'a2ui-widgets)
(require 'a2ui-transport-a2a)
(require 'a2ui-transport-mcp)
(require 'a2ui)

(ert-deftest a2ui-vui-dependency-available ()
  (require 'vui)
  (should (fboundp 'vui-mount))
  (should (fboundp 'vui-stream-append))
  (should (fboundp 'vui-element-at)))

(defun a2ui-test--conn ()
  "Return a connection with no buffer and a capturing send function."
  (a2ui--make-connection
   :name "test" :kind 'test :version "v0.9" :state 'ready
   :surfaces (make-hash-table :test #'equal)
   :surface-order nil
   :send (lambda (&rest _) nil)))

(defun a2ui-test--surface (data &optional version)
  "Return a surface with DATA and VERSION."
  (let ((surface (a2ui--make-surface :id "s" :version (or version "v1.0"))))
    (setf (a2ui--surface-data surface) data)
    surface))

(defun a2ui-test--element-bounds (elt)
  "Return bounds of ELEMENT ELT."
  (if (fboundp 'vui-element-bounds)
      (vui-element-bounds elt)
    (vui--widget-bounds elt)))

(defun a2ui-test--field-value (key)
  "Return value of the field with KEY."
  (catch 'found
    (dolist (w widget-field-list)
      (when (and (eq (car w) 'editable-field)
                 (equal (widget-get w :vui-key) key))
        (throw 'found (widget-value w))))))

;;; JSON helpers

(ert-deftest a2ui-json-parse-shapes ()
  (should (equal (a2ui-json-parse "{\"a\":1,\"b\":\"x\"}") '(("a" . 1) ("b" . "x"))))
  (should (equal (a2ui-json-parse "[1,2]") [1 2]))
  (should (vectorp (a2ui-json-parse "[]")))
  (should (null (a2ui-json-parse "{}"))))

(ert-deftest a2ui-json-parse-sentinels ()
  (should (eq (a2ui--jget (a2ui-json-parse "{\"a\":null}") "a") a2ui--null))
  (should (eq (a2ui--jget (a2ui-json-parse "{\"a\":false}") "a") a2ui--false))
  (should (eq (a2ui--jget (a2ui-json-parse "{\"a\":true}") "a") t))
  (should (a2ui--jhas (a2ui-json-parse "{\"a\":null}") "a")))

(ert-deftest a2ui-json-serialize-roundtrip ()
  (let ((text "{\"a\":{\"b\":[1,null,false,{\"c\":\"d\"}]}}"))
    (should (equal (a2ui-json-serialize (a2ui-json-parse text)) text))))

(ert-deftest a2ui-json-roundtrip-unusual-keys ()
  ;; Native parsing interns keys as symbols and native serialization
  ;; rejects string keys, so these cases guard the converters.
  (dolist (text '("{\"a/b\":1}" "{\"\":1}" "{\"1\":2}" "{\"A\":1}"
                  "{\"a b\":4}" "{\"a~b\":5}" "{\"$schema\":6}"
                  "{\"@path\":7}" "{\"org.a2ui/ui\":8}"))
    (should (equal (a2ui-json-serialize (a2ui-json-parse text)) text))))

(ert-deftest a2ui-json-fallback-roundtrip ()
  (cl-letf (((symbol-function 'a2ui--native-json-p) (lambda () nil)))
    (let ((text "{\"a\":1,\"b\":null,\"c\":false,\"d\":[1,2],\"e\":{\"f\":\"\u044f\"},\"g\":true,\"empty\":{},\"arr\":[]}"))
      (let ((parsed (a2ui-json-parse text)))
        (should (equal (a2ui--jget parsed "a") 1))
        (should (equal (a2ui--jget parsed "b") a2ui--null))
        (should (eq (a2ui--jget parsed "b") a2ui--null))
        (should (eq (a2ui--jget parsed "c") a2ui--false))
        (should (equal (a2ui--jget parsed "d") [1 2]))
        (should (vectorp (a2ui--jget parsed "d")))
        (should (equal (a2ui--jget (a2ui--jget parsed "e") "f") "\u044f"))
        (should (eq (a2ui--jget parsed "g") t))
        (should (null (a2ui--jget parsed "empty")))
        (should (vectorp (a2ui--jget parsed "arr")))
        (should (equal (a2ui--jget parsed "arr") [])))
      (let ((serialized (a2ui-json-serialize (a2ui-json-parse text))))
        (should (null (string-match-p "[ \t\n\r]" serialized)))
        (should (equal (a2ui-json-parse serialized)
                       (a2ui-json-parse text)))))
    (dolist (text '("{\"a/b\":1}" "{\"\":1}" "{\"$schema\":6}"
                    "{\"@path\":7}"))
      (should (equal (a2ui-json-serialize (a2ui-json-parse text)) text)))
    (should-error (a2ui-json-parse "{"))))

(ert-deftest a2ui-json-parse-keys-are-strings ()
  (should (equal (mapcar #'car (a2ui-json-parse "{\"a\":1}")) '("a")))
  (should (stringp (caar (a2ui-json-parse "{\"a\":1}")))))

(ert-deftest a2ui-json-predicates ()
  (should (a2ui--jobject-p (a2ui-json-parse "{\"a\":1}")))
  (should (a2ui--jobject-p (a2ui-json-parse "{}")))
  (should (a2ui--jarray-p (a2ui-json-parse "[]")))
  (should-not (a2ui--jarray-p (a2ui-json-parse "{\"a\":1}")))
  (should-not (a2ui--jobject-p (a2ui-json-parse "[1]"))))

(ert-deftest a2ui-alist-remove ()
  (should (equal (a2ui--alist-remove '("a") (a2ui-json-parse "{\"a\":1,\"b\":2}"))
                 (a2ui-json-parse "{\"b\":2}"))))

;;; JSON Pointer

(ert-deftest a2ui-ptr-escape-roundtrip ()
  (should (equal (a2ui--ptr-escape "a/b~c") "a~1b~0c"))
  (dolist (token '("a/b~c" "~1" "~0" "a b" "" "0" "-"))
    (should (equal (a2ui--ptr-unescape (a2ui--ptr-escape token)) token))))

(ert-deftest a2ui-ptr-parse ()
  (should (equal (a2ui--ptr-parse "/a/b~1c") '("a" "b/c")))
  (should (equal (a2ui--ptr-parse "/items/0") '("items" "0")))
  (should (equal (a2ui--ptr-parse "") nil))
  (should (equal (a2ui--ptr-parse "/") nil))
  (should (equal (a2ui--ptr-parse nil) nil))
  (should-error (a2ui--ptr-parse "relative")))

(ert-deftest a2ui-ptr-index ()
  (should (= (a2ui--ptr-index "0") 0))
  (should (= (a2ui--ptr-index "12") 12))
  (should-not (a2ui--ptr-index "01"))
  (should-not (a2ui--ptr-index "-"))
  (should-not (a2ui--ptr-index "x")))

(ert-deftest a2ui-ptr-get ()
  (let ((data (a2ui-json-parse "{\"a\":{\"b\":[10,20,{\"c\":\"d\"}]}}")))
    (should (equal (a2ui--ptr-get data "/a/b/0") 10))
    (should (equal (a2ui--ptr-get data "/a/b/2/c") "d"))
    (should (equal (a2ui--ptr-get data "/a/b" 'missing)
                   (a2ui-json-parse "[10,20,{\"c\":\"d\"}]")))
    (should (equal (a2ui--ptr-get data "/a/x" 'missing) 'missing))
    (should (equal (a2ui--ptr-get data "/a/b/9" 'missing) 'missing))
    (should (equal (a2ui--ptr-get data "" 'missing) data))))

(ert-deftest a2ui-ptr-set ()
  (should (equal (a2ui--ptr-set nil "/a/b/c" 1)
                 (a2ui-json-parse "{\"a\":{\"b\":{\"c\":1}}}")))
  (should (equal (a2ui--ptr-set (a2ui-json-parse "{\"a\":1}") "/a" 2)
                 (a2ui-json-parse "{\"a\":2}")))
  (let ((data (a2ui-json-parse "[10,20]")))
    (should (equal (a2ui--ptr-set data "/1" 99) (a2ui-json-parse "[10,99]")))
    (should (equal (a2ui--ptr-set data "/-" 30) (a2ui-json-parse "[10,20,30]")))
    (should (equal (a2ui--ptr-set data "/0/x" 1)
                   (a2ui-json-parse "[{\"x\":1},20]"))))
  (should (equal (a2ui--ptr-set (a2ui-json-parse "{\"a\":1}") ""
                                (a2ui-json-parse "{\"b\":2}"))
                 (a2ui-json-parse "{\"b\":2}"))))

(ert-deftest a2ui-ptr-set-idempotent ()
  (let ((data (a2ui-json-parse "{\"a\":{\"b\":1}}")))
    (should (equal (a2ui--ptr-set data "/a/b" 1) data))))

(ert-deftest a2ui-ptr-operations-do-not-mutate-input ()
  ;; `copy-sequence' on an alist is shallow, so a naive implementation
  ;; mutates the caller's data through the shared entry cells.  That
  ;; would silently break change detection in the renderer.
  (let ((data (a2ui-json-parse "{\"a\":{\"b\":1},\"c\":2}")))
    (a2ui--ptr-set data "/a/b" 99)
    (should (equal data (a2ui-json-parse "{\"a\":{\"b\":1},\"c\":2}")))
    (a2ui--ptr-delete data "/a/b")
    (should (equal data (a2ui-json-parse "{\"a\":{\"b\":1},\"c\":2}")))
    (a2ui--ptr-set data "/new/deep" 1)
    (should (equal data (a2ui-json-parse "{\"a\":{\"b\":1},\"c\":2}")))))

(ert-deftest a2ui-ptr-delete ()
  (let ((data (a2ui-json-parse "{\"a\":1,\"b\":{\"c\":2},\"d\":[1,2,3]}")))
    (should (equal (a2ui--ptr-delete data "/a")
                   (a2ui-json-parse "{\"b\":{\"c\":2},\"d\":[1,2,3]}")))
    (should (equal (a2ui--ptr-delete data "/b/c")
                   (a2ui-json-parse "{\"a\":1,\"b\":{},\"d\":[1,2,3]}")))
    (should (equal (a2ui--ptr-delete data "/d/1")
                   (a2ui-json-parse "{\"a\":1,\"b\":{\"c\":2},\"d\":[1,3]}")))
    (should (eq (a2ui--ptr-delete data "") a2ui--null))))

;;; Data model operations

(ert-deftest a2ui-normalize-path ()
  (should (equal (a2ui--normalize-path nil) ""))
  (should (equal (a2ui--normalize-path "") ""))
  (should (equal (a2ui--normalize-path "/") ""))
  (should (equal (a2ui--normalize-path "user") "/user"))
  (should (equal (a2ui--normalize-path "/user/name") "/user/name")))

(ert-deftest a2ui-v08-contents-to-object ()
  (should (equal (a2ui--v08-contents->object
                  (a2ui-json-parse "[{\"key\":\"name\",\"valueString\":\"Bob\"},{\"key\":\"verified\",\"valueBoolean\":true},{\"key\":\"age\",\"valueNumber\":3}]"))
                 (a2ui-json-parse "{\"name\":\"Bob\",\"verified\":true,\"age\":3}")))
  (should (equal (a2ui--v08-contents->object
                  (a2ui-json-parse "[{\"key\":\"address\",\"valueMap\":[{\"key\":\"city\",\"valueString\":\"Anytown\"}]}]"))
                 (a2ui-json-parse "{\"address\":{\"city\":\"Anytown\"}}"))))

(ert-deftest a2ui-data-ops-v08 ()
  (should (equal (a2ui--data-ops
                  "v0.8"
                  (a2ui-json-parse "{\"surfaceId\":\"s\",\"contents\":[{\"key\":\"title\",\"valueString\":\"Interstellar\"}]}"))
                 '((set "/title" "Interstellar"))))
  (should (equal (a2ui--data-ops
                  "v0.8"
                  (a2ui-json-parse "{\"surfaceId\":\"s\",\"path\":\"user\",\"contents\":[{\"key\":\"name\",\"valueString\":\"Bob\"}]}"))
                 '((set "/user/name" "Bob")))))

(ert-deftest a2ui-data-ops-v09 ()
  (should (equal (a2ui--data-ops
                  "v0.9"
                  (a2ui-json-parse "{\"surfaceId\":\"s\",\"path\":\"/email\",\"value\":\"a@b\"}"))
                 '((set "/email" "a@b"))))
  (should (equal (a2ui--data-ops
                  "v0.9"
                  (a2ui-json-parse "{\"surfaceId\":\"s\",\"path\":\"/email\"}"))
                 '((delete "/email"))))
  (should (equal (a2ui--data-ops
                  "v0.9"
                  (a2ui-json-parse "{\"surfaceId\":\"s\",\"path\":\"/email\",\"value\":null}"))
                 '((delete "/email"))))
  (should (equal (a2ui--data-ops
                  "v0.9"
                  (a2ui-json-parse "{\"surfaceId\":\"s\",\"path\":\"/\",\"value\":{\"email\":\"\"}}"))
                 (list (list 'set "" (a2ui-json-parse "{\"email\":\"\"}"))))))

(ert-deftest a2ui-apply-ops ()
  (should (equal (a2ui--apply-ops nil '((set "/title" "Hi")))
                 (a2ui-json-parse "{\"title\":\"Hi\"}")))
  (should (equal (a2ui--apply-ops (a2ui-json-parse "{\"a\":1,\"b\":2}") '((delete "/a")))
                 (a2ui-json-parse "{\"b\":2}")))
  (should (equal (a2ui--apply-ops nil
                                  (list (list 'set "" (a2ui-json-parse "{\"email\":\"\"}"))))
                 (a2ui-json-parse "{\"email\":\"\"}"))))

(ert-deftest a2ui-apply-ops-idempotent ()
  (let* ((ops '((set "/a/b" 1) (set "/a/c" 2)))
         (once (a2ui--apply-ops nil ops)))
    (should (equal (a2ui--apply-ops once ops) once))))

;;; Version detection and normalization

(ert-deftest a2ui-version-from-extension-uri ()
  (should (equal (a2ui-version-from-extension-uri
                  "https://a2ui.org/a2a-extension/a2ui/v0.8") "v0.8"))
  (should (equal (a2ui-version-from-extension-uri
                  "https://a2ui.org/a2a-extension/a2ui/v1.0") "v1.0"))
  (should-not (a2ui-version-from-extension-uri "https://example.com/other")))

(ert-deftest a2ui-normalize-version ()
  (should (equal (a2ui-normalize-version "v0.9") "v0.9"))
  (should (equal (a2ui-normalize-version "0.9") "v0.9"))
  (should (equal (a2ui-normalize-version "1.0") "v1.0"))
  (should (equal (a2ui-normalize-version "v0.9.1") "v0.9.1"))
  (should-not (a2ui-normalize-version "0.10")))

(ert-deftest a2ui-detect-version-by-shape ()
  (should (equal (a2ui-detect-version
                  (a2ui-json-parse "{\"surfaceUpdate\":{\"surfaceId\":\"s\"}}"))
                 "v0.8"))
  (should (equal (a2ui-detect-version
                  (a2ui-json-parse "{\"beginRendering\":{\"surfaceId\":\"s\"}}"))
                 "v0.8"))
  (should (equal (a2ui-detect-version
                  (a2ui-json-parse "{\"createSurface\":{\"surfaceId\":\"s\"}}"))
                 "v0.9"))
  (should (equal (a2ui-detect-version
                  (a2ui-json-parse "{\"callRendererFunction\":{\"surfaceId\":\"s\"}}"))
                 "v1.0")))

(ert-deftest a2ui-detect-version-envelope-field-wins ()
  (should (equal (a2ui-detect-version
                  (a2ui-json-parse "{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"login\"}}"))
                 "v0.9"))
  (should (equal (a2ui-detect-version
                  (a2ui-json-parse "{\"version\":\"1.0\",\"createSurface\":{\"surfaceId\":\"s\"}}"))
                 "v1.0")))

(ert-deftest a2ui-detect-version-fallback-and-at-path ()
  (should (equal (a2ui-detect-version
                  (a2ui-json-parse "{\"updateComponents\":{\"surfaceId\":\"s\"}}")
                  "v0.9.1")
                 "v0.9.1"))
  (should (equal (a2ui-detect-version
                  (a2ui-json-parse "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"t\",\"component\":\"Text\",\"text\":{\"@path\":\"/x\"}}]}}"))
                 "v1.0"))
  (should-not (a2ui-detect-version (a2ui-json-parse "{\"other\":{}}"))))

(ert-deftest a2ui-normalize-value ()
  (should (equal (a2ui--normalize-value "v0.9" "plain") '(:lit "plain")))
  (should (equal (a2ui--normalize-value
                  "v0.9" (a2ui-json-parse "{\"path\":\"/email\"}"))
                 '(:path "/email")))
  (should (equal (a2ui--normalize-value
                  "v1.0" (a2ui-json-parse "{\"@path\":\"/email\"}"))
                 '(:path "/email")))
  (should (equal (a2ui--normalize-value
                  "v0.8" (a2ui-json-parse "{\"literalString\":\"hi\"}"))
                 '(:lit "hi")))
  (should (equal (a2ui--normalize-value
                  "v1.0" (a2ui-json-parse "{\"@call\":\"required\",\"args\":{}}"))
                 (list :call "required" (a2ui-json-parse "{}"))))
  (should (equal (a2ui--normalize-value "v0.9" (a2ui-json-parse "[1,2]"))
                 (list :raw (a2ui-json-parse "[1,2]")))))

(ert-deftest a2ui-normalize-component-v08 ()
  (let ((node (a2ui--normalize-component
               "v0.8"
               (a2ui-json-parse "{\"id\":\"title\",\"component\":{\"Text\":{\"text\":{\"path\":\"/title\"},\"usageHint\":\"h2\"}}}"))))
    (should (equal (a2ui--node-id node) "title"))
    (should (equal (a2ui--node-type node) "Text"))
    (should (equal (a2ui--node-prop node "text") '(:path "/title")))
    (should (equal (a2ui--node-prop node "usageHint") '(:lit "h2")))))

(ert-deftest a2ui-normalize-component-v09 ()
  (let ((node (a2ui--normalize-component
               "v0.9"
               (a2ui-json-parse "{\"id\":\"emailField\",\"component\":\"TextField\",\"label\":\"Email\",\"value\":{\"path\":\"/email\"},\"variant\":\"obscured\"}"))))
    (should (equal (a2ui--node-type node) "TextField"))
    (should (equal (a2ui--node-prop node "label") '(:lit "Email")))
    (should (equal (a2ui--node-prop node "value") '(:path "/email")))
    (should-not (a2ui--node-prop node "id"))))

(ert-deftest a2ui-child-ids ()
  (should (equal (a2ui--child-ids
                  (a2ui--normalize-component
                   "v0.8"
                   (a2ui-json-parse "{\"id\":\"c\",\"component\":{\"Column\":{\"children\":{\"explicitList\":[\"a\",\"b\"]}}}}"))
                  "children")
                 '("a" "b")))
  (should (equal (a2ui--child-ids
                  (a2ui--normalize-component
                   "v0.9"
                   (a2ui-json-parse "{\"id\":\"c\",\"component\":\"Column\",\"children\":[\"a\",\"b\"]}"))
                  "children")
                 '("a" "b")))
  (should (equal (a2ui--child-ids
                  (a2ui--normalize-component
                   "v0.9"
                   (a2ui-json-parse "{\"id\":\"c\",\"component\":\"Column\",\"children\":{\"array\":[\"a\"]}}"))
                  "children")
                 '("a"))))

(ert-deftest a2ui-child-template ()
  (should (equal (a2ui--child-template
                  (a2ui--normalize-component
                   "v0.8"
                   (a2ui-json-parse "{\"id\":\"l\",\"component\":{\"List\":{\"children\":{\"template\":{\"componentId\":\"item\",\"dataBinding\":\"/items\"}}}}}"))
                  "children")
                 '("item" . "/items")))
  (should (equal (a2ui--child-template
                  (a2ui--normalize-component
                   "v0.9"
                   (a2ui-json-parse "{\"id\":\"l\",\"component\":\"List\",\"children\":{\"componentId\":\"item\",\"path\":\"/items\"}}"))
                  "children")
                 '("item" . "/items"))))

;;; Surface state machine

(ert-deftest a2ui-create-surface ()
  (let* ((conn (a2ui-test--conn))
         (result (a2ui-handle-message
                  conn
                  (a2ui-json-parse "{\"createSurface\":{\"surfaceId\":\"s1\",\"catalogId\":\"cat\",\"sendDataModel\":true}}"))))
    (should (plist-get result :surface))
    (should (equal (a2ui--surface-id (a2ui--surface-get conn "s1")) "s1"))
    (should (equal (a2ui--surface-catalog-id (a2ui--surface-get conn "s1")) "cat"))
    (should (a2ui--surface-send-data-model (a2ui--surface-get conn "s1")))
    (should (equal (a2ui--connection-surface-order conn) '("s1")))))

(ert-deftest a2ui-duplicate-create-is-integrity-error ()
  (let* ((conn (a2ui-test--conn))
         (message (a2ui-json-parse "{\"createSurface\":{\"surfaceId\":\"dup\",\"catalogId\":\"cat\"}}"))
         (errors nil))
    (a2ui-handle-message conn message)
    (let ((a2ui-on-error-functions
           (list (lambda (_conn plist) (push (plist-get plist :code) errors)))))
      (a2ui-handle-message conn message))
    (should (equal errors '("INTEGRITY_ERROR")))))

(ert-deftest a2ui-update-components-before-create-is-progressive ()
  (let* ((conn (a2ui-test--conn))
         (result (a2ui-handle-message
                  conn
                  (a2ui-json-parse "{\"updateComponents\":{\"surfaceId\":\"early\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"hi\"}]}}"))))
    (should (plist-get result :surface))
    (should (a2ui--surface-pending (a2ui--surface-get conn "early")))
    (should (equal (a2ui--node-type
                    (gethash "root"
                             (a2ui--surface-components (a2ui--surface-get conn "early"))))
                   "Text"))))

(ert-deftest a2ui-update-components-merges-and-marks-dirty ()
  (let ((conn (a2ui-test--conn)))
    (a2ui-handle-message conn (a2ui-json-parse
                               "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"))
    (a2ui-handle-message conn (a2ui-json-parse
                               "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"a\",\"component\":\"Text\",\"text\":\"one\"},{\"id\":\"b\",\"component\":\"Text\",\"text\":\"two\"}]}}"))
    (let ((result (a2ui-handle-message
                   conn
                   (a2ui-json-parse
                    "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"a\",\"component\":\"Text\",\"text\":\"changed\"}]}}"))))
      (should (equal (plist-get result :dirty) '("a")))
      (should (equal (a2ui--node-prop
                      (gethash "a"
                               (a2ui--surface-components (a2ui--surface-get conn "s")))
                      "text")
                     '(:lit "changed")))
      (should (gethash "b"
                       (a2ui--surface-components (a2ui--surface-get conn "s")))))))

(ert-deftest a2ui-same-components-twice-is-idempotent ()
  (let* ((conn (a2ui-test--conn))
         (message (a2ui-json-parse
                   "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"a\",\"component\":\"Text\",\"text\":\"one\"}]}}")))
    (a2ui-handle-message conn (a2ui-json-parse
                               "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"))
    (a2ui-handle-message conn message)
    (should-not (plist-get (a2ui-handle-message conn message) :dirty))))

(ert-deftest a2ui-v08-begin-rendering-sets-root ()
  (let ((conn (a2ui-test--conn)))
    (a2ui-handle-message conn (a2ui-json-parse
                               "{\"surfaceUpdate\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":{\"Text\":{\"text\":\"hi\"}}}]}}"))
    (a2ui-handle-message conn (a2ui-json-parse
                               "{\"beginRendering\":{\"surfaceId\":\"s\",\"root\":\"root\"}}"))
    (should (equal (a2ui--surface-root (a2ui--surface-get conn "s")) "root"))
    (should (equal (a2ui--surface-version (a2ui--surface-get conn "s")) "v0.8"))))

(ert-deftest a2ui-delete-surface ()
  (let ((conn (a2ui-test--conn)))
    (a2ui-handle-message conn (a2ui-json-parse
                               "{\"createSurface\":{\"surfaceId\":\"gone\",\"catalogId\":\"c\"}}"))
    (should (equal (plist-get (a2ui-handle-message
                               conn (a2ui-json-parse
                                     "{\"deleteSurface\":{\"surfaceId\":\"gone\"}}"))
                              :removed)
                   "gone"))
    (should-not (a2ui--surface-get conn "gone"))
    (should-not (a2ui--connection-surface-order conn))))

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

(ert-deftest a2ui-v09-data-update-applies ()
  (let ((conn (a2ui-test--conn)))
    (a2ui-handle-message conn (a2ui-json-parse
                               "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"))
    (let ((result (a2ui-handle-message
                   conn
                   (a2ui-json-parse
                    "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/email\",\"value\":\"a@b\"}}"))))
      (should (equal (a2ui--surface-data (a2ui--surface-get conn "s"))
                     (a2ui-json-parse "{\"email\":\"a@b\"}")))
      (should (plist-get result :data-changed)))))

;;; Value resolution

(ert-deftest a2ui-resolve-literal-and-raw ()
  (should (equal (a2ui-resolve-value '(:lit "x")) "x"))
  (should (equal (a2ui-resolve-value '(:lit 3)) 3))
  (should (equal (a2ui-resolve-value (list :raw (a2ui-json-parse "[1,2]")))
                 (a2ui-json-parse "[1,2]")))
  (should (equal (a2ui-resolve-value "raw-string") "raw-string")))

(ert-deftest a2ui-resolve-absolute-path ()
  (let ((surface (a2ui-test--surface (a2ui-json-parse "{\"user\":{\"name\":\"Bob\"}}"))))
    (should (equal (a2ui-resolve-value '(:path "/user/name") nil surface) "Bob"))
    (should-not (a2ui-resolve-value '(:path "/nope") nil surface))))

(ert-deftest a2ui-resolve-relative-path-with-context ()
  (let ((surface (a2ui-test--surface
                  (a2ui-json-parse "{\"items\":[{\"name\":\"A\"},{\"name\":\"B\"}]}"))))
    (should (equal (a2ui-resolve-value '(:path "name") "/items/1" surface) "B"))
    (should (equal (a2ui-resolve-value '(:path "/items/0/name") "/items/1" surface) "A"))))

(ert-deftest a2ui-resolve-index ()
  (let ((surface (a2ui-test--surface nil)))
    (should (equal (a2ui-resolve-value '(:call "@index" nil) "/items/2" surface) 2))
    (should-not (a2ui-resolve-value '(:call "@index" nil) "/items" surface))))

(ert-deftest a2ui-resolve-predicates ()
  (let ((surface (a2ui-test--surface
                  (a2ui-json-parse "{\"email\":\"a@b.co\",\"empty\":\"\"}"))))
    (should (a2ui-resolve-value
             (list :call "required" (list (cons "value" '(:path "/email"))))
             nil surface))
    (should-not (a2ui-resolve-value
                 (list :call "required" (list (cons "value" '(:path "/empty"))))
                 nil surface))
    (should (a2ui-resolve-value
             (list :call "email" (list (cons "value" '(:path "/email"))))
             nil surface))
    (should (= (a2ui-resolve-value
                (list :call "length" (list (cons "value" '(:path "/email"))))
                nil surface)
               6))))

(ert-deftest a2ui-resolve-unknown-function-reports ()
  (let* ((surface (a2ui-test--surface nil))
         (errors nil)
         (a2ui-on-error-functions
          (list (lambda (_conn plist) (push (plist-get plist :code) errors)))))
    (should-not (a2ui-resolve-value '(:call "noSuchFunction" nil) nil surface))
    (should (equal errors '("UNKNOWN_FUNCTION")))))

(ert-deftest a2ui-resolve-validation-result-object ()
  (let ((surface (a2ui-test--surface nil)))
    (should (eq (a2ui-resolve-value
                 (list :raw (a2ui-json-parse "{\"valid\":true,\"message\":\"ok\"}"))
                 nil surface)
                t))))

(ert-deftest a2ui-bindings-referencing ()
  (let* ((conn (a2ui-test--conn))
         (surface (a2ui--surface-ensure conn "s" "v1.0")))
    (a2ui--surface-set-components
     surface
     (a2ui-json-parse "[{\"id\":\"t\",\"component\":\"Text\",\"text\":{\"path\":\"/user/name\"}},{\"id\":\"u\",\"component\":\"Text\",\"text\":{\"path\":\"/other\"}}]")
     "v0.9")
    (should (equal (a2ui-bindings-referencing surface "/user/name") '("t")))
    (should (equal (a2ui-bindings-referencing surface "/user") '("t")))
    (should (equal (a2ui-bindings-referencing surface "/nothing") nil))))

(ert-deftest a2ui-set-data-value ()
  (let ((surface (a2ui-test--surface nil)))
    (should (a2ui-set-data-value "/a/b" 5 surface))
    (should (equal (a2ui--surface-data surface) (a2ui-json-parse "{\"a\":{\"b\":5}}")))
    (should-not (a2ui-set-data-value "/a/b" 5 surface))))

(ert-deftest a2ui-surface-revision-tracks-changes ()
  (let* ((conn (a2ui-test--conn))
         (surface (a2ui--surface-ensure conn "s" "v1.0"))
         (start (a2ui--surface-revision surface)))
    (a2ui--surface-touch surface)
    (should (= (a2ui--surface-revision surface) (1+ start)))
    (a2ui--surface-set-components
     surface
     (a2ui-json-parse "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"hi\"}]")
     "v1.0")
    (should (= (a2ui--surface-revision surface) (+ start 2)))
    (a2ui--surface-apply-ops surface (list (list 'set "/x" 1)))
    (should (= (a2ui--surface-revision surface) (+ start 3)))))

(ert-deftest a2ui-node-accessors-resolve-values ()
  (let* ((node (a2ui--normalize-component
                "v1.0"
                (a2ui-json-parse
                 "{\"id\":\"t\",\"component\":\"Text\",\"text\":{\"path\":\"/name\"},\"n\":5}")))
         (surface (a2ui-test--surface (a2ui-json-parse "{\"name\":\"Ada\"}"))))
    (should (equal (a2ui-node-prop node "text") '(:path "/name")))
    (should (equal (a2ui-node-value node "text" nil surface) "Ada"))
    (should (equal (a2ui-node-string node "n" nil surface) "5"))
    (should-not (a2ui-node-string node "missing" nil surface))))

(ert-deftest a2ui-write-value-touches-and-requests-redraw ()
  (let* ((surface (a2ui-test--surface nil))
         (asked nil)
         (a2ui--request-redraw-function (lambda (s) (setq asked s))))
    (should (a2ui-write-value "/name" "Ada" surface))
    (should (eq asked surface))
    (should (= (a2ui--surface-revision surface) 1))
    (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/name") "Ada"))
    (should-not (a2ui-write-value "/name" "Ada" surface))
    (should (= (a2ui--surface-revision surface) 1))))

(ert-deftest a2ui-write-value-synchronous-and-deferred ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":{\"path\":\"/name\"}}]"
                  "{\"name\":\"old\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (let* ((asked nil)
             (calls 0)
             (a2ui--request-redraw-function
              (lambda (s)
                (setq calls (1+ calls) asked s)
                (a2ui--request-redraw s))))
        (let ((a2ui--render-synchronously nil))
          (should (a2ui-write-value "/name" "new" surface))
          (should (= calls 1))
          (should (eq asked surface))
          (should (string-match-p "old" (buffer-string)))
          (should-not (string-match-p "new" (buffer-string)))
          (vui-flush-sync)
          (should (string-match-p "new" (buffer-string))))
        (let ((a2ui--render-synchronously t))
          (should (a2ui-write-value "/name" "sync" surface))
          (should (string-match-p "sync" (buffer-string)))
          (let ((before calls))
            (should-not (a2ui-write-value "/name" "sync" surface))
            (should (= calls before))))))))


;;; Component registry

(ert-deftest a2ui-register-and-list ()
  (unwind-protect
      (let ((renderer (lambda (&rest _) nil)))
        (a2ui-register-component "Probe" renderer)
        (should (member "Probe" (a2ui-list-components)))
        (should (eq (a2ui--component-renderer "Probe") renderer)))
    (a2ui-unregister-component "Probe"))
  (should-not (member "Probe" (a2ui-list-components))))

(ert-deftest a2ui-register-override-protection ()
  (unwind-protect
      (let ((first (lambda (&rest _) 'first))
            (second (lambda (&rest _) 'second)))
        (a2ui-register-component "Locked" first)
        (should-error (a2ui-register-component "Locked" second :override nil))
        (should (eq (a2ui--component-renderer "Locked") first))
        (a2ui-register-component "Locked" second)
        (should (eq (a2ui--component-renderer "Locked") second)))
    (a2ui-unregister-component "Locked")))

(ert-deftest a2ui-register-custom-catalog ()
  (unwind-protect
      (progn
        (a2ui-register-component "Widget" (lambda (&rest _) nil) :catalog "custom-cat")
        (should (member "Widget" (a2ui-list-components "custom-cat")))
        (should-not (member "Widget" (a2ui-list-components "standard")))
        (should (a2ui--component-renderer "Widget" '("custom-cat")))
        (should-not (a2ui--component-renderer "Widget")))
    (a2ui-unregister-component "Widget" "custom-cat")))

(ert-deftest a2ui-client-capabilities-shape ()
  (let* ((caps (a2ui-get-client-capabilities "v0.8"))
         (v08 (a2ui--jget caps "v0.8"))
         (ids (append (a2ui--jget v08 "supportedCatalogIds") nil)))
    (should (equal (mapcar #'car caps) '("v0.8")))
    (should (vectorp (a2ui--jget v08 "supportedCatalogIds")))
    (should (member "https://a2ui.org/specification/v0_8/standard_catalog_definition.json"
                    ids))))

(ert-deftest a2ui-client-capabilities-all-versions ()
  ;; R31: the v1.0 entry is keyed by the wire string "1.0".
  (should (equal (sort (mapcar #'car (a2ui-get-client-capabilities)) #'string<)
                 '("1.0" "v0.8" "v0.9" "v0.9.1"))))

(ert-deftest a2ui-client-capabilities-inline-catalog ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "Sig" (lambda (&rest _) nil) :catalog "sigcat"
         :schema (a2ui-json-parse "{\"type\":\"object\",\"properties\":{\"penColor\":{\"type\":\"string\"}}}"))
        (let* ((caps (a2ui-get-client-capabilities "v1.0"))
               (v10 (a2ui--jget caps "1.0"))
               (inline (a2ui--jget v10 "inlineCatalogs"))
               (catalog (seq-find
                         (lambda (entry)
                           (equal (a2ui--jget entry "catalogId") "sigcat"))
                         (append inline nil)))
               (ids (append (a2ui--jget v10 "supportedCatalogIds") nil)))
          (should (member "sigcat" ids))
          (should (equal (a2ui--jget catalog "catalogId") "sigcat"))
          (should (a2ui--jget (a2ui--jget (a2ui--jget catalog "components") "Sig")
                              "type"))
          (should (equal (plist-get (gethash (cons "sigcat" "Sig") a2ui--registry)
                                    :schema)
                         (a2ui-json-parse "{\"type\":\"object\",\"properties\":{\"penColor\":{\"type\":\"string\"}}}")))))
    (a2ui-unregister-component "Sig" "sigcat")))

(ert-deftest a2ui-standard-catalog-ids-cover-versions ()
  (dolist (version '("v0.8" "v0.9" "v0.9.1" "v1.0"))
    (should (cdr (assoc version a2ui-standard-catalog-ids)))))

;;; Actions

(ert-deftest a2ui-action-envelope-v08 ()
  (let* ((payload (a2ui-json-parse "{\"name\":\"sign_in\",\"surfaceId\":\"s\",\"sourceComponentId\":\"btn\",\"context\":{\"email\":\"a@b\"}}"))
         (envelope (a2ui--action-envelope "v0.8" payload))
         (body (a2ui--jget envelope "userAction")))
    (should (a2ui--jhas envelope "userAction"))
    (should-not (a2ui--jhas envelope "action"))
    (should (equal (a2ui--jget body "name") "sign_in"))
    (should (equal (a2ui--jget body "sourceComponentId") "btn"))
    (should (stringp (a2ui--jget body "timestamp")))
    (should (a2ui--jhas body "context"))))

(ert-deftest a2ui-action-envelope-v09-and-v10 ()
  (dolist (version '("v0.9" "v0.9.1" "v1.0"))
    (let* ((payload (a2ui-json-parse "{\"name\":\"sign_in\",\"surfaceId\":\"s\",\"sourceComponentId\":\"btn\",\"context\":{}}"))
           (envelope (a2ui--action-envelope version payload)))
      (should (a2ui--jhas envelope "action"))
      (should-not (a2ui--jhas envelope "userAction"))
      (should (equal (a2ui--jget (a2ui--jget envelope "action") "name") "sign_in")))))

(ert-deftest a2ui-action-context-array-form ()
  (let ((surface (a2ui-test--surface (a2ui-json-parse "{\"email\":\"a@b\"}"))))
    (should (equal (a2ui--action-context
                    (a2ui-json-parse "[{\"key\":\"email\",\"value\":{\"path\":\"/email\"}},{\"key\":\"static\",\"value\":\"x\"}]")
                    nil surface)
                   (a2ui-json-parse "{\"email\":\"a@b\",\"static\":\"x\"}")))))

(ert-deftest a2ui-action-context-object-form ()
  (let ((surface (a2ui-test--surface (a2ui-json-parse "{\"email\":\"a@b\"}"))))
    (should (equal (a2ui--action-context
                    (a2ui-json-parse "{\"email\":{\"path\":\"/email\"}}")
                    nil surface)
                   (a2ui-json-parse "{\"email\":\"a@b\"}")))))

(ert-deftest a2ui-dispatch-action-sends-envelope ()
  (let* ((conn (a2ui-test--conn))
         (surface (a2ui--surface-ensure conn "s" "v0.9"))
         (sent nil)
         (a2ui--current-connection conn)
         (a2ui--current-surface surface))
    (setf (a2ui--connection-send conn)
          (lambda (envelope &optional _meta) (push envelope sent)))
    (let ((envelope (a2ui-dispatch-action "btn" "sign_in" (a2ui-json-parse "{\"email\":\"x\"}"))))
      (should (equal envelope (car sent)))
      (should (equal (a2ui--jget (a2ui--jget envelope "action") "sourceComponentId")
                     "btn")))))

(ert-deftest a2ui-dispatch-local-action-does-not-send ()
  (let* ((conn (a2ui-test--conn))
         (surface (a2ui--surface-ensure conn "s" "v0.9"))
         (sent nil)
         (called nil)
         (a2ui--current-connection conn)
         (a2ui--current-surface surface)
         (a2ui-local-action-functions
          (list (cons "noop" (lambda (_surface _context) (setq called t))))))
    (setf (a2ui--connection-send conn)
          (lambda (envelope &optional _meta) (push envelope sent)))
    (should-not (a2ui-dispatch-action "btn" "noop" nil))
    (should called)
    (should-not sent)))

(ert-deftest a2ui-format-timestamp-is-utc ()
  (should (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}T[0-9]\\{2\\}:[0-9]\\{2\\}:[0-9]\\{2\\}Z\\'"
                          (a2ui-format-timestamp))))

;;; Rendering skeleton

(defun a2ui-test--rendered (messages)
  "Return a buffer with a connection that applied MESSAGES."
  (let ((a2ui--render-synchronously t))
    (let* ((conn (a2ui-test--conn))
           (buffer (a2ui--buffer-create conn)))
      (dolist (message messages)
        (a2ui-apply-result conn (a2ui-handle-message conn (a2ui-json-parse message))))
      (a2ui--flush conn)
      buffer)))

(ert-deftest a2ui-render-registered-component ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "Probe" (lambda (node _context _surface)
                   (vui-text (format "probe:%s"
                                     (a2ui-node-string
                                      node "label" _context _surface)))))
        (let ((buffer (a2ui-test--rendered
                       '("{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"
                         "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Probe\",\"label\":\"hello\"}]}}"
                         "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/unused\",\"value\":1}}"
                         "{\"deleteSurface\":{\"surfaceId\":\"gone\"}}"))))
          (with-current-buffer buffer
            (should (string-match-p "probe:hello" (buffer-string)))
            (should (derived-mode-p 'a2ui-mode))
            (should (equal (a2ui--surface-effective-root
                            (a2ui--surface-get a2ui--current-connection "s"))
                           "root")))))
    (a2ui-unregister-component "Probe")))

(defun a2ui-test--error-count (connection code)
  "Return the number of logged errors CODE on CONNECTION."
  (seq-count (lambda (entry)
               (and (eq (nth 1 entry) 'error)
                    (equal (nth 2 entry) code)))
             (a2ui--connection-log connection)))

(ert-deftest a2ui-render-unknown-component-marker ()
  (let ((buffer (a2ui-test--rendered
                 '("{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"
                   "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"NoSuchWidget\"}]}}"))))
    (with-current-buffer buffer
      (should (string-match-p "unknown: NoSuchWidget (root)" (buffer-string))))))

(ert-deftest a2ui-render-unknown-component-reports-error-once ()
  (let ((buffer (a2ui-test--rendered
                 '("{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"
                   "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"NoSuchWidget\"}]}}")))
        (conn nil))
    (with-current-buffer buffer
      (setq conn a2ui--current-connection)
      (should (= (a2ui-test--error-count conn "UNKNOWN_COMPONENT") 1))
      (should (string-match-p "⚠ errors" (buffer-string)))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/x\",\"value\":1}}")
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/y\",\"value\":2}}")
      (vui-flush-sync)
      (should (= (a2ui-test--error-count conn "UNKNOWN_COMPONENT") 1))
      (should (string-match-p "unknown: NoSuchWidget (root)" (buffer-string))))))

(ert-deftest a2ui-render-throwing-plugin-reports-error-once ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "ThrowingProbe" (lambda (&rest _) (error "boom")))
        (let ((buffer (a2ui-test--rendered
                       '("{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"
                         "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"ThrowingProbe\"}]}}")))
              (conn nil))
          (with-current-buffer buffer
            (setq conn a2ui--current-connection)
            (should (= (a2ui-test--error-count conn "RENDER_ERROR") 1))
            (should (string-match-p "⟪error: ThrowingProbe⟫" (buffer-string)))
            (should (string-match-p "⚠ errors" (buffer-string)))
            (a2ui-test--apply
             conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/x\",\"value\":1}}")
            (a2ui-test--apply
             conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/y\",\"value\":2}}")
            (vui-flush-sync)
            (should (= (a2ui-test--error-count conn "RENDER_ERROR") 1)))))
    (a2ui-unregister-component "ThrowingProbe")))

(ert-deftest a2ui-render-new-error-after-healthy-reports-again ()
  (let ((buffer (a2ui-test--rendered
                 '("{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"
                   "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"NoSuchWidget\"}]}}")))
        (conn nil))
    (with-current-buffer buffer
      (setq conn a2ui--current-connection)
      (should (= (a2ui-test--error-count conn "UNKNOWN_COMPONENT") 1))
      (a2ui-test--apply
       conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"healthy\"}]}}")
      (should (string-match-p "healthy" (buffer-string)))
      (a2ui-test--apply
       conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"NoSuchWidget\"}]}}")
      (should (= (a2ui-test--error-count conn "UNKNOWN_COMPONENT") 2))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/x\",\"value\":1}}")
      (should (= (a2ui-test--error-count conn "UNKNOWN_COMPONENT") 2)))))

(ert-deftest a2ui-no-edit-guard ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"f\",\"t\"]},{\"id\":\"f\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/name\"}},{\"id\":\"t\",\"component\":\"Text\",\"text\":\"static\"}]"
                  "{\"name\":\"\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (derived-mode-p 'a2ui-mode))
      (goto-char (point-min))
      (should (search-forward "Name: " nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        (goto-char (car (a2ui-test--element-bounds field)))
        (insert "ok")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/name")
                       "ok")))
      (goto-char (point-max))
      (should-error (insert "x") :type 'text-read-only))))

;;; Regression tests for the R10 review findings

(ert-deftest a2ui-render-redraw-keeps-sibling-surface ()
  "Redrawing one surface must not delete the surface rendered after it."
  (unwind-protect
      (progn
        (a2ui-register-component
         "Probe" (lambda (node _context _surface)
                   (vui-text (format "probe:%s"
                                     (a2ui-node-string
                                      node "label" _context _surface)))))
        (let* ((conn (a2ui-test--conn))
               (buffer (a2ui--buffer-create conn)))
          (let ((a2ui--render-synchronously t))
            (dolist (message
                     '("{\"createSurface\":{\"surfaceId\":\"s1\",\"catalogId\":\"c\"}}"
                       "{\"updateComponents\":{\"surfaceId\":\"s1\",\"components\":[{\"id\":\"root\",\"component\":\"Probe\",\"label\":\"ONE\"}]}}"
                       "{\"createSurface\":{\"surfaceId\":\"s2\",\"catalogId\":\"c\"}}"
                       "{\"updateComponents\":{\"surfaceId\":\"s2\",\"components\":[{\"id\":\"root\",\"component\":\"Probe\",\"label\":\"TWO\"}]}}"))
              (a2ui-apply-result
               conn (a2ui-handle-message conn (a2ui-json-parse message))))
            (a2ui--flush conn)
            (with-current-buffer buffer
              (should (string-match-p "probe:ONE" (buffer-string)))
              (should (string-match-p "probe:TWO" (buffer-string)))
              (a2ui--redraw-surface (a2ui--surface-get conn "s1"))
              (should (string-match-p "probe:ONE" (buffer-string)))
              (should (string-match-p "probe:TWO" (buffer-string)))))))
    (a2ui-unregister-component "Probe")))

(ert-deftest a2ui-render-container-renders-child-nodes ()
  "Children inside a custom container render with their own VUI keys."
  (unwind-protect
      (progn
        ;; Not "Column": that name belongs to the standard catalog, and
        ;; unregistering it would delete the real renderer for later
        ;; tests in the suite.
        (a2ui-register-component
         "TestContainer" (lambda (node context _surface)
                           (apply #'vui-vstack
                                  (vui-text "col:")
                                  (a2ui-render-children
                                   node "children" context))))
        (a2ui-register-component
         "Probe" (lambda (node _context _surface)
                   (vui-text (format "probe:%s"
                                     (a2ui-node-string
                                      node "label" _context _surface)))))
        (let ((buffer (a2ui-test--rendered
                       '("{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"
                         "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"TestContainer\",\"children\":[\"c1\",\"c2\"]},{\"id\":\"c1\",\"component\":\"Probe\",\"label\":\"a\"},{\"id\":\"c2\",\"component\":\"Probe\",\"label\":\"b\"}]}}"))))
          (with-current-buffer buffer
            (should (string-match-p "col:" (buffer-string)))
            (goto-char (point-min))
            (should (search-forward "probe:a" nil t))
            (let ((key (vui-key-at (1- (point))))
                  (surface (a2ui--surface-get a2ui--current-connection "s")))
              ;; vui.el 1.4.0 has no key for plain text; check the
              ;; rendered instance registry there instead.
              (if key
                  (progn
                    (should (eq (car key) 'a2ui))
                    (should (equal (car (nth 3 key)) "c1")))
                (should (a2ui-test--key-for surface "c1" nil))))
            (goto-char (point-min))
            (should (search-forward "probe:b" nil t))
            (let ((key (vui-key-at (1- (point))))
                  (surface (a2ui--surface-get a2ui--current-connection "s")))
              (if key
                  (progn
                    (should (eq (car key) 'a2ui))
                    (should (equal (car (nth 3 key)) "c2")))
                (should (a2ui-test--key-for surface "c2" nil)))))))
    (a2ui-unregister-component "TestContainer")
    (a2ui-unregister-component "Probe")))

(ert-deftest a2ui-render-partial-redraw-keeps-field-live ()
  "Two rendered fields both stay live and typing in the second edits it."
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"f1\",\"f2\"]},{\"id\":\"f1\",\"component\":\"TextField\",\"label\":\"A\",\"value\":{\"path\":\"/a\"}},{\"id\":\"f2\",\"component\":\"TextField\",\"label\":\"B\",\"value\":{\"path\":\"/b\"}}]"
                  "{\"a\":\"one\",\"b\":\"\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "A: " nil t))
      (let* ((first (a2ui--field-at-p (point)))
             (first-key (and first (vui-element-get first :vui-key))))
        (should first)
        (should (equal (a2ui-test--field-value first-key) "one"))
        (goto-char (point-min))
        (should (search-forward "B: " nil t))
        (let* ((second (a2ui--field-at-p (point)))
               (second-key (vui-element-get second :vui-key)))
          (should second)
          (goto-char (car (a2ui-test--element-bounds second)))
          (insert "two")
          (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/b")
                         "two"))
          (should (equal (a2ui-test--field-value second-key) "two"))
          (should (equal (a2ui-test--field-value first-key) "one")))))))

;;; Incremental patching and focus

(defun a2ui-test--apply (connection message)
  "Apply and render MESSAGE on CONNECTION.
`a2ui-handle-message' only computes a result; the renderer applies it
through `a2ui-apply-result', so tests must do both.  The synchronous
binding is local to this call, so tests do not leak render state."
  (let ((a2ui--render-synchronously t))
    (a2ui-apply-result connection
                       (a2ui-handle-message
                        connection (a2ui-json-parse message)))))

(defun a2ui-test--register-probes ()
  "Register leaf and container probes returning vnodes."
  (a2ui-register-component
   "Probe" (lambda (node _context _surface)
             (vui-text (format "probe:%s"
                               (a2ui-node-string node "label" _context _surface)))))
  (a2ui-register-component
   "TestColumn" (lambda (node _context _surface)
                  (apply #'vui-vstack
                         (a2ui-render-children node "children" _context)))))

(ert-deftest a2ui-update-components-renders-changed-node ()
  (unwind-protect
      (progn
        (a2ui-test--register-probes)
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"TestColumn\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"Probe\",\"label\":\"one\"},{\"id\":\"b\",\"component\":\"Probe\",\"label\":\"two\"}]"))
               (conn (nth 0 result))
               (buffer (nth 1 result))
               (surface (nth 2 result)))
          (with-current-buffer buffer
            (should (string-match-p "probe:one" (buffer-string)))
            (should (string-match-p "probe:two" (buffer-string)))
            (a2ui-test--apply
             conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"a\",\"component\":\"Probe\",\"label\":\"ONE\"}]}}")
            (vui-flush-sync)
            (should (string-match-p "probe:ONE" (buffer-string)))
            (should (string-match-p "probe:two" (buffer-string)))
            (should (> (a2ui--surface-revision surface) 0)))))
    (a2ui-unregister-component "Probe")
    (a2ui-unregister-component "TestColumn")))

(ert-deftest a2ui-render-nested-component-update ()
  "Updating a nested leaf re-renders its new text."
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"mid\"]},{\"id\":\"mid\",\"component\":\"Column\",\"children\":[\"leaf\"]},{\"id\":\"leaf\",\"component\":\"Text\",\"text\":\"x\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "x" (buffer-string)))
      (a2ui-test--apply
       conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"leaf\",\"component\":\"Text\",\"text\":\"y\"}]}}")
      (vui-flush-sync)
      (should (string-match-p "y" (buffer-string)))
      (should-not (string-match-p "x" (buffer-string))))))

(ert-deftest a2ui-patch-restores-focus ()
  (unwind-protect
      (progn
        (a2ui-test--register-probes)
        (let* ((conn (a2ui-test--conn))
               (buffer (a2ui--buffer-create conn)))
          (a2ui-test--apply
           conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}")
          (a2ui-test--apply
           conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"TestColumn\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"Probe\",\"label\":\"one\"},{\"id\":\"b\",\"component\":\"Probe\",\"label\":\"two\"}]}}")
          (with-current-buffer buffer
            (goto-char (point-min))
            (should (search-forward "probe:two" nil t))
            (goto-char (match-beginning 0))
            (let ((before (point)))
              (a2ui-test--apply
               conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"a\",\"component\":\"Probe\",\"label\":\"ONE\"}]}}")
              (should (equal (point) before))))))
    (a2ui-unregister-component "Probe")
    (a2ui-unregister-component "TestColumn")))

(ert-deftest a2ui-data-update-patches-bound-nodes ()
  (unwind-protect
      (progn
        (a2ui-test--register-probes)
        (let* ((conn (a2ui-test--conn))
               (buffer (a2ui--buffer-create conn)))
          (a2ui-test--apply
           conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}")
          (a2ui-test--apply
           conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Probe\",\"label\":{\"path\":\"/greeting\"}}]}}")
          (with-current-buffer buffer
            (should (string-match-p "probe:nil" (buffer-string))))
          (a2ui-test--apply
           conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/\",\"value\":{\"greeting\":\"hello\"}}}")
          (with-current-buffer buffer
            (should (string-match-p "probe:hello" (buffer-string))))))
    (a2ui-unregister-component "Probe")
    (a2ui-unregister-component "TestColumn")))

(ert-deftest a2ui-data-update-reports-paths ()
  ;; This one inspects the result plist directly, so it must not use the
  ;; rendering helper.
  (let ((conn (a2ui-test--conn)))
    (a2ui-handle-message
     conn (a2ui-json-parse
           "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"))
    (should (equal (plist-get
                    (a2ui-handle-message
                     conn (a2ui-json-parse
                           "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/user/name\",\"value\":\"Bob\"}}"))
                    :paths)
                   '("/user/name")))))

(ert-deftest a2ui-render-shrinking-container-removes-child ()
  ;; Shrinking a container after one child was updated must drop the
  ;; removed child's text, and a full redraw must not resurrect it.
  (unwind-protect
      (progn
        (a2ui-test--register-probes)
        (let* ((conn (a2ui-test--conn))
               (buffer (a2ui--buffer-create conn)))
          (a2ui-test--apply
           conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}")
          (a2ui-test--apply
           conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"TestColumn\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"Probe\",\"label\":\"one\"},{\"id\":\"b\",\"component\":\"Probe\",\"label\":\"two\"}]}}")
          (with-current-buffer buffer
            (should (string-match-p "probe:one" (buffer-string)))
            (should (string-match-p "probe:two" (buffer-string)))
            ;; Patch the second child only.
            (a2ui-test--apply
             conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"b\",\"component\":\"Probe\",\"label\":\"TWO\"}]}}")
            (should (string-match-p "probe:TWO" (buffer-string)))
            ;; Shrink the container: the patched child must disappear.
            (a2ui-test--apply
             conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"TestColumn\",\"children\":[\"a\"]}]}}")
            (should (string-match-p "probe:one" (buffer-string)))
            (should-not (string-match-p "probe:TWO" (buffer-string)))
            (should-not (string-match-p "probe:two" (buffer-string)))
            (should (= (how-many "probe:" (point-min) (point-max)) 1))
            ;; A full redraw must not resurrect or duplicate anything.
            (a2ui--redraw-surface (a2ui--surface-get conn "s"))
            (should (string-match-p "probe:one" (buffer-string)))
            (should-not (string-match-p "probe:TWO" (buffer-string)))
            (should (= (how-many "probe:" (point-min) (point-max)) 1)))))
    (a2ui-unregister-component "Probe")
    (a2ui-unregister-component "TestColumn")))

(ert-deftest a2ui-parents-understand-explicit-child-lists ()
  ;; v0.8 wraps children as {"explicitList": [...]}; rendering and
  ;; shrinking such a container must follow the explicit list.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":{\"Column\":{\"children\":{\"explicitList\":[\"a\",\"b\"]}}}},{\"id\":\"a\",\"component\":{\"Text\":{\"text\":\"one\"}}},{\"id\":\"b\",\"component\":{\"Text\":{\"text\":\"two\"}}}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "one" (buffer-string)))
      (should (string-match-p "two" (buffer-string)))
      (a2ui-test--apply
       conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":{\"Column\":{\"children\":{\"explicitList\":[\"a\"]}}}}]}}")
      (vui-flush-sync)
      (should (string-match-p "one" (buffer-string)))
      (should-not (string-match-p "two" (buffer-string))))))

;;; Container widgets
;;
;; Task 11 registers the real `Text' component; this task's containers need
;; only a leaf that renders a resolved string, so the tests below use a local
;; probe instead of depending on a component a later task owns.

(a2ui-register-component
 "TestText"
 (lambda (node context surface)
   (vui-text (or (a2ui-node-string node "text" context surface) ""))))

(defun a2ui-test--render-surface (components-json &optional data-json)
  "Render a surface with COMPONENTS-JSON and optional DATA-JSON."
  (let ((a2ui--render-synchronously t))
    (let* ((conn (a2ui-test--conn))
           (buffer (a2ui--buffer-create conn)))
      (a2ui-test--apply conn
                        "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}")
      (when data-json
        (a2ui-test--apply conn
                          (format "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/\",\"value\":%s}}"
                                  data-json)))
      (a2ui-test--apply conn
                        (format "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":%s}}"
                                components-json))
      (list conn buffer (a2ui--surface-get conn "s")))))

(ert-deftest a2ui-vui-root-and-mode ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"hello\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (derived-mode-p 'vui-mode))
      (should (vui-get-instance buffer))
      (should (string-match-p "hello" (buffer-string))))))

(ert-deftest a2ui-vui-renderer-returns-vnode ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "VnodeProbe" (lambda (_node _context _surface)
                        (vui-text "probe-vnode" :face 'a2ui-body)))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"VnodeProbe\"}]"))
               (buffer (nth 1 result)))
          (with-current-buffer buffer
            (should (string-match-p "probe-vnode" (buffer-string))))))
    (a2ui-unregister-component "VnodeProbe")))

(ert-deftest a2ui-plugin-vnode-component-with-state ()
  (unwind-protect
      (progn
        (vui-defcomponent a2ui-test-counter ()
          :state ((count 0))
          :render
          (vui-button (format "count:%d" count)
                      :key 'inc
                      :on-click (lambda () (vui-set-state :count #'1+))))
        (a2ui-register-component
         "Counter" (lambda (_node _context _surface)
                     (vui-component 'a2ui-test-counter :key 'counter)))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"Counter\"}]"))
               (buffer (nth 1 result)))
          (with-current-buffer buffer
            (goto-char (point-min))
            (should (search-forward "count:0" nil t))
            (goto-char (match-beginning 0))
            (should (vui-activate (point)))
            (vui-flush-sync)
            (goto-char (point-min))
            (should (search-forward "count:1" nil t)))))
    (a2ui-unregister-component "Counter")))

(ert-deftest a2ui-plugin-children-helper-returns-vnodes ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "VnodeBox" (lambda (node context _surface)
                      (apply #'vui-vstack
                             (a2ui-render-children node "children" context))))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"VnodeBox\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"Text\",\"text\":\"A\"},{\"id\":\"b\",\"component\":\"Text\",\"text\":\"B\"}]"))
               (buffer (nth 1 result)))
          (with-current-buffer buffer
            (should (string-match-p "A" (buffer-string)))
            (should (string-match-p "B" (buffer-string))))))
    (a2ui-unregister-component "VnodeBox")))

(ert-deftest a2ui-plugin-renderer-returns-vnode-list ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "ListNode" (lambda (_node _context _surface)
                      (list (vui-text "first-node")
                            (vui-text "second-node"))))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"ListNode\"}]"))
               (buffer (nth 1 result)))
          (with-current-buffer buffer
            (should (string-match-p "first-node" (buffer-string)))
            (should (string-match-p "second-node" (buffer-string)))
            (should-not (string-match-p "⟪error" (buffer-string))))))
    (a2ui-unregister-component "ListNode")))

(ert-deftest a2ui-plugin-renderer-returns-nil ()
  (unwind-protect
      (progn
        (a2ui-register-component
         "NilNode" (lambda (_node _context _surface) nil))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"NilNode\"}]"))
               (buffer (nth 1 result)))
          (with-current-buffer buffer
            (should (string-match-p "── \\[s\\] ──" (buffer-string)))
            (should-not (string-match-p "⟪error" (buffer-string)))
            (should-not (string-match-p "unknown:" (buffer-string))))))
    (a2ui-unregister-component "NilNode")))

(ert-deftest a2ui-plugin-renderer-receives-context-and-surface ()
  (unwind-protect
      (let (calls)
        (a2ui-register-component
         "ArgumentSpy"
         (lambda (node context surface)
           (push (list (a2ui--node-id node) context surface) calls)
           (vui-text (format "ctx:%s" (or context "none")))))
        (let* ((result (a2ui-test--render-surface
                        "[{\"id\":\"root\",\"component\":\"List\",\"children\":{\"componentId\":\"spy\",\"path\":\"/items\"}},{\"id\":\"spy\",\"component\":\"ArgumentSpy\"}]"
                        "{\"items\":[\"A\",\"B\"]}"))
               (surface (nth 2 result))
               (contexts (mapcar #'cadr calls)))
          (should (member "/items/0" contexts))
          (should (member "/items/1" contexts))
          (should (seq-every-p (lambda (call)
                                 (eq (nth 2 call) surface))
                               calls))))
    (a2ui-unregister-component "ArgumentSpy")))

(ert-deftest a2ui-vui-renders-updated-surface-text ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"one\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result))
         (start (a2ui--surface-revision surface)))
    (with-current-buffer buffer
      (should (string-match-p "one" (buffer-string)))
      (a2ui-test--apply
       conn
       "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"two\"}]}}")
      (should (string-match-p "two" (buffer-string)))
      (should (> (a2ui--surface-revision surface) start)))))

(ert-deftest a2ui-widget-column-and-row ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"r1\",\"r2\"]},{\"id\":\"r1\",\"component\":\"Row\",\"children\":[\"t1\",\"t2\"]},{\"id\":\"r2\",\"component\":\"TestText\",\"text\":\"second\"},{\"id\":\"t1\",\"component\":\"TestText\",\"text\":\"left\"},{\"id\":\"t2\",\"component\":\"TestText\",\"text\":\"right\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "left" (buffer-string)))
      (should (string-match-p "left  right\\|left right" (buffer-string)))
      (should (string-match-p "second" (buffer-string))))))

(ert-deftest a2ui-widget-card-and-divider ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Card\",\"child\":\"inner\"},{\"id\":\"inner\",\"component\":\"Column\",\"children\":[\"t\",\"d\"]},{\"id\":\"t\",\"component\":\"TestText\",\"text\":\"inside\"},{\"id\":\"d\",\"component\":\"Divider\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "╭" (buffer-string)))
      (should (string-match-p "╰" (buffer-string)))
      (should (string-match-p "│.*inside\\|│[^\n]*\n[^\n]*inside"
                              (buffer-string)))
      (should (string-match-p "inside" (buffer-string)))
      ;; The Card's own border already matches a run of `─', so this
      ;; alone would not prove the Divider rendered.
      (should (string-match-p "─\\{5,\\}" (buffer-string)))))
  ;; A bare Divider must produce a run of `─' that no border can supply.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Divider\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "─\\{10,\\}" (buffer-string))))))

(ert-deftest a2ui-widget-list-template ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"List\",\"children\":{\"componentId\":\"item\",\"path\":\"/items\"}},{\"id\":\"item\",\"component\":\"TestText\",\"text\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"Alpha\"},{\"name\":\"Beta\"}]}"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "Alpha" (buffer-string)))
      (should (string-match-p "Beta" (buffer-string))))))

(ert-deftest a2ui-widget-list-v08-explicit ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":{\"Column\":{\"children\":{\"explicitList\":[\"one\",\"two\"]}}}},{\"id\":\"one\",\"component\":{\"TestText\":{\"text\":\"first\"}}},{\"id\":\"two\",\"component\":{\"TestText\":{\"text\":\"second\"}}}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "first" (buffer-string))))))

(ert-deftest a2ui-widget-tabs ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Tabs\",\"tabs\":[{\"title\":\"One\",\"child\":\"t1\"},{\"title\":\"Two\",\"child\":\"t2\"}]},{\"id\":\"t1\",\"component\":\"TestText\",\"text\":\"tab one body\"},{\"id\":\"t2\",\"component\":\"TestText\",\"text\":\"tab two body\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "One" (buffer-string)))
      (should (string-match-p "tab one body" (buffer-string)))
      (should-not (string-match-p "tab two body" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "Two" nil t))
      (should (vui-activate (match-beginning 0)))
      (vui-flush-sync)
      (should (string-match-p "tab two body" (buffer-string)))
      (should-not (string-match-p "tab one body" (buffer-string))))))

;; Moved here from Task 8 (ruling R9): this test needs a container that renders
;; children, and the only containers are registered in this task.

(ert-deftest a2ui-render-missing-component-marker ()
  (let ((buffer (a2ui-test--rendered
                 '("{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"
                   "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"nope\"]}]}}"))))
    (with-current-buffer buffer
      (should (string-match-p "missing: nope" (buffer-string))))))

(ert-deftest a2ui-widget-modal ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Modal\",\"trigger\":\"t1\",\"content\":\"t2\"},{\"id\":\"t1\",\"component\":\"TestText\",\"text\":\"open me\"},{\"id\":\"t2\",\"component\":\"TestText\",\"text\":\"modal body\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "Open" (buffer-string)))
      (should-not (string-match-p "modal body" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "Open" nil t))
      (should (vui-activate (match-beginning 0)))
      (vui-flush-sync)
      (should (string-match-p "modal body" (buffer-string))))))

(ert-deftest a2ui-widget-row-renders-templates ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Row\",\"children\":{\"componentId\":\"item\",\"path\":\"/items\"}},{\"id\":\"item\",\"component\":\"TestText\",\"text\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"Alpha\"},{\"name\":\"Beta\"}]}"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "Alpha  Beta" (buffer-string))))))

(ert-deftest a2ui-widget-card-and-tabs-child-shapes ()
  ;; `child', v1.0 `tabs' and v0.8 `tabItems' all reference children;
  ;; each shape must render its child, not just record a parent edge.
  (let* ((card (nth 1 (a2ui-test--render-surface
                       "[{\"id\":\"root\",\"component\":\"Card\",\"child\":\"inner\"},{\"id\":\"inner\",\"component\":\"Text\",\"text\":\"card inner\"}]")))
         (tabs10 (nth 1 (a2ui-test--render-surface
                         "[{\"id\":\"root\",\"component\":\"Tabs\",\"tabs\":[{\"title\":\"One\",\"child\":\"t1\"},{\"title\":\"Two\",\"child\":\"t2\"}]},{\"id\":\"t1\",\"component\":\"Text\",\"text\":\"tab one body\"},{\"id\":\"t2\",\"component\":\"Text\",\"text\":\"tab two body\"}]")))
         (conn (a2ui-test--conn))
         (tabs08 (a2ui--buffer-create conn)))
    (a2ui-test--apply
     conn "{\"version\":\"v0.8\",\"beginRendering\":{\"surfaceId\":\"s\",\"root\":\"root\"}}")
    (a2ui-test--apply
     conn "{\"version\":\"v0.8\",\"surfaceUpdate\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":{\"Tabs\":{\"tabItems\":[{\"title\":\"One\",\"child\":\"t1\"}]}}},{\"id\":\"t1\",\"component\":{\"Text\":{\"text\":\"tab v08 body\"}}}]}}")
    (with-current-buffer card
      (should (string-match-p "card inner" (buffer-string))))
    (with-current-buffer tabs10
      (should (string-match-p "One" (buffer-string)))
      (should (string-match-p "tab one body" (buffer-string)))
      (should-not (string-match-p "tab two body" (buffer-string))))
    (unwind-protect
        (with-current-buffer tabs08
          (should (string-match-p "One" (buffer-string)))
          (should (string-match-p "tab v08 body" (buffer-string))))
      (kill-buffer tabs08))))

(defconst a2ui-test--tabs-components
  "[{\"id\":\"root\",\"component\":\"Tabs\",\"tabs\":[{\"title\":\"One\",\"child\":\"t1\"},{\"title\":\"Two\",\"child\":\"t2\"}]},{\"id\":\"t1\",\"component\":\"Text\",\"text\":\"tab one body\"},{\"id\":\"t2\",\"component\":\"Text\",\"text\":\"tab two body\"}]"
  "Tabs surface used by state and recreate tests.")

(ert-deftest a2ui-widget-state-isolated-per-buffer ()
  ;; VUI component state is mounted per buffer, so two connections whose
  ;; surfaces are both named "s" must not share their active tab.
  (let* ((buffer-a (nth 1 (a2ui-test--render-surface
                           a2ui-test--tabs-components)))
         (buffer-b (nth 1 (a2ui-test--render-surface
                           a2ui-test--tabs-components))))
    (unwind-protect
        (progn
          (with-current-buffer buffer-a
            (goto-char (point-min))
            (should (search-forward "Two" nil t))
            (should (vui-activate (match-beginning 0)))
            (vui-flush-sync)
            (should (string-match-p "tab two body" (buffer-string)))
            (should-not (string-match-p "tab one body" (buffer-string))))
          (with-current-buffer buffer-b
            (should (string-match-p "tab one body" (buffer-string)))
            (should-not (string-match-p "tab two body" (buffer-string)))))
      (kill-buffer buffer-a)
      (kill-buffer buffer-b))))

(ert-deftest a2ui-render-surface-state-resets-after-recreate ()
  "A surface recreated with the same id must not inherit active-tab state."
  (let* ((result (a2ui-test--render-surface a2ui-test--tabs-components))
         (conn (nth 0 result))
         (buffer (nth 1 result)))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (goto-char (point-min))
            (should (search-forward "Two" nil t))
            (should (vui-activate (match-beginning 0)))
            (vui-flush-sync)
            (should (string-match-p "tab two body" (buffer-string)))
            ;; Delete and recreate with the same id on the same buffer.
            (a2ui-test--apply
             conn "{\"deleteSurface\":{\"surfaceId\":\"s\"}}")
            (vui-flush-sync)
            (should-not (a2ui--surface-get conn "s"))
            (a2ui-test--apply
             conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}")
            (a2ui-test--apply
             conn (format "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":%s}}"
                          a2ui-test--tabs-components))
            (vui-flush-sync)
            (should (string-match-p "tab one body" (buffer-string)))
            (should-not (string-match-p "tab two body" (buffer-string)))))
      (kill-buffer buffer))))

(ert-deftest a2ui-render-delete-surface-removes-output ()
  "Deleting a surface removes its rendered output and bookkeeping."
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"gone soon\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result)))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (should (string-match-p "gone soon" (buffer-string)))
            (a2ui-test--apply
             conn "{\"deleteSurface\":{\"surfaceId\":\"s\"}}")
            (vui-flush-sync)
            (should-not (a2ui--surface-get conn "s"))
            (should-not (string-match-p "gone soon" (buffer-string)))))
      (kill-buffer buffer))))

;;; Display widgets

(ert-deftest a2ui-widget-text-variants ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"h\",\"b\",\"c\"]},{\"id\":\"h\",\"component\":\"Text\",\"text\":\"Title\",\"variant\":\"h2\"},{\"id\":\"b\",\"component\":\"Text\",\"text\":\"body text\"},{\"id\":\"c\",\"component\":\"Text\",\"text\":\"caption\",\"variant\":\"caption\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "Title" (buffer-string)))
      (goto-char (point-min))
      (search-forward "Title")
      (should (eq (get-text-property (1- (point)) 'face) 'a2ui-h2))
      (goto-char (point-min))
      (search-forward "caption")
      (should (eq (get-text-property (1- (point)) 'face) 'a2ui-caption)))))

(ert-deftest a2ui-widget-text-markdown-heading ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"### Sign in to your account\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "Sign in to your account" (buffer-string)))
      (should-not (string-match-p "###" (buffer-string)))
      (goto-char (point-min))
      (search-forward "Sign in")
      (should (eq (get-text-property (1- (point)) 'face) 'a2ui-h3)))))

(ert-deftest a2ui-widget-text-heading-level-clamp ()
  ;; Six hashes map to the deepest defined heading face and the marker
  ;; itself must never reach the buffer.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"###### Deep\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should-not (string-match-p "#" (buffer-string)))
      (goto-char (point-min))
      (search-forward "Deep")
      (should (eq (get-text-property (1- (point)) 'face) 'a2ui-h5)))))

(ert-deftest a2ui-widget-text-v08-usage-hint ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":{\"Text\":{\"text\":\"Heading\",\"usageHint\":\"h1\"}}}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "Heading")
      (should (eq (get-text-property (1- (point)) 'face) 'a2ui-h1)))))

(ert-deftest a2ui-widget-text-coerces-values ()
  ;; A non-string `text' must go through the shared coercion, not a
  ;; local `format', so numbers, booleans and null behave as elsewhere.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"n\",\"b\",\"z\"]},{\"id\":\"n\",\"component\":\"Text\",\"text\":{\"path\":\"/n\"}},{\"id\":\"b\",\"component\":\"Text\",\"text\":{\"path\":\"/b\"}},{\"id\":\"z\",\"component\":\"Text\",\"text\":{\"path\":\"/z\"}}]"
                  "{\"n\":42,\"b\":true,\"z\":null}"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "42" (buffer-string)))
      (should (string-match-p "true" (buffer-string)))
      (should-not (string-match-p "null" (buffer-string))))))

(ert-deftest a2ui-widget-media-placeholders ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"img\",\"icon\",\"audio\",\"video\"]},{\"id\":\"img\",\"component\":\"Image\",\"url\":\"http://x/y.png\",\"description\":\"A poster\"},{\"id\":\"icon\",\"component\":\"Icon\",\"name\":\"star\"},{\"id\":\"audio\",\"component\":\"AudioPlayer\",\"url\":\"http://x/a.mp3\"},{\"id\":\"video\",\"component\":\"Video\",\"url\":\"http://x/v.mp4\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "image: A poster" (buffer-string)))
      (should (string-match-p "icon: star" (buffer-string)))
      (should (string-match-p "audio: http://x/a.mp3" (buffer-string)))
      (should (string-match-p "video: http://x/v.mp4" (buffer-string))))))

;;; Extension catalog

(ert-deftest a2ui-widget-extensions ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"badge\",\"progress\",\"code\"]},{\"id\":\"badge\",\"component\":\"Badge\",\"text\":\"NEW\"},{\"id\":\"progress\",\"component\":\"Progress\",\"value\":40,\"maxValue\":100},{\"id\":\"code\",\"component\":\"CodeBlock\",\"code\":\"(message \\\"hi\\\")\",\"language\":\"elisp\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "NEW" (buffer-string)))
      (should (string-match-p "40%" (buffer-string)))
      (should (string-match-p "(message" (buffer-string))))))

(ert-deftest a2ui-widget-extensions-catalog-isolation ()
  ;; Extensions are a separate catalog: they must not appear in the
  ;; standard catalog.  OrgView and DiffView carry schemas, so the
  ;; extension catalog is advertised as an inline catalog; the
  ;; schema-less extensions are not included in its definition.
  (dolist (name '("Badge" "Progress" "CodeBlock" "OrgView" "DiffView"))
    (should (member name (a2ui-list-components a2ui-catalog-extensions)))
    (should-not (member name (a2ui-list-components a2ui-catalog-standard))))
  (dolist (name '("Text" "Icon" "Image" "AudioPlayer" "Video"))
    (should (member name (a2ui-list-components))))
  (should (member a2ui-catalog-extensions (a2ui--inline-catalog-names)))
  (let* ((catalog (seq-find
                   (lambda (entry)
                     (equal (a2ui--jget entry "catalogId")
                            a2ui-catalog-extensions))
                   (append (a2ui--inline-catalogs) nil)))
         (components (a2ui--jget catalog "components")))
    (should (a2ui--jget components "OrgView"))
    (should (a2ui--jget components "DiffView"))
    (dolist (name '("Badge" "Progress" "CodeBlock"))
      (should-not (a2ui--jget components name)))))

(ert-deftest a2ui-widget-progress-edge-values ()
  ;; A zero maximum must not divide by zero, and out-of-range values
  ;; clamp to an empty or a full bar.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"z\",\"over\",\"neg\"]},{\"id\":\"z\",\"component\":\"Progress\",\"value\":5,\"maxValue\":0},{\"id\":\"over\",\"component\":\"Progress\",\"value\":250,\"maxValue\":100},{\"id\":\"neg\",\"component\":\"Progress\",\"value\":-5,\"maxValue\":100}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p
               (concat "\\[" (make-string 20 ?░) "\\] 0%")
               (buffer-string)))
      (should (string-match-p
               (concat "\\[" (make-string 20 ?█) "\\] 100%")
               (buffer-string)))
      (goto-char (point-min))
      (should (= 2 (how-many " 0%"))))))

(ert-deftest a2ui-widget-progress-faces ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Progress\",\"value\":40,\"maxValue\":100}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p
               (concat "\\[" (make-string 8 ?█) (make-string 12 ?░)
                       "\\] 40%")
               (buffer-string)))
      (goto-char (point-min))
      (search-forward "█")
      (should (eq (get-text-property (1- (point)) 'face)
                  'a2ui-progress-filled))
      (goto-char (point-min))
      (search-forward "░")
      (should (eq (get-text-property (1- (point)) 'face)
                  'a2ui-progress-empty)))))

(ert-deftest a2ui-vui-codeblock-keeps-token-faces ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CodeBlock\",\"code\":\"(defun f () 1)\",\"language\":\"emacs-lisp\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "(defun f () 1)" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "defun" nil t))
      (should (facep (get-text-property (match-beginning 0) 'face))))))

(ert-deftest a2ui-widget-codeblock-syntax-faces ()
  ;; Highlighting is delegated to vui-modes; faces come from font-lock
  ;; in the resolved major mode.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CodeBlock\",\"code\":\"(message \\\"hi\\\")\",\"language\":\"elisp\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "(message")
      (should-not (eq (get-text-property (1- (point)) 'face) 'a2ui-code))
      (goto-char (point-min))
      (search-forward "\"hi\"")
      (should (eq (get-text-property (1- (point)) 'face)
                  'font-lock-string-face)))))

(ert-deftest a2ui-widget-codeblock-unknown-language ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CodeBlock\",\"code\":\"plain text\",\"language\":\"cobol\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "plain text" (buffer-string)))
      (should-not (string-match-p "⟪error" (buffer-string)))
      (goto-char (point-min))
      (search-forward "plain")
      (should-not (eq (get-text-property (1- (point)) 'face) 'a2ui-code)))))

(ert-deftest a2ui-widget-null-properties-use-defaults ()
  ;; `a2ui--string' maps JSON null to "", so a null variant must not
  ;; shadow the v0.8 usage hint, and a null maxValue must not turn a
  ;; progress bar into a division.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"t\",\"p\"]},{\"id\":\"t\",\"component\":\"Text\",\"text\":\"Hinted\",\"variant\":{\"path\":\"/variant\"},\"usageHint\":\"h2\"},{\"id\":\"p\",\"component\":\"Progress\",\"value\":50,\"maxValue\":null}]"
                  "{\"variant\":null}"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "Hinted")
      (should (eq (get-text-property (1- (point)) 'face) 'a2ui-h2))
      (should (string-match-p
               (concat "\\[" (make-string 10 ?█) (make-string 10 ?░)
                       "\\] 50%")
               (buffer-string))))))

;;; Mode widgets

(ert-deftest a2ui-widget-vui-modes-dependency ()
  (require 'vui-modes)
  (should (fboundp 'vui-modes-org-view))
  (should (boundp 'vui-modes-org-view-map))
  (should (fboundp 'vui-mode-propertize)))

(defun a2ui-test--org-view-surface (text)
  "Render a surface with a single OrgView holding TEXT."
  (a2ui-test--render-surface
   (format "[{\"id\":\"root\",\"component\":\"OrgView\",\"text\":%s}]"
           (a2ui-json-serialize text))))

(ert-deftest a2ui-widget-org-view-renders-highlighted-org ()
  (let* ((result (a2ui-test--org-view-surface
                  "* Heading\nbody\n** Sub\nsub body"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "\\* Heading" (buffer-string)))
      (should (string-match-p "body" (buffer-string)))
      (goto-char (point-min))
      (search-forward "* Heading")
      (should (memq 'org-level-1
                    (ensure-list (get-text-property (match-beginning 0)
                                                    'face))))
      (goto-char (point-min))
      (search-forward "** Sub")
      (should (memq 'org-level-2
                    (ensure-list (get-text-property (match-beginning 0)
                                                    'face)))))))

(ert-deftest a2ui-widget-org-view-renders-data-model-binding ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"OrgView\",\"text\":{\"path\":\"/doc\"}}]"
                  "{\"doc\":\"* Bound Heading\\nbound body\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "Bound Heading" (buffer-string)))
      (a2ui-write-value "/doc" "* Updated Heading\nupdated body" surface)
      (vui-flush-sync)
      (should (string-match-p "Updated Heading" (buffer-string)))
      (should-not (string-match-p "Bound Heading" (buffer-string))))))

(ert-deftest a2ui-widget-org-view-validates-required-text ()
  (let* ((conn (a2ui-test--conn))
         (buffer (a2ui--buffer-create conn)))
    (a2ui-test--apply
     conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"root\":\"root\"}}")
    (a2ui-test--apply
     conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"OrgView\"}]}}")
    (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                   "VALIDATION_ERROR"))
    (with-current-buffer buffer
      (should (string-match-p "invalid: root (OrgView)" (buffer-string))))))

(ert-deftest a2ui-widget-org-view-annotates-headings-and-body ()
  (let* ((result (a2ui-test--org-view-surface
                  "pre\n* One\nbody one\n** Sub\nsub body"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "pre")
      (should-not (get-text-property (match-beginning 0)
                                     'vui-modes-org-path))
      (goto-char (point-min))
      (search-forward "* One")
      (should (equal (get-text-property (match-beginning 0)
                                        'vui-modes-org-path)
                     '(0)))
      (should (= (get-text-property (match-beginning 0)
                                    'vui-modes-org-heading)
                 1))
      (goto-char (point-min))
      (search-forward "body one")
      (should (equal (get-text-property (match-beginning 0)
                                        'vui-modes-org-path)
                     '(0)))
      (should-not (get-text-property (match-beginning 0)
                                     'vui-modes-org-heading))
      (goto-char (point-min))
      (search-forward "** Sub")
      (should (equal (get-text-property (match-beginning 0)
                                        'vui-modes-org-path)
                     '(0 0)))
      (should (= (get-text-property (match-beginning 0)
                                    'vui-modes-org-heading)
                 2)))))

(ert-deftest a2ui-widget-org-view-folds-heading-with-tab ()
  (let* ((result (a2ui-test--org-view-surface
                  "intro\n* One\nbody one\n* Two\nbody two"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (let ((before (a2ui--surface-data surface))
            (dispatched nil))
        (goto-char (point-min))
        (search-forward "* One")
        (goto-char (match-beginning 0))
        (cl-letf (((symbol-function 'a2ui-dispatch-action)
                   (lambda (&rest _)
                     (setq dispatched t)
                     nil)))
          (call-interactively (key-binding (kbd "TAB")))
          (vui-flush-sync))
        (should (string-match-p "intro" (buffer-string)))
        (should (string-match-p "\\* One …" (buffer-string)))
        (should-not (string-match-p "body one" (buffer-string)))
        (should (string-match-p "body two" (buffer-string)))
        (should-not dispatched)
        (should (equal (a2ui--surface-data surface) before))
        (goto-char (point-min))
        (search-forward "* One")
        (goto-char (match-beginning 0))
        (call-interactively (key-binding (kbd "TAB")))
        (vui-flush-sync)
        (should (string-match-p "body one" (buffer-string)))))))

(ert-deftest a2ui-widget-org-view-folds-nested-heading ()
  (let* ((result (a2ui-test--org-view-surface
                  "* One\nbody one\n** Sub\nsub body\n* Two\nbody two"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "** Sub")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "TAB")))
      (vui-flush-sync)
      (should (string-match-p "\\*\\* Sub …" (buffer-string)))
      (should-not (string-match-p "sub body" (buffer-string)))
      (should (string-match-p "body one" (buffer-string)))
      (goto-char (point-min))
      (search-forward "* One")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "TAB")))
      (vui-flush-sync)
      (should-not (string-match-p "\\*\\* Sub" (buffer-string)))
      (should-not (string-match-p "body one" (buffer-string))))))

(ert-deftest a2ui-widget-org-view-navigation-stays-in-widget ()
  (let* ((result (a2ui-test--render-surface
                  (format "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"OrgView\",\"text\":%s},{\"id\":\"b\",\"component\":\"OrgView\",\"text\":%s}]"
                          (a2ui-json-serialize
                           "* One\nbody\n** Sub\nsub body\n* Two\nbody two")
                          (a2ui-json-serialize
                           "* Next widget\nnext body"))))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "* One")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p
               "\\*\\* Sub"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position))))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p
               "\\* Two"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position))))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p
               "\\* Two"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position))))
      (call-interactively (key-binding (kbd "p")))
      (should (string-match-p
               "\\*\\* Sub"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position)))))))

(ert-deftest a2ui-widget-org-view-keymap-keeps-base-keys ()
  (let* ((result (a2ui-test--org-view-surface "* Heading\nbody"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "* Heading")
      (goto-char (match-beginning 0))
      (should (eq (key-binding (kbd "TAB")) 'vui-modes-org-view-toggle))
      (should (eq (key-binding (kbd "<tab>")) 'vui-modes-org-view-toggle))
      (should (eq (key-binding (kbd "n"))
                  'vui-modes-org-view-next-heading))
      (should (eq (key-binding (kbd "p"))
                  'vui-modes-org-view-prev-heading))
      (should (eq (key-binding (kbd "q")) 'vui-quit))
      (should (eq (key-binding (kbd "g")) 'a2ui--refresh-or-insert))
      (should-not (lookup-key (get-char-property (point) 'keymap)
                              (kbd "C-c"))))))

(ert-deftest a2ui-widget-org-view-empty-text-renders-nothing ()
  (let* ((result (a2ui-test--org-view-surface "  \n  "))
         (conn (nth 0 result))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (let ((text (string-trim
                   (buffer-substring-no-properties (point-min) (point-max)))))
        (should (equal text "── [s] ──"))
        (should-not (string-match-p "⟪error\\|invalid\\|unknown" text))))
    (should-not (seq-some (lambda (entry)
                            (eq (nth 1 entry) 'error))
                          (a2ui--connection-log conn)))
    (should-not (a2ui--connection-last-error conn))))

(ert-deftest a2ui-widget-org-view-works-without-org-modern ()
  (let* ((vui-modes-org-modern nil)
         (result (a2ui-test--org-view-surface
                  "* One\nbody one\n* Two\nbody two"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "\\* One" (buffer-string)))
      (goto-char (point-min))
      (search-forward "* One")
      (should (memq 'org-level-1
                    (ensure-list (get-text-property (match-beginning 0)
                                                    'face))))
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "TAB")))
      (vui-flush-sync)
      (should-not (string-match-p "body one" (buffer-string)))
      (should (string-match-p "body two" (buffer-string))))))

;;; DiffView

(defconst a2ui-test--diff
  "--- a/x
+++ b/x
@@ -1,2 +1,2 @@
-old
+new
 context"
  "Sample unified diff for DiffView tests.")

(defun a2ui-test--diff-view-surface (diff)
  "Render a surface with a single DiffView holding DIFF."
  (a2ui-test--render-surface
   (format "[{\"id\":\"root\",\"component\":\"DiffView\",\"diff\":%s}]"
           (a2ui-json-serialize diff))))

(ert-deftest a2ui-widget-diff-view-renders-highlighted-diff ()
  (let* ((result (a2ui-test--diff-view-surface a2ui-test--diff))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "@@ -1,2 \\+1,2 @@" (buffer-string)))
      (goto-char (point-min))
      (search-forward "new")
      (should (memq 'diff-added
                    (ensure-list (get-text-property (match-beginning 0) 'face))))
      (goto-char (point-min))
      (search-forward "old")
      (should (memq 'diff-removed
                    (ensure-list (get-text-property (match-beginning 0) 'face))))
      (goto-char (point-min))
      (search-forward "@@ -1,2")
      (should (get-text-property (match-beginning 0) 'vui-modes-diff-hunk))
      (should (= (get-text-property (match-beginning 0) 'vui-modes-diff-chunk)
                 0)))))

(ert-deftest a2ui-widget-diff-view-navigation-stays-in-widget ()
  (let* ((two-hunks "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n@@ -10 +10 @@\n-c\n+d")
         (result (a2ui-test--render-surface
                  (format "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"DiffView\",\"diff\":%s},{\"id\":\"b\",\"component\":\"DiffView\",\"diff\":%s}]"
                          (a2ui-json-serialize two-hunks)
                          (a2ui-json-serialize
                           "--- a/y\n+++ b/y\n@@ -1 +1 @@\n-e\n+f"))))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "@@ -1 +1 @@")
      (goto-char (match-beginning 0))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p
               "@@ -10 \\+10 @@"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position))))
      (call-interactively (key-binding (kbd "n")))
      (should (string-match-p
               "@@ -10 \\+10 @@"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position))))
      (call-interactively (key-binding (kbd "p")))
      (should (string-match-p
               "@@ -1 \\+1 @@"
               (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position)))))))

(ert-deftest a2ui-widget-diff-view-apply-is-read-only ()
  (let* ((result (a2ui-test--diff-view-surface a2ui-test--diff))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (let ((before (a2ui--surface-data surface))
            (dispatched nil))
        (goto-char (point-min))
        (search-forward "@@ -1,2")
        (goto-char (match-beginning 0))
        (cl-letf (((symbol-function 'a2ui-dispatch-action)
                   (lambda (&rest _)
                     (setq dispatched t)
                     nil)))
          (call-interactively (key-binding (kbd "a")))
          (vui-flush-sync))
        (should-not dispatched)
        (should (equal (a2ui--surface-data surface) before))
        (should (string-match-p "@@ -1,2" (buffer-string)))))))

(ert-deftest a2ui-widget-diff-view-keymap-keeps-base-keys ()
  (let* ((result (a2ui-test--diff-view-surface a2ui-test--diff))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "@@ -1,2")
      (goto-char (match-beginning 0))
      (should (eq (key-binding (kbd "n")) 'vui-modes-diff-next-hunk))
      (should (eq (key-binding (kbd "p")) 'vui-modes-diff-prev-hunk))
      (should (eq (key-binding (kbd "a")) 'vui-modes-diff-apply))
      (should (eq (key-binding (kbd "q")) 'vui-quit))
      (should (eq (key-binding (kbd "g")) 'a2ui--refresh-or-insert))
      (should-not (lookup-key (get-char-property (point) 'keymap)
                              (kbd "C-c"))))))

(ert-deftest a2ui-widget-diff-view-validates-required-diff ()
  (let* ((conn (a2ui-test--conn))
         (buffer (a2ui--buffer-create conn)))
    (a2ui-test--apply
     conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"root\":\"root\"}}")
    (a2ui-test--apply
     conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"DiffView\"}]}}")
    (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                   "VALIDATION_ERROR"))
    (with-current-buffer buffer
      (should (string-match-p "invalid: root (DiffView)" (buffer-string))))))

(ert-deftest a2ui-widget-diff-view-renders-data-model-binding ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"DiffView\",\"diff\":{\"path\":\"/d\"}}]"
                  "{\"d\":\"--- a/x\\n+++ b/x\\n@@ -1 +1 @@\\n-old\\n+new\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "\\+new" (buffer-string)))
      (a2ui-write-value "/d"
                        "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+updated"
                        surface)
      (vui-flush-sync)
      (should (string-match-p "\\+updated" (buffer-string)))
      (should-not (string-match-p "\\+new" (buffer-string))))))

(ert-deftest a2ui-widget-diff-view-empty-renders-nothing ()
  (let* ((result (a2ui-test--diff-view-surface "  \n  "))
         (conn (nth 0 result))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (let ((text (buffer-substring-no-properties (point-min) (point-max))))
        (should (equal text "── [s] ──"))
        (should-not (string-match-p "⟪error\\|invalid\\|unknown" text))))
    (should-not (seq-some (lambda (entry)
                            (eq (nth 1 entry) 'error))
                          (a2ui--connection-log conn)))
    (should-not (a2ui--connection-last-error conn))))

;;; Interactive widgets

(defun a2ui-test--field-value-end (field)
  "Return the position at the end of FIELD's current value."
  (+ (car (a2ui-test--element-bounds field))
     (length (or (a2ui-test--field-value (vui-element-get field :vui-key)) ""))))

(defun a2ui-test--log-text (&rest names)
  "Return the concatenated contents of the buffers NAMES."
  (mapconcat (lambda (name)
               (if (get-buffer name)
                   (with-current-buffer name (buffer-string))
                 ""))
             names "\n"))

(ert-deftest a2ui-vui-button-dispatches-action ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Button\",\"child\":\"label\",\"action\":{\"event\":{\"name\":\"sign_in\",\"context\":{\"email\":\"a@b\"}}}},{\"id\":\"label\",\"component\":\"Text\",\"text\":\"Sign In\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (sent nil))
    (with-current-buffer buffer
      (setf (a2ui--connection-send conn)
            (lambda (envelope &optional _meta) (push envelope sent)))
      (goto-char (point-min))
      (should (search-forward "Sign In" nil t))
      (goto-char (match-beginning 0))
      (should (vui-activate (point)))
      (should sent)
      (should (equal (a2ui--jget (a2ui--jget (car sent) "action") "name")
                     "sign_in")))))

(ert-deftest a2ui-widget-button-dispatches-action ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Button\",\"child\":\"label\",\"action\":{\"event\":{\"name\":\"sign_in\",\"context\":{\"email\":\"a@b\"}}}},{\"id\":\"label\",\"component\":\"Text\",\"text\":\"Sign In\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (sent nil))
    (with-current-buffer buffer
      (should (string-match-p "Sign In" (buffer-string)))
      (setf (a2ui--connection-send conn)
            (lambda (envelope &optional _meta) (push envelope sent)))
      (goto-char (point-min))
      (should (search-forward "Sign In" nil t))
      (should (vui-activate (match-beginning 0)))
      (should sent)
      (should (equal (a2ui--jget (a2ui--jget (car sent) "action") "name")
                     "sign_in")))))

(ert-deftest a2ui-widget-button-keeps-action-context ()
  ;; The dispatch argument must be the raw context object: passing the
  ;; IR form makes `a2ui--action-context' see a plist and drop every
  ;; key, so the server receives an empty context.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Button\",\"child\":\"label\",\"action\":{\"name\":\"go\",\"context\":{\"email\":\"a@b\",\"admin\":true}}},{\"id\":\"label\",\"component\":\"Text\",\"text\":\"Go\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (sent nil))
    (with-current-buffer buffer
      (setf (a2ui--connection-send conn)
            (lambda (envelope &optional _meta) (push envelope sent)))
      (goto-char (point-min))
      (should (search-forward "Go" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (equal (a2ui--jget (a2ui--jget (car sent) "action") "context")
                     '(("email" . "a@b") ("admin" . t)))))))

(ert-deftest a2ui-vui-text-field-writes-on-change ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"TextField\",\"label\":\"Email\",\"value\":{\"path\":\"/email\"}}]"
                  "{\"email\":\"\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Email: " nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        (goto-char (car (a2ui-test--element-bounds field)))
        (insert "hi")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/email")
                       "hi"))))))

(ert-deftest a2ui-vui-text-field-secret ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"TextField\",\"label\":\"Key\",\"variant\":\"obscured\",\"value\":{\"path\":\"/key\"}}]"
                  "{\"key\":\"\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Key: " nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        (should (vui-element-get field :secret))
        (goto-char (car (a2ui-test--element-bounds field)))
        (insert "s3cret")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/key")
                       "s3cret"))))))

(ert-deftest a2ui-widget-text-field-writes-data ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"TextField\",\"label\":\"Email\",\"value\":{\"path\":\"/email\"}}]"
                  "{\"email\":\"\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "Email" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "Email: " nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        (goto-char (car (a2ui-test--element-bounds field)))
        (insert "hi")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/email")
                       "hi"))))))

(ert-deftest a2ui-widget-text-field-accepts-typing ()
  ;; An empty value without :size makes a zero-width field, and the
  ;; first character then signals "Change in different fields".
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"TextField\",\"label\":\"\",\"value\":{\"path\":\"/name\"}}]"
                  "{\"name\":\"\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "\n" nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        (let ((bounds (a2ui-test--element-bounds field)))
          (should (>= (cdr bounds) (car bounds))))
        (goto-char (car (a2ui-test--element-bounds field)))
        (insert "a")
        (insert "b")
        (should (equal (a2ui-test--field-value (vui-element-get field :vui-key)) "ab"))
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/name")
                       "ab"))))))

(ert-deftest a2ui-widget-text-field-keeps-point-when-sibling-repaints ()
  ;; Typing updates the model while point stays in the field, so the
  ;; second keystroke lands in the same field.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"f\",\"g\"]},{\"id\":\"f\",\"component\":\"TextField\",\"label\":\"A\",\"value\":{\"path\":\"/a\"}},{\"id\":\"g\",\"component\":\"Text\",\"text\":{\"path\":\"/a\"}}]"
                  "{\"a\":\"\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "A: " nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        (goto-char (car (a2ui-test--element-bounds field)))
        (insert "a")
        (insert "b")
        (should (equal (a2ui-test--field-value (vui-element-get field :vui-key)) "ab"))
        (should (a2ui--field-at-p (point)))
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/a")
                       "ab"))))))

(ert-deftest a2ui-vui-checkbox-writes-data ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CheckBox\",\"label\":\"Agree\",\"value\":{\"path\":\"/agree\"}}]"
                  "{\"agree\":false}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "[ ]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (eq (a2ui--ptr-get (a2ui--surface-data surface) "/agree") t)))))

(ert-deftest a2ui-widget-checkbox-writes-data ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CheckBox\",\"label\":\"Agree\",\"value\":{\"path\":\"/agree\"}}]"
                  "{\"agree\":false}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "Agree" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "[ ]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (eq (a2ui--ptr-get (a2ui--surface-data surface) "/agree") t)))))

(ert-deftest a2ui-vui-choice-picker-writes-single-selection ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"ChoicePicker\",\"label\":\"Size\",\"value\":{\"path\":\"/size\"},\"options\":[{\"label\":\"Small\",\"value\":\"s\"},{\"label\":\"Large\",\"value\":\"l\"}]}]"
                  "{\"size\":\"s\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Small" nil t))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) "Large")))
        (should (vui-activate (match-beginning 0))))
      (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/size") "l")))))

(ert-deftest a2ui-widget-choice-picker-renders-options ()
  ;; A select shows the selected option; the rest live in the menu.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"ChoicePicker\",\"options\":[{\"label\":\"Small\",\"value\":\"s\"},{\"label\":\"Large\",\"value\":\"l\"}],\"value\":[]}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "Small" (buffer-string)))
      (should-not (string-match-p "invalid" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "[Small]" nil t))
      (should (vui-element-at (match-beginning 0))))))

(ert-deftest a2ui-vui-choice-picker-writes-multiple-selections ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"MultipleChoice\",\"selections\":{\"path\":\"/picked\"},\"maxAllowedSelections\":3,\"options\":[{\"label\":\"Red\",\"value\":\"r\"},{\"label\":\"Blue\",\"value\":\"b\"}]}]"
                  "{\"picked\":[]}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "[ ]" nil t))
      (should (search-forward "[ ]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (equal (append (a2ui--ptr-get (a2ui--surface-data surface)
                                             "/picked")
                             nil)
                     '("b"))))))

(ert-deftest a2ui-widget-choice-picker-multiple-choice ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"MultipleChoice\",\"selections\":{\"path\":\"/picked\"},\"maxAllowedSelections\":3,\"options\":[{\"label\":\"Red\",\"value\":\"r\"},{\"label\":\"Blue\",\"value\":\"b\"}]}]"
                  "{\"picked\":[\"r\"]}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "Red" (buffer-string)))
      (should (string-match-p "Blue" (buffer-string)))
      ;; The first option starts selected from the data model.
      (should (string-match-p "\\[X\\] Red" (buffer-string)))
      (should (string-match-p "\\[ \\] Blue" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "[ ]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (equal (append (a2ui--ptr-get (a2ui--surface-data surface)
                                             "/picked")
                             nil)
                     '("r" "b"))))))

(ert-deftest a2ui-vui-choice-picker-rejects-over-maximum ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"MultipleChoice\",\"selections\":{\"path\":\"/picked\"},\"maxAllowedSelections\":2,\"options\":[{\"label\":\"Red\",\"value\":\"r\"},{\"label\":\"Blue\",\"value\":\"b\"},{\"label\":\"Green\",\"value\":\"g\"}]}]"
                  "{\"picked\":[\"r\",\"b\"]}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "[ ] Green" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (equal (append (a2ui--ptr-get (a2ui--surface-data surface)
                                             "/picked")
                             nil)
                     '("r" "b")))
      (vui-flush-sync)
      (should (string-match-p "\\[ \\] Green" (buffer-string))))))

(ert-deftest a2ui-vui-slider-increments-and-clamps ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Slider\",\"label\":\"Volume\",\"value\":{\"path\":\"/volume\"},\"step\":2,\"minValue\":0,\"maxValue\":5,\"max\":5}]"
                  "{\"volume\":4}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "[+]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/volume") 5))
      (goto-char (point-min))
      (should (search-forward "[+]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/volume") 5)))))

(ert-deftest a2ui-widget-slider-adjusts-value ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Slider\",\"label\":\"Volume\",\"value\":{\"path\":\"/volume\"},\"minValue\":0,\"maxValue\":10,\"max\":10}]"
                  "{\"volume\":5}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "Volume" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "[+]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/volume") 6)))))

(ert-deftest a2ui-widget-slider-uses-live-value-and-clamps ()
  ;; The action re-runs the render closure, so a captured value makes a
  ;; second click repeat the first increment.  Values must be read from
  ;; the data model and clamped to the range.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Slider\",\"value\":{\"path\":\"/v\"},\"step\":2,\"minValue\":0,\"maxValue\":5,\"max\":5}]"
                  "{\"v\":4}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "[+]" nil t))
      (should (vui-activate (match-beginning 0)))
      ;; 4 + 2 clamps to 5 rather than 6.
      (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/v") 5))
      (goto-char (point-min))
      (should (search-forward "[−]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/v") 3)))))

(ert-deftest a2ui-widget-slider-tolerates-non-numeric-value ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Slider\",\"value\":{\"path\":\"/v\"},\"minValue\":0,\"maxValue\":10,\"max\":10}]"
                  "{\"v\":\"loud\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "[+]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/v") 1)))))

(ert-deftest a2ui-vui-datetime-input-validates-draft ()
  ;; The field only writes a value that matches the enabled format, so
  ;; a half-typed date never reaches the data model.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"DateTimeInput\",\"value\":{\"path\":\"/when\"},\"enableTime\":false}]"
                  "{\"when\":\"2026-01-02\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "\n" nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        (delete-region (car (a2ui-test--element-bounds field))
                       (a2ui-test--field-value-end field))
        (insert "2026-13")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/when")
                       "2026-01-02"))
        (delete-region (car (a2ui-test--element-bounds field))
                       (a2ui-test--field-value-end field))
        (insert "2026-02-03")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/when")
                       "2026-02-03"))))))

(ert-deftest a2ui-widget-datetime-input-renders-field ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"DateTimeInput\",\"label\":\"When\",\"value\":{\"path\":\"/when\"}}]"
                  "{\"when\":\"\"}"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "When" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "When: " nil t))
      (should (a2ui--field-at-p (point))))))

(ert-deftest a2ui-vui-datetime-input-keeps-draft-over-unrelated-update ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"dt\",\"txt\"]},{\"id\":\"dt\",\"component\":\"DateTimeInput\",\"value\":{\"path\":\"/when\"},\"enableTime\":false},{\"id\":\"txt\",\"component\":\"Text\",\"text\":{\"path\":\"/other\"}}]"
                  "{\"when\":\"2026-01-02\",\"other\":\"one\"}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "2026-01-02" nil t))
      (let* ((field (a2ui--field-at-p (match-beginning 0)))
             (field-key (and field (vui-element-get field :vui-key))))
        (should field)
        (goto-char (car (a2ui-test--element-bounds field)))
        (delete-region (car (a2ui-test--element-bounds field))
                       (a2ui-test--field-value-end field))
        (insert "2026-13")
        (should (equal (a2ui-test--field-value field-key) "2026-13"))
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/when")
                       "2026-01-02"))
        (a2ui-test--apply
         conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/other\",\"value\":\"two\"}}")
        (vui-flush-sync)
        (should (equal (a2ui-test--field-value field-key) "2026-13"))
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/when")
                       "2026-01-02"))
        (a2ui-test--apply
         conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/when\",\"value\":\"2026-03-04\"}}")
        (vui-flush-sync)
        (should (equal (a2ui-test--field-value field-key) "2026-03-04"))))))

(ert-deftest a2ui-widget-datetime-input-validates-format ()
  ;; The field only writes a value that matches the enabled format, so
  ;; a half-typed date never reaches the data model.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"DateTimeInput\",\"value\":{\"path\":\"/when\"},\"enableTime\":false}]"
                  "{\"when\":\"2026-01-02\"}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "\n" nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        ;; Partially clear the field: a half-typed date must not reach
        ;; the data model.
        (goto-char (a2ui-test--field-value-end field))
        (delete-region (car (a2ui-test--element-bounds field)) (point))
        (insert "2026-13")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/when")
                       "2026-01-02"))
        (delete-region (car (a2ui-test--element-bounds field))
                       (a2ui-test--field-value-end field))
        (insert "2026-02-03")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/when")
                       "2026-02-03"))))))

;;; Carry-forward fixes from the Task 11 review

(ert-deftest a2ui-widget-codeblock-activation-is-silent ()
  ;; A tree-sitter language warns once per activation and python
  ;; messages about `python-indent-offset'; neither may reach the user
  ;; and neither may break the render.
  (let* ((before (a2ui-test--log-text "*Warnings*" "*Messages*"))
         (result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"ts\",\"py\"]},{\"id\":\"ts\",\"component\":\"CodeBlock\",\"code\":\"let x = 1;\",\"language\":\"ts\"},{\"id\":\"py\",\"component\":\"CodeBlock\",\"code\":\"x = 1\",\"language\":\"python\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "let x = 1;" (buffer-string)))
      (should (string-match-p "x = 1" (buffer-string)))
      (should-not (string-match-p "⟪error" (buffer-string))))
    (should (equal (a2ui-test--log-text "*Warnings*" "*Messages*") before))))

(ert-deftest a2ui-widget-empty-properties-fall-back ()
  ;; `a2ui--string' turns JSON null into "", so `or' never reached the
  ;; placeholder: an Icon with a null name printed "icon: ", and an
  ;; Image never fell back to its url.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"i\",\"img\",\"desc\",\"a\",\"v\",\"b\"]},{\"id\":\"i\",\"component\":\"Icon\",\"name\":{\"path\":\"/name\"}},{\"id\":\"img\",\"component\":\"Image\",\"description\":{\"path\":\"/description\"},\"url\":\"http://x/y.png\"},{\"id\":\"desc\",\"component\":\"Image\",\"description\":\"A chart\",\"url\":\"http://x/z.png\"},{\"id\":\"a\",\"component\":\"AudioPlayer\",\"url\":{\"path\":\"/url\"}},{\"id\":\"v\",\"component\":\"Video\",\"url\":{\"path\":\"/url\"}},{\"id\":\"b\",\"component\":\"Badge\",\"text\":null}]"
                  "{\"name\":null,\"description\":null,\"url\":null}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      ;; Literal searches: a regexp "icon: ?" would match "icon: "
      ;; with or without the placeholder, because `?' is a quantifier.
      (goto-char (point-min))
      (should (search-forward "icon: ?" nil t))
      (goto-char (point-min))
      (should (search-forward "audio: ?" nil t))
      (goto-char (point-min))
      (should (search-forward "video: ?" nil t))
      (goto-char (point-min))
      (should (search-forward "«?»" nil t))
      (should (string-match-p
               (concat "image: "
                       (regexp-quote "http://x/y.png"))
               (buffer-string)))
      ;; A real description still wins over the url: the label shows the
      ;; description and only the tooltip carries the url.
      (goto-char (point-min))
      (should (search-forward "image: A chart" nil t))
      (should (equal (get-text-property (1- (point)) 'help-echo)
                     "http://x/z.png"))
      ;; The tooltip must not degrade to an empty string either.
      (goto-char (point-min))
      (search-forward "image: ")
      (should (equal (get-text-property (1- (point)) 'help-echo)
                     "http://x/y.png"))
      (goto-char (point-min))
      (search-forward "icon: ?")
      (let ((key (vui-key-at (1- (point)))))
        (if key
            (progn
              (should (eq (car key) 'a2ui))
              (should (equal (car (nth 3 key)) "i")))
          (should (a2ui-test--key-for surface "i" nil)))))))

(ert-deftest a2ui-widget-json-mode-exists ()
  ;; A json block must still get a mode that exists and highlights it.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CodeBlock\",\"language\":\"json\",\"code\":\"{\\\"a\\\": 1}\"}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (search-forward "\"a\"")
      (should (eq (get-text-property (1- (point)) 'face)
                  'font-lock-string-face)))))

;;; Carry-forward fixes from the Task 12 fix round

(defun a2ui-test--render-v10-inline (data-model-json components-json)
  "Render a v1.0 surface with inline DATA-MODEL-JSON and COMPONENTS-JSON.
The inline `dataModel' of `createSurface' is the only path that can
put JSON null into the model: `updateDataModel' deletes the key."
  (let* ((conn (a2ui-test--conn))
         (buffer (a2ui--buffer-create conn)))
    (a2ui-test--apply
     conn (format "{\"version\":\"v1.0\",\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\",\"dataModel\":%s}}"
                  data-model-json))
    (a2ui-test--apply
     conn (format "{\"version\":\"v1.0\",\"updateComponents\":{\"surfaceId\":\"s\",\"components\":%s}}"
                  components-json))
    (list conn buffer (a2ui--surface-get conn "s"))))

(ert-deftest a2ui-widget-checkbox-uncheck-writes-json-false ()
  ;; A nil value serializes to {} rather than false, so an unchecked
  ;; box must write the `a2ui--false' sentinel.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"CheckBox\",\"label\":\"Agree\",\"value\":{\"path\":\"/agree\"}}]"
                  "{\"agree\":true}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "\\[X\\] Agree" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "[X]" nil t))
      (should (vui-activate (match-beginning 0)))
      (should (eq (a2ui--ptr-get (a2ui--surface-data surface) "/agree")
                  a2ui--false))
      (should (equal (a2ui-json-serialize (a2ui--surface-data surface))
                     "{\"agree\":false}")))))

(ert-deftest a2ui-widget-checkbox-null-renders-unchecked ()
  ;; JSON null is a value, not truth: `(and value ...)' checked the box
  ;; for `:null', 0, "" and "false" alike.
  (let* ((result (a2ui-test--render-v10-inline
                  "{\"agree\":null}"
                  "[{\"id\":\"root\",\"component\":\"CheckBox\",\"label\":\"Agree\",\"value\":{\"path\":\"/agree\"}}]"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (eq (a2ui--ptr-get (a2ui--surface-data surface) "/agree")
                  a2ui--null))
      (should (string-match-p "\\[ \\] Agree" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "[ ]" nil t))
      (should (vui-element-at (match-beginning 0))))))

(ert-deftest a2ui-widget-choice-picker-null-falls-back-to-first ()
  ;; A selection the options do not contain, null among them, must fall
  ;; back to the first option instead of showing an invalid value.
  (let* ((result (a2ui-test--render-v10-inline
                  "{\"pick\":null}"
                  "[{\"id\":\"root\",\"component\":\"ChoicePicker\",\"value\":{\"path\":\"/pick\"},\"options\":[{\"label\":\"A\",\"value\":\"a\"},{\"label\":\"B\",\"value\":\"b\"}]}]"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "\\[A\\]" (buffer-string)))
      (should-not (string-match-p "invalid" (buffer-string)))
      (goto-char (point-min))
      (should (search-forward "[A]" nil t))
      (should (vui-element-at (match-beginning 0))))))

(ert-deftest a2ui-widget-slider-repaints-readout-at-point ()
  ;; The Slider draws its state as text, so the readout must be
  ;; repainted after a press, not left stale.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"sl\"]},{\"id\":\"sl\",\"component\":\"Slider\",\"label\":\"Volume\",\"value\":{\"path\":\"/volume\"},\"minValue\":0,\"maxValue\":10,\"max\":10}]"
                  "{\"volume\":5}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      ;; Two presses must show both increments: 5 -> 6 -> 7, not 6/10
      ;; twice, which is what a stale readout would show.
      (dolist (expected '(6 7))
        (goto-char (point-min))
        (should (search-forward "[+]" nil t))
        (should (vui-activate (match-beginning 0)))
        (vui-flush-sync)
        (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/volume")
                   expected))
        (should (string-match-p
                 (regexp-quote (format "[−] %d/10 [+]" expected))
                 (substring-no-properties (buffer-string))))))))

(ert-deftest a2ui-widget-slider-readout-is-clamped ()
  ;; A model value outside the range reads as the clamped bound, not
  ;; as the raw number.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Slider\",\"value\":{\"path\":\"/volume\"},\"minValue\":0,\"maxValue\":10,\"max\":10}]"
                  "{\"volume\":99}"))
         (buffer (nth 1 result)))
    (with-current-buffer buffer
      (should (string-match-p "10/10" (buffer-string)))
      (should-not (string-match-p "99/10" (buffer-string))))))

(ert-deftest a2ui-widget-slider-and-text-field-share-a-path ()
  ;; A Slider and a TextField bound to the same path both write the
  ;; model, and a non-numeric field value makes the Slider count from 0.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"tf\",\"sl\"]},{\"id\":\"tf\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/v\"}},{\"id\":\"sl\",\"component\":\"Slider\",\"label\":\"Volume\",\"value\":{\"path\":\"/v\"},\"minValue\":0,\"maxValue\":10,\"max\":10}]"
                  "{\"v\":5}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Name: " nil t))
      (let ((field (a2ui--field-at-p (point))))
        (should field)
        ;; A numeric model value must render as text, not as "".
        (should (equal (a2ui-test--field-value (vui-element-get field :vui-key)) "5"))
        (goto-char (car (a2ui-test--element-bounds field)))
        (insert "abc")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/v")
                       "abc5")))
      ;; The field's own text is not a number, so the Slider counts
      ;; from 0: two presses give 1/10 then 2/10, model in step.
      (dolist (expected '(1 2))
        (goto-char (point-min))
        (should (search-forward "[+]" nil t))
        (should (vui-activate (match-beginning 0)))
        (vui-flush-sync)
        (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/v")
                   expected))
        (should (string-match-p
                 (regexp-quote (format "[−] %d/10 [+]" expected))
                 (substring-no-properties (buffer-string))))))))

(ert-deftest a2ui-render-removed-field-keeps-editing-live ()
  ;; Removing a node that contains a live field leaves the rest of the
  ;; surface editable, and adding the field back still accepts edits.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"tf\",\"tl\"]},{\"id\":\"tf\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/v\"}},{\"id\":\"tl\",\"component\":\"Text\",\"text\":\"tail\"}]"
                  "{\"v\":5}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Name: " nil t))
      (let* ((field (a2ui--field-at-p (point)))
             (field-key (and field (vui-element-get field :vui-key))))
        (should field)
        (should (equal (a2ui-test--field-value field-key) "5"))
        (a2ui-test--apply
         conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"tl\"]}]}}")
        (vui-flush-sync)
        (should-not (a2ui-test--field-value field-key))
        (should (string-match-p "tail" (buffer-string)))
        (a2ui-test--apply
         conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"tf\",\"tl\"]}]}}")
        (vui-flush-sync)
        (goto-char (point-min))
        (should (search-forward "Name: " nil t))
        (let ((live (a2ui--field-at-p (point))))
          (should live)
          (goto-char (car (a2ui-test--element-bounds live)))
          (insert "z")
          (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/v")
                         "z5"))
          (should (string-match-p "tail" (buffer-string))))))))

(ert-deftest a2ui-widget-text-field-is-controlled-from-model ()
  ;; A sibling write updates the model, and the field then shows the
  ;; model value rather than keeping stale local text.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"tf\",\"sl\"]},{\"id\":\"tf\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/v\"}},{\"id\":\"sl\",\"component\":\"Slider\",\"label\":\"Volume\",\"value\":{\"path\":\"/v\"},\"minValue\":0,\"maxValue\":10,\"max\":10}]"
                  "{\"v\":5}"))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Name: " nil t))
      (let* ((field (a2ui--field-at-p (point)))
             (field-key (and field (vui-element-get field :vui-key))))
        (should field)
        (goto-char (car (a2ui-test--element-bounds field)))
        (insert "abc")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface) "/v")
                       "abc5"))
        (goto-char (point-min))
        (should (search-forward "[+]" nil t))
        (should (vui-activate (match-beginning 0)))
        (vui-flush-sync)
        ;; The Slider counts from 0 and writes 1 to the model.
        (should (= (a2ui--ptr-get (a2ui--surface-data surface) "/v") 1))
        ;; After the flush the field reflects the model value.
        (should (equal (a2ui-test--field-value field-key) "1"))))))

(ert-deftest a2ui-surface-at-point-reads-vui-key ()
  ;; vui-key-at names the surface from inside a live field and from
  ;; another surface's text, so inspection commands find the right one.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/name\"}}]"
                  "{\"name\":\"\"}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result))
         (data-buffer nil)
         (json-buffer nil))
    (unwind-protect
        (with-current-buffer buffer
                (a2ui-test--apply
           conn "{\"createSurface\":{\"surfaceId\":\"s2\",\"catalogId\":\"c\"}}")
          (a2ui-test--apply
           conn "{\"updateDataModel\":{\"surfaceId\":\"s2\",\"path\":\"/from\",\"value\":\"second surface\"}}")
          (a2ui-test--apply
           conn "{\"updateComponents\":{\"surfaceId\":\"s2\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":{\"path\":\"/from\"}}]}}")
          (let ((surface2 (a2ui--surface-get conn "s2")))
            (goto-char (point-min))
            (should (search-forward "Name: " nil t))
            (let ((field (a2ui--field-at-p (point))))
              (should field)
              (goto-char (car (a2ui-test--element-bounds field)))
              (insert "hi")
              (goto-char (car (a2ui-test--element-bounds field)))
              (let ((key (vui-key-at (point))))
                (should (eq (car key) 'a2ui))
                (should (equal (nth 1 key) "s")))
              (should (eq (a2ui--surface-at-point) surface)))
            (goto-char (point-min))
            (should (search-forward "── [s2] ──" nil t))
            (let ((key (vui-key-at (match-beginning 0))))
              ;; vui.el 1.4.0 has no key for plain text; the header
              ;; property is the fallback there.
              (if key
                  (progn
                    (should (eq (car key) 'a2ui))
                    (should (equal (nth 1 key) "s2")))
                (should (equal (get-text-property (match-beginning 0)
                                                  'a2ui-surface)
                               "s2"))))
            (should (eq (a2ui--surface-at-point) surface2))
            (goto-char (point-min))
            (should (search-forward "second surface" nil t))
            (let ((key (vui-key-at (match-beginning 0))))
              (when key
                (should (eq (car key) 'a2ui))
                (should (equal (nth 1 key) "s2"))))
            (should (eq (a2ui--surface-at-point) surface2))
            (setq data-buffer (a2ui-show-data-model))
            (with-current-buffer data-buffer
              (should (string-match-p "second surface" (buffer-string))))
            (goto-char (point-min))
            (should (search-forward "second surface" nil t))
            (setq json-buffer (a2ui-show-surface-json))
            (with-current-buffer json-buffer
              (should (string-match-p "from" (buffer-string))))
            ;; Point in unkeyed surface chrome falls back to the first
            ;; surface of the connection.
            (goto-char (point-min))
            (should (eq (a2ui--surface-at-point) surface))))
      (dolist (show-buffer (list data-buffer json-buffer))
        (when (buffer-live-p show-buffer)
          (kill-buffer show-buffer))))))

;;; Template instance identity

(defun a2ui-test--key-for (surface id context)
  "Return the instance key of SURFACE for component ID at CONTEXT.
Scans `a2ui--surface-rendered' because the container part of the key
comes from the render tree, which tests should not hard-code.  The
keys are sorted deterministically so the choice is stable."
  (let ((found nil))
    (maphash (lambda (key _value)
               (when (and (stringp (car key))
                          (equal (nth 0 key) id)
                          (equal (nth 1 key) context))
                 (push key found)))
             (a2ui--surface-rendered surface))
    (car (sort found (lambda (a b)
                       (string< (format "%S" a) (format "%S" b)))))))

(defun a2ui-test--keys-for-id (surface id)
  "Return every rendered instance key of SURFACE for component ID."
  (let ((found nil))
    (maphash (lambda (key _value)
               (when (and (stringp (car key))
                          (equal (nth 0 key) id))
                 (push key found)))
             (a2ui--surface-rendered surface))
    (sort found (lambda (a b)
                  (string< (format "%S" a) (format "%S" b))))))

(ert-deftest a2ui-template-renders-per-item ()
  ;; One component description rendered per array element must produce
  ;; one rendered instance per element, keyed by the iterator path.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"alpha\"},{\"name\":\"beta\"},{\"name\":\"gamma\"}]}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (dolist (path '("/items/0" "/items/1" "/items/2"))
      (let ((key (a2ui-test--key-for surface "row" path)))
        (should key)
        (should (equal (nth 0 key) "row"))
        (should (equal (nth 1 key) path))))
    (should (= (length (a2ui-test--keys-for-id surface "row")) 3))
    (with-current-buffer buffer
      (should (string-match-p "alpha" (buffer-string)))
      (should (string-match-p "beta" (buffer-string)))
      (should (string-match-p "gamma" (buffer-string)))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items/1/name\",\"value\":\"BETA2\"}}")
      (vui-flush-sync)
      (should (string-match-p "BETA2" (buffer-string)))
      (should (string-match-p "alpha" (buffer-string)))
      (should (string-match-p "gamma" (buffer-string)))
      (should (= (length (a2ui-test--keys-for-id surface "row")) 3)))))

(ert-deftest a2ui-template-nested-relative-paths ()
  ;; A template inside a template binds relative to the resolved array
  ;; path of its own container, `/outer/0/inner', not to the raw pointer
  ;; `inner', which resolves under `/` and renders nothing.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/outer\"}},{\"id\":\"row\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"inner-list\"]}},{\"id\":\"inner-list\",\"component\":\"List\",\"children\":{\"componentId\":\"cell\",\"path\":\"inner\"}},{\"id\":\"cell\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]"
                  "{\"outer\":[{\"name\":\"A\",\"inner\":[{\"name\":\"A1\"}]}]}"))
         (buffer (nth 1 result))
         (surface (nth 2 result))
         (cell-key (a2ui-test--key-for surface "cell" "/outer/0/inner/0"))
         (inner-key (a2ui-test--key-for surface "inner-list" "/outer/0")))
    (with-current-buffer buffer
      (should (string-match-p "A1" (buffer-string))))
    (should cell-key)
    (should (equal (nth 0 cell-key) "cell"))
    (should (equal (nth 1 cell-key) "/outer/0/inner/0"))
    (should inner-key)
    (should (equal (nth 0 inner-key) "inner-list"))
    (should (equal (nth 1 inner-key) "/outer/0"))
    ;; The unresolved shapes must not exist: `inner/0' is what the raw
    ;; pointer produced.
    (should-not (a2ui-test--key-for surface "cell" "inner/0"))
    (should (equal (a2ui-bindings-referencing surface "/outer/0/inner/0/name")
                   '("cell")))
    (should (equal (a2ui--referencing-instances surface "/outer/0/inner/0/name")
                   (list cell-key)))))

(ert-deftest a2ui-static-node-update-by-id ()
  ;; A static child node is addressable by its component id when an
  ;; update names only that node.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"TestText\",\"text\":\"one\"},{\"id\":\"b\",\"component\":\"TestText\",\"text\":\"two\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "one" (buffer-string)))
      (should (string-match-p "two" (buffer-string)))
      (should (a2ui-test--key-for surface "b" nil))
      (a2ui-test--apply
       conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"b\",\"component\":\"TestText\",\"text\":\"second\"}]}}")
      (vui-flush-sync)
      (should (string-match-p "second" (buffer-string)))
      (should (string-match-p "one" (buffer-string)))
      (should-not (string-match-p "two" (buffer-string))))))

(ert-deftest a2ui-template-data-update-patches-one-instance ()
  ;; Updating one item's data path changes that row's text while the
  ;; sibling rows keep their values.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"alpha\"},{\"name\":\"beta\"},{\"name\":\"gamma\"}]}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (a2ui-test--key-for surface "row" "/items/0"))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items/1/name\",\"value\":\"BETA2\"}}")
      (vui-flush-sync)
      (should (string-match-p "BETA2" (buffer-string)))
      (should (string-match-p "alpha" (buffer-string)))
      (should (string-match-p "gamma" (buffer-string)))
      (should (= (length (a2ui-test--keys-for-id surface "row")) 3)))))

(ert-deftest a2ui-template-array-grow-shrink ()
  ;; Reshaping the array repaints the container: growing adds the new
  ;; instance and shrinking drops removed ones, with surviving rows
  ;; still tracking the data model.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"alpha\"},{\"name\":\"beta\"},{\"name\":\"gamma\"}]}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result))
         (rows "alpha\\|beta\\|BETA2\\|gamma\\|delta"))
    (with-current-buffer buffer
      (should (= (length (a2ui-test--keys-for-id surface "row")) 3))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items\",\"value\":[{\"name\":\"alpha\"},{\"name\":\"beta\"},{\"name\":\"gamma\"},{\"name\":\"delta\"}]}}")
      (vui-flush-sync)
      (should (string-match-p "delta" (buffer-string)))
      (let ((grew (a2ui-test--key-for surface "row" "/items/3")))
        (should grew)
        (should (equal (nth 1 grew) "/items/3")))
      (should (= (length (a2ui-test--keys-for-id surface "row")) 4))
      (should (= (how-many rows (point-min) (point-max)) 4))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items\",\"value\":[{\"name\":\"alpha\"},{\"name\":\"beta\"}]}}")
      (vui-flush-sync)
      (should (= (length (a2ui-test--keys-for-id surface "row")) 2))
      (should (= (how-many rows (point-min) (point-max)) 2))
      (should-not (string-match-p "gamma" (buffer-string)))
      (should-not (string-match-p "delta" (buffer-string)))
      (should-not (a2ui-test--key-for surface "row" "/items/2"))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items/1/name\",\"value\":\"BETA2\"}}")
      (vui-flush-sync)
      (should (string-match-p "BETA2" (buffer-string)))
      (should (= (how-many rows (point-min) (point-max)) 2)))))

(ert-deftest a2ui-template-bindings-referencing-names-instance-child ()
  ;; A relative binding resolves against its instance path, so the
  ;; lookup on `/items/1/name' names the child of item 1; the public
  ;; lookup keeps returning component ids.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"alpha\"},{\"name\":\"beta\"},{\"name\":\"gamma\"}]}"))
         (surface (nth 2 result))
         (row-key (a2ui-test--key-for surface "row" "/items/1")))
    (should row-key)
    (should (equal (nth 0 row-key) "row"))
    (should (equal (nth 1 row-key) "/items/1"))
    (should (equal (a2ui--referencing-instances surface "/items/1/name")
                   (list row-key)))
    (should (equal (a2ui-bindings-referencing surface "/items/1/name")
                   '("row")))
    ;; A container path names every instance of the template.
    (should (= (length (a2ui--referencing-instances surface "/items")) 3))
    (should (equal (a2ui-bindings-referencing surface "/items") '("row")))))

(ert-deftest a2ui-template-focus-survives-sibling-patch ()
  ;; A field inside a template edits its own instance, and a sibling
  ;; data update must leave that row's field and point intact.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"list\"]}},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"alpha\"},{\"name\":\"beta\"},{\"name\":\"gamma\"}]}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Name: " nil t))
      (should (search-forward "Name: " nil t))
      (let* ((field (a2ui--field-at-p (point)))
             (field-key (and field (vui-element-get field :vui-key))))
        (should field)
        (should (equal (a2ui-test--field-value field-key) "beta"))
        (goto-char (car (a2ui-test--element-bounds field)))
        ;; Typing goes through the field's `:notify', which writes the
        ;; model at this row's instance path.
        (insert "abc")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface)
                                      "/items/1/name")
                       "abcbeta"))
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface)
                                      "/items/0/name")
                       "alpha"))
        ;; A sibling's write must not disturb the field in row 1.
        (a2ui-test--apply
         conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items/2/name\",\"value\":\"GAMMA2\"}}")
        (vui-flush-sync)
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface)
                                      "/items/2/name")
                       "GAMMA2"))
        (should (string-match-p "GAMMA2" (buffer-string)))
        (should (string-match-p "alpha" (buffer-string)))
        (should (equal (a2ui-test--field-value field-key) "abcbeta"))
        (let ((at-point (a2ui--field-at-p (point))))
          (should at-point)
          (should (equal (vui-element-get at-point :vui-key) field-key)))
        (insert "d")
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface)
                                      "/items/1/name")
                       "abcdbeta"))
        (should (equal (a2ui--ptr-get (a2ui--surface-data surface)
                                      "/items/0/name")
                       "alpha"))))))

(ert-deftest a2ui-template-two-containers-share-template ()
  ;; Two containers using the same child component and the same array
  ;; path must render independently and both follow the model.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"l1\",\"l2\"]}},{\"id\":\"l1\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"l2\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"first\"},{\"name\":\"second\"}]}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result))
         (row-keys (a2ui-test--keys-for-id surface "row")))
    (should (= (length row-keys) 4))
    (should (= (length (delete-dups (copy-sequence row-keys))) 4))
    (should (= (length (delete-dups
                        (mapcar (lambda (key) (format "%S" (nth 2 key)))
                                row-keys)))
               2))
    (with-current-buffer buffer
      (should (= (a2ui-test--occurrences "first" (buffer-string)) 2))
      (should (= (a2ui-test--occurrences "second" (buffer-string)) 2))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items/1/name\",\"value\":\"SECOND2\"}}")
      (vui-flush-sync)
      (should (= (a2ui-test--occurrences "SECOND2" (buffer-string)) 2))
      (should (= (a2ui-test--occurrences "first" (buffer-string)) 2))
      (should (= (length (a2ui-test--keys-for-id surface "row")) 4)))))

(ert-deftest a2ui-render-replacing-template-container ()
  ;; Replacing a template container with a static Column removes its
  ;; rendered rows, and a later array update must not resurrect them.
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"sib\",\"list\"]}},{\"id\":\"sib\",\"component\":\"Text\",\"text\":\"keep\"},{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},{\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]"
                  "{\"items\":[{\"name\":\"alpha\"},{\"name\":\"beta\"}]}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (surface (nth 2 result)))
    (with-current-buffer buffer
      (should (string-match-p "keep" (buffer-string)))
      (should (string-match-p "alpha" (buffer-string)))
      (should (string-match-p "beta" (buffer-string)))
      (a2ui-test--apply
       conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"list\",\"component\":\"Column\",\"children\":{\"explicitList\":[\"static\"]}},{\"id\":\"static\",\"component\":\"Text\",\"text\":\"done\"}]}}")
      (vui-flush-sync)
      (should (string-match-p "keep" (buffer-string)))
      (should (string-match-p "done" (buffer-string)))
      (should-not (string-match-p "alpha" (buffer-string)))
      (should-not (string-match-p "beta" (buffer-string)))
      (should-not (a2ui-test--keys-for-id surface "row"))
      (a2ui-test--apply
       conn "{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/items\",\"value\":[{\"name\":\"gamma\"}]}}")
      (vui-flush-sync)
      (should (= (a2ui-test--occurrences "done" (buffer-string)) 1))
      (should-not (string-match-p "gamma" (buffer-string))))))

;;; Streaming parsers

(ert-deftest a2ui-sse-single-event ()
  (let* ((state (a2ui--make-sse))
         (events (a2ui-sse-feed state "event: message\ndata: {\"a\":1}\n\n")))
    (should (= (length events) 1))
    (should (equal (plist-get (car events) :event) "message"))
    (should (equal (plist-get (car events) :data) "{\"a\":1}"))))

(ert-deftest a2ui-sse-ignores-comments-and-handles-crlf ()
  (let* ((state (a2ui--make-sse))
         (events (a2ui-sse-feed state ": ping - 2026\r\ndata: one\r\n\r\ndata: two\r\n\r\n")))
    (should (= (length events) 2))
    (should (equal (plist-get (nth 0 events) :data) "one"))
    (should (equal (plist-get (nth 1 events) :data) "two"))))

(ert-deftest a2ui-sse-multiline-data ()
  (let* ((state (a2ui--make-sse))
         (events (a2ui-sse-feed state "data: line1\ndata: line2\n\n")))
    (should (equal (plist-get (car events) :data) "line1\nline2"))))

(ert-deftest a2ui-sse-survives-any-split ()
  (let* ((stream ": ping\ndata: a\n\ndata: b\n\n")
         (expected (a2ui-sse-feed (a2ui--make-sse) stream)))
    (dotimes (index (1+ (length stream)))
      (let* ((state (a2ui--make-sse))
             (events (append (a2ui-sse-feed state (substring stream 0 index))
                             (a2ui-sse-feed state (substring stream index)))))
        (should (equal events expected))))
    ;; one character at a time
    (let ((state (a2ui--make-sse))
          (events nil))
      (dotimes (index (length stream))
        (setq events (append events (a2ui-sse-feed state (substring stream index (1+ index))))))
      (should (equal events expected)))))

(ert-deftest a2ui-sse-finish-flushes-trailing-event ()
  (let* ((state (a2ui--make-sse)))
    (should-not (a2ui-sse-feed state "data: tail"))
    (should (equal (plist-get (car (a2ui-sse-finish state)) :data) "tail"))))

(ert-deftest a2ui-jsonl-feed ()
  (let* ((state (a2ui--make-jsonl))
         (objects (a2ui-jsonl-feed state "{\"a\":1}\n{\"b\":2}\n")))
    (should (equal (mapcar #'caar objects) '("a" "b")))))

(ert-deftest a2ui-sse-finish-keeps-every-trailing-field ()
  (let* ((state (a2ui--make-sse))
         (events nil))
    (should-not (a2ui-sse-feed state "event: X\nid: 2"))
    (setq events (a2ui-sse-finish state))
    (should (= (length events) 1))
    (should (equal (plist-get (car events) :event) "X"))
    (should (equal (plist-get (car events) :id) "2"))))

(ert-deftest a2ui-sse-finish-strips-trailing-cr ()
  (let* ((state (a2ui--make-sse)))
    (should-not (a2ui-sse-feed state "data: a\r"))
    (should (equal (plist-get (car (a2ui-sse-finish state)) :data) "a"))))

(ert-deftest a2ui-sse-finish-agrees-with-feed-at-eof ()
  (dolist (stream '("data: a\n\n" "data: a\r\n\r\n" "data: a\r"))
    (let* ((state (a2ui--make-sse))
           (events (a2ui-sse-feed state stream)))
      (setq events (append events (a2ui-sse-finish state)))
      (should (= (length events) 1))
      (should (equal (plist-get (car events) :data) "a")))))

(ert-deftest a2ui-jsonl-skips-malformed-line ()
  (let* ((state (a2ui--make-jsonl))
         ;; A malformed line must be dropped, not signalled.
         (objects (a2ui-jsonl-feed state "{\"a\":1}\n{bad}\n{\"c\":3}\n")))
    (should (equal (mapcar #'caar objects) '("a" "c")))))

(ert-deftest a2ui-jsonl-ignores-non-object-line ()
  (let* ((state (a2ui--make-jsonl)))
    (should-not (a2ui-jsonl-feed state "42\n\"hi\"\n"))))

(ert-deftest a2ui-jsonl-survives-any-split ()
  (let* ((stream "{\"a\":1}\n{\"b\":[2,3]}\n")
         (expected (a2ui-jsonl-feed (a2ui--make-jsonl) stream)))
    (dotimes (index (1+ (length stream)))
      (let* ((state (a2ui--make-jsonl))
             (objects (append (a2ui-jsonl-feed state (substring stream 0 index))
                              (a2ui-jsonl-feed state (substring stream index)))))
        (should (equal objects expected))))))

;;; A2A message layer

(ert-deftest a2ui-a2a-agent-card-url ()
  (should (equal (a2ui-a2a-agent-card-url "http://localhost:10002")
                 "http://localhost:10002/.well-known/agent-card.json"))
  (should (equal (a2ui-a2a-agent-card-url "http://localhost:10002/")
                 "http://localhost:10002/.well-known/agent-card.json")))

(ert-deftest a2ui-a2a-choose-version ()
  (let ((card (a2ui-json-parse
               "{\"capabilities\":{\"extensions\":[{\"uri\":\"https://a2ui.org/a2a-extension/a2ui/v0.8\"},{\"uri\":\"https://a2ui.org/a2a-extension/a2ui/v0.9\"}]}}")))
    (should (equal (a2ui-a2a-choose-version card) "v0.9"))
    (should (equal (a2ui-a2a-choose-version card "v0.8") "v0.8")))
  (should-not (a2ui-a2a-choose-version (a2ui-json-parse "{}"))))

(ert-deftest a2ui-a2a-headers-carry-extension ()
  (let* ((conn (a2ui-test--conn)))
    (setf (a2ui--connection-version conn) "v0.9")
    (should (equal (cdr (assoc "X-A2A-Extensions" (a2ui-a2a-headers conn)))
                   "https://a2ui.org/a2a-extension/a2ui/v0.9"))
    (should (assoc "Content-Type" (a2ui-a2a-headers conn)))))

(ert-deftest a2ui-capabilities-use-protocol-strings ()
  ;; R31: v1.0 is written "1.0" on the wire; a "v1.0" entry is ignored
  ;; by the server and no surface is ever sent.  The v0.x forms keep
  ;; their prefix.
  (should (equal (caar (a2ui-get-client-capabilities "v1.0")) "1.0"))
  (should (equal (caar (a2ui-get-client-capabilities "v0.8")) "v0.8"))
  (should (equal (a2ui-version-protocol-string "v0.9") "v0.9")))

(ert-deftest a2ui-a2a-request-shape ()
  (let* ((conn (a2ui-test--conn))
         (request nil))
    (setf (a2ui--connection-version conn) "v0.8")
    (setq request (a2ui-a2a-request conn "hello"))
    (should (equal (a2ui--jget request "jsonrpc") "2.0"))
    (should (equal (a2ui--jget request "method") "message/stream"))
    (let* ((message (a2ui--jget (a2ui--jget request "params") "message"))
           (parts (a2ui--jget message "parts")))
      (should (equal (a2ui--jget (aref parts 0) "text") "hello"))
      (should (equal (a2ui--jget message "role") "user")))
    (let* ((params (a2ui--jget request "params"))
           ;; R30: capabilities ride on the MESSAGE metadata; a server
           ;; ignores them on params.metadata and answers plain text.
           (metadata (a2ui--jget (a2ui--jget params "message") "metadata"))
           (legacy (a2ui--jget metadata "a2uiClientCapabilities"))
           (current (a2ui--jget metadata "a2uiRendererCapabilities")))
      ;; Both keys, because v0.9 and v1.0 servers read different ones.
      (should legacy)
      (should current)
      (should (a2ui--jget legacy "v0.8"))
      (should (a2ui--jget current "v0.8")))))

(ert-deftest a2ui-a2a-part-envelopes-mime ()
  (let ((part (a2ui-json-parse
               "{\"kind\":\"data\",\"metadata\":{\"mimeType\":\"application/json+a2ui\"},\"data\":{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"s\"}}}")))
    (should (a2ui-a2ui-part-p part))
    (should (equal (length (a2ui-a2a-part-envelopes part)) 1)))
  (let ((part (a2ui-json-parse
               "{\"kind\":\"data\",\"metadata\":{\"mimeType\":\"application/a2ui+json\"},\"data\":[{\"createSurface\":{\"surfaceId\":\"s\"}}]}")))
    (should (equal (length (a2ui-a2a-part-envelopes part)) 1))))

(ert-deftest a2ui-a2a-part-envelopes-text-is-ignored ()
  (let ((part (a2ui-json-parse "{\"kind\":\"text\",\"text\":\"hello\"}")))
    (should-not (a2ui-a2ui-part-p part))
    (should-not (a2ui-a2a-part-envelopes part))))

(ert-deftest a2ui-a2a-result-envelopes-status-and-artifact ()
  (let* ((result (a2ui-json-parse
                  "{\"kind\":\"status-update\",\"status\":{\"state\":\"working\",\"message\":{\"parts\":[{\"kind\":\"data\",\"metadata\":{\"mimeType\":\"application/json+a2ui\"},\"data\":{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/a\",\"value\":1}}}]}}}"))
         (artifact (a2ui-json-parse
                    "{\"kind\":\"artifact-update\",\"artifact\":{\"parts\":[{\"kind\":\"data\",\"metadata\":{\"mimeType\":\"application/json+a2ui\"},\"data\":{\"deleteSurface\":{\"surfaceId\":\"s\"}}}]}}"))
         (task (a2ui-json-parse
                (concat "{\"kind\":\"task\","
                        "\"artifacts\":[{\"artifactId\":\"a1\",\"parts\":["
                        "{\"kind\":\"data\",\"metadata\":{\"mimeType\":\"application/a2ui+json\"},"
                        "\"data\":{\"version\":\"1.0\",\"updateComponents\":{\"surfaceId\":\"login\",\"components\":[]}}}]}],"
                        "\"history\":["
                        "{\"kind\":\"message\",\"role\":\"user\",\"parts\":["
                        "{\"kind\":\"data\",\"metadata\":{\"mimeType\":\"application/a2ui+json\"},"
                        "\"data\":{\"action\":{\"name\":\"sign_in\",\"surfaceId\":\"login\"}}}]},"
                        "{\"kind\":\"message\",\"role\":\"agent\",\"parts\":["
                        "{\"kind\":\"data\",\"metadata\":{\"mimeType\":\"application/a2ui+json\"},"
                        "\"data\":{\"version\":\"1.0\",\"updateComponents\":{\"surfaceId\":\"login\",\"components\":[]}}}]}"
                        "]}")))
         (task-envelopes (a2ui-a2a-result-envelopes task)))
    (should (= (length (a2ui-a2a-result-envelopes result)) 1))
    (should (= (length (a2ui-a2a-result-envelopes artifact)) 1))
    (should (= (length task-envelopes) 2))
    (should (seq-every-p (lambda (envelope)
                           (a2ui--jhas envelope "updateComponents"))
                         task-envelopes))
    (should-not (seq-some (lambda (envelope)
                            (a2ui--jhas envelope "action"))
                          task-envelopes))))

(ert-deftest a2ui-a2a-action-part ()
  (let* ((conn (a2ui-test--conn))
         (envelope (a2ui-json-parse "{\"action\":{\"name\":\"go\",\"surfaceId\":\"s\",\"sourceComponentId\":\"b\",\"timestamp\":\"t\",\"context\":{}}}"))
         (part (a2ui-a2a-action-part envelope)))
    (should (equal (a2ui--jget (a2ui--jget part "metadata") "mimeType")
                   "application/a2ui+json"))
    (should (a2ui--jget part "data"))))

(ert-deftest a2ui-a2a-choose-version-malformed-extensions ()
  (let ((malformed (a2ui-json-parse
                    "{\"capabilities\":{\"extensions\":{\"uri\":\"https://a2ui.org/a2a-extension/a2ui/v0.9\"}}}"))
        (proper (a2ui-json-parse
                 "{\"capabilities\":{\"extensions\":[{\"uri\":\"https://a2ui.org/a2a-extension/a2ui/v0.8\"},{\"uri\":\"https://a2ui.org/a2a-extension/a2ui/v0.9\"}]}}")))
    ;; An object where the array belongs must not reach `a2ui--jget'.
    (should-not (a2ui-a2a-choose-version malformed))
    (should (equal (a2ui-a2a-choose-version proper) "v0.9"))))

(ert-deftest a2ui-a2a-part-envelopes-keeps-only-objects ()
  (let* ((part (a2ui-json-parse
                "{\"kind\":\"data\",\"metadata\":{\"mimeType\":\"application/json+a2ui\"},\"data\":[{\"createSurface\":{}},\"str\",{\"deleteSurface\":{}}]}"))
         (envelopes (a2ui-a2a-part-envelopes part)))
    (should (equal envelopes '((("createSurface")) (("deleteSurface")))))
    (should-not (seq-some #'stringp envelopes))))

(ert-deftest a2ui-a2a-result-envelopes-malformed-parts ()
  (let ((result (a2ui-json-parse
                 "{\"kind\":\"status-update\",\"status\":{\"message\":{\"parts\":{\"kind\":\"data\"}}}}")))
    ;; An object where the parts array belongs must not signal.
    (should-not (a2ui-a2a-result-envelopes result))))

;;; A2A transport plumbing

(ert-deftest a2ui-a2a-curl-args ()
  (let* ((conn (a2ui-test--conn)))
    (setf (a2ui--connection-version conn) "v0.9")
    (setf (a2ui--connection-url conn) "http://localhost:10010")
    (let ((args (a2ui-a2a-curl-args conn "/tmp/body.json")))
      (should (member "-N" args))
      (should (member "--data-binary" args))
      (should (member "@/tmp/body.json" args))
      (should (member "http://localhost:10010" args))
      (should (member "X-A2A-Extensions: https://a2ui.org/a2a-extension/a2ui/v0.9"
                      args)))))

(ert-deftest a2ui-a2a-event-envelopes-jsonrpc ()
  (let* ((conn (a2ui-test--conn))
         (event (list :event "message"
                      :data (concat "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":"
                                    "{\"kind\":\"status-update\",\"taskId\":\"t1\",\"contextId\":\"c1\","
                                    "\"status\":{\"message\":{\"parts\":[{\"kind\":\"data\","
                                    "\"metadata\":{\"mimeType\":\"application/json+a2ui\"},"
                                    "\"data\":{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/a\",\"value\":1}}}]}}}}"))))
    (should (= (length (a2ui-a2a-event-envelopes conn event)) 1))
    (should (equal (a2ui--connection-task-id conn) "t1"))
    (should (equal (a2ui--connection-context-id conn) "c1"))))

(ert-deftest a2ui-a2a-event-envelopes-raw-and-agui ()
  (let ((conn (a2ui-test--conn)))
    (should (= (length (a2ui-a2a-event-envelopes
                        conn (list :data "{\"createSurface\":{\"surfaceId\":\"s\"}}")))
               1))
    (should (= (length (a2ui-a2a-event-envelopes
                        conn (list :data "{\"type\":\"CUSTOM\",\"name\":\"a2ui\",\"value\":{\"deleteSurface\":{\"surfaceId\":\"s\"}}}")))
               1))
    (should-not (a2ui-a2a-event-envelopes
                 conn (list :data "{\"type\":\"RUN_STARTED\"}")))
    (should-not (a2ui-a2a-event-envelopes
                 conn (list :data "{\"type\":\"RUN_FINISHED\"}")))))

(ert-deftest a2ui-a2a-event-envelopes-bad-json ()
  (let* ((conn (a2ui-test--conn))
         (errors nil)
         (a2ui-on-error-functions
          (list (lambda (_conn plist) (push (plist-get plist :code) errors)))))
    (should-not (a2ui-a2a-event-envelopes conn (list :data "{not json")))
    (should (equal errors '("PARSE_ERROR")))))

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

(ert-deftest a2ui-a2a-duplicate-envelopes-applied-once ()
  ;; A measured real reply repeats the same envelope byte for byte,
  ;; once in `status.message.parts' and once in `artifact.parts'.
  (let* ((conn (a2ui-test--conn))
         (messages 0)
         (applied 0)
         (envelope "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}")
         (event (list :event "message"
                      :data (concat
                             "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":"
                             "{\"kind\":\"status-update\",\"status\":{\"message\":"
                             "{\"parts\":[{\"kind\":\"data\",\"metadata\":"
                             "{\"mimeType\":\"application/json+a2ui\"},\"data\":"
                             envelope "}]}},"
                             "\"artifact\":{\"parts\":[{\"kind\":\"data\",\"metadata\":"
                             "{\"mimeType\":\"application/json+a2ui\"},\"data\":"
                             envelope "}]}}}"))))
    (setf (a2ui--connection-options conn)
          (list :seen (make-hash-table :test #'equal)))
    ;; Both copies survive extraction, yet they are distinct objects
    ;; with no envelope id: only the serialized form can key the table.
    (let ((copies (a2ui-a2a-event-envelopes conn event)))
      (should (= (length copies) 2))
      (should-not (eq (nth 0 copies) (nth 1 copies)))
      (should (equal (nth 0 copies) (nth 1 copies)))
      (should (equal (a2ui-json-serialize (nth 0 copies))
                     (a2ui-json-serialize (nth 1 copies)))))
    (cl-letf (((symbol-function 'a2ui-handle-message)
               (lambda (_connection _message _version)
                 (setq messages (1+ messages))
                 nil))
              ((symbol-function 'a2ui-apply-result)
               (lambda (_connection _result)
                 (setq applied (1+ applied))
                 nil)))
      (a2ui-a2a-handle-event conn event)
      ;; The same event can also arrive again later in the stream.
      (a2ui-a2a-handle-event conn event))
    (should (= messages 1))
    (should (= applied 1))))

(ert-deftest a2ui-a2a-envelope-request-shape ()
  (let* ((conn (a2ui-test--conn))
         (envelope (a2ui-json-parse "{\"action\":{\"name\":\"go\",\"surfaceId\":\"s\",\"sourceComponentId\":\"b\",\"timestamp\":\"t\",\"context\":{}}}"))
         (request (a2ui-a2a-envelope-request conn envelope))
         ;; R26 + R30: both capability keys, on the message metadata.
         (metadata (a2ui--jget
                    (a2ui--jget (a2ui--jget request "params") "message")
                    "metadata")))
    (should (a2ui--jget metadata "a2uiClientCapabilities"))
    (should (a2ui--jget metadata "a2uiRendererCapabilities"))
    (should (equal (a2ui--jget request "method") "message/send"))
    (let* ((parts (a2ui--jget (a2ui--jget (a2ui--jget request "params") "message")
                              "parts")))
      (should (equal (a2ui--jget (a2ui--jget (aref parts 0) "metadata") "mimeType")
                     "application/a2ui+json"))
      (should (a2ui--jget (aref parts 0) "data")))))

;;; MCP message layer

(ert-deftest a2ui-mcp-request-shape ()
  (let ((request (a2ui-mcp-request 7 "tools/list" (a2ui-json-parse "{}"))))
    (should (equal (a2ui--jget request "jsonrpc") "2.0"))
    (should (equal (a2ui--jget request "id") 7))
    (should (equal (a2ui--jget request "method") "tools/list"))
    (should (a2ui--jhas request "params"))))

(ert-deftest a2ui-mcp-initialize-carries-capabilities ()
  (let* ((conn (a2ui-test--conn))
         (request (a2ui-mcp-initialize-request conn))
         (capabilities (a2ui--jget (a2ui--jget request "params") "capabilities"))
         ;; R35: the binding reads `a2ui.clientCapabilities', not
         ;; `experimental.a2ui'.
         (a2ui (a2ui--jget (a2ui--jget capabilities "a2ui") "clientCapabilities")))
    (should (equal (a2ui--jget request "method") "initialize"))
    (should a2ui)
    (should (a2ui--jget a2ui (a2ui--connection-version conn)))
    (should (a2ui--jget (a2ui--jget request "params") "clientInfo"))))

(ert-deftest a2ui-mcp-extract-from-resource ()
  (let ((result (a2ui-json-parse
                 "{\"content\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"a2ui://s\",\"mimeType\":\"application/a2ui+json\",\"text\":\"{\\\"createSurface\\\":{\\\"surfaceId\\\":\\\"s\\\"}}\"}}]}")))
    (should (= (length (a2ui-mcp-extract-envelopes result)) 1))))

(ert-deftest a2ui-mcp-extract-from-structured-content ()
  (let ((result (a2ui-json-parse
                 "{\"structuredContent\":{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}}")))
    (should (= (length (a2ui-mcp-extract-envelopes result)) 1))))

(ert-deftest a2ui-mcp-extract-from-meta ()
  (let ((result (a2ui-json-parse
                 "{\"_meta\":{\"org.a2ui/ui\":{\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/a\",\"value\":1}}}}")))
    (should (= (length (a2ui-mcp-extract-envelopes result)) 1))))

(ert-deftest a2ui-mcp-resource-uri ()
  (let ((result (a2ui-json-parse
                 "{\"_meta\":{\"org.a2ui/ui\":\"a2ui://layouts/login\"}}")))
    (should (equal (a2ui-mcp-resource-uri result) "a2ui://layouts/login"))))

(ert-deftest a2ui-mcp-extract-from-contents ()
  ;; R33: a resources/read result carries the template in `contents'.
  (let ((result (a2ui-json-parse
                 "{\"contents\":[{\"uri\":\"a2ui://recipe-card\",\"mimeType\":\"application/a2ui+json\",\"text\":\"[{\\\"version\\\":\\\"v0.9\\\",\\\"createSurface\\\":{\\\"surfaceId\\\":\\\"recipe-card\\\"}}]\"}]}")))
    (should (= (length (a2ui-mcp-extract-envelopes result)) 1))))

(ert-deftest a2ui-mcp-resource-uri-nested-ui ()
  ;; R32: the a2ui-over-mcp recipe server sends the link as an object.
  (let ((result (a2ui-json-parse
                 "{\"_meta\":{\"ui\":{\"resourceUri\":\"a2ui://recipe-card\",\"mimeType\":\"application/a2ui+json\"}}}")))
    (should (equal (a2ui-mcp-resource-uri result) "a2ui://recipe-card"))))

;;; MCP wiring

(defun a2ui-test--mcp-conn ()
  "Return an MCP connection with pending and seen bookkeeping."
  (let ((conn (a2ui--make-connection
               :name "mcp" :kind 'mcp :version "v1.0" :state 'ready
               :options (list :pending (make-hash-table :test #'equal)
                              :seen (make-hash-table :test #'equal)))))
    conn))

(ert-deftest a2ui-mcp-dispatch-calls-pending-callback ()
  (let* ((conn (a2ui-test--mcp-conn))
         (seen nil)
         (pending (plist-get (a2ui--connection-options conn) :pending)))
    (puthash 5 (lambda (result) (setq seen result)) pending)
    (a2ui-mcp-dispatch conn (a2ui-json-parse
                             "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"ok\":true}}"))
    (should (equal (a2ui--jget seen "ok") t))))

(ert-deftest a2ui-mcp-dispatch-routes-tool-result-to-core ()
  (let* ((conn (a2ui-test--mcp-conn))
         (applied 0))
    (cl-letf (((symbol-function 'a2ui-apply-result)
               (lambda (_connection _result) (setq applied (1+ applied)))))
      (a2ui-mcp-dispatch
       conn
       (a2ui-json-parse
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"structuredContent\":{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}}}"))
      (should (= applied 1)))))

(ert-deftest a2ui-mcp-action-payload-unwraps-the-envelope ()
  ;; R38: a tool takes the action object, not the envelope.
  (let* ((envelope (a2ui-json-parse
                    "{\"action\":{\"name\":\"go\",\"surfaceId\":\"s\",\"context\":{\"a\":1}}}"))
         (payload (a2ui--mcp-action-payload envelope)))
    (should (equal (a2ui--jget payload "name") "go"))
    (should (a2ui--jget payload "context"))
    (should-not (a2ui--jget payload "action"))))

(ert-deftest a2ui-mcp-send-notifies-without-a-bound-tool ()
  ;; R38: unbound means notify, never an invented tool name.
  (let* ((conn (a2ui-test--mcp-conn))
         (sent nil))
    (a2ui--mcp-set-option conn :send (lambda (request) (push request sent)))
    (setf (a2ui--connection-send conn) (a2ui--mcp-action-sender conn))
    (funcall (a2ui--connection-send conn)
             (a2ui-json-parse "{\"action\":{\"name\":\"go\"}}"))
    (should (= (length sent) 1))
    (should (equal (a2ui--jget (car sent) "method")
                   "notifications/a2ui/action"))))

(ert-deftest a2ui-mcp-tool-error-is-reported ()
  ;; R38: an isError result is a failure, not an empty render.
  (let* ((conn (a2ui-test--mcp-conn))
         (errors nil)
         (a2ui-on-error-functions
          (list (lambda (_connection plist) (push (plist-get plist :code) errors)))))
    (a2ui-mcp-handle-result
     conn
     (a2ui-json-parse
      "{\"content\":[{\"type\":\"text\",\"text\":\"Unknown tool: a2ui_render\"}],\"isError\":true}"))
    (should (equal errors '("TOOL_ERROR")))))

(ert-deftest a2ui-mcp-dispatch-requests-resource-read ()
  (let* ((conn (a2ui-test--mcp-conn))
         (requested nil))
    (cl-letf (((symbol-function 'a2ui-mcp-read-resource)
               (lambda (_connection uri &optional _callback)
                 (setq requested uri) 10)))
      (a2ui-mcp-dispatch
       conn
       (a2ui-json-parse
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":{\"_meta\":{\"org.a2ui/ui\":\"a2ui://layouts/login\"}}}"))
      (should (equal requested "a2ui://layouts/login")))))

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

;;; Facade

(ert-deftest a2ui-render-file-jsonl ()
  (let* ((file (make-temp-file "a2ui_stream" nil ".jsonl"))
         (buffer nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}\n")
            (insert "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"from file\"}]}}\n"))
          (let ((connection (a2ui-render-file file t)))
            (setq buffer (a2ui--connection-buffer connection))
            (with-current-buffer buffer
              (should (string-match-p "from file" (buffer-string))))))
      (delete-file file)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-render-file-json-array ()
  (let* ((file (make-temp-file "a2ui_stream" nil ".json"))
         (buffer nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "[{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}},{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"array form\"}]}}]"))
          (let ((connection (a2ui-render-file file)))
            (setq buffer (a2ui--connection-buffer connection))
            (with-current-buffer buffer
              (should (string-match-p "array form" (buffer-string))))))
      (delete-file file)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-send-message-requires-connection ()
  (with-temp-buffer
    (a2ui-mode)
    (setq-local a2ui--current-connection nil)
    (should-error (a2ui-show-log))))

;;;; Transport robustness

(ert-deftest a2ui-sse-body-p-detects-any-field ()
  ;; C4: a legal SSE body can open with any field or a comment; only
  ;; a body with no SSE field at all is not SSE.
  (dolist (body '("data: {}\n\n"
                  "event: message\ndata: {}\n\n"
                  "id: 7\ndata: {}\n\n"
                  "retry: 3000\ndata: {}\n\n"
                  ": keep-alive\ndata: {}\n\n"
                  "  data: {}\n\n"
                  "\tdata: {}\n\n"))
    (should (a2ui--sse-body-p body)))
  (dolist (body '("{\"a\":1}" "[1,2]" "" "hello"))
    (should-not (a2ui--sse-body-p body))))

(ert-deftest a2ui-curl-succeeded-p-accepts-only-zero ()
  (should (a2ui--curl-succeeded-p 0))
  (dolist (status '(7 52 18 nil))
    (should-not (a2ui--curl-succeeded-p status))))

(ert-deftest a2ui-apply-result-drops-results-when-closed ()
  ;; C3: a late envelope must not mutate a closed connection.
  (let ((conn (a2ui-test--conn)))
    (setf (a2ui--connection-state conn) 'closed)
    ;; With queueing on, a live connection holds the result in
    ;; `:pending' and schedules a flush; a closed one keeps neither.
    (let ((a2ui--render-synchronously nil))
      (a2ui-apply-result conn (list :redraw "s"))
      (a2ui-apply-result conn (list :redraw "s")))
    (should-not (a2ui--connection-pending conn))
    (should-not (a2ui--connection-timer conn))
    ;; And a live connection does queue, so the check above is not
    ;; passing because queueing is simply broken everywhere.
    (setf (a2ui--connection-state conn) 'ready)
    (a2ui-apply-result conn (list :redraw "s"))
    (should (= (length (a2ui--connection-pending conn)) 1))
    (let ((timer (a2ui--connection-timer conn)))
      (when timer (cancel-timer timer))
      (setf (a2ui--connection-timer conn) nil)
      (setf (a2ui--connection-pending conn) nil))))

(ert-deftest a2ui-mcp-call-skips-ids-already-pending ()
  ;; I4: a reset id counter must not overwrite a live callback.
  (let* ((conn (a2ui-test--mcp-conn))
         (sent nil)
         (seen nil))
    (a2ui--mcp-set-option conn :next-id 0)
    (a2ui--mcp-set-option conn :send (lambda (request) (push request sent)))
    (let ((first (a2ui-mcp-call conn "tools/call" nil
                                (lambda (_result) (setq seen 'first)))))
      (should (= first 1))
      ;; Simulate a reset counter: the next call must not collide.
      (a2ui--mcp-set-option conn :next-id 0)
      (let ((second (a2ui-mcp-call conn "tools/call" nil
                                   (lambda (_result) (setq seen 'second)))))
        (should (= second 2))
        (should-not (= first second))
        (let ((pending (plist-get (a2ui--connection-options conn) :pending)))
          (should (gethash first pending))
          (should (gethash second pending))
          (a2ui-mcp-dispatch
           conn (a2ui-json-parse "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}"))
          (should (eq seen 'second))
          (a2ui-mcp-dispatch
           conn (a2ui-json-parse "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}"))
          (should (eq seen 'first)))))))

(defun a2ui-test--wrapper-file ()
  "Write the official example wrapper shape to a temp file and return it."
  (let ((file (make-temp-file "a2ui_wrapper" nil ".json")))
    (with-temp-file file
      (insert
       (concat
        "{\"name\":\"Wrap\",\"description\":\"wrapper\",\"messages\":["
        "{\"version\":\"1.0\",\"createSurface\":{\"surfaceId\":\"wrapped\","
        "\"catalogId\":\"https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json\"}},"
        "{\"version\":\"1.0\",\"updateComponents\":{\"surfaceId\":\"wrapped\","
        "\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"wrapped text\"}]}}"
        "]}")))
    file))

(ert-deftest a2ui-render-file-wrapper-object ()
  ;; M2: the official example shape nests the envelopes under `messages'.
  (let* ((file (a2ui-test--wrapper-file))
         (buffer nil))
    (unwind-protect
        (let ((connection (a2ui-render-file file)))
          (setq buffer (a2ui--connection-buffer connection))
          (should (gethash "wrapped" (a2ui--connection-surfaces connection)))
          (should (equal (a2ui--connection-surface-order connection)
                         '("wrapped")))
          (with-current-buffer buffer
            (should (string-match-p "wrapped text" (buffer-string)))))
      (delete-file file)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-mcp-http-valid-p-accepts-id-first-sse ()
  ;; C4: an `id:'-first SSE body is complete, not a truncated response.
  (should (a2ui--mcp-http-valid-p
           (concat "id: 7\ndata: {\"jsonrpc\":\"2.0\",\"id\":7,"
                   "\"result\":{\"ok\":true}}\n\n")))
  (should (a2ui--mcp-http-valid-p
           ": comment\ndata: {\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}\n\n"))
  (should (a2ui--mcp-http-valid-p
           "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"ok\":true}}"))
  (should-not (a2ui--mcp-http-valid-p
               "id: 7\ndata: {\"jsonrpc\":\"2.0\",\"id\":7,\"resu")))

(ert-deftest a2ui-mcp-http-handle-parses-id-first-sse ()
  ;; C4: handling must not discard an `id:'-first body either.
  (let* ((conn (a2ui-test--mcp-conn))
         (seen nil)
         (pending (plist-get (a2ui--connection-options conn) :pending)))
    (puthash 7 (lambda (result) (setq seen result)) pending)
    (a2ui--mcp-http-handle
     conn
     (concat "id: 7\ndata: {\"jsonrpc\":\"2.0\",\"id\":7,"
             "\"result\":{\"ok\":true}}\n\n"))
    (should (equal (a2ui--jget seen "ok") t))))

(defun a2ui-test--a2a-buffer-count ()
  "Return the number of live A2A process buffers.
The process buffers are named \" *a2ui-a2a-out*\" and
\" *a2ui-a2a-err*\" with a leading space, so match the whole name."
  (seq-count (lambda (buffer)
               (string-match-p "a2ui-a2a-" (buffer-name buffer)))
             (buffer-list)))

(ert-deftest a2ui-a2a-failed-transfer-recovers ()
  ;; C1: curl fails on a refused port; the connection must leave
  ;; `busy', log a transport error and leak neither buffers nor files.
  (let* ((conn (a2ui--make-connection
                :name "a2a-fail" :kind 'a2a :version "v1.0" :state 'ready
                :url "http://127.0.0.1:9"
                :options (list :seen (make-hash-table :test #'equal))))
         (before (a2ui-test--a2a-buffer-count))
         (deadline (+ (float-time) 15))
         (finished nil)
         (sends 0))
    (unwind-protect
        (progn
          (a2ui--buffer-create conn)
          ;; Two sends: the measurement saw one leaked pair per request.
          (dotimes (_ 2)
            (setq sends (1+ sends))
            (a2ui-a2a-send-text conn "hello")
            (setq finished nil)
            (while (and (not finished) (< (float-time) deadline))
              (accept-process-output nil 0.05)
              (setq finished (eq (a2ui--connection-state conn) 'ready)))
            (unless finished
              (ert-fail
               (format "send %d timed out after 15s in state %S"
                       sends (a2ui--connection-state conn)))))
          (should (eq (a2ui--connection-state conn) 'ready))
          (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                         "TRANSPORT_ERROR"))
          (should (= (a2ui-test--a2a-buffer-count) before)))
      (when-let ((process (plist-get (a2ui--connection-options conn)
                                     :process)))
        (when (process-live-p process) (delete-process process)))
      (when (buffer-live-p (a2ui--connection-buffer conn))
        (kill-buffer (a2ui--connection-buffer conn))))))

(ert-deftest a2ui-mcp-send-http-missing-curl-reports ()
  ;; I1: a missing curl raised `file-missing' after the body file was
  ;; written; it must become a logged transport error with no leftovers.
  (let* ((conn (a2ui-test--mcp-conn))
         (errors nil)
         (a2ui-on-error-functions
          (list (lambda (_connection plist) (push (plist-get plist :code) errors))))
         (temp-files (a2ui-test--temp-count)))
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest _) (signal 'file-missing '("Searching for program" "curl")))))
      (a2ui--mcp-send-http conn (a2ui-mcp-request 1 "ping" nil)))
    (should (equal errors '("TRANSPORT_ERROR")))
    (should (= (a2ui-test--temp-count) temp-files))
    (should (eq (a2ui--connection-state conn) 'ready))))

(ert-deftest a2ui-a2a-start-process-missing-curl-reports ()
  ;; I1 on the A2A side: the same cleanup, driven through the split
  ;; start function so the failure path is exercised without a network.
  (let* ((conn (a2ui-test--conn))
         (errors nil)
         (a2ui-on-error-functions
          (list (lambda (_connection plist) (push (plist-get plist :code) errors))))
         (file (make-temp-file "a2ui_a2a" nil ".json"))
         (before (a2ui-test--a2a-buffer-count)))
    (with-temp-file file (insert "{}"))
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest _) (signal 'file-missing '("Searching for program" "curl")))))
      (should-not (a2ui--a2a-start-process conn file #'ignore)))
    (should (equal errors '("TRANSPORT_ERROR")))
    (should-not (file-exists-p file))
    (should (= (a2ui-test--a2a-buffer-count) before))
    (should (eq (a2ui--connection-state conn) 'ready))))

(ert-deftest a2ui-a2a-finish-failure-reports-and-clears ()
  ;; C1 at the unit level: a non-zero exit logs TRANSPORT_ERROR, kills
  ;; both buffers, deletes the body file and returns the state to ready.
  (let* ((before (a2ui-test--a2a-buffer-count))
         (conn (a2ui-test--conn))
         (file (make-temp-file "a2ui_a2a" nil ".json"))
         (stdout (generate-new-buffer " *a2ui-a2a-out*"))
         (stderr (generate-new-buffer " *a2ui-a2a-err*"))
         (process (make-process :name "a2ui-a2a-probe" :command '("true")
                                :noquery t)))
    (with-temp-file file (insert "{}"))
    (with-current-buffer stderr (insert "curl: (7) connect refused\n"))
    (setf (a2ui--connection-state conn) 'busy)
    (unwind-protect
        (progn
          (accept-process-output process 5)
          ;; Force the failure status the sentinel would see.
          (cl-letf (((symbol-function 'process-exit-status)
                     (lambda (_process) 7)))
            (a2ui--a2a-finish conn process file stdout stderr))
          (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                         "TRANSPORT_ERROR"))
          (should (string-match-p
                   "connect refused"
                   (plist-get (a2ui--connection-last-error conn) :message)))
          (should-not (file-exists-p file))
          (should-not (buffer-live-p stdout))
          (should-not (buffer-live-p stderr))
          (should (= (a2ui-test--a2a-buffer-count) before))
          (should (eq (a2ui--connection-state conn) 'ready))
          (should-not (plist-get (a2ui--connection-options conn) :process)))
      (when (file-exists-p file) (delete-file file))
      (dolist (buffer (list stdout stderr))
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (when (process-live-p process) (delete-process process)))))

(ert-deftest a2ui-a2a-finish-kills-buffers-on-success ()
  ;; The clean path must clean up the same way.
  (let* ((before (a2ui-test--a2a-buffer-count))
         (conn (a2ui-test--conn))
         (file (make-temp-file "a2ui_a2a" nil ".json"))
         (stdout (generate-new-buffer " *a2ui-a2a-out*"))
         (stderr (generate-new-buffer " *a2ui-a2a-err*"))
         (process (make-process :name "a2ui-a2a-probe" :command '("true")
                                :noquery t)))
    (with-temp-file file (insert "{}"))
    (setf (a2ui--connection-state conn) 'busy)
    (accept-process-output process 5)
    (unwind-protect
        (progn
          (a2ui--a2a-finish conn process file stdout stderr)
          (should-not (file-exists-p file))
          (should-not (buffer-live-p stdout))
          (should-not (buffer-live-p stderr))
          (should (= (a2ui-test--a2a-buffer-count) before))
          (should (eq (a2ui--connection-state conn) 'ready))
          (should-not (a2ui--connection-last-error conn)))
      (when (file-exists-p file) (delete-file file))
      (dolist (buffer (list stdout stderr))
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (when (process-live-p process) (delete-process process)))))

(defun a2ui-test--temp-count ()
  "Return the number of `a2ui_' temp files currently on disk."
  (length (file-expand-wildcards
           (expand-file-name "a2ui_*" temporary-file-directory))))

(ert-deftest a2ui-mcp-stdio-sentinel-closes-on-death ()
  ;; I3: a dead server must close the connection and report it, instead
  ;; of staying `ready' with an orphaned callback.
  (let* ((conn (a2ui-test--mcp-conn))
         (errors nil)
         (a2ui-on-error-functions
          (list (lambda (_connection plist) (push (plist-get plist :code) errors)))))
    (puthash 1 (lambda (&rest _) nil)
             (plist-get (a2ui--connection-options conn) :pending))
    (let* ((process (a2ui--mcp-start-stdio conn '("true")))
           (deadline (+ (float-time) 5)))
      (unwind-protect
          (progn
            (while (and (not (eq (a2ui--connection-state conn) 'closed))
                        (< (float-time) deadline))
              (accept-process-output process 0.05)
              (accept-process-output nil 0.02))
            (should (eq (a2ui--connection-state conn) 'closed))
            (should (equal errors '("TRANSPORT_ERROR")))
            (should (= (hash-table-count
                        (plist-get (a2ui--connection-options conn) :pending))
                       0)))
        (when (process-live-p process) (delete-process process))))))

(ert-deftest a2ui-a2a-finish-reports-json-error-body ()
  ;; I2: curl exits 0 on a 500 and the JSON error body is not SSE, so
  ;; nothing used to be reported.  It is a reply and must be handled.
  (let* ((before (a2ui-test--a2a-buffer-count))
         (conn (a2ui-test--conn))
         (file (make-temp-file "a2ui_a2a" nil ".json"))
         (stdout (generate-new-buffer " *a2ui-a2a-out*"))
         (stderr (generate-new-buffer " *a2ui-a2a-err*"))
         (process (make-process :name "a2ui-a2a-probe" :command '("true")
                                :noquery t))
         (errors nil))
    (with-temp-file file (insert "{}"))
    (with-current-buffer stdout
      (insert "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"error\":{\"code\":-32600,\"message\":\"nope\"}}"))
    (setf (a2ui--connection-state conn) 'busy)
    (accept-process-output process 5)
    (unwind-protect
        (let ((a2ui-on-error-functions
               (list (lambda (_connection plist)
                       (push (plist-get plist :code) errors)))))
          (a2ui--a2a-finish conn process file stdout stderr)
          (should (equal errors '("RPC_ERROR")))
          (should (eq (a2ui--connection-state conn) 'ready))
          (should (= (a2ui-test--a2a-buffer-count) before)))
      (when (file-exists-p file) (delete-file file))
      (dolist (buffer (list stdout stderr))
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (when (process-live-p process) (delete-process process)))))

(ert-deftest a2ui-a2a-finish-reports-unparsable-body ()
  ;; A non-SSE, non-JSON body (an HTML error page) is reported, not
  ;; silently dropped.
  (let* ((before (a2ui-test--a2a-buffer-count))
         (conn (a2ui-test--conn))
         (file (make-temp-file "a2ui_a2a" nil ".json"))
         (stdout (generate-new-buffer " *a2ui-a2a-out*"))
         (stderr (generate-new-buffer " *a2ui-a2a-err*"))
         (process (make-process :name "a2ui-a2a-probe" :command '("true")
                                :noquery t)))
    (with-temp-file file (insert "{}"))
    (with-current-buffer stdout (insert "<html>500 Internal Server Error</html>"))
    (setf (a2ui--connection-state conn) 'busy)
    (accept-process-output process 5)
    (unwind-protect
        (progn
          (a2ui--a2a-finish conn process file stdout stderr)
          (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                         "TRANSPORT_ERROR"))
          (should (string-match-p
                   "500 Internal Server Error"
                   (plist-get (a2ui--connection-last-error conn) :message)))
          (should (= (a2ui-test--a2a-buffer-count) before)))
      (when (file-exists-p file) (delete-file file))
      (dolist (buffer (list stdout stderr))
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (when (process-live-p process) (delete-process process)))))

;;; AG-UI direct mode

(ert-deftest a2ui-a2a-agui-request-shape ()
  (let* ((conn (a2ui-test--conn))
         (request (a2ui-a2a-agui-request conn "hello")))
    (should (stringp (a2ui--jget request "threadId")))
    (should (stringp (a2ui--jget request "runId")))
    (let* ((messages (a2ui--jget request "messages"))
           (first (aref messages 0)))
      (should (equal (a2ui--jget first "role") "user"))
      (should (equal (a2ui--jget first "content") "hello")))
    (let ((props (a2ui--jget request "forwardedProps")))
      ;; Capabilities must travel here or the run fails with RUN_ERROR.
      (should (a2ui--jget props "a2uiRendererCapabilities"))
      (should (a2ui--jget props "a2uiClientCapabilities")))))

(ert-deftest a2ui-a2a-agui-request-carries-the-dialog ()
  ;; AG-UI carries the conversation in `messages': the history comes first.
  (let* ((conn (a2ui-test--conn)))
    (a2ui--agui-remember conn (list (cons "id" "u1") (cons "role" "user")
                                    (cons "content" "меня зовут Василий")))
    (a2ui--agui-remember conn (list (cons "id" "a1") (cons "role" "assistant")
                                    (cons "content" "Запомнил.")))
    (let* ((request (a2ui-a2a-agui-request conn "как меня зовут?"))
           (messages (a2ui--jget request "messages")))
      (should (= (length messages) 3))
      (should (equal (a2ui--jget (aref messages 0) "role") "user"))
      (should (equal (a2ui--jget (aref messages 1) "role") "assistant"))
      (should (equal (a2ui--jget (aref messages 1) "content") "Запомнил."))
      (should (equal (a2ui--jget (aref messages 2) "content")
                     "как меня зовут?")))))

(ert-deftest a2ui-a2a-agui-turn-records-user-and-assistant ()
  ;; За ход клиент записывает свою реплику и ответ агента (текст или
  ;; поверхность), и следующий запрос несёт их в messages.
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair))
         (bodies nil)
         (a2ui--render-synchronously t))
    (unwind-protect
        (progn
          (setf (a2ui--connection-options conn)
                (plist-put (a2ui--connection-options conn) :protocol 'agui))
          (cl-letf (((symbol-function 'a2ui--a2a-start-process)
                     (lambda (_connection file _handler)
                       (with-temp-buffer
                         (insert-file-contents file)
                         (push (buffer-string) bodies))
                       nil)))
            (a2ui-a2a-send-text conn "Меня зовут Василий")
            (a2ui--a2a-text-event
             conn (a2ui-json-parse "{\"type\":\"TEXT_MESSAGE_START\",\"messageId\":\"t1\"}"))
            (a2ui--a2a-text-event
             conn (a2ui-json-parse "{\"type\":\"TEXT_MESSAGE_CONTENT\",\"messageId\":\"t1\",\"delta\":\"Запомнил.\"}"))
            (a2ui--a2a-text-event
             conn (a2ui-json-parse "{\"type\":\"TEXT_MESSAGE_END\",\"messageId\":\"t1\"}"))
            (a2ui-a2a-send-text conn "Как меня зовут?"))
          (let* ((second (a2ui-json-parse (car bodies)))
                 (messages (a2ui--jget second "messages")))
            (should (= (length messages) 3))
            (should (equal (a2ui--jget (aref messages 0) "content")
                           "Меня зовут Василий"))
            (should (equal (a2ui--jget (aref messages 1) "role") "assistant"))
            (should (equal (a2ui--jget (aref messages 1) "content") "Запомнил."))
            (should (equal (a2ui--jget (aref messages 2) "content")
                           "Как меня зовут?"))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-a2a-agui-run-error-drops-the-turn ()
  ;; Сорвавшийся запуск не оставляет в истории ни своей реплики, ни ответа.
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair))
         (a2ui--render-synchronously t))
    (unwind-protect
        (progn
          (a2ui--agui-open-turn conn (a2ui-a2a-agui-request conn "привет"))
          (a2ui--agui-note-answer conn "половина" t)
          (a2ui-a2a-event-envelopes
           conn (list :data "{\"type\":\"RUN_ERROR\",\"message\":\"сломалось\"}"))
          (should (null (a2ui--agui-history conn)))
          (should-not (plist-get (a2ui--connection-options conn) :agui-answer-open)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-a2a-agui-surface-only-turn-records-surface-text ()
  ;; Ответ одной поверхностью: assistant-сообщением становится её текст.
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair))
         (a2ui--render-synchronously t))
    (unwind-protect
        (progn
          (setf (a2ui--connection-options conn)
                (plist-put (a2ui--connection-options conn) :protocol 'agui))
          (a2ui--agui-open-turn conn (a2ui-a2a-agui-request conn "покажи питомцев"))
          (a2ui-handle-message
           conn (a2ui-json-parse "{\"version\":\"1.0\",\"createSurface\":{\"surfaceId\":\"main\",\"catalogId\":\"c\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"t\"]},{\"id\":\"t\",\"component\":\"Text\",\"text\":\"Питомцы со статусом available\"}]}}"))
          (a2ui--agui-finish-turn conn)
          (let* ((history (a2ui--agui-history conn))
                 (last (car (last history))))
            (should (equal (a2ui--jget last "role") "assistant"))
            (should (string-match-p "Питомцы со статусом available"
                                    (a2ui--jget last "content")))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-a2a-agui-request-reuses-the-thread ()
  (let* ((conn (a2ui-test--conn)))
    (setf (a2ui--connection-context-id conn) "thread-1")
    (should (equal (a2ui--jget (a2ui-a2a-agui-request conn "x") "threadId")
                   "thread-1"))))

(ert-deftest a2ui-a2a-send-text-uses-the-agui-body ()
  (let* ((conn (a2ui-test--conn))
         (captured nil))
    (setf (a2ui--connection-options conn) (list :protocol 'agui))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (_connection file _handler)
                 (with-temp-buffer
                   (insert-file-contents file)
                   (setq captured (buffer-string)))
                 nil)))
      (a2ui-a2a-send-text conn "hi"))
    (should (string-match-p "\"threadId\"" captured))
    (should (string-match-p "\"forwardedProps\"" captured))
    (should-not (string-match-p "\"jsonrpc\"" captured))))

(ert-deftest a2ui-a2a-send-text-keeps-jsonrpc-for-a2a ()
  (let* ((conn (a2ui-test--conn))
         (captured nil))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (_connection file _handler)
                 (with-temp-buffer
                   (insert-file-contents file)
                   (setq captured (buffer-string)))
                 nil)))
      (a2ui-a2a-send-text conn "hi"))
    (should (string-match-p "\"jsonrpc\"" captured))
    (should-not (string-match-p "\"forwardedProps\"" captured))))

(ert-deftest a2ui-a2a-agui-run-started-captures-the-thread ()
  (let* ((conn (a2ui-test--conn))
         (event (list :data "{\"type\":\"RUN_STARTED\",\"threadId\":\"tok-9\",\"runId\":\"r1\"}")))
    (should-not (a2ui-a2a-event-envelopes conn event))
    (should (equal (a2ui--connection-context-id conn) "tok-9"))))

(ert-deftest a2ui-a2a-agui-run-error-is-reported ()
  (let* ((conn (a2ui-test--conn))
         (codes nil)
         (a2ui-on-error-functions
          (list (lambda (_connection plist) (push (plist-get plist :code) codes))))
         (event (list :data "{\"type\":\"RUN_ERROR\",\"message\":\"capabilities missing\"}")))
    (should-not (a2ui-a2a-event-envelopes conn event))
    (should (equal codes '("RUN_ERROR")))))

(ert-deftest a2ui-a2a-headers-send-authorization ()
  (let ((conn (a2ui-test--conn)))
    (setf (a2ui--connection-options conn) (list :authorization "Bearer t0k"))
    (should (equal (cdr (assoc "Authorization" (a2ui-a2a-headers conn)))
                   "Bearer t0k"))
    (setf (a2ui--connection-options conn) nil)
    (should-not (assoc "Authorization" (a2ui-a2a-headers conn)))))

(ert-deftest a2ui-a2a-headers-drop-the-extension-for-agui ()
  (let ((conn (a2ui-test--conn)))
    (setf (a2ui--connection-options conn) (list :protocol 'agui))
    (should-not (assoc "X-A2A-Extensions" (a2ui-a2a-headers conn)))
    (setf (a2ui--connection-options conn) (list :protocol 'a2a))
    (should (assoc "X-A2A-Extensions" (a2ui-a2a-headers conn)))))

(ert-deftest a2ui-a2a-stderr-note-drops-the-emacs-note ()
  (should (equal (a2ui--stderr-note "Process a2ui-a2a stderr finished") ""))
  (should (equal (a2ui--stderr-note "real failure\nProcess x stderr finished")
                 "real failure")))

(ert-deftest a2ui-a2a-error-json-body-is-reported ()
  ;; A 401 body is JSON but not a reply; it used to be parsed into silence.
  (should-not (a2ui--a2a-meaningful-reply-p
               (a2ui-json-parse "{\"detail\":\"Not Found\"}")))
  (should (a2ui--a2a-meaningful-reply-p
           (a2ui-json-parse "{\"jsonrpc\":\"2.0\",\"result\":{}}")))
  (should (a2ui--a2a-meaningful-reply-p
           (a2ui-json-parse "{\"type\":\"RUN_STARTED\"}"))
          )
  (should (a2ui--a2a-meaningful-reply-p
           (a2ui-json-parse "{\"createSurface\":{\"surfaceId\":\"s\"}}"))))

(ert-deftest a2ui-a2a-send-text-handles-non-ascii ()
  ;; A Cyrillic prompt used to die in the temp-file write, which asked
  ;; Emacs to choose a coding system.  The escape keeps this file ASCII.
  (let* ((conn (a2ui-test--conn))
         (text "\u044f\u0447\u043c\u0435\u043d\u044c, 5 \u0433\u0430")
         (captured nil))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (_connection file _handler)
                 (let ((coding-system-for-read 'utf-8-unix))
                   (with-temp-buffer
                     (insert-file-contents file)
                     (setq captured (buffer-string))))
                 nil)))
      (a2ui-a2a-send-text conn text))
    (should (string-match-p "\u044f\u0447\u043c\u0435\u043d\u044c" captured))))

(ert-deftest a2ui-a2a-agui-action-request-shape ()
  ;; The canonical AG-UI binding: the action travels in
  ;; forwardedProps.a2uiAction.userAction and messages is empty.
  (let* ((conn (a2ui-test--conn))
         (envelope (a2ui-json-parse
                    "{\"version\":\"1.0\",\"action\":{\"name\":\"save\",\"surfaceId\":\"s\",\"sourceComponentId\":\"b\",\"timestamp\":\"t\",\"context\":{\"area\":\"5 ha\"}}}"))
         (request (a2ui-a2a-agui-action-request conn envelope))
         (props (a2ui--jget request "forwardedProps"))
         (user-action (a2ui--jget (a2ui--jget props "a2uiAction") "userAction")))
    (should (equal (length (a2ui--jget request "messages")) 0))
    (should (stringp (a2ui--jget request "threadId")))
    (should (stringp (a2ui--jget request "runId")))
    (should (equal (a2ui--jget user-action "name") "save"))
    (should (equal (a2ui--jget user-action "surfaceId") "s"))
    (should (equal (a2ui--jget user-action "sourceComponentId") "b"))
    (should (equal (a2ui--jget user-action "timestamp") "t"))
    (should (equal (a2ui--jget user-action "context")
                   (a2ui-json-parse "{\"area\":\"5 ha\"}")))
    ;; Both capability keys travel or the run fails with RUN_ERROR.
    (should (equal (a2ui--jget props "a2uiRendererCapabilities")
                   (a2ui-get-client-capabilities "v0.9")))
    (should (equal (a2ui--jget props "a2uiClientCapabilities")
                   (a2ui-get-client-capabilities "v0.9")))))

(ert-deftest a2ui-a2a-agui-action-request-v08-useraction ()
  ;; v0.8 spells the payload `userAction'; it lands in the same slot.
  (let* ((conn (a2ui-test--conn))
         (envelope (a2ui-json-parse
                    "{\"version\":\"v0.8\",\"userAction\":{\"name\":\"order_submit\",\"surfaceId\":\"form\",\"sourceComponentId\":\"go\",\"timestamp\":\"t\",\"context\":{\"crop\":\"wheat\"}}}"))
         (request (a2ui-a2a-agui-action-request conn envelope))
         (user-action (a2ui--jget
                       (a2ui--jget (a2ui--jget request "forwardedProps")
                                   "a2uiAction")
                       "userAction")))
    (should (equal (length (a2ui--jget request "messages")) 0))
    (should (equal (a2ui--jget user-action "name") "order_submit"))
    (should (equal (a2ui--jget user-action "surfaceId") "form"))
    (should (equal (a2ui--jget user-action "sourceComponentId") "go"))
    (should (equal (a2ui--jget user-action "timestamp") "t"))
    (should (equal (a2ui--jget user-action "context")
                   (a2ui-json-parse "{\"crop\":\"wheat\"}")))))

(ert-deftest a2ui-a2a-agui-action-request-keeps-messages-clean ()
  ;; Not one serialized A2UI envelope in `messages': the action JSON
  ;; appears only under forwardedProps.
  (let* ((conn (a2ui-test--conn))
         (envelope (a2ui-json-parse
                    "{\"version\":\"1.0\",\"action\":{\"name\":\"save\",\"surfaceId\":\"s\",\"sourceComponentId\":\"b\",\"context\":{\"area\":\"5 ha\"}}}"))
         (body (a2ui-json-serialize
                (a2ui-a2a-agui-action-request conn envelope)))
         (request (a2ui-json-parse body)))
    (should (equal (length (a2ui--jget request "messages")) 0))
    (should-not (string-match-p "\"role\"" body))
    (should-not (string-match-p "\"content\"" body))
    (should-not (string-match-p "\"version\"" body))
    (should (string-match-p "\"forwardedProps\"" body))
    (should (string-match-p "\"userAction\"" body))
    (should (string-match-p "\"save\"" body))))

(ert-deftest a2ui-a2a-custom-reset-drops-surfaces ()
  ;; `a2ui_reset' tells the renderer to clear the screen before a restore.
  (let* ((conn (a2ui-test--conn))
         (a2ui--render-synchronously t)
         (event (list :data "{\"type\":\"CUSTOM\",\"name\":\"a2ui_reset\",\"value\":{}}")))
    (a2ui--surface-ensure conn "s" "v1.0")
    (should (= 1 (hash-table-count (a2ui--connection-surfaces conn))))
    (should-not (a2ui-a2a-event-envelopes conn event))
    (should (= 0 (hash-table-count (a2ui--connection-surfaces conn))))
    (should-not (a2ui--connection-surface-order conn))))

(ert-deftest a2ui-a2a-custom-error-is-reported ()
  ;; A block the server refused to validate must not vanish.
  (let* ((conn (a2ui-test--conn))
         (a2ui--render-synchronously t)
         (reported nil)
         (a2ui-on-error-functions
          (list (lambda (_connection plist) (push plist reported))))
         (event (list :data "{\"type\":\"CUSTOM\",\"name\":\"a2ui_error\",\"value\":{\"code\":\"SCHEMA_INVALID\",\"message\":\"unknown property\"}}")))
    (should-not (a2ui-a2a-event-envelopes conn event))
    (should (equal (plist-get (car reported) :code) "SCHEMA_INVALID"))
    (should (equal (plist-get (car reported) :message) "unknown property"))
    (should (eq (plist-get (car reported) :source) 'a2ui))))

(ert-deftest a2ui-a2a-custom-status-sets-the-progress-text ()
  ;; Progress events have no surface; they become the mode-line text.
  (let* ((conn (a2ui-test--conn))
         (a2ui--render-synchronously t)
         (started (list :data "{\"type\":\"RUN_STARTED\",\"threadId\":\"t-1\"}"))
         (status (list :data "{\"type\":\"CUSTOM\",\"name\":\"tool_progress\",\"value\":{\"text\":\"ищу поле\"}}"))
         (finished (list :data "{\"type\":\"RUN_FINISHED\"}")))
    (a2ui-a2a-event-envelopes conn started)
    (a2ui-a2a-event-envelopes conn status)
    (should (equal (a2ui--connection-status conn) "ищу поле"))
    (a2ui-a2a-event-envelopes conn finished)
    (should-not (a2ui--connection-status conn))))

(ert-deftest a2ui-a2a-send-envelope-uses-the-agui-body ()
  (let* ((conn (a2ui-test--conn))
         (captured nil))
    (setf (a2ui--connection-options conn) (list :protocol 'agui))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (_connection file _handler)
                 (let ((coding-system-for-read 'utf-8-unix))
                   (with-temp-buffer
                     (insert-file-contents file)
                     (setq captured (buffer-string))))
                 nil)))
      (a2ui-a2a-send-envelope
       conn
       (a2ui-json-parse "{\"version\":\"1.0\",\"action\":{\"name\":\"go\"}}")))
    (should (string-match-p "\"forwardedProps\"" captured))
    (should-not (string-match-p "\"jsonrpc\"" captured))
    (should (string-match-p "action" captured))))

(ert-deftest a2ui-json-embed-survives-non-ascii ()
  ;; a2ui-json-serialize returns a unibyte UTF-8 string on Emacs 30.1+
  ;; and a multibyte string on Emacs 29.x/fallback; embedding a unibyte
  ;; non-ASCII string as a JSON value fails with "json-value-p".  The
  ;; action path depends on this round-tripping for both forms.
  (let* ((text "\u044f\u0447\u043c\u0435\u043d\u044c")
         (json (a2ui-json-serialize (list (cons "crop" text)))))
    (should (equal (a2ui--jget (a2ui-json-parse json) "crop") text))
    (let ((embedded (a2ui-json-embed (list (cons "crop" text)))))
      (should (multibyte-string-p embedded))
      (should (equal (a2ui--jget (a2ui-json-parse embedded) "crop") text))
      ;; and the embedded string is itself serializable
      (let* ((body (list (cons "content" embedded)))
             (back (a2ui-json-parse (a2ui-json-serialize body))))
        (should (equal (a2ui--jget (a2ui-json-parse (a2ui--jget back "content"))
                                   "crop")
                       text))))
    ;; (a) serializer output is multibyte
    (let ((multibyte-json "{\"crop\":\"\u044f\u0447\u043c\u0435\u043d\u044c\"}"))
      (should (multibyte-string-p multibyte-json))
      (cl-letf (((symbol-function 'a2ui-json-serialize)
                 (lambda (_object) multibyte-json)))
        (let ((embedded (a2ui-json-embed (list (cons "crop" text)))))
          (should (equal embedded multibyte-json))
          (should (multibyte-string-p embedded)))))
    ;; (b) serializer output is unibyte UTF-8
    (let ((unibyte-json (encode-coding-string
                         "{\"crop\":\"\u044f\u0447\u043c\u0435\u043d\u044c\"}"
                         'utf-8)))
      (should-not (multibyte-string-p unibyte-json))
      (cl-letf (((symbol-function 'a2ui-json-serialize)
                 (lambda (_object) unibyte-json)))
        (let ((embedded (a2ui-json-embed (list (cons "crop" text)))))
          (should (multibyte-string-p embedded))
          (should (equal (a2ui--jget (a2ui-json-parse embedded) "crop")
                         text)))))))

(ert-deftest a2ui-a2a-authorization-connection-option-wins ()
  ;; The connection option must win over auth-source, and stopping at
  ;; the first hit means auth-source is never even consulted.
  (let ((conn (a2ui-test--conn))
        (asked 0))
    (setf (a2ui--connection-url conn) "https://a2ui-demo.tun.memonik.ru/awp")
    (setf (a2ui--connection-options conn) (list :authorization "Bearer conn"))
    (cl-letf (((symbol-function 'auth-source-search)
               (lambda (&rest _) (cl-incf asked) (list (list :secret "tok")))))
      (should (equal (a2ui--authorization conn) "Bearer conn"))
      (should (equal (cdr (assoc "Authorization" (a2ui-a2a-headers conn)))
                     "Bearer conn")))
    (should (zerop asked))))

(ert-deftest a2ui-a2a-authorization-from-authinfo ()
  ;; Emacs hands :secret back either as a string or as a function that
  ;; yields one; both must resolve, and a bare token gains the prefix.
  (let ((conn (a2ui-test--conn))
        (a2ui-authorization-header nil))
    (setf (a2ui--connection-url conn) "https://a2ui-demo.tun.memonik.ru/awp")
    (setf (a2ui--connection-options conn) nil)
    (cl-letf (((symbol-function 'auth-source-search)
               (lambda (&rest _) (list (list :host "h" :secret "t0k")))))
      (should (equal (a2ui--authorization conn) "Bearer t0k")))
    ;; A real auth-source entry is a plist whose :secret is a closure;
    ;; the shorthand dotted pair is accepted too.
    (dolist (stub (list (list (cons :secret "t0k"))
                        (list (list :secret (lambda () "t0k")))
                        (list (cons :secret (lambda () "t0k")))))
      (cl-letf (((symbol-function 'auth-source-search)
                 (lambda (&rest _) stub)))
        (should (equal (a2ui--authorization conn) "Bearer t0k"))
        (should (equal (cdr (assoc "Authorization" (a2ui-a2a-headers conn)))
                       "Bearer t0k"))))
    ;; Non-string secrets and signaling functions resolve to nil.
    (should-not (a2ui--auth-entry-secret (list :secret 42)))
    (should-not (a2ui--auth-entry-secret (list :secret (lambda () 42))))
    (should-not (a2ui--auth-entry-secret
                 (list :secret (lambda () (error "boom")))))
    ;; A malformed function secret must not block the global header fallback.
    (let ((a2ui-authorization-header "Bearer global"))
      (cl-letf (((symbol-function 'auth-source-search)
                 (lambda (&rest _) (list (list :secret (lambda () 42))))))
        (should (equal (a2ui--authorization conn) "Bearer global"))
        (should (equal (cdr (assoc "Authorization" (a2ui-a2a-headers conn)))
                       "Bearer global"))))))

(ert-deftest a2ui-a2a-authorization-absent ()
  (let ((conn (a2ui-test--conn))
        (a2ui-authorization-header nil))
    (setf (a2ui--connection-url conn) "https://a2ui-demo.tun.memonik.ru/awp")
    (setf (a2ui--connection-options conn) nil)
    (cl-letf (((symbol-function 'auth-source-search) (lambda (&rest _) nil)))
      (should-not (a2ui--authorization conn))
      (should-not (assoc "Authorization" (a2ui-a2a-headers conn))))))

;;; Agent prose

(defun a2ui-test--prose-buffer ()
  "Return (CONNECTION . BUFFER) for a connection ready to render prose."
  (let ((conn (a2ui--make-connection
               :name "prose" :kind 'a2a :version "v1.0" :state 'ready
               :options (list :seen (make-hash-table :test #'equal)))))
    (cons conn (a2ui--buffer-create conn))))

(defun a2ui-test--occurrences (string text)
  "Return how many times STRING occurs in TEXT, as a plain substring."
  (let ((start 0) (count 0))
    (while (string-match (regexp-quote string) text start)
      (setq count (1+ count)
            start (match-end 0)))
    count))

(ert-deftest a2ui-a2a-result-text-extraction ()
  (let ((text-result
         (a2ui-json-parse
          (concat "{\"kind\":\"status-update\",\"status\":{\"state\":\"working\","
                  "\"message\":{\"role\":\"agent\",\"parts\":[{\"kind\":\"text\","
                  "\"text\":\"Please sign in below.\"}]}}}")))
        (data-only
         (a2ui-json-parse
          (concat "{\"kind\":\"status-update\",\"status\":{\"message\":{\"parts\":"
                  "[{\"kind\":\"data\",\"metadata\":{\"mimeType\":"
                  "\"application/json+a2ui\"},\"data\":{\"deleteSurface\":"
                  "{\"surfaceId\":\"s\"}}}]}}}")))
        (task-history
         (a2ui-json-parse
          (concat "{\"kind\":\"task\",\"history\":["
                  "{\"kind\":\"message\",\"role\":\"user\",\"parts\":["
                  "{\"kind\":\"text\",\"text\":\"Show a login form\"}]},"
                  "{\"kind\":\"message\",\"role\":\"agent\",\"parts\":["
                  "{\"kind\":\"text\",\"text\":\"You are now signed in.\"}]}"
                  "]}"))))
    (should (equal (a2ui--a2a-result-text text-result) "Please sign in below."))
    (should-not (a2ui--a2a-result-text data-only))
    (should (equal (a2ui--a2a-result-text task-history)
                   "You are now signed in."))
    ;; The prompt echo is a user message and must not read as prose.
    (should-not (a2ui--a2a-result-text
                 (a2ui-json-parse
                  (concat "{\"kind\":\"status-update\",\"status\":{\"message\":"
                          "{\"role\":\"user\",\"parts\":[{\"kind\":\"text\","
                          "\"text\":\"Show a login form\"}]}}}"))))))

(ert-deftest a2ui-render-agent-text-appended ()
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair)))
    (unwind-protect
        (progn
          (a2ui-register-component
           "ProseProbe" (lambda (_node _context _surface)
                          (vui-text "probe-body")))
          (dolist (message
                   '("{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}}"
                     "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"ProseProbe\"}]}}"))
            (a2ui-apply-result conn (a2ui-handle-message
                                     conn (a2ui-json-parse message))))
          (a2ui--flush conn)
          (with-current-buffer buffer
            (vui-flush-sync)
            (should (string-match-p "\\[s\\]" (buffer-string)))
            (should (string-match-p "probe-body" (buffer-string)))
            (a2ui--insert-agent-text conn "Please sign in below.")
            (vui-flush-sync)
            (should (string-match-p "Please sign in below\\." (buffer-string)))
            (should (string-match-p "probe-body" (buffer-string)))
            (a2ui--insert-agent-text conn "Signed in.")
            (vui-flush-sync)
            (should (= (a2ui-test--occurrences "Signed in." (buffer-string)) 1))
            (should (= (a2ui-test--occurrences "Please sign in below."
                                               (buffer-string))
                       1))
            ;; Each flush is its own paragraph, after the surfaces.
            (should (string-match-p
                     "Please sign in below\\.\n+Signed in\\."
                     (buffer-string)))
            (should (< (save-excursion
                         (goto-char (point-min))
                         (search-forward "probe-body")
                         (point))
                       (save-excursion
                         (goto-char (point-min))
                         (search-forward "Please sign in below.")
                         (point))))))
      (a2ui-unregister-component "ProseProbe")
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-agui-text-message-accumulates ()
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair))
         (event (lambda (payload)
                  (list :event "message"
                        :data (a2ui-json-serialize
                               (a2ui-json-parse payload))))))
    (unwind-protect
        (progn
          (should-not (a2ui-a2a-event-envelopes
                       conn (funcall event
                                     "{\"type\":\"TEXT_MESSAGE_START\",\"messageId\":\"m1\"}")))
          (should-not (a2ui-a2a-event-envelopes
                       conn (funcall event
                                     "{\"type\":\"TEXT_MESSAGE_CONTENT\",\"messageId\":\"m1\",\"delta\":\"Hello\"}")))
          (should-not (a2ui-a2a-event-envelopes
                       conn (funcall event
                                     "{\"type\":\"TEXT_MESSAGE_CONTENT\",\"messageId\":\"m1\",\"delta\":\", world\"}")))
          (should (equal (cdr (plist-get (a2ui--connection-options conn)
                                         :text-buffer))
                         "Hello, world"))
          (should-not (a2ui-a2a-event-envelopes
                       conn (funcall event
                                     "{\"type\":\"TEXT_MESSAGE_END\",\"messageId\":\"m1\"}")))
          (should-not (plist-get (a2ui--connection-options conn) :text-buffer))
          (with-current-buffer buffer
            (vui-flush-sync)
            (should (= (a2ui-test--occurrences "Hello, world" (buffer-string)) 1))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-render-agent-text-ignores-blank ()
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair)))
    (unwind-protect
        (with-current-buffer buffer
          (let ((before (buffer-size)))
            (dolist (text (list nil "" "   " "\n\t \n"))
              (a2ui--insert-agent-text conn text)
              (vui-flush-sync)
              (should (= (buffer-size) before)))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-vui-agent-text-uses-stream ()
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair)))
    (unwind-protect
        (with-current-buffer buffer
          (a2ui--insert-agent-text conn "First paragraph.")
          (vui-flush-sync)
          (should (string-match-p "First paragraph\\." (buffer-string)))
          (a2ui--insert-agent-text conn "Second paragraph.")
          (vui-flush-sync)
          (should (string-match-p
                   "First paragraph\\.\n+Second paragraph\\."
                   (buffer-string))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-render-refresh-preserves-agent-text ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"surface body\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result)))
    (unwind-protect
        (with-current-buffer buffer
          (a2ui--insert-agent-text conn "Agent reply.")
          (vui-flush-sync)
          (should (string-match-p "Agent reply\\." (buffer-string)))
          (a2ui-render-connection conn)
          (vui-flush-sync)
          (should (string-match-p "Agent reply\\." (buffer-string)))
          (should (string-match-p "surface body" (buffer-string)))
          (a2ui-refresh)
          (vui-flush-sync)
          (should (string-match-p "Agent reply\\." (buffer-string)))
          (should (string-match-p "surface body" (buffer-string))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-vui-stream-chunk-replaces-last-item ()
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair)))
    (unwind-protect
        (with-current-buffer buffer
          (a2ui--a2a-chunk-grow conn "m1" "Hel" "Hello" nil)
          (vui-flush-sync)
          (should (string-match-p "Hello" (buffer-string)))
          (a2ui--a2a-chunk-grow conn "m1" "lo" "Hello" t)
          (vui-flush-sync)
          (should (string-match-p "Hello" (buffer-string)))
          (should (= (a2ui-test--occurrences "Hello" (buffer-string)) 1)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

;;; MCP Streamable HTTP session state

(defun a2ui-test--mcp-http-conn (&rest options)
  "Return an HTTP MCP connection with OPTIONS merged into its plist."
  (let ((conn (a2ui-test--mcp-conn)))
    (a2ui--mcp-set-option conn :url "http://localhost:9/mcp")
    (while options
      (a2ui--mcp-set-option conn (car options) (cadr options))
      (setq options (cddr options)))
    conn))

(ert-deftest a2ui-mcp-curl-args-dumps-headers ()
  ;; Without the dump the session id in the reply headers is unreachable.
  (let* ((conn (a2ui-test--mcp-http-conn))
         (curl (a2ui--mcp-curl-args conn "/tmp/a2ui_body.json"))
         (args (plist-get curl :args))
         (header-file (plist-get curl :header-file)))
    (should (member "--dump-header" args))
    (should (equal (cadr (member "--dump-header" args)) header-file))
    (should (stringp header-file))
    (should (member (concat "@" "/tmp/a2ui_body.json") args))))

(ert-deftest a2ui-mcp-http-session-id-parsed ()
  ;; HTTP header names are case-insensitive; a conforming server may
  ;; spell the header any way it likes.
  (should (equal (a2ui--mcp-session-id-from-headers
                  "HTTP/1.1 200 OK\r\nMcp-Session-Id: abc123\r\n\r\n")
                 "abc123"))
  (should (equal (a2ui--mcp-session-id-from-headers
                  "HTTP/1.1 200 OK\r\nmcp-session-id: abc123\r\n\r\n")
                 "abc123"))
  (should-not (a2ui--mcp-session-id-from-headers
               "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n")))

(ert-deftest a2ui-mcp-http-request-headers ()
  (let* ((conn (a2ui-test--mcp-http-conn
                :session-id "S1" :protocol-version "2025-06-18"))
         (args (plist-get (a2ui--mcp-curl-args conn "/tmp/a2ui_body.json")
                          :args)))
    (should (member "Mcp-Session-Id: S1" args))
    (should (member "MCP-Protocol-Version: 2025-06-18" args)))
  (let* ((conn (a2ui-test--mcp-http-conn))
         (args (plist-get (a2ui--mcp-curl-args conn "/tmp/a2ui_body.json")
                          :args)))
    (should-not (seq-some (lambda (arg) (string-prefix-p "Mcp-Session-Id:" arg))
                          args))
    (should-not (seq-some (lambda (arg) (string-prefix-p "MCP-Protocol-Version:" arg))
                          args))))

(ert-deftest a2ui-render-file-reports-unusable-input ()
  ;; A file that yields no envelope must say so, not open an empty
  ;; buffer that looks like a stream which carried nothing.
  (let ((file (make-temp-file "a2ui_garbage" nil ".json")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{ this is not json "))
          (let ((error-data (should-error (a2ui-render-file file)
                                          :type 'user-error)))
            (should (equal (car error-data) 'user-error))
            (should (string-match-p "no A2UI messages"
                                    (cadr error-data)))
            (should (string-match-p (regexp-quote file)
                                    (cadr error-data)))))
      (delete-file file))))

(ert-deftest a2ui-render-file-still-renders-official-wrapper ()
  ;; Pins the wrapper path: the unusable-input fix must not turn the
  ;; 129 official examples into an error.
  (let ((file (make-temp-file "a2ui_wrapper" nil ".json"))
        (buffer nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert
             (concat
              "{\"name\":\"x\",\"description\":\"y\",\"messages\":["
              "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\","
              "\"components\":[{\"id\":\"root\",\"component\":\"Text\","
              "\"text\":\"wrapped\"}]}}]}")))
          (let ((connection (a2ui-render-file file)))
            (setq buffer (a2ui--connection-buffer connection))
            (should (gethash "s" (a2ui--connection-surfaces connection)))
            (with-current-buffer buffer
              (should (string-match-p "wrapped" (buffer-string))))))
      (delete-file file)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-render-file-simulate-array-matches-plain ()
  ;; SIMULATE must exercise the streaming parser without changing what
  ;; a JSON array renders to.
  (let ((file (make-temp-file "a2ui_array" nil ".json"))
        (plain-buffer nil)
        (simulated-buffer nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert
             (concat
              "[{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"c\"}},"
              "{\"updateComponents\":{\"surfaceId\":\"s\","
              "\"components\":[{\"id\":\"root\",\"component\":\"Text\","
              "\"text\":\"streamed\"}]}}]")))
          (let* ((plain (a2ui-render-file file))
                 (simulated (a2ui-render-file file t)))
            (setq plain-buffer (a2ui--connection-buffer plain)
                  simulated-buffer (a2ui--connection-buffer simulated))
            (should (equal (a2ui--connection-surface-order simulated)
                           (a2ui--connection-surface-order plain)))
            (should (equal (with-current-buffer simulated-buffer
                             (buffer-string))
                           (with-current-buffer plain-buffer
                             (buffer-string))))
            (with-current-buffer simulated-buffer
              (should (string-match-p "streamed" (buffer-string))))))
      (delete-file file)
      (when (buffer-live-p plain-buffer) (kill-buffer plain-buffer))
      (when (buffer-live-p simulated-buffer) (kill-buffer simulated-buffer)))))

(ert-deftest a2ui-a2a-action-part-without-connection ()
  "The action part names the MIME and carries the envelope unchanged."
  (let ((envelope (a2ui-json-parse
                   "{\"action\":{\"name\":\"go\",\"surfaceId\":\"s\",\"sourceComponentId\":\"b\",\"timestamp\":\"t\",\"context\":{}}}")))
    (let ((part (a2ui-a2a-action-part envelope)))
      (should (equal (a2ui--jget part "kind") "data"))
      (should (equal (a2ui--jget (a2ui--jget part "metadata") "mimeType")
                     a2ui-a2a-mime-canonical))
      (should (eq (a2ui--jget part "data") envelope)))
    (let ((a2ui-write-deprecated-mime t))
      (let ((part (a2ui-a2a-action-part envelope)))
        (should (equal (a2ui--jget (a2ui--jget part "metadata") "mimeType")
                       a2ui-a2a-mime-legacy))
        (should (eq (a2ui--jget part "data") envelope))))))

(ert-deftest a2ui-connect-a2a-interactive-spec ()
  "The interactive spec prompts for url, version and buffer name."
  (should (= (length (split-string (cadr (interactive-form #'a2ui-connect-a2a))
                                   "\n"))
             3))
  (let* ((seen nil)
         (connection (a2ui-test--conn)))
    (cl-letf (((symbol-function 'a2ui-a2a-connect)
               (lambda (_url version _name) (setq seen version) connection)))
      (a2ui-connect-a2a "https://example.test" "v0.9")
      (should (equal seen "v0.9")))))

(ert-deftest a2ui-mcp-initialized-notification-is-not-pending ()
  "The initialized notification leaves no callback awaiting a reply."
  (let* ((requests nil)
         (connection
          (a2ui--make-connection
           :name "test" :kind 'mcp :version "v1.0" :state 'ready
           :surfaces (make-hash-table :test #'equal)
           :options (list :pending (make-hash-table :test #'equal)
                          :next-id 0
                          :url "http://127.0.0.1:9/mcp")
           :send (lambda (request) (push request requests)))))
    (unwind-protect
        (let ((spawned nil))
          ;; The HTTP path must not spawn curl synchronously with a
          ;; callback; stub `make-process' so nothing leaves the test.
          (cl-letf (((symbol-function 'make-process)
                     (lambda (&rest args) (push args spawned) nil)))
            (a2ui--mcp-notify connection (a2ui-mcp-initialized-notification)))
          ;; The HTTP path is fire-and-forget: no pending entry is made and
          ;; the notification never goes through the request sender.
          (should (= 0 (hash-table-count (a2ui--mcp-option connection :pending))))
          (should-not requests)
          (should (= 1 (length spawned))))
      (let ((buffers (buffer-list)))
        (dolist (one buffers)
          (when (and (string-prefix-p " *a2ui-mcp-note*" (buffer-name one))
                     (buffer-live-p one))
            (kill-buffer one)))))))

(ert-deftest a2ui-a2a-activity-snapshot-yields-envelopes ()
  "An AG-UI activity snapshot of type a2ui-surface yields its envelopes.
The measured demo sends no CUSTOM event at all: the createSurface that
draws the form arrives only inside `content.a2ui_operations'."
  (let* ((conn (a2ui-test--conn))
         (event
          (list :event "message"
                :data (concat
                       "{\"type\":\"ACTIVITY_SNAPSHOT\","
                       "\"messageId\":\"a2ui-surface-field_form\","
                       "\"activityType\":\"a2ui-surface\",\"content\":"
                       "{\"a2ui_operations\":["
                       "{\"version\":\"1.0\",\"createSurface\":"
                       "{\"surfaceId\":\"field_form\",\"catalogId\":\"c\","
                       "\"components\":[],\"dataModel\":{}}},"
                       "{\"version\":\"1.0\",\"deleteSurface\":"
                       "{\"surfaceId\":\"other\"}}]},"
                       "\"replace\":true}")))
         (envelopes (a2ui-a2a-event-envelopes conn event)))
    (should (= (length envelopes) 2))
    (should (equal (a2ui--jget (a2ui--jget (nth 0 envelopes) "createSurface")
                               "surfaceId")
                   "field_form"))
    (should-not (a2ui--jhas (nth 0 envelopes) "a2ui_operations"))
    (should (equal (a2ui--jget (a2ui--jget (nth 1 envelopes) "deleteSurface")
                               "surfaceId")
                   "other"))))

(ert-deftest a2ui-a2a-activity-snapshot-ignores-foreign-types ()
  "An activity snapshot of another type yields nothing and logs no diagnostic.
Agents emit their own activities on this stream; treating them as a
protocol error would flood the log and the *Messages* buffer."
  (let* ((conn (a2ui-test--conn))
         (event
          (list :data (concat
                       "{\"type\":\"ACTIVITY_SNAPSHOT\",\"messageId\":\"p1\","
                       "\"activityType\":\"PLAN\",\"content\":"
                       "{\"steps\":[{\"id\":\"s1\",\"status\":\"pending\"}]}}"))))
    (should-not (a2ui-a2a-event-envelopes conn event))
    (a2ui-a2a-handle-event conn event)
    (let ((log (a2ui--connection-log conn)))
      (should (= (length log) 1))
      (should (equal (nth 1 (car log)) 'received))
      (should-not (seq-some (lambda (entry)
                              (memq (nth 1 entry) '(error warning)))
                            log)))))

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

(ert-deftest a2ui-a2a-send-envelope-resets-turn-dedupe ()
  "An action turn starts with an empty deduplication table.
The demo deletes and re-creates the same surface every turn; a table
carried over from the previous turn drops the repeated `deleteSurface'
and keeps the changed `createSurface', which then reports
INTEGRITY_ERROR and loses the update."
  (let* ((delete (a2ui-json-parse
                  "{\"version\":\"1.0\",\"deleteSurface\":{\"surfaceId\":\"s\"}}"))
         (conn (a2ui--make-connection
                :name "dedupe" :kind 'a2a :version "v1.0" :state 'ready
                :options (list :protocol 'agui
                               :seen (let ((table (make-hash-table :test #'equal)))
                                       (puthash (a2ui-json-serialize delete) t table)
                                       table))))
         (stale (plist-get (a2ui--connection-options conn) :seen)))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (&rest _) nil)))
      (a2ui-a2a-send-envelope
       conn
       (a2ui-json-parse "{\"version\":\"1.0\",\"action\":{\"name\":\"go\"}}")))
    (let ((seen (plist-get (a2ui--connection-options conn) :seen)))
      (should (hash-table-p seen))
      (should-not (eq seen stale))
      (should (= (hash-table-count seen) 0)))))

(ert-deftest a2ui-a2a-text-chunk-flushes-on-its-own ()
  "A lone TEXT_MESSAGE_CHUNK carries prose with no START or END around it."
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair))
         (event (lambda (payload)
                  (list :event "message"
                        :data (a2ui-json-serialize (a2ui-json-parse payload))))))
    (unwind-protect
        (progn
          (should-not
           (a2ui-a2a-event-envelopes
            conn (funcall event
                          "{\"type\":\"TEXT_MESSAGE_CHUNK\",\"messageId\":\"m1\",\"delta\":\"Hel\"}")))
          (should-not
           (a2ui-a2a-event-envelopes
            conn (funcall event
                          "{\"type\":\"TEXT_MESSAGE_CHUNK\",\"messageId\":\"m1\",\"delta\":\"lo\"}")))
          (with-current-buffer buffer
            (should (= (a2ui-test--occurrences "Hello" (buffer-string)) 1))
            (should (string-match-p "Hello" (buffer-string)))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-a2a-text-chunk-inside-a-message-accumulates ()
  "A CHUNK between START and END is another delta, not a flush."
  (let* ((pair (a2ui-test--prose-buffer))
         (conn (car pair))
         (buffer (cdr pair))
         (event (lambda (payload)
                  (list :event "message"
                        :data (a2ui-json-serialize (a2ui-json-parse payload))))))
    (unwind-protect
        (progn
          (dolist (payload '("{\"type\":\"TEXT_MESSAGE_START\",\"messageId\":\"m1\"}"
                             "{\"type\":\"TEXT_MESSAGE_CONTENT\",\"messageId\":\"m1\",\"delta\":\"a\"}"
                             "{\"type\":\"TEXT_MESSAGE_CHUNK\",\"messageId\":\"m1\",\"delta\":\"b\"}"
                             "{\"type\":\"TEXT_MESSAGE_END\",\"messageId\":\"m1\"}"))
            (should-not (a2ui-a2a-event-envelopes conn (funcall event payload))))
          (with-current-buffer buffer
            ;; An early flush at the CHUNK would leave two paragraphs,
            ;; "a" and "b", and no contiguous "ab" at all.
            (should (= (a2ui-test--occurrences "ab" (buffer-string)) 1))
            (should (= (a2ui-test--occurrences "a" (buffer-string)) 1))
            (should (= (a2ui-test--occurrences "b" (buffer-string)) 1))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest a2ui-a2a-activity-snapshot-replace-false-is-once ()
  "A non-replacing snapshot applies once; a replacing one always applies.
JSON false parses to `a2ui--false', so a nil test would never fire."
  (let* ((conn (a2ui-test--conn))
         (snapshot (lambda (replace)
                     (list :data (concat
                                  "{\"type\":\"ACTIVITY_SNAPSHOT\","
                                  "\"messageId\":\"a2ui-surface-field_form\","
                                  "\"activityType\":\"a2ui-surface\","
                                  "\"content\":{\"a2ui_operations\":["
                                  "{\"version\":\"1.0\",\"deleteSurface\":"
                                  "{\"surfaceId\":\"field_form\"}}]},"
                                  "\"replace\":" replace "}")))))
    (should (= (length (a2ui-a2a-event-envelopes
                        conn (funcall snapshot "false")))
               1))
    (should-not (a2ui-a2a-event-envelopes conn (funcall snapshot "false")))
    (should (= (length (a2ui-a2a-event-envelopes
                        conn (funcall snapshot "true")))
               1))
    (should (= (length (a2ui-a2a-event-envelopes
                        conn (funcall snapshot "true")))
               1))))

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
                   (a2ui-json-parse "[{\"op\":\"test\",\"path\":\"/a/b\",\"value\":5}]")))
    (let ((reordered (a2ui-json-parse "{\"a\":{\"b\":1,\"c\":2}}")))
      (should (a2ui--json-patch-apply
               reordered
               (a2ui-json-parse "[{\"op\":\"test\",\"path\":\"/a\",\"value\":{\"c\":2,\"b\":1}}]")))
      (should (a2ui--json-patch-apply
               (a2ui-json-parse "{\"a\":1}")
               (a2ui-json-parse "[{\"op\":\"test\",\"path\":\"/a\",\"value\":1.0}]"))))
    (let ((tree (a2ui-json-parse "{\"a\":{\"b\":1}}")))
      (should (equal (a2ui--json-patch-apply
                      tree
                      (a2ui-json-parse "[{\"op\":\"move\",\"from\":\"/a\",\"path\":\"/a\"}]"))
                     tree))
      (should-error (a2ui--json-patch-apply
                     tree
                     (a2ui-json-parse "[{\"op\":\"move\",\"from\":\"/a\",\"path\":\"/a/b\"}]"))))))

(ert-deftest a2ui-a2a-activity-delta-applies-patch ()
  (let* ((conn (a2ui-test--conn))
         (snapshot (list :data (concat
                                "{\"type\":\"ACTIVITY_SNAPSHOT\",\"messageId\":\"m1\","
                                "\"activityType\":\"a2ui-surface\",\"content\":{\"a2ui_operations\":["
                                "{\"version\":\"1.0\",\"deleteSurface\":{\"surfaceId\":\"s1\"}}]}}"
                                )))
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
            (should (equal (nth 1 entry) 'warning))
            (should (equal (nth 2 entry) "RENDERER_FUNCTION_UNAVAILABLE"))))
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
      (should (equal (nth 1 entry) 'warning))
      (should (equal (nth 2 entry) "INVALID_FUNCTION_RESPONSE")))))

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

(ert-deftest a2ui-validation-reports-missing-required-prop ()
  (let* ((conn (a2ui-test--conn))
         (buffer (a2ui--buffer-create conn)))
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
           "Custom" (lambda (&rest _) (vui-text "ok")) :catalog "customcat"
           :schema (a2ui-json-parse
                    "{\"type\":\"object\",\"required\":[\"label\"],\"properties\":{\"label\":{\"type\":\"string\"},\"note\":{\"description\":\"free text\"}}}"))
                (a2ui-test--apply
           conn "{\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":\"customcat\",\"root\":\"root\"}}")
          (setf (a2ui--connection-last-error conn) nil)
          (a2ui-test--apply
           conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Custom\",\"label\":\"ok\",\"note\":\"hi\"}]}}")
          (should-not (a2ui--connection-last-error conn))
          (a2ui-test--apply
           conn "{\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Custom\"}]}}")
          (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                         "VALIDATION_ERROR")))
      (a2ui-unregister-component "Custom" "customcat"))))

(defun a2ui-test--call-connection ()
  "Return a v1.0 connection suitable for callAgentFunction tests."
  (let ((conn (a2ui-test--conn)))
    (setf (a2ui--connection-version conn) "v1.0")
    conn))

(ert-deftest a2ui-call-agent-function-sends-envelope-and-resolves-pending ()
  (let* ((conn (a2ui-test--call-connection))
         (surface (a2ui--make-surface :id "s" :version "v1.0"
                                      :catalog-id "cat"))
         (sent nil)
         (seen nil))
    (setf (a2ui--surface-data surface)
          (a2ui-json-parse "{\"sku\":\"A-1\"}"))
    (puthash "s" surface (a2ui--connection-surfaces conn))
    (setf (a2ui--connection-send conn)
          (lambda (envelope &optional _meta) (push envelope sent)))
    (let* ((envelope
            (a2ui-call-agent-function
             "lookupStock"
             :args (a2ui-json-parse "{\"sku\":{\"@path\":\"/sku\"}}")
             :surface surface
             :connection conn
             :callback (lambda (payload) (setq seen payload))))
           (call (a2ui--jget envelope "callAgentFunction"))
           (call-id (a2ui--jget call "functionCallId"))
           (call-function (a2ui--jget call "callFunction"))
           (pending (plist-get (a2ui--connection-options conn)
                               :pending-agent-calls)))
      (should envelope)
      (should (equal (car sent) envelope))
      (should (equal (a2ui--jget envelope "version") "1.0"))
      (should (equal (a2ui--jget call "surfaceId") "s"))
      (should (stringp call-id))
      (should (string-prefix-p "call-" call-id))
      (should (equal (a2ui--jget call-function "@call") "lookupStock"))
      (should (equal (a2ui--jget call-function "catalogId") "cat"))
      (should (equal (a2ui--jget (a2ui--jget call-function "args") "sku")
                     "A-1"))
      (should (gethash call-id pending))
      (a2ui-handle-message
       conn
       (a2ui-json-parse
        (format "{\"agentFunctionResponse\":{\"functionCallId\":\"%s\",\"value\":{\"inStock\":true}}}"
                call-id)))
      (should seen)
      (should (eq (a2ui--jget (a2ui--jget seen "value") "inStock") t))
      (should-not (gethash call-id pending))
      (should-not (a2ui--connection-last-error conn)))))

(ert-deftest a2ui-call-agent-function-without-channel-warns ()
  (let* ((conn (a2ui-test--call-connection))
         (surface (a2ui--make-surface :id "s" :version "v1.0"))
         (sent nil))
    (setf (a2ui--connection-send conn) nil)
    (setf (a2ui--connection-call-sender conn) nil)
    (puthash "s" surface (a2ui--connection-surfaces conn))
    (should-not (a2ui-call-agent-function
                 "lookupStock" :surface surface :connection conn))
    (should-not sent)
    (should-not (a2ui--connection-last-error conn))
    (let ((entry (car (a2ui--connection-log conn))))
      (should (equal (nth 1 entry) 'warning))
      (should (equal (nth 2 entry) "AGENT_FUNCTION_UNAVAILABLE")))))

(ert-deftest a2ui-resolve-call-runs-local-function-with-resolved-args ()
  (let* ((conn (a2ui-test--call-connection))
         (surface (a2ui--make-surface :id "s" :version "v1.0"
                                      :catalog-id "cat"))
         (sent nil)
         (called nil))
    (setf (a2ui--surface-data surface)
          (a2ui-json-parse "{\"email\":\"a@b.co\"}"))
    (setf (a2ui--connection-send conn)
          (lambda (&rest _) (setq sent t)))
    (unwind-protect
        (progn
          (a2ui-register-function
           "localEcho"
           (lambda (args _context _surf)
             (setq called args)
             (a2ui--jget args "value"))
           :catalog "cat")
          (let ((a2ui--current-connection conn))
            (should (equal
                     (a2ui-resolve-value
                      (list :call "localEcho"
                            (list (cons "value" (list :path "/email")))
                            "cat")
                      nil surface)
                     "a@b.co")))
          (should (equal (a2ui--jget called "value") "a@b.co"))
          (should-not sent))
      (a2ui-unregister-function "localEcho" "cat"))))

(ert-deftest a2ui-resolve-call-routes-unknown-once-and-caches ()
  (let* ((conn (a2ui-test--call-connection))
         (surface (a2ui--make-surface :id "s" :version "v1.0"
                                      :catalog-id "cat"))
         (sent nil)
         (call-id nil))
    (setf (a2ui--surface-data surface)
          (a2ui-json-parse "{\"sku\":\"A-1\"}"))
    (puthash "s" surface (a2ui--connection-surfaces conn))
    (setf (a2ui--connection-send conn)
          (lambda (envelope &optional _meta)
            (push envelope sent)
            (setq call-id
                  (a2ui--jget (a2ui--jget envelope "callAgentFunction")
                              "functionCallId"))))
    (let ((a2ui--current-connection conn)
          (a2ui--render-synchronously t)
          (form (list :call "lookupStock"
                      (list (cons "sku" (list :path "/sku")))
                      "cat")))
      (should-not (a2ui-resolve-value form nil surface))
      (should (= (length sent) 1))
      (let* ((call (a2ui--jget (car sent) "callAgentFunction"))
             (call-function (a2ui--jget call "callFunction")))
        (should (equal (a2ui--jget call "surfaceId") "s"))
        (should (equal (a2ui--jget call-function "@call") "lookupStock"))
        (should (equal (a2ui--jget call-function "catalogId") "cat"))
        (should (equal (a2ui--jget (a2ui--jget call-function "args") "sku")
                       "A-1")))
      ;; A second render while the answer is pending must not resend.
      (should-not (a2ui-resolve-value form nil surface))
      (should (= (length sent) 1))
      (a2ui-handle-message
       conn
       (a2ui-json-parse
        (format "{\"agentFunctionResponse\":{\"functionCallId\":\"%s\",\"value\":\"ok\"}}"
                call-id)))
      (should (equal (a2ui-resolve-value form nil surface) "ok"))
      (should (= (length sent) 1))
      (should-not (a2ui--connection-last-error conn)))))

(ert-deftest a2ui-resolve-call-reports-agent-error ()
  (let* ((conn (a2ui-test--call-connection))
         (surface (a2ui--make-surface :id "s" :version "v1.0"
                                      :catalog-id "cat"))
         (sent nil)
         (call-id nil))
    (puthash "s" surface (a2ui--connection-surfaces conn))
    (setf (a2ui--connection-send conn)
          (lambda (envelope &optional _meta)
            (push envelope sent)
            (setq call-id
                  (a2ui--jget (a2ui--jget envelope "callAgentFunction")
                              "functionCallId"))))
    (let ((a2ui--current-connection conn)
          (a2ui--render-synchronously t)
          (form (list :call "failLookup" nil "cat")))
      (a2ui-resolve-value form nil surface)
      (a2ui-handle-message
       conn
       (a2ui-json-parse
        (format "{\"agentFunctionResponse\":{\"functionCallId\":\"%s\",\"error\":{\"code\":\"UNKNOWN_FUNCTION\",\"message\":\"nope\"}}}"
                call-id)))
      (should (equal (plist-get (a2ui--connection-last-error conn) :code)
                     "EXPRESSION_ERROR"))
      (should (string-match-p "failLookup"
                              (plist-get (a2ui--connection-last-error conn)
                                         :message)))
      (should-not (a2ui-resolve-value form nil surface))
      (should (= (length sent) 1)))))

(ert-deftest a2ui-widget-button-function-call-routes-to-agent ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Button\",\"child\":\"label\",\"action\":{\"functionCall\":{\"@call\":\"lookup\",\"catalogId\":\"cat\",\"args\":{\"q\":{\"@path\":\"/q\"}}}}},{\"id\":\"label\",\"component\":\"Text\",\"text\":\"Lookup\"}]"
                  "{\"q\":\"needle\"}"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (sent nil))
    (with-current-buffer buffer
      (setf (a2ui--connection-send conn)
            (lambda (envelope &optional _meta) (push envelope sent)))
      (goto-char (point-min))
      (should (search-forward "Lookup" nil t))
      (should (vui-activate (match-beginning 0)))
      (should sent)
      (let* ((call (a2ui--jget (car sent) "callAgentFunction"))
             (call-function (a2ui--jget call "callFunction")))
        (should (equal (a2ui--jget call "surfaceId") "s"))
        (should (equal (a2ui--jget call-function "@call") "lookup"))
        (should (equal (a2ui--jget call-function "catalogId") "cat"))
        (should (equal (a2ui--jget (a2ui--jget call-function "args") "q")
                       "needle"))))))

(ert-deftest a2ui-widget-button-function-call-runs-locally ()
  (let* ((result (a2ui-test--render-surface
                  "[{\"id\":\"root\",\"component\":\"Button\",\"child\":\"label\",\"action\":{\"functionCall\":{\"@call\":\"localClick\",\"catalogId\":\"cat\"}}},{\"id\":\"label\",\"component\":\"Text\",\"text\":\"Local\"}]"))
         (conn (nth 0 result))
         (buffer (nth 1 result))
         (sent nil)
         (called nil))
    (unwind-protect
        (progn
          (a2ui-register-function
           "localClick"
           (lambda (_args _context _surface) (setq called t) "ok")
           :catalog "cat")
          (with-current-buffer buffer
            (setf (a2ui--connection-send conn)
                  (lambda (envelope &optional _meta) (push envelope sent)))
            (goto-char (point-min))
            (should (search-forward "Local" nil t))
            (should (vui-activate (match-beginning 0)))
            (should called)
            (should-not sent)))
      (a2ui-unregister-function "localClick" "cat"))))

(ert-deftest a2ui-a2a-agui-envelope-request-shape ()
  (let* ((conn (a2ui-test--conn))
         (envelope (a2ui-json-parse
                    "{\"version\":\"1.0\",\"callAgentFunction\":{\"surfaceId\":\"s\",\"functionCallId\":\"c1\",\"callFunction\":{\"@call\":\"lookup\",\"args\":{\"q\":\"x\"}}}}"))
         (request (a2ui-a2a-agui-envelope-request conn envelope))
         (props (a2ui--jget request "forwardedProps"))
         (body (a2ui--jget props "a2uiCallAgentFunction"))
         (list (a2ui--jget props "a2ui")))
    (setf (a2ui--connection-context-id conn) "thread-7")
    (should (equal (length (a2ui--jget request "messages")) 0))
    (should (equal (a2ui--jget body "surfaceId") "s"))
    (should (equal (a2ui--jget body "functionCallId") "c1"))
    (should (equal (a2ui--jget (a2ui--jget body "callFunction") "@call")
                   "lookup"))
    (should (vectorp list))
    (should (equal (a2ui--jget (aref list 0) "callAgentFunction")
                   (a2ui--jget envelope "callAgentFunction")))
    (should (a2ui--jget props "a2uiRendererCapabilities"))
    (should (a2ui--jget props "a2uiClientCapabilities"))))

(ert-deftest a2ui-a2a-agui-send-call-function-uses-forwarded-props ()
  (let* ((conn (a2ui-test--conn))
         (captured nil)
         (envelope (a2ui-json-parse
                    "{\"version\":\"1.0\",\"callAgentFunction\":{\"surfaceId\":\"s\",\"functionCallId\":\"c1\",\"callFunction\":{\"@call\":\"lookup\"}}}")))
    (setf (a2ui--connection-options conn) (list :protocol 'agui))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (_connection file _handler)
                 (with-temp-buffer
                   (insert-file-contents file)
                   (setq captured (buffer-string)))
                 nil)))
      (a2ui-a2a-send-envelope conn envelope))
    (should (string-match-p "\"forwardedProps\"" captured))
    (should (string-match-p "\"a2uiCallAgentFunction\"" captured))
    (should (string-match-p "\"messages\":\\[\\]" captured))
    (should-not (string-match-p "\"jsonrpc\"" captured))))

(ert-deftest a2ui-a2a-agui-renderer-response-uses-forwarded-props ()
  (let* ((conn (a2ui-test--conn))
         (captured nil)
         (envelope (a2ui-json-parse
                    "{\"version\":\"1.0\",\"rendererFunctionResponse\":{\"functionCallId\":\"c1\",\"value\":\"ok\"}}")))
    (setf (a2ui--connection-options conn) (list :protocol 'agui))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (_connection file _handler)
                 (with-temp-buffer
                   (insert-file-contents file)
                   (setq captured (buffer-string)))
                 nil)))
      (a2ui-a2a-send-renderer-response conn envelope))
    (let* ((request (a2ui-json-parse captured))
           (props (a2ui--jget request "forwardedProps"))
           (body (a2ui--jget props "a2uiRendererFunctionResponse")))
      (should (equal (length (a2ui--jget request "messages")) 0))
      (should (equal (a2ui--jget body "functionCallId") "c1"))
      (should (equal (a2ui--jget body "value") "ok"))
      (should (a2ui--jget props "a2ui"))
      (should-not (string-match-p "\"jsonrpc\"" captured)))))

(ert-deftest a2ui-a2a-connect-agui-sets-function-senders ()
  (cl-letf (((symbol-function 'a2ui-a2a-fetch-card) (lambda (_url) nil))
            ((symbol-function 'a2ui--buffer-create)
             (lambda (_connection) nil)))
    (let ((conn (a2ui-a2a-connect "https://example.test/awp"
                                  "v1.0" "agui" 'agui)))
      (should (functionp (a2ui--connection-send conn)))
      (should (functionp (a2ui--connection-call-sender conn)))
      (should (functionp (a2ui--connection-response-sender conn))))))

(ert-deftest a2ui-agui-events-resolve-agent-function-response ()
  (let* ((conn (a2ui-test--call-connection))
         (surface (a2ui--make-surface :id "s" :version "v1.0"))
         (sent nil)
         (seen nil))
    (setf (a2ui--connection-options conn)
          (list :protocol 'agui :seen (make-hash-table :test #'equal)))
    (puthash "s" surface (a2ui--connection-surfaces conn))
    (setf (a2ui--connection-send conn)
          (lambda (envelope &optional _meta) (push envelope sent)))
    (a2ui-call-agent-function
     "lookup" :surface surface :connection conn
     :callback (lambda (payload) (setq seen payload)))
    (let ((call-id (a2ui--jget (a2ui--jget (car sent) "callAgentFunction")
                               "functionCallId")))
      (a2ui-a2a-handle-event
       conn
       (list :data
             (format
              "{\"type\":\"ACTIVITY_SNAPSHOT\",\"messageId\":\"a2ui-function-%s\",\"activityType\":\"a2ui-surface\",\"content\":{\"a2ui_operations\":[{\"version\":\"1.0\",\"agentFunctionResponse\":{\"functionCallId\":\"%s\",\"value\":{\"ok\":true}}}]},\"replace\":true}"
              call-id call-id)))
      (should seen)
      (should (eq (a2ui--jget (a2ui--jget seen "value") "ok") t)))))

(ert-deftest a2ui-agui-call-renderer-function-answers-without-warning ()
  (let* ((conn (a2ui-test--conn))
         (sent nil)
         (catalog "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"))
    (unwind-protect
        (progn
          (setf (a2ui--connection-options conn) (list :protocol 'agui))
          (a2ui-register-function
           "getAnswer" (lambda (&rest _) "yes")
           :catalog catalog :allowed-callers "rendererOrAgent")
          (setf (a2ui--connection-response-sender conn)
                (lambda (envelope) (push envelope sent)))
          (a2ui-handle-message
           conn
           (a2ui-json-parse
            "{\"callRendererFunction\":{\"functionCallId\":\"fc1\",\"callFunction\":{\"@call\":\"getAnswer\",\"catalogId\":\"https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json\"}}}"))
          (should (= (length sent) 1))
          (should (a2ui--jget (car sent) "rendererFunctionResponse"))
          (should-not (seq-some (lambda (entry)
                                  (equal (nth 2 entry)
                                         "RENDERER_FUNCTION_UNAVAILABLE"))
                                (a2ui--connection-log conn))))
      (a2ui-unregister-function "getAnswer" catalog))))

(ert-deftest a2ui-mcp-call-agent-function-uses-reserved-tool ()
  (let* ((conn (a2ui-test--mcp-conn))
         (sent nil)
         (envelope (a2ui-json-parse
                    "{\"version\":\"1.0\",\"callAgentFunction\":{\"surfaceId\":\"s\",\"functionCallId\":\"c1\",\"callFunction\":{\"@call\":\"lookup\",\"args\":{\"q\":\"x\"}}}}")))
    (a2ui--mcp-set-option conn :send (lambda (request) (push request sent)))
    (a2ui--mcp-set-option conn :next-id 0)
    (funcall (a2ui--mcp-action-sender conn) envelope)
    (should (= (length sent) 1))
    (let* ((request (car sent))
           (params (a2ui--jget request "params")))
      (should (equal (a2ui--jget request "method") "tools/call"))
      (should (equal (a2ui--jget params "name") "a2ui_call_function"))
      (should (equal (a2ui--jget (a2ui--jget params "arguments")
                                 "functionCallId")
                     "c1")))))

(ert-deftest a2ui-a2a-send-call-function-uses-data-part ()
  (let* ((conn (a2ui-test--conn))
         (captured nil)
         (envelope (a2ui-json-parse
                    "{\"version\":\"1.0\",\"callAgentFunction\":{\"surfaceId\":\"s\",\"functionCallId\":\"c1\",\"callFunction\":{\"@call\":\"lookup\"}}}")))
    (cl-letf (((symbol-function 'a2ui--a2a-start-process)
               (lambda (_connection file _handler)
                 (with-temp-buffer
                   (insert-file-contents file)
                   (setq captured (buffer-string)))
                 nil)))
      (a2ui-a2a-send-envelope conn envelope))
    (let* ((request (a2ui-json-parse captured))
           (message (a2ui--jget (a2ui--jget request "params") "message"))
           (part (aref (a2ui--jget message "parts") 0)))
      (should (equal (a2ui--jget request "method") "message/send"))
      (should (equal (a2ui--jget part "kind") "data"))
      (should (equal (a2ui--jget
                      (aref (a2ui--jget part "data") 0)
                      "callAgentFunction")
                     (a2ui--jget envelope "callAgentFunction"))))))

(provide 'a2ui-test)
