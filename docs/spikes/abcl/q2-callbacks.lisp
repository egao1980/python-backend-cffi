;;; Q2: Python calls a Lisp function through a cffi callback in a PyMethodDef,
;;; on the calling thread and on threads Python made (threading.Thread).
;; common.lisp is compiled and loaded first by run.sh
(in-package #:spike)

(init-python)

(defvar *seen* (make-hash-table :test 'equal) "thread description → calls")
(defvar *seen-lock* (bt:make-lock))
(defvar *java-threads* '())

(defun thread-key ()
  (let ((jt (java:jstatic "currentThread" "java.lang.Thread")))
    (format nil "~A | bt:~A" (java:jcall "getName" jt) (bt:thread-name (bt:current-thread)))))

(cffi:defcallback lisp-add :pointer ((self :pointer) (args :pointer))
  (declare (ignore self))
  (let ((sum 0))
    (dotimes (i (py-tuple-size args))
      (incf sum (py-long-as-long-long (py-tuple-get-item args i))))
    (bt:with-lock-held (*seen-lock*)
      (incf (gethash (thread-key) *seen* 0))
      (let ((jt (java:jstatic "currentThread" "java.lang.Thread")))
        (pushnew jt *java-threads* :test #'java:jequal)))
    (py-long-from-long-long sum)))

(make-py-function "lisp_add" (cffi:callback lisp-add))

;; No bookkeeping: for timing.
(cffi:defcallback lisp-add-bare :pointer ((self :pointer) (args :pointer))
  (declare (ignore self))
  (let ((sum 0))
    (dotimes (i (py-tuple-size args))
      (incf sum (py-long-as-long-long (py-tuple-get-item args i))))
    (py-long-from-long-long sum)))
(make-py-function "lisp_add_bare" (cffi:callback lisp-add-bare))

;; Baseline: a Python builtin with the same shape, and a pure-CFFI downcall loop.
(let* ((n 20000) (t0 (get-internal-real-time)))
  (dotimes (i n) (py-long-as-long-long (py-long-from-long-long i)))
  (report "Q2" t "(info) baseline: ~D x 2 cffi downcalls from Lisp: ~,1F us/pair" n
          (* 1e6 (/ (/ (- (get-internal-real-time) t0) internal-time-units-per-second) n))))

(report "Q2" (= 6 (py-eval-int "lisp_add(1, 2, 3)")) "callback on the calling thread: lisp_add(1,2,3) = ~A"
        (py-eval-int "lisp_add(1, 2, 3)"))

;; Throughput on the calling thread.
(let* ((n 20000)
       (t0 (get-internal-real-time))
       (r (py-eval-int (format nil "sum(lisp_add_bare(i, 1) for i in range(~D))" n)))
       (dt (/ (- (get-internal-real-time) t0) internal-time-units-per-second)))
  (report "Q2" (= r (+ (/ (* n (1- n)) 2) n)) "~D callbacks on the calling thread: ~,2F s (~,1F us/call)"
          n (float dt) (* 1e6 (/ dt n))))

;; Python-created threads: 4 threads x 5000 calls.
(setf *java-threads* '())
(clrhash *seen*)
(let* ((t0 (get-internal-real-time))
       (rc (py-run-simple-string "
import threading
results = []
def work(k):
    s = 0
    for i in range(5000):
        s += (lisp_add if i < 50 else lisp_add_bare)(i, k)
    results.append(s)
ts = [threading.Thread(target=work, args=(k,), name='py-%d' % k) for k in range(4)]
for t in ts: t.start()
for t in ts: t.join()
ok_threads = int(len(results) == 4 and sorted(results) == sorted(sum(range(5000)) + 5000 * k for k in range(4)))
"))
       (dt (/ (- (get-internal-real-time) t0) internal-time-units-per-second)))
  (report "Q2" (and (zerop rc) (= 1 (py-eval-int "ok_threads")))
          "4 Python threads x 5000 callbacks: results right, ~,2F s (~,1F us/call)"
          (float dt) (* 1e6 (/ dt 20000)))
  (report "Q2" t "(info) distinct Java Thread objects seen during 200 instrumented foreign-thread calls: ~D"
          (length *java-threads*))
  (let ((keys (loop for k being the hash-keys of *seen* collect k)))
    (report "Q2" t "(info) distinct (Java name | bt name) pairs: ~D, e.g. ~{~A~^; ~}"
            (length keys) (subseq keys 0 (min 3 (length keys))))))

;; Same with JNA's CallbackThreadInitializer(daemon=t, detach=nil, name):
;; a Python thread stays attached after its first callback.
(cffi:defcallback lisp-add-attached :pointer ((self :pointer) (args :pointer))
  (declare (ignore self))
  (let ((sum 0))
    (dotimes (i (py-tuple-size args))
      (incf sum (py-long-as-long-long (py-tuple-get-item args i))))
    (when (< (py-long-as-long-long (py-tuple-get-item args 0)) 50)
      (bt:with-lock-held (*seen-lock*)
        (incf (gethash (thread-key) *seen* 0))
        (let ((jt (java:jstatic "currentThread" "java.lang.Thread")))
          (pushnew jt *java-threads* :test #'java:jequal))))
    (py-long-from-long-long sum)))
(java:jstatic "setCallbackThreadInitializer" "com.sun.jna.Native"
              (gethash 'lisp-add-attached cffi-sys::*callbacks*)
              (java:jnew "com.sun.jna.CallbackThreadInitializer" t nil "py-attached"))
(make-py-function "lisp_add_attached" (cffi:callback lisp-add-attached))
(setf *java-threads* '())
(clrhash *seen*)
(let* ((t0 (get-internal-real-time))
       (rc (py-run-simple-string "
results = []
def work2(k):
    s = 0
    for i in range(5000):
        s += lisp_add_attached(i, k)
    results.append(s)
ts = [threading.Thread(target=work2, args=(k,)) for k in range(4)]
for t in ts: t.start()
for t in ts: t.join()
ok_threads = int(len(results) == 4 and sorted(results) == sorted(sum(range(5000)) + 5000 * k for k in range(4)))
"))
       (dt (/ (- (get-internal-real-time) t0) internal-time-units-per-second)))
  (report "Q2" (and (zerop rc) (= 1 (py-eval-int "ok_threads")))
          "detach=false: 4 Python threads x 5000 callbacks: ~,2F s (~,1F us/call)" (float dt) (* 1e6 (/ dt 20000)))
  (report "Q2" (= 4 (length *java-threads*))
          "detach=false: distinct Java threads over 200 instrumented calls: ~D; ~{~A~^; ~}"
          (length *java-threads*)
          (loop for k being the hash-keys of *seen* using (hash-value v) collect (format nil "~A x~D" k v))))

;; Do attached threads go away when the Python thread exits? (JNA's native
;; thread-local destructor should detach them.)
(defun live-attached ()
  (let ((n 0))
    (dolist (th (coerce (java:jcall "toArray" (java:jcall "keySet" (java:jstatic "getAllStackTraces" "java.lang.Thread"))) 'list) n)
      (when (search "py-attached" (java:jcall "getName" th)) (incf n)))))
(sleep 0.5)
(report "Q2" (= 4 (live-attached)) "detach=false without a hook LEAKS: attached Java threads alive after the Python threads exited: ~D"
        (live-attached))

;; Fix: before a Python thread exits, one callback calls Native.detach(true):
;; JNA then detaches the thread when that callback returns. Here the hook is a
;; threading.local value's __del__ (cleared on the exiting thread).
(cffi:defcallback lisp-detach :pointer ((self :pointer) (args :pointer))
  (declare (ignore self args))
  (java:jstatic "detach" "com.sun.jna.Native" t)
  (cffi:foreign-symbol-pointer "_Py_NoneStruct"))
(java:jstatic "setCallbackThreadInitializer" "com.sun.jna.Native"
              (gethash 'lisp-detach cffi-sys::*callbacks*)
              (java:jnew "com.sun.jna.CallbackThreadInitializer" t nil "py-attached"))
(make-py-function "lisp_detach" (cffi:callback lisp-detach))
(py-run-simple-string "
_tls = threading.local()
class _Detach:
    def __del__(self):
        lisp_detach()
def work3(k):
    _tls.d = _Detach()
    s = 0
    for i in range(1000):
        s += lisp_add_attached(i, k)
ts = [threading.Thread(target=work3, args=(k,)) for k in range(4)]
for t in ts: t.start()
for t in ts: t.join()
")
(sleep 0.5)
(report "Q2" (= 4 (live-attached)) "detach hook: attached threads after 4 more Python threads ran and exited: ~D (only the 4 earlier ones)"
        (live-attached))

;; A Lisp thread (bt) calling into Python with PyGILState_Ensure, after the
;; init thread releases the GIL.
(defvar *main-ts* (py-eval-save-thread))
(let* ((result nil)
       (th (bt:make-thread (lambda ()
                             (with-gil (setf result (py-eval-int "lisp_add(40, 2)"))))
                           :name "lisp-worker")))
  (bt:join-thread th)
  (report "Q2" (eql result 42) "bt thread → Python → Lisp callback: ~A" result))
;; JNA's default: a foreign thread is attached for the callback and detached
;; after it. With CallbackThreadInitializer(daemon, detach=false) it stays.
(report "Q2" t "(info) JNA version ~A" (java:jstatic "getProperty" "java.lang.System" "jna.version"))
(ext:quit)
