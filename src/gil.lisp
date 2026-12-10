(in-package #:python-backend-cffi)

;;; Every call into Python goes through WITH-PYTHON: float traps masked (SBCL
;;; traps by default; CPython computes inf/nan freely), the thread attached
;;; (PyGILState_Ensure: takes the GIL on GIL builds, attaches a thread state on
;;; free-threaded ones), pending releases drained, the error indicator checked.
;;; A Python error is signalled after the GIL is released, so handlers and the
;;; debugger never hold it.
;;;
;;; The callback boundary (Python → Lisp) is %CALL-FROM-PYTHON, below.

(defvar *runtime* nil "The interpreter of this image (a PYTHON-RUNTIME), or NIL.")

(defun current-runtime ()
  "The running interpreter, or NIL."
  (let ((runtime *runtime*))
    (and runtime (eq (runtime-state runtime) :running) runtime)))

(defun python-running-p ()
  "True while an interpreter runs in this image."
  (and (current-runtime) t))

(defmacro with-float-traps-masked (&body body)
  `(float-features:with-float-traps-masked t ,@body))

;;; Decrefs from finalizers: the GC's thread never calls Python. Drained by
;;; the next WITH-PYTHON, on whatever thread.
(defvar *release-lock* (bt2:make-lock :name "python release queue"))
(defvar *release-queue* '())

(defun %enqueue-release (pointer)
  "Queue POINTER's decref, or a function to call under the GIL (buffer releases)."
  (bt2:with-lock-held (*release-lock*)
    (push pointer *release-queue*)))

(defun %drain-releases ()
  "Decref every queued pointer, call every queued function. Under the GIL. → how many."
  (let ((items (bt2:with-lock-held (*release-lock*)
                 (shiftf *release-queue* '()))))
    (dolist (p items)
      (if (functionp p) (funcall p) (%py-decref p)))
    (length items)))

(defun %finalizer-thread-p ()
  "True on SBCL's finalizer thread: no calls into Python from there."
  (eq sb-thread:*current-thread* sb-impl::*finalizer-thread*))

;;; SBCL threads run C on their own stack (arm64: the alien stack; x86-64: the
;;; control stack), not the pthread stack Python measures. 3.14+ compares stack
;;; addresses: with wrong bounds it defers every deallocation on the thread.
;;; A new thread state gets the real bounds, when the stack pointer is in them.
(defun %native-stack-region ()
  "→ start, size of the C stack the calling thread is on, or NIL."
  (let ((sp #+arm64 (sb-kernel:get-lisp-obj-address (sb-c::%primitive sb-vm::current-nsp))
            #-arm64 (sb-sys:sap-int (sb-kernel:current-sp))))
    (multiple-value-bind (start end)
        #+arm64 (let ((start (sb-sys:sap-ref-word (sb-thread::current-thread-sap)
                                                  (* sb-vm::thread-alien-stack-start-slot sb-vm:n-word-bytes))))
                  (values start (+ start (sb-alien:extern-alien "thread_alien_stack_size" sb-alien:unsigned-int))))
        #-arm64 (values (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-start*)
                        (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-end*))
      (when (< start sp end)
        (values start (- end start))))))

(defun %report-native-stack (&optional (runtime *runtime*))
  (multiple-value-bind (start size) (%native-stack-region)
    (when start
      (set-thread-stack-limits runtime start size))))

(defun %call-with-python (function)
  (unless (current-runtime)
    (error 'python-not-running))
  (let ((result
          (with-float-traps-masked
            (let* ((new-thread (cffi:null-pointer-p (%py-gilstate-get-this-thread-state)))
                   (state (%py-gilstate-ensure)))
              (when new-thread
                (%report-native-stack))
              (unwind-protect
                   (catch '%python-failure
                     (%drain-releases)
                     (multiple-value-prog1 (multiple-value-list (funcall function))
                       (%check-error-indicator)))
                (%py-gilstate-release state))))))
    (cond ((typep result 'condition) (error result))
          ((pending-exit-p result) (resume-exit result))
          (t (values-list result)))))

(defmacro with-python (&body body)
  "Run BODY as a call into Python (traps masked, thread attached, releases
drained, errors checked). Raise inside with %RAISE-PYTHON-ERROR."
  `(%call-with-python (lambda () ,@body)))

(defun py-drain-releases ()
  "Decref Python objects whose wrappers the GC collected. → how many.
Any call into Python does this too."
  (with-python (%drain-releases)))

;;; Callback boundary. Python calls Lisp (any thread, thread state attached):
;;; the body runs with Lisp's float traps; nothing ever unwinds the C frames.
;;;   serious condition → lisp.LispError (report + the condition); a Lisp caller
;;;     further out gets the same condition re-signalled (errors.lisp).
;;;   throw / return-from / go / restart → stopped here (unwind.lisp), raised as
;;;     lisp.LispUnwind; the outer WITH-PYTHON resumes it on the Lisp side.
;;;   %PYTHON-RAISE → that Python exception (TypeError, KeyError …).
;;;   a failed C API call in the body → its own exception again.
;;; Then the callback returns ERROR-VALUE (NULL / -1) with the exception set.

(defvar *lisp-float-traps* (getf (sb-int:get-floating-point-modes) :traps)
  "Float traps for Lisp code run from Python: those of the loading thread.")

(defmacro with-lisp-float-traps (&body body)
  (let ((saved (gensym "MODES")))
    `(let ((,saved (sb-int:get-floating-point-modes)))
       (unwind-protect
            (progn
              (sb-int:set-floating-point-modes :traps *lisp-float-traps*
                                               :accrued-exceptions '() :current-exceptions '())
              ,@body)
         (apply #'sb-int:set-floating-point-modes ,saved)))))

(define-condition %python-raise (condition)
  ((type :initarg :type :reader %python-raise-type
         :documentation ":type-error :key-error :index-error :attribute-error.")
   (message :initarg :message :initform nil :reader %python-raise-message)
   (value :initarg :value :initform nil :reader %python-raise-value
          :documentation "KeyError's key (a Lisp value), when given."))
  (:documentation "Inside a callback: leave it with this Python exception."))

(defun %python-raise (type message &optional value)
  (signal '%python-raise :type type :message message :value value)
  ;; Only reached outside a callback.
  (error "~A" message))

(defmacro with-gil-released (&body body)
  "Inside a callback: BODY without the GIL (other Python threads run)."
  (let ((state (gensym "STATE")))
    `(let ((,state (%py-eval-save-thread)))
       (unwind-protect (progn ,@body)
         (%py-eval-restore-thread ,state)))))

(defun %call-from-python (thunk error-value)
  "THUNK's value, or ERROR-VALUE with a Python exception set. Never unwinds."
  (let ((outcome nil))                  ; (kind . datum) once the body failed
    (flet ((leave (kind datum)
             (setf outcome (cons kind datum))
             (throw '%callback-exit error-value)))
      (let ((value
              (catch '%callback-exit
                (with-exits-stopped (pending :unless outcome)
                    (handler-bind ((serious-condition (lambda (c) (leave :error c)))
                                   (%python-raise (lambda (c) (leave :raise c))))
                      (with-lisp-float-traps
                        ;; A failed C API call in the body: re-raise that exception.
                        (let* ((failed t)
                               (value (catch '%python-failure
                                        (prog1 (funcall thunk) (setf failed nil)))))
                          (if failed (leave :python value) value))))
                  (leave :exit pending)))))
        (when outcome
          (%set-callback-exception outcome))
        value))))

(defmacro define-python-callback (name return-type (&rest args) &body body)
  "A cffi callback whose BODY runs behind the callback boundary."
  `(cffi:defcallback ,name ,return-type ,args
     (%call-from-python (lambda () ,@body)
                        ,(if (eq return-type :pointer) '(cffi:null-pointer) -1))))
