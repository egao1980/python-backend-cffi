(in-package #:python-backend-cffi)

;;; Every call into Python goes through WITH-PYTHON: float traps masked (SBCL
;;; traps by default; CPython computes inf/nan freely), the thread attached
;;; (PyGILState_Ensure: takes the GIL on GIL builds, attaches a thread state on
;;; free-threaded ones), pending releases drained, the error indicator checked.
;;; A Python error is signalled after the GIL is released, so handlers and the
;;; debugger never hold it.
;;;
;;; P2: the callback boundary (Python → Lisp) goes here as CALL-FROM-PYTHON:
;;; catch every Lisp error and non-local exit, set a Python exception, return
;;; NULL. Never unwind C frames.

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
  (bt2:with-lock-held (*release-lock*)
    (push pointer *release-queue*)))

(defun %drain-releases ()
  "Decref every queued pointer. Under the GIL. → how many."
  (let ((pointers (bt2:with-lock-held (*release-lock*)
                    (shiftf *release-queue* '()))))
    (dolist (p pointers)
      (%py-decref p))
    (length pointers)))

(defun %call-with-python (function)
  (unless (current-runtime)
    (error 'python-not-running))
  (let ((result
          (with-float-traps-masked
            (let ((state (%py-gilstate-ensure)))
              (unwind-protect
                   (catch '%python-failure
                     (%drain-releases)
                     (multiple-value-prog1 (multiple-value-list (funcall function))
                       (%check-error-indicator)))
                (%py-gilstate-release state))))))
    (if (typep result 'condition)
        (error result)
        (values-list result))))

(defmacro with-python (&body body)
  "Run BODY as a call into Python (traps masked, thread attached, releases
drained, errors checked). Raise inside with %RAISE-PYTHON-ERROR."
  `(%call-with-python (lambda () ,@body)))

(defun py-drain-releases ()
  "Decref Python objects whose wrappers the GC collected. → how many.
Any call into Python does this too."
  (with-python (%drain-releases)))
