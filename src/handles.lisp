(in-package #:python-backend-cffi)

;;; The handle table: Lisp objects held by Python proxies (lisp.Object). One
;;; integer handle per object while any proxy holds it (so proxies of one object
;;; compare and hash equal), counted; tp_dealloc releases. Locked: free-threaded
;;; builds call in from several threads at once.

(defvar *handle-lock* (bt2:make-lock :name "python handle table"))
(defvar *handles* (make-hash-table) "handle → (object . count).")
(defvar *handle-ids* (make-hash-table :test 'eq) "object → handle.")
(defvar *next-handle* 0)

(defun %acquire-handle (object)
  "A handle for OBJECT, its count raised by one."
  (bt2:with-lock-held (*handle-lock*)
    (let ((id (gethash object *handle-ids*)))
      (if id
          (incf (cdr (gethash id *handles*)))
          (progn
            (setf id (incf *next-handle*)
                  (gethash object *handle-ids*) id
                  (gethash id *handles*) (cons object 1))))
      id)))

(defun %release-handle (id)
  "Drop one count of handle ID; the entry goes at zero. → the object when its
entry went, else NIL."
  (let ((gone (bt2:with-lock-held (*handle-lock*)
                (let ((entry (gethash id *handles*)))
                  (when (and entry (zerop (decf (cdr entry))))
                    (remhash id *handles*)
                    (remhash (car entry) *handle-ids*)
                    entry)))))
    (when gone
      (%handle-released (car gone))
      (car gone))))

(defgeneric %handle-released (object)
  (:documentation "OBJECT's last proxy is gone. Runs in tp_dealloc: no Python calls.")
  (:method ((object t)) nil))

(defun %handle-object (id)
  "→ the object of handle ID, found-p."
  (bt2:with-lock-held (*handle-lock*)
    (let ((entry (gethash id *handles*)))
      (if entry (values (car entry) t) (values nil nil)))))

(defun handle-count ()
  "Lisp objects currently held by Python proxies."
  (bt2:with-lock-held (*handle-lock*)
    (hash-table-count *handles*)))

;;; Proxy types and exception classes, made at start (lisp-module.lisp).
(defvar *proxy-type* nil "lisp.Object type object.")
(defvar *function-proxy-type* nil "lisp.Function (callable lisp.Object).")
(defvar *lisp-error-class* nil "lisp.LispError.")
(defvar *lisp-unwind-class* nil "lisp.LispUnwind.")
(defvar *iterator-proxy-type* nil "lisp.Iterator (a Lisp closure as a Python iterator).")
(defvar *buffer-proxy-type* nil "lisp.Buffer (exports a stack buffer's memory).")

(defvar *proxy-subtypes-p* nil
  "True once a subtype of lisp.Object exists (PY-EXPORT-CLASS, clos-types.lisp).")

(defun %proxy-type-p (type)
  (and *proxy-type*
       (or (cffi:pointer-eq type *proxy-type*)
           (cffi:pointer-eq type *function-proxy-type*)
           (cffi:pointer-eq type *iterator-proxy-type*)
           (cffi:pointer-eq type *buffer-proxy-type*)
           (and *proxy-subtypes-p* (= 1 (%py-type-is-subtype type *proxy-type*))))))

(defun %proxy-pointer-p (pointer)
  "True when POINTER is a lisp.Object. Under the GIL."
  (let ((type (%py-object-type pointer)))
    (%py-decref type)
    (%proxy-type-p type)))

(defun %proxy-handle-cell (pointer)
  (%py-object-get-type-data pointer *proxy-type*))

(defun %proxy-handle (pointer)
  (cffi:mem-ref (%proxy-handle-cell pointer) :int64))

(defun %proxy-object (pointer)
  "The Lisp object behind the proxy POINTER."
  (multiple-value-bind (object found) (%handle-object (%proxy-handle pointer))
    (unless found
      (error "Stale Lisp proxy (handle ~D)." (%proxy-handle pointer)))
    object))

(defun %new-proxy (object &optional (type *proxy-type*))
  "New reference to a fresh proxy of OBJECT. Under the GIL."
  (unless type
    (error 'python-not-running))
  (let ((pointer (%check-new (%py-type-generic-alloc type 0))))
    (setf (cffi:mem-ref (%proxy-handle-cell pointer) :int64) (%acquire-handle object))
    pointer))
