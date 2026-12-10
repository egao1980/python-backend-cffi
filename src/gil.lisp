(in-package #:python-backend-cffi)

;;; Every call into Python goes through WITH-PYTHON: float traps masked (CPython
;;; computes inf/nan freely), the thread attached (PyGILState_Ensure: takes the
;;; GIL on GIL builds, attaches a thread state on free-threaded ones), pending
;;; releases drained, the error indicator checked. A Python error is signalled
;;; after the GIL is released, so handlers and the debugger never hold it.
;;;
;;; The callback boundary (Python → Lisp) is %CALL-FROM-PYTHON, below.
;;; What differs per Lisp goes through the host (host.lisp).

(defvar *runtime* nil "The interpreter of this image (a PYTHON-RUNTIME), or NIL.")

(defun current-runtime ()
  "The running interpreter, or NIL."
  (let ((runtime *runtime*))
    (and runtime (eq (runtime-state runtime) :running) runtime)))

(defun python-running-p ()
  "True while an interpreter runs in this image."
  (and (current-runtime) t))

(defmacro with-float-traps-masked (&body body)
  (let ((f (gensym "BODY")))
    `(flet ((,f () ,@body))
       (declare (dynamic-extent #',f))
       (host-call-with-foreign-float-traps *host* #',f))))

;;; Decrefs from finalizers: the GC's thread never calls Python. Drained by
;;; the next WITH-PYTHON, on whatever thread. Lock-free (#32): some Lisps run
;;; finalizers on the allocating thread, which may be inside the queue code
;;; already; atomic-protocol's push (a CAS loop) just retries.
(defvar *release-queue* (stack-atomic:make-atomic-reference :value '()))

(defun %enqueue-release (pointer)
  "Queue POINTER's decref, or a function to call under the GIL (buffer releases)."
  (stack-atomic:atomic-push pointer *release-queue*)
  nil)

(defun %take-releases ()
  "Empty the queue. → its items, newest first."
  (stack-atomic:atomic-pop-all *release-queue*))

(defun %drain-releases ()
  "Decref every queued pointer, call every queued function. Under the GIL. → how many."
  (let ((items (%take-releases)))
    (dolist (p items)
      (if (functionp p) (funcall p) (%py-decref p)))
    (length items)))

;;; Guards PYTHON-OBJECT's pointer slot (PY-RELEASE). Finalizers never take it.
(defvar *release-lock* (bt2:make-lock :name "python object release"))

(defun %finalizer-thread-p ()
  "True on a thread that must not call Python (the host's finalizer thread)."
  (host-finalizer-thread-p *host*))

(defun %report-native-stack (&optional (runtime *runtime*))
  (multiple-value-bind (start size) (host-thread-stack-bounds *host*)
    (when start
      (set-thread-stack-limits runtime start size))))

(defvar *type-bases-stale* nil
  "True after a class an exported CLOS type depends on was redefined: the next
call into Python refreshes the Python bases (clos-types.lisp).")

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
                     (when *type-bases-stale* (%refresh-stale-bases))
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
;;;   throw / return-from / go / restart → stopped by the host
;;;     (HOST-CALL-STOPPING-EXITS), raised as lisp.LispUnwind; the outer
;;;     WITH-PYTHON resumes it on the Lisp side (LISP-EXIT-LOST without
;;;     :EXACT-EXITS).
;;;   %PYTHON-RAISE → that Python exception (TypeError, KeyError …).
;;;   a failed C API call in the body → its own exception again.
;;; Then the callback returns ERROR-VALUE (NULL / -1) with the exception set.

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
    (multiple-value-bind (value stopped datum)
        (host-call-stopping-exits
         *host*
         (lambda ()
           ;; Inside the boundary: leaving through this catch is no exit.
           (catch '%callback-exit
             (flet ((leave (kind datum)
                      (setf outcome (cons kind datum))
                      (throw '%callback-exit error-value)))
               (handler-bind ((serious-condition (lambda (c) (leave :error c)))
                              (%python-raise (lambda (c) (leave :raise c))))
                 (when (host-attach-callback-thread *host*)
                   (%report-native-stack)
                   (%arm-thread-detach))
                 (host-call-with-lisp-float-traps
                  *host*
                  (lambda ()
                    ;; A failed C API call in the body: re-raise that exception.
                    (let* ((failed t)
                           (value (catch '%python-failure
                                    (prog1 (funcall thunk) (setf failed nil)))))
                      (if failed (leave :python value) value)))))))))
      (ecase stopped
        ((nil))
        (:exit (setf outcome (cons :exit (%make-pending-exit datum)) value error-value))
        (:error (setf outcome (cons :error datum) value error-value)))
      (when outcome
        (%set-callback-exception outcome))
      value)))

;;; Foreign threads the host attached for a callback: detached when Python
;;; ends them (a threading.local whose __del__ calls back, lisp.interop).

(defun %detach-callback-thread ()
  (host-detach-callback-thread *host*)
  nil)

(defun %arm-thread-detach ()
  "Call HOST-DETACH-CALLBACK-THREAD when Python ends the calling thread."
  (py-funcall (%interop "arm_thread_detach") #'%detach-callback-thread))

(defmacro define-python-callback (name return-type (&rest args) &body body)
  "A C callback (through the host) whose BODY runs behind the callback boundary."
  `(progn
     (define-foreign-callback ,name ,return-type ,args
       (%call-from-python (lambda () ,@body)
                          ,(if (eq return-type :pointer) '(cffi:null-pointer) -1)))
     (pushnew ',name *boundary-callbacks*)
     ',name))
