(in-package #:python-backend-cffi)

;;; 3.13: no PEP 741 config API. The program name makes Python find the venv's
;;; pyvenv.cfg; Py_InitializeEx(0) leaves signal handlers to Lisp.
;;; 3.13t (experimental) is not registered.

(defpyfun "Py_DecodeLocale" %py-decode-locale :pointer (s :string) (size :pointer))
(defpyfun "Py_SetProgramName" %py-set-program-name :void (name :pointer))
(defpyfun "Py_InitializeEx" %py-initialize-ex :void (install-signal-handlers :int))

(define-python-runtime python-3.13 (3 13) (python-runtime)
  "CPython 3.13 (GIL build).")

(defmethod initialize-interpreter ((runtime python-3.13))
  (let ((name (%py-decode-locale (runtime-executable runtime) (cffi:null-pointer))))
    (when (cffi:null-pointer-p name)
      (error 'python-init-failed
             :message (format nil "Py_DecodeLocale failed on ~A" (runtime-executable runtime))))
    ;; Python keeps NAME: never freed. A failed init aborts inside CPython.
    (%py-set-program-name name)
    (%py-initialize-ex 0)))
