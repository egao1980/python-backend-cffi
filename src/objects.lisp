(in-package #:python-backend-cffi)

;;; PYTHON-OBJECT: one strong reference. Collected wrappers queue their
;;; decref (see gil.lisp); PY-RELEASE drops it at once.

(defclass python-object ()
  ((pointer :initarg :pointer :initform nil))
  (:documentation "A Python object held by Lisp (a strong reference).
Released when the wrapper is collected, or at once with PY-RELEASE."))

(defun wrap-pointer (pointer &key (class 'python-object))
  "Wrap the new reference POINTER (stolen). Under the GIL."
  (let ((object (make-instance class :pointer pointer)))
    (tg:finalize object (lambda () (%enqueue-release pointer)))
    object))

(defun python-object-pointer (object)
  "OBJECT's PyObject*, or PYTHON-OBJECT-RELEASED."
  (or (slot-value object 'pointer)
      (error 'python-object-released :object object)))

(declaim (notinline %keep-alive))
(defun %keep-alive (object)
  object)

(defmacro with-object-pointer ((var object) &body body)
  "BODY with VAR bound to OBJECT's pointer; OBJECT stays reachable through BODY,
so its finalizer can't queue the decref meanwhile."
  (let ((o (gensym "OBJECT")))
    `(let* ((,o ,object)
            (,var (python-object-pointer ,o)))
       (multiple-value-prog1 (progn ,@body)
         (%keep-alive ,o)))))

(defun py-release (object)
  "Drop OBJECT's reference now. Later use signals PYTHON-OBJECT-RELEASED. → NIL."
  (let ((pointer (bt2:with-lock-held (*release-lock*)
                   (shiftf (slot-value object 'pointer) nil))))
    (when pointer
      (tg:cancel-finalization object)
      (if (python-running-p)
          (with-python (%py-decref pointer))
          nil)))
  nil)

(defun %type-name (pointer)
  "Qualified type name of the object at POINTER. Under the GIL."
  (let ((type (%py-object-type pointer)))
    (unwind-protect (%string-result (%py-type-get-fully-qualified-name type))
      (%py-decref type))))

;; P3 replaces this with repr.
(defmethod print-object ((object python-object) stream)
  (print-unreadable-object (object stream :type t :identity t)
    (let ((pointer (slot-value object 'pointer)))
      (cond ((null pointer) (write-string "released" stream))
            ((not (python-running-p)) (write-string "stale" stream))
            (t (write-string (handler-case (with-python (%type-name pointer))
                               (python-backend-error () "?"))
                             stream))))))
