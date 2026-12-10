;;; A few more CPython entry points for the callback experiments (Q2–Q4).
(in-package #:spike)

(cffi:defcfun ("PyCFunction_NewEx" %cfunction-new-ex) :pointer (def :pointer) (self :pointer) (module :pointer))
(cffi:defcfun ("PyImport_AddModule" %import-add-module) :pointer (name :string))
(cffi:defcfun ("PyObject_SetAttrString" %set-attr-string) :int (o :pointer) (n :string) (v :pointer))
(cffi:defcfun ("PyObject_GetAttrString" %get-attr-string) :pointer (o :pointer) (n :string))
(cffi:defcfun ("PyTuple_Size" %tuple-size) :long (o :pointer))
(cffi:defcfun ("PyTuple_GetItem" %tuple-get-item) :pointer (o :pointer) (i :long))
(cffi:defcfun ("PyLong_AsLong" %long-as-long) :long (o :pointer))
(cffi:defcfun ("PyLong_FromLong" %long-from-long) :pointer (v :long))
(cffi:defcfun ("PyErr_SetString" %err-set-string) :void (type :pointer) (msg :string))
(cffi:defcfun ("Py_DecRef" %decref) :void (o :pointer))
(cffi:defcfun ("PyUnicode_AsUTF8" %unicode-as-utf8) :string (o :pointer))

(defun exc (name)
  "PyExc_<NAME> (a PyObject*)."
  (cffi:mem-ref (cffi:foreign-symbol-pointer (format nil "PyExc_~A" name)) :pointer))

(defconstant +meth-varargs-keywords+ 3)

(defun make-method-def (name function-pointer)
  "A PyMethodDef {name, meth, flags, doc} kept forever."
  (let ((def (cffi:foreign-alloc :pointer :count 4)))
    (setf (cffi:mem-aref def :pointer 0) (cffi:foreign-string-alloc name)
          (cffi:mem-aref def :pointer 1) function-pointer
          (cffi:mem-aref def :pointer 2) (cffi:make-pointer +meth-varargs-keywords+) ; int flags + pad
          (cffi:mem-aref def :pointer 3) (cffi:null-pointer))
    def))

(defun install-function (name function-pointer)
  "__main__.NAME = a builtin calling FUNCTION-POINTER. Under the GIL."
  (let ((f (%cfunction-new-ex (make-method-def name function-pointer) (cffi:null-pointer) (cffi:null-pointer))))
    (assert (not (cffi:null-pointer-p f)))
    (%set-attr-string (%import-add-module "__main__") name f)
    (%decref f)))

(defun main-attr-string (name)
  "str(__main__.NAME) as a Lisp string. Under the GIL."
  (let ((o (%get-attr-string (%import-add-module "__main__") name)))
    (prog1 (%unicode-as-utf8 o) (%decref o))))
