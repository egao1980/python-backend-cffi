(in-package #:python-backend-cffi)

;;; 3.14: PEP 741 PyInitConfig. Errors come back as text, no abort.

(defpyfun "PyInitConfig_Create" %py-init-config-create :pointer)
(defpyfun "PyInitConfig_Free" %py-init-config-free :void (config :pointer))
(defpyfun "PyInitConfig_GetError" %py-init-config-get-error :int (config :pointer) (message :pointer))
(defpyfun "PyInitConfig_SetStr" %py-init-config-set-str :int (config :pointer) (name :string) (value :string))
(defpyfun "PyInitConfig_SetInt" %py-init-config-set-int :int (config :pointer) (name :string) (value :int64))
(defpyfun "Py_InitializeFromInitConfig" %py-initialize-from-init-config :int (config :pointer))

(defclass init-config-runtime () ()
  (:documentation "Mixin: init through PEP 741 PyInitConfig (3.14 and later)."))

(defpyfun "PyThreadState_Get" %py-thread-state-get :pointer)
(defpyfun "PyUnstable_ThreadState_SetStackProtection" %py-thread-state-set-stack-protection
  :int (tstate :pointer) (start :pointer) (size :size))

(defclass stack-limit-runtime () ()
  (:documentation "Mixin: Python checks recursion against C stack addresses (3.14
and later), so SBCL threads must report their real stack."))

(defmethod set-thread-stack-limits ((runtime stack-limit-runtime) start size)
  (%py-thread-state-set-stack-protection (%py-thread-state-get) (cffi:make-pointer start) size))

(define-python-runtime python-3.14 (3 14) (stack-limit-runtime init-config-runtime python-runtime)
  "CPython 3.14 (GIL build).")

(define-python-runtime python-3.14t (3 14 :free-threaded t) (free-threaded python-3.14)
  "CPython 3.14t (free-threaded build).")

(defun %init-config-error (config what)
  (cffi:with-foreign-object (message :pointer)
    (format nil "~A: ~A" what
            (if (= 1 (%py-init-config-get-error config message))
                (cffi:foreign-string-to-lisp (cffi:mem-ref message :pointer) :encoding :utf-8)
                "unknown error"))))

(defmethod initialize-interpreter ((runtime init-config-runtime))
  (let ((config (%py-init-config-create)))
    (when (cffi:null-pointer-p config)
      (error 'python-init-failed :message "PyInitConfig_Create returned NULL"))
    (unwind-protect
         (flet ((check (code what)
                  (unless (zerop code)
                    (error 'python-init-failed :message (%init-config-error config what)))))
           (check (%py-init-config-set-str config "executable" (runtime-executable runtime))
                  "executable")
           (check (%py-init-config-set-int config "install_signal_handlers" 0)
                  "install_signal_handlers")
           (check (%py-initialize-from-init-config config) "Py_InitializeFromInitConfig"))
      (%py-init-config-free config))))
