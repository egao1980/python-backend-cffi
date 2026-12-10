;;; Shared setup for the S1 (ABCL) experiments. SPIKE_PY = 3.14 (default), 3.14t, 3.13.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (let ((*standard-output* (make-broadcast-stream)))
    (handler-bind ((warning #'muffle-warning))
      (asdf:load-system "cffi")
      (asdf:load-system "bordeaux-threads")
      (asdf:load-system "float-features"))))

(defpackage #:spike (:use #:cl))
(in-package #:spike)

(defvar *py* (or (uiop:getenv "SPIKE_PY") "3.14"))

(defun python-exe ()
  (string-trim '(#\Newline #\Space)
               (uiop:run-program (list "uv" "python" "find" *py* "--managed-python") :output :string)))

(defun probe (exe code)
  (string-trim '(#\Newline #\Space)
               (uiop:run-program (list exe "-I" "-c" code) :output :string)))

(defvar *exe* (python-exe))
(defvar *libpython*
  (probe *exe* "import sysconfig,os;print(os.path.join(sysconfig.get_config_var('LIBDIR'),sysconfig.get_config_var('LDLIBRARY')))"))
(defvar *version-list*
  (mapcar #'parse-integer (uiop:split-string (probe *exe* "import sys;print('%d.%d'%sys.version_info[:2])") :separator ".")))

(defun report (q ok fmt &rest args)
  (format t "~&~A ~:[FAIL~;ok  ~] ~?~%" q ok fmt args)
  (finish-output))

(cffi:load-foreign-library *libpython*)

;;; As python-backend-cffi's DEFPYFUN: address cached, foreign-funcall-pointer.
;;; (cffi:defcfun on ABCL looks the symbol up by name on every call: ~36 us.)
(defmacro defpy ((c-name lisp-name) return-type &rest args)
  (let ((cell (intern (format nil "*~A-ADDR*" lisp-name))))
    `(progn
       (defvar ,cell (cffi:foreign-symbol-pointer ,c-name))
       (defun ,lisp-name ,(mapcar #'first args)
         (cffi:foreign-funcall-pointer ,cell () ,@(loop for (n ty) in args append (list ty n)) ,return-type)))))

(defpy ("Py_GetVersion" py-get-version) :string)
(defpy ("PyRun_SimpleString" py-run-simple-string) :int (code :string))
(defpy ("PyEval_SaveThread" py-eval-save-thread) :pointer)
(defpy ("PyEval_RestoreThread" py-eval-restore-thread) :void (ts :pointer))
(defpy ("PyGILState_Ensure" py-gilstate-ensure) :int)
(defpy ("PyGILState_Release" py-gilstate-release) :void (s :int))
(defpy ("PyGILState_GetThisThreadState" py-gilstate-get-this-thread-state) :pointer)
(defpy ("PyImport_AddModule" py-import-add-module) :pointer (name :string))
(defpy ("PyObject_SetAttrString" py-object-set-attr-string) :int (o :pointer) (n :string) (v :pointer))
(defpy ("PyObject_GetAttrString" py-object-get-attr-string) :pointer (o :pointer) (n :string))
(defpy ("PyCFunction_NewEx" py-cfunction-new-ex) :pointer (def :pointer) (self :pointer) (mod :pointer))
(defpy ("PyLong_FromLongLong" py-long-from-long-long) :pointer (v :long-long))
(defpy ("PyLong_AsLongLong" py-long-as-long-long) :long-long (o :pointer))
(defpy ("PyTuple_GetItem" py-tuple-get-item) :pointer (o :pointer) (i :ssize))
(defpy ("PyTuple_Size" py-tuple-size) :ssize (o :pointer))
(defpy ("PyErr_SetString" py-err-set-string) :void (type :pointer) (msg :string))
(defpy ("PyErr_Occurred" py-err-occurred) :pointer)
(defpy ("PyErr_Print" py-err-print) :void)
(defpy ("PyEval_EvalCode" py-eval-eval-code) :pointer (co :pointer) (g :pointer) (l :pointer))
(defpy ("PyRun_String" py-run-string) :pointer (code :string) (start :int) (g :pointer) (l :pointer))
(defpy ("PyModule_GetDict" py-module-get-dict) :pointer (m :pointer))
(defpy ("Py_DecRef" py-decref) :void (o :pointer))
(defpy ("Py_IncRef" py-incref) :void (o :pointer))

(defconstant +eval-input+ 258)

(defun init-python ()
  "Start CPython: PEP 741 on 3.14+, Py_InitializeEx on 3.13. GIL held on return."
  (if (equal (subseq *version-list* 0 2) '(3 13))
      (let ((name (cffi:foreign-funcall "Py_DecodeLocale" :string *exe* :pointer (cffi:null-pointer) :pointer)))
        (cffi:foreign-funcall "Py_SetProgramName" :pointer name :void)
        (cffi:foreign-funcall "Py_InitializeEx" :int 0 :void)
        :py-initialize-ex)
      (let ((config (cffi:foreign-funcall "PyInitConfig_Create" :pointer)))
        (assert (not (cffi:null-pointer-p config)))
        (assert (zerop (cffi:foreign-funcall "PyInitConfig_SetStr" :pointer config :string "executable" :string *exe* :int)))
        (assert (zerop (cffi:foreign-funcall "PyInitConfig_SetInt" :pointer config :string "install_signal_handlers" :int64 0 :int)))
        (let ((rc (cffi:foreign-funcall "Py_InitializeFromInitConfig" :pointer config :int)))
          (unless (zerop rc)
            (cffi:with-foreign-object (msg :pointer)
              (cffi:foreign-funcall "PyInitConfig_GetError" :pointer config :pointer msg :int)
              (error "init: ~A" (cffi:foreign-string-to-lisp (cffi:mem-ref msg :pointer)))))
          (cffi:foreign-funcall "PyInitConfig_Free" :pointer config :void)
          :pep-741))))

(defun main-dict () (py-module-get-dict (py-import-add-module "__main__")))

(defun py-eval-int (code)
  "Evaluate CODE in __main__ (GIL held), → integer or :error."
  (let ((r (py-run-string code +eval-input+ (main-dict) (main-dict))))
    (if (cffi:null-pointer-p r)
        (progn (py-err-print) :error)
        (prog1 (py-long-as-long-long r) (py-decref r)))))

(defmacro with-gil (&body body)
  (let ((s (gensym)))
    `(let ((,s (py-gilstate-ensure)))
       (unwind-protect (progn ,@body) (py-gilstate-release ,s)))))

;;; PyMethodDef { const char *name; PyCFunction meth; int flags; const char *doc; }
(cffi:defcstruct py-method-def
  (name :pointer) (meth :pointer) (flags :int) (doc :pointer))
(defconstant +meth-varargs+ 1)

(defun make-py-function (pyname callback-pointer)
  "A builtin function object calling CALLBACK-POINTER (METH_VARARGS). GIL held."
  (let ((def (cffi:foreign-alloc '(:struct py-method-def))))
    (setf (cffi:foreign-slot-value def '(:struct py-method-def) 'name) (cffi:foreign-string-alloc pyname)
          (cffi:foreign-slot-value def '(:struct py-method-def) 'meth) callback-pointer
          (cffi:foreign-slot-value def '(:struct py-method-def) 'flags) +meth-varargs+
          (cffi:foreign-slot-value def '(:struct py-method-def) 'doc) (cffi:null-pointer))
    (let ((f (py-cfunction-new-ex def (cffi:null-pointer) (cffi:null-pointer))))
      (assert (not (cffi:null-pointer-p f)))
      (py-object-set-attr-string (py-import-add-module "__main__") pyname f)
      f)))

(defun exc-cell (name)
  (cffi:mem-ref (cffi:foreign-symbol-pointer name) :pointer))
