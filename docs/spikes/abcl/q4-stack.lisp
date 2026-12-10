;;; Q4: CPython 3.14+ checks the C stack by address. On SBCL, C ran on a
;;; stack of SBCL's own, so deallocations were deferred forever until the
;;; thread state got the real bounds. On the JVM, Java and native frames share
;;; the thread's one pthread stack: CPython's own pthread query should be right.
(in-package #:spike)
(init-python)

(defun thread-stack-bounds ()
  "→ low, high (addresses) of the calling thread's pthread stack, via JNA."
  (let ((self (cffi:foreign-funcall "pthread_self" :pointer)))
    (if (uiop:os-macosx-p)
        (let ((high (cffi:pointer-address (cffi:foreign-funcall "pthread_get_stackaddr_np" :pointer self :pointer)))
              (size (cffi:foreign-funcall "pthread_get_stacksize_np" :pointer self :size)))
          (values (- high size) high))
        (cffi:with-foreign-objects ((attr :char 128) (addr :pointer) (size :size))
          (cffi:foreign-funcall "pthread_getattr_np" :pointer self :pointer attr :int)
          (cffi:foreign-funcall "pthread_attr_getstack" :pointer attr :pointer addr :pointer size :int)
          (cffi:foreign-funcall "pthread_attr_destroy" :pointer attr :int)
          (let ((low (cffi:pointer-address (cffi:mem-ref addr :pointer))))
            (values low (+ low (cffi:mem-ref size :size))))))))

(defun describe-thread ()
  (multiple-value-bind (low high) (thread-stack-bounds)
    (format nil "~A: pthread stack ~X..~X (~D KiB)"
            (java:jcall "getName" (java:jstatic "currentThread" "java.lang.Thread"))
            low high (floor (- high low) 1024))))

;;; SPIKE_STACK_RESERVE (KiB): tell CPython the pthread stack minus that much
;;; at the low end (the JVM's guard zones), after each thread state is made.
(defvar *reserve* (let ((r (uiop:getenv "SPIKE_STACK_RESERVE"))) (and r (* 1024 (parse-integer r)))))
(defun report-stack-to-python ()
  (when (and *reserve* (cffi:foreign-symbol-pointer "PyUnstable_ThreadState_SetStackProtection"))
    (multiple-value-bind (low high) (thread-stack-bounds)
      (let ((rc (cffi:foreign-funcall "PyUnstable_ThreadState_SetStackProtection"
                                      :pointer (cffi:foreign-funcall "PyThreadState_Get" :pointer)
                                      :pointer (cffi:make-pointer (+ low *reserve*))
                                      :size (- high low *reserve*) :int)))
        (unless (zerop rc) (report "Q4" nil "SetStackProtection → ~D" rc))))))
(report-stack-to-python)
(report "Q4" t "(info) stack reserve given to CPython: ~A" (if *reserve* (format nil "~D KiB" (/ *reserve* 1024)) "none (CPython's own bounds)"))
(py-run-simple-string "
import sys, threading
deleted = 0
class Del:
    def __del__(self):
        global deleted
        deleted += 1
def nested(depth):
    x = []
    for _ in range(depth):
        x = [x]
    return x
def deep_repr(depth):
    try:
        repr(nested(depth))
        return 0      # no error: fine if the depth fits
    except RecursionError:
        return 1
    except MemoryError:
        return 2
")

;; 1. Deallocation is immediate (not deferred) on the init thread and on a bt thread.
(report "Q4" t "(info) ~A" (describe-thread))
(py-run-simple-string "x = Del(); del x")
(report "Q4" (= 1 (py-eval-int "deleted")) "__del__ ran at once on the init thread (deleted = ~D)" (py-eval-int "deleted"))
(defvar *main-ts* (py-eval-save-thread))
(let (info)
  (bt:join-thread (bt:make-thread (lambda ()
                                    (setf info (describe-thread))
                                    (with-gil (py-run-simple-string "x = Del(); del x")))
                                  :name "lisp-worker"))
  (report "Q4" t "(info) ~A" info)
  (with-gil
    (report "Q4" (= 2 (py-eval-int "deleted")) "__del__ ran at once on a bt thread (deleted = ~D)" (py-eval-int "deleted"))))

;; 2. Deep C recursion (repr of a 1e6-deep list) raises RecursionError instead
;; of running into the JVM's guard pages: init thread, bt thread, Python thread.
(unless (uiop:getenv "SPIKE_SKIP_INIT_DEEP")   ; init and bt threads: crash without a reserve
  (with-gil
    (report "Q4" (= 1 (py-eval-int "deep_repr(1000000)")) "init thread: deep repr → RecursionError")))
(unless (uiop:getenv "SPIKE_SKIP_INIT_DEEP")
 (let (r)
  (bt:join-thread (bt:make-thread (lambda () (with-gil (report-stack-to-python) (setf r (py-eval-int "deep_repr(1000000)"))))
                                  :name "lisp-worker-2"))
  (report "Q4" (eql r 1) "bt thread: deep repr → ~A" (case r (1 "RecursionError") (t r)))))
(with-gil
  (py-run-simple-string "
res = []
t = threading.Thread(target=lambda: res.append(deep_repr(1000000))); t.start(); t.join()
")
  (report "Q4" (= 1 (py-eval-int "res[0]")) "Python thread: deep repr → RecursionError"))

;; 2b. A Python thread that a callback attached to the JVM (detach=false, as
;; the backend would keep it), then recursing deep in C.
(cffi:defcallback lisp-noop :pointer ((self :pointer) (args :pointer))
  (declare (ignore self args))
  (report-stack-to-python)          ; first attach of this thread: tell CPython
  (cffi:foreign-symbol-pointer "_Py_NoneStruct"))
(java:jstatic "setCallbackThreadInitializer" "com.sun.jna.Native"
              (gethash 'lisp-noop cffi-sys::*callbacks*)
              (java:jnew "com.sun.jna.CallbackThreadInitializer" t nil "py-attached"))
(with-gil
  (make-py-function "lisp_noop" (cffi:callback lisp-noop))
  (py-run-simple-string "
res2 = []
def attached_then_deep():
    lisp_noop()
    res2.append(deep_repr(1000000))
t = threading.Thread(target=attached_then_deep); t.start(); t.join()
")
  (report "Q4" (= 1 (py-eval-int "res2[0]")) "Python thread attached to the JVM by a callback: deep repr → RecursionError"))

;; 3. Mixed recursion Python → Lisp callback → Python … on the init thread.
;; Lisp frames (JVM) use the same stack between CPython's checks.
(defvar *depth* 0)
(cffi:defcallback lisp-recurse :pointer ((self :pointer) (args :pointer))
  (declare (ignore self))
  (let ((n (py-long-as-long-long (py-tuple-get-item args 0))))
    (setf *depth* (max *depth* n))
    (handler-case
        (let ((f (py-object-get-attr-string (py-import-add-module "__main__") "py_recurse")))
          (cffi:foreign-funcall "PyObject_CallOneArg" :pointer f :pointer (py-long-from-long-long (1+ n)) :pointer))
      (storage-condition (c)
        (py-err-set-string (exc-cell "PyExc_RecursionError") (format nil "Lisp: ~A" (type-of c)))
        (cffi:null-pointer)))))
(with-gil
  (make-py-function "lisp_recurse" (cffi:callback lisp-recurse))
  (py-run-simple-string "
def py_recurse(n):
    return lisp_recurse(n)
def mixed():
    try:
        py_recurse(0)
        return 'no error'
    except RecursionError as e:
        return 'RecursionError: ' + str(e)[:60]
    except BaseException as e:
        return type(e).__name__ + ': ' + str(e)[:60]
mixed_result = mixed()
")
  (let ((r (cffi:foreign-funcall "PyUnicode_AsUTF8" :pointer (py-object-get-attr-string (py-import-add-module "__main__") "mixed_result") :string)))
    (report "Q4" (search "RecursionError" r) "mixed Python/Lisp recursion on the init thread: ~A (depth ~D)" r *depth*)))
(ext:quit)
