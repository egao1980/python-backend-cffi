(in-package #:python-backend-cffi)

;;; Common C API. Every symbol resolves on first call, never at load: libpython
;;; is chosen at START-PYTHON, and a version file's symbols may be absent from
;;; other versions. Version files use DEFPYFUN for their own symbols too.

(defvar *symbol-cells* '() "(c-name . pointer-or-nil) per declared symbol.")
(defvar *symbol-cells-lock* (bt2:make-lock :name "python symbol cells"))

(defun %symbol-cell (name)
  (bt2:with-lock-held (*symbol-cells-lock*)
    (or (assoc name *symbol-cells* :test #'string=)
        (let ((cell (cons name nil)))
          (push cell *symbol-cells*)
          cell))))

(defun %reset-symbol-cells ()
  (bt2:with-lock-held (*symbol-cells-lock*)
    (dolist (cell *symbol-cells*)
      (setf (cdr cell) nil))))

(defun %resolve-symbol (cell)
  (or (cdr cell)
      (setf (cdr cell)
            (or (and *library* (host-foreign-symbol-pointer *host* (car cell)))
                (error 'python-symbol-missing :name (car cell))))))

(defun python-symbol-p (name)
  "True when the loaded libpython exports NAME."
  (and *library* (host-foreign-symbol-pointer *host* name) t))

(defmacro defpyfun (c-name lisp-name return-type &rest args)
  "Define LISP-NAME calling C-NAME (resolved on first call). ARGS: (name type)."
  (let ((cell (intern (format nil "*~A-CELL*" (symbol-name lisp-name)))))
    `(progn
       (defvar ,cell (%symbol-cell ,c-name))
       (defun ,lisp-name ,(mapcar #'first args)
         (cffi:foreign-funcall-pointer (or (cdr ,cell) (%resolve-symbol ,cell)) ()
                                       ,@(loop for (name type) in args
                                               append (list type name))
                                       ,return-type)))))

(defmacro defpydata (c-name lisp-name)
  "Define LISP-NAME → address of the data symbol C-NAME."
  (let ((cell (intern (format nil "*~A-CELL*" (symbol-name lisp-name)))))
    `(progn
       (defvar ,cell (%symbol-cell ,c-name))
       (defun ,lisp-name ()
         (or (cdr ,cell) (%resolve-symbol ,cell))))))

;;; Lifecycle, threads
(defpyfun "Py_GetVersion" %py-get-version :string)
(defpyfun "Py_IsInitialized" %py-is-initialized :int)
(defpyfun "Py_FinalizeEx" %py-finalize-ex :int)
(defpyfun "PyEval_SaveThread" %py-eval-save-thread :pointer)
(defpyfun "PyEval_RestoreThread" %py-eval-restore-thread :void (tstate :pointer))
(defpyfun "PyGILState_Ensure" %py-gilstate-ensure :int)
(defpyfun "PyGILState_Release" %py-gilstate-release :void (state :int))
(defpyfun "PyGILState_GetThisThreadState" %py-gilstate-get-this-thread-state :pointer)

;;; References, constants (Py_GetConstantBorrowed: 3.13+)
(defpyfun "Py_IncRef" %py-incref :void (o :pointer))
(defpyfun "Py_DecRef" %py-decref :void (o :pointer))
(defpyfun "Py_GetConstantBorrowed" %py-get-constant-borrowed :pointer (id :uint))

;;; Errors (PyErr_GetRaisedException: 3.12+)
(defpyfun "PyErr_Occurred" %py-err-occurred :pointer)
(defpyfun "PyErr_GetRaisedException" %py-err-get-raised-exception :pointer)
(defpyfun "PyErr_Clear" %py-err-clear :void)
(defpyfun "PyErr_ExceptionMatches" %py-err-exception-matches :int (exc :pointer))
(defpydata "PyExc_AttributeError" %py-exc-attribute-error-cell)

;;; Objects
(defpyfun "PyObject_Str" %py-object-str :pointer (o :pointer))
(defpyfun "PyObject_Repr" %py-object-repr :pointer (o :pointer))
(defpyfun "PyObject_Type" %py-object-type :pointer (o :pointer))
(defpyfun "PyObject_GetAttrString" %py-object-get-attr-string :pointer (o :pointer) (name :string))
(defpyfun "PyObject_SetAttrString" %py-object-set-attr-string :int (o :pointer) (name :string) (v :pointer))
(defpyfun "PyObject_Call" %py-object-call :pointer (callable :pointer) (args :pointer) (kwargs :pointer))

(defpyfun "PyMethod_New" %py-method-new :pointer (function :pointer) (self :pointer))

(defpyfun "PyEval_GetFrame" %py-eval-get-frame :pointer)
(defpyfun "PyType_GetFullyQualifiedName" %py-type-get-fully-qualified-name :pointer (type :pointer))

;;; Modules, code
(defpyfun "PyImport_ImportModule" %py-import-import-module :pointer (name :string))
(defpyfun "PyImport_AddModuleRef" %py-import-add-module-ref :pointer (name :string))

(defpyfun "PyImport_GetModuleDict" %py-import-get-module-dict :pointer)
(defpyfun "PyModule_GetDict" %py-module-get-dict :pointer (module :pointer))
(defpyfun "Py_CompileString" %py-compile-string :pointer (code :string) (file :string) (start :int))
(defpyfun "PyEval_EvalCode" %py-eval-eval-code :pointer (code :pointer) (globals :pointer) (locals :pointer))

;;; Numbers (PyLong_*NativeBytes: 3.13+)
(defpyfun "PyBool_FromLong" %py-bool-from-long :pointer (v :long))
(defpyfun "PyLong_FromLongLong" %py-long-from-long-long :pointer (v :int64))
(defpyfun "PyLong_AsLongLongAndOverflow" %py-long-as-long-long-and-overflow :int64 (o :pointer) (overflow :pointer))
(defpyfun "PyLong_AsNativeBytes" %py-long-as-native-bytes :ssize (o :pointer) (buffer :pointer) (n :ssize) (flags :int))
(defpyfun "PyLong_FromNativeBytes" %py-long-from-native-bytes :pointer (buffer :pointer) (n :size) (flags :int))
(defpyfun "PyFloat_FromDouble" %py-float-from-double :pointer (v :double))
(defpyfun "PyFloat_AsDouble" %py-float-as-double :double (o :pointer))
(defpyfun "PyComplex_FromDoubles" %py-complex-from-doubles :pointer (re :double) (im :double))
(defpyfun "PyComplex_RealAsDouble" %py-complex-real-as-double :double (o :pointer))
(defpyfun "PyComplex_ImagAsDouble" %py-complex-imag-as-double :double (o :pointer))

;;; Strings, bytes
(defpyfun "PyUnicode_FromStringAndSize" %py-unicode-from-string-and-size :pointer (s :pointer) (n :ssize))
(defpyfun "PyUnicode_AsUTF8AndSize" %py-unicode-as-utf8-and-size :pointer (o :pointer) (size :pointer))
(defpyfun "PyUnicode_Join" %py-unicode-join :pointer (separator :pointer) (seq :pointer))
(defpyfun "PyBytes_FromStringAndSize" %py-bytes-from-string-and-size :pointer (s :pointer) (n :ssize))
(defpyfun "PyBytes_AsStringAndSize" %py-bytes-as-string-and-size :int (o :pointer) (buffer :pointer) (size :pointer))

;;; Containers (PyList_GetItemRef, PyDict_GetItemStringRef: 3.13+)
(defpyfun "PyList_New" %py-list-new :pointer (n :ssize))
(defpyfun "PyList_Size" %py-list-size :ssize (o :pointer))
(defpyfun "PyList_SetItem" %py-list-set-item :int (o :pointer) (i :ssize) (item :pointer))
(defpyfun "PyList_GetItemRef" %py-list-get-item-ref :pointer (o :pointer) (i :ssize))
(defpyfun "PyTuple_New" %py-tuple-new :pointer (n :ssize))
(defpyfun "PyTuple_Size" %py-tuple-size :ssize (o :pointer))
(defpyfun "PyTuple_SetItem" %py-tuple-set-item :int (o :pointer) (i :ssize) (item :pointer))
(defpyfun "PyTuple_GetItem" %py-tuple-get-item :pointer (o :pointer) (i :ssize))
(defpyfun "PyDict_New" %py-dict-new :pointer)
(defpyfun "PyDict_SetItem" %py-dict-set-item :int (d :pointer) (k :pointer) (v :pointer))
(defpyfun "PyDict_Items" %py-dict-items :pointer (d :pointer))
(defpyfun "PyDict_GetItemStringRef" %py-dict-get-item-string-ref :int (d :pointer) (key :string) (result :pointer))

;;; Type objects, for exact-type conversion
(defpydata "PyBool_Type" %py-bool-type)
(defpydata "PyLong_Type" %py-long-type)
(defpydata "PyFloat_Type" %py-float-type)
(defpydata "PyComplex_Type" %py-complex-type)
(defpydata "PyUnicode_Type" %py-unicode-type)
(defpydata "PyBytes_Type" %py-bytes-type)
(defpydata "PyList_Type" %py-list-type)
(defpydata "PyTuple_Type" %py-tuple-type)
(defpydata "PyDict_Type" %py-dict-type)

;;; Constants for Py_GetConstantBorrowed, compile-time inputs
(defconstant +py-constant-none+ 0)
(defconstant +py-constant-false+ 1)
(defconstant +py-constant-true+ 2)
(defconstant +py-constant-empty-str+ 7)
(defconstant +py-file-input+ 257)
(defconstant +py-eval-input+ 258)
(defconstant +native-bytes-little-endian+ 1)

;;; P2: callbacks, proxy types, exceptions
(defpyfun "PyCFunction_NewEx" %py-cfunction-new-ex :pointer (def :pointer) (self :pointer) (module :pointer))
(defpyfun "PyCFunction_GetSelf" %py-cfunction-get-self :pointer (function :pointer))
(defpydata "PyCFunction_Type" %py-cfunction-type)
(defpyfun "PyType_FromSpecWithBases" %py-type-from-spec-with-bases :pointer (spec :pointer) (bases :pointer))
(defpyfun "PyType_GenericAlloc" %py-type-generic-alloc :pointer (type :pointer) (n :ssize))
(defpyfun "PyType_GetSlot" %py-type-get-slot :pointer (type :pointer) (slot :int))
(defpyfun "PyObject_GetTypeData" %py-object-get-type-data :pointer (o :pointer) (type :pointer))
(defpyfun "PyObject_GenericGetAttr" %py-object-generic-get-attr :pointer (o :pointer) (name :pointer))
(defpyfun "PyObject_GenericSetAttr" %py-object-generic-set-attr :int (o :pointer) (name :pointer) (value :pointer))
(defpyfun "PyType_IsSubtype" %py-type-is-subtype :int (a :pointer) (b :pointer))
(defpyfun "PyWeakref_NewRef" %py-weakref-new-ref :pointer (o :pointer) (callback :pointer))
(defpyfun "PyObject_GetIter" %py-object-get-iter :pointer (o :pointer))
(defpyfun "PyErr_SetString" %py-err-set-string :void (type :pointer) (message :string))
(defpyfun "PyErr_SetObject" %py-err-set-object :void (type :pointer) (value :pointer))
(defpyfun "PyErr_SetRaisedException" %py-err-set-raised-exception :void (exception :pointer))
(defpyfun "PyErr_GivenExceptionMatches" %py-err-given-exception-matches :int (given :pointer) (exc :pointer))
(defpydata "PyExc_TypeError" %py-exc-type-error-cell)
(defpydata "PyExc_KeyError" %py-exc-key-error-cell)
(defpydata "PyExc_IndexError" %py-exc-index-error-cell)
(defpydata "PyExc_SystemError" %py-exc-system-error-cell)

(defconstant +py-constant-not-implemented+ 4)

;;; typeslots.h (stable ABI numbers)
(defconstant +py-mp-ass-subscript+ 3)
(defconstant +py-mp-length+ 4)
(defconstant +py-mp-subscript+ 5)
(defconstant +py-nb-bool+ 9)
(defconstant +py-tp-call+ 50)
(defconstant +py-tp-dealloc+ 52)
(defconstant +py-tp-doc+ 56)
(defconstant +py-tp-getattro+ 58)
(defconstant +py-tp-hash+ 59)
(defconstant +py-tp-iter+ 62)
(defconstant +py-tp-repr+ 66)
(defconstant +py-tp-richcompare+ 67)
(defconstant +py-tp-setattro+ 69)
(defconstant +py-tp-str+ 70)
(defconstant +py-tp-free+ 74)

;;; object.h type flags, methodobject.h call flags
(defconstant +py-tpflags-default+ (ash 1 18))      ; HAVE_VERSION_TAG
(defconstant +py-tpflags-disallow-instantiation+ (ash 1 7))
(defconstant +py-tpflags-immutabletype+ (ash 1 8))
(defconstant +py-tpflags-basetype+ (ash 1 10))
(defconstant +meth-varargs-keywords+ 3)

(cffi:defcstruct py-type-spec
  (name :pointer) (basicsize :int) (itemsize :int) (flags :uint) (slots :pointer))
(cffi:defcstruct py-type-slot
  (slot :int) (pfunc :pointer))
(cffi:defcstruct py-method-def
  (name :pointer) (meth :pointer) (flags :int) (doc :pointer))

;;; P3: object protocol
(defpyfun "PyObject_GetItem" %py-object-get-item :pointer (o :pointer) (key :pointer))
(defpyfun "PyObject_SetItem" %py-object-set-item :int (o :pointer) (key :pointer) (v :pointer))
(defpyfun "PyObject_DelItem" %py-object-del-item :int (o :pointer) (key :pointer))
(defpyfun "PyObject_Size" %py-object-size :ssize (o :pointer))
(defpyfun "PySequence_Contains" %py-sequence-contains :int (o :pointer) (item :pointer))
(defpyfun "PyObject_Hash" %py-object-hash :ssize (o :pointer))
(defpyfun "PyObject_RichCompare" %py-object-rich-compare :pointer (a :pointer) (b :pointer) (op :int))
(defpyfun "PyObject_RichCompareBool" %py-object-rich-compare-bool :int (a :pointer) (b :pointer) (op :int))
(defpyfun "PyObject_IsTrue" %py-object-is-true :int (o :pointer))
(defpyfun "PyObject_IsInstance" %py-object-is-instance :int (o :pointer) (class :pointer))
(defpyfun "PyObject_Dir" %py-object-dir :pointer (o :pointer))
(defpyfun "PyIter_Next" %py-iter-next :pointer (iterator :pointer))
(defpydata "PyExc_RuntimeError" %py-exc-runtime-error-cell)
(defpydata "PyExc_BufferError" %py-exc-buffer-error-cell)
(defpydata "PyExc_ValueError" %py-exc-value-error-cell)

;;; P3: buffers (Py_buffer is part of the stable ABI since 3.11)
(defpyfun "PyObject_GetBuffer" %py-object-get-buffer :int (o :pointer) (view :pointer) (flags :int))
(defpyfun "PyBuffer_Release" %py-buffer-release :void (view :pointer))
(defpyfun "PyBuffer_IsContiguous" %py-buffer-is-contiguous :int (view :pointer) (order :char))
(defpyfun "PyBuffer_ToContiguous" %py-buffer-to-contiguous :int (buf :pointer) (view :pointer) (len :ssize) (order :char))
(defpyfun "PyMemoryView_FromObject" %py-memoryview-from-object :pointer (o :pointer))

(cffi:defcstruct py-buffer
  (buf :pointer) (obj :pointer) (len :ssize) (itemsize :ssize) (readonly :int) (ndim :int)
  (format :pointer) (shape :pointer) (strides :pointer) (suboffsets :pointer) (internal :pointer))

;;; pybuffer.h request flags
(defconstant +pybuf-writable+ #x0001)
(defconstant +pybuf-format+ #x0004)
(defconstant +pybuf-nd+ #x0008)
(defconstant +pybuf-strides+ (logior #x0010 +pybuf-nd+))
(defconstant +pybuf-records-ro+ (logior +pybuf-strides+ +pybuf-format+))

;;; typeslots.h, P3
(defconstant +py-bf-getbuffer+ 1)
(defconstant +py-bf-releasebuffer+ 2)
(defconstant +py-tp-iternext+ 63)

;;; Rich comparison ops (object.h)
(defconstant +py-lt+ 0)
(defconstant +py-le+ 1)
(defconstant +py-eq+ 2)
(defconstant +py-ne+ 3)
(defconstant +py-gt+ 4)
(defconstant +py-ge+ 5)
