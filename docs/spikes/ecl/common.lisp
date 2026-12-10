;;; Shared prelude for the ECL spike experiments.
;;; SPIKE_PY = 3.14 | 3.14t | 3.13 (venv-<ver> next to this file).
(defpackage #:spike (:use #:cl))
(in-package #:spike)

(defvar *dir* (namestring (uiop:getcwd)))
(defvar *py* (or (ext:getenv "SPIKE_PY") "3.14"))
(defvar *venv-python* (format nil "~Avenv-~A/bin/python" *dir* *py*))

(defun report (ok label &rest more)
  (format t "~&~:[FAIL~;ok  ~] [~A] ~A~{ ~A~}~%" ok *py* label more)
  (finish-output)
  ok)

(defun py-query (code)
  (string-trim '(#\Newline #\Space)
               (uiop:run-program (list *venv-python* "-I" "-c" code) :output :string)))

(defvar *libpython*
  (py-query "import sysconfig,os;v=sysconfig.get_config_var;print(os.path.join(v('LIBDIR'),v('LDLIBRARY')))"))
(defvar *version* (py-query "import sys;print('%d.%d'%sys.version_info[:2])"))

(defun load-python ()
  (cffi:load-foreign-library *libpython*))

(cffi:defcfun ("PyInitConfig_Create" %init-config-create) :pointer)
(cffi:defcfun ("PyInitConfig_Free" %init-config-free) :void (c :pointer))
(cffi:defcfun ("PyInitConfig_SetStr" %init-config-set-str) :int (c :pointer) (n :string) (v :string))
(cffi:defcfun ("PyInitConfig_SetInt" %init-config-set-int) :int (c :pointer) (n :string) (v :int64))
(cffi:defcfun ("PyInitConfig_GetError" %init-config-get-error) :int (c :pointer) (m :pointer))
(cffi:defcfun ("Py_InitializeFromInitConfig" %initialize-from-init-config) :int (c :pointer))
(cffi:defcfun ("Py_DecodeLocale" %decode-locale) :pointer (s :string) (size :pointer))
(cffi:defcfun ("Py_SetProgramName" %set-program-name) :void (n :pointer))
(cffi:defcfun ("Py_InitializeEx" %initialize-ex) :void (i :int))
(cffi:defcfun ("PyRun_SimpleString" %run-simple-string) :int (s :string))
(cffi:defcfun ("PyEval_SaveThread" %eval-save-thread) :pointer)
(cffi:defcfun ("PyEval_RestoreThread" %eval-restore-thread) :void (s :pointer))
(cffi:defcfun ("PyGILState_Ensure" %gil-ensure) :int)
(cffi:defcfun ("PyGILState_Release" %gil-release) :void (s :int))
(cffi:defcfun ("Py_GetVersion" %get-version) :string)
(cffi:defcfun ("PyErr_Occurred" %err-occurred) :pointer)
(cffi:defcfun ("PyErr_Print" %err-print) :void)

(defmacro with-traps-masked (&body body)
  `(float-features:with-float-traps-masked t ,@body))

(defun init-python ()
  "Start CPython in the venv; GIL held on return."
  (with-traps-masked
    (if (string= *version* "3.13")
        (progn (%set-program-name (%decode-locale *venv-python* (cffi:null-pointer)))
               (%initialize-ex 0))
        (let ((c (%init-config-create)))
          (assert (zerop (%init-config-set-str c "executable" *venv-python*)))
          (assert (zerop (%init-config-set-int c "install_signal_handlers" 0)))
          (let ((rc (%initialize-from-init-config c)))
            (unless (zerop rc)
              (cffi:with-foreign-object (m :pointer)
                (%init-config-get-error c m)
                (error "init: ~A" (cffi:foreign-string-to-lisp (cffi:mem-ref m :pointer))))))
          (%init-config-free c)))))

(defun run (code)
  (with-traps-masked (%run-simple-string code)))

(defmacro with-gil (&body body)
  (let ((s (gensym)))
    `(with-traps-masked
       (let ((,s (%gil-ensure)))
         (unwind-protect (progn ,@body) (%gil-release ,s))))))

(defun start ()
  (load-python)
  (init-python)
  (%eval-save-thread))                  ; release the GIL; WITH-GIL from now on
