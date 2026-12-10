;;; Q2: Python calls Lisp through a PyMethodDef; on the calling thread and on
;;; threads Python made (threading.Thread). ECL's compiled callbacks start with
;;; ecl_process_env(), which aborts on an unregistered thread, so the C entry is
;;; a trampoline that imports the thread first (ecl_import_current_thread).
(in-package #:spike)

(ffi:clines "
#include <ecl/ecl.h>
#include <pthread.h>
typedef void *(*spike_cb3)(void *, void *, void *);
static spike_cb3 spike_inner = 0;
static volatile long spike_imports = 0;
static int spike_keep = 0;               /* 1: import once per thread, release at thread exit */
static pthread_key_t spike_key;
static pthread_once_t spike_once = PTHREAD_ONCE_INIT;
static volatile long spike_releases = 0;
/* pthread destructor. macOS has already cleared ECL's own TSD slot here
   (seen: env NULL), so the env saved as this key's value is put back first. */
static void spike_thread_exit(void *v) {
  if (ecl_process_env_unsafe() == NULL) ecl_set_process_env((cl_env_ptr)v);
  if (ecl_process_env_unsafe() != NULL) {
    ecl_release_current_thread();
    __atomic_add_fetch(&spike_releases, 1, __ATOMIC_RELAXED);
  }
}
static void spike_make_key(void) { pthread_key_create(&spike_key, spike_thread_exit); }

/* PyCFunction (METH_VARARGS|METH_KEYWORDS) entry. */
static void *spike_tramp(void *self, void *args, void *kw)
{
  int imported = 0;
  if (ecl_process_env_unsafe() == NULL) {
    if (!ecl_import_current_thread(ECL_NIL, ECL_NIL)) return 0;   /* NULL, no exception: SystemError */
    __atomic_add_fetch(&spike_imports, 1, __ATOMIC_RELAXED);
    imported = 1;
  }
  void *r = spike_inner(self, args, kw);
  if (imported) {
    if (spike_keep) { pthread_once(&spike_once, spike_make_key); pthread_setspecific(spike_key, (void *)ecl_process_env()); }
    else ecl_release_current_thread();
  }
  return r;
}
")

(defun set-inner (pointer)
  (ffi:c-inline (pointer) (:pointer-void) :void "spike_inner = (spike_cb3)#0;" :one-liner nil))
(defun tramp-pointer ()
  (ffi:c-inline () () :pointer-void "(void*)spike_tramp" :one-liner t))
(defun imports ()
  (ffi:c-inline () () :long "spike_imports" :one-liner t))
(defun releases ()
  (ffi:c-inline () () :long "spike_releases" :one-liner t))
(defun set-keep (on)
  (ffi:c-inline (on) (:int) :void "spike_keep = #0;" :one-liner nil))

(defvar *threads-seen* (make-hash-table :test 'equal :synchronized t))

(cffi:defcallback lisp-sum :pointer ((self :pointer) (args :pointer) (kw :pointer))
  (declare (ignore self kw))
  (setf (gethash (mp:process-name mp:*current-process*) *threads-seen*) t)
  (%long-from-long (loop for i below (%tuple-size args) sum (%long-as-long (%tuple-get-item args i)))))

(start)
(with-gil
  (install-function "lisp_sum_direct" (cffi:callback lisp-sum))
  (set-inner (cffi:callback lisp-sum))
  (install-function "lisp_sum" (tramp-pointer)))

;; 1. Calling thread (the Lisp main thread holds the GIL through GILState).
(report (zerop (with-gil (%run-simple-string "assert lisp_sum_direct(1, 2, 3) == 6; assert lisp_sum(4, 5) == 9")))
        "Python → Lisp on the calling thread (direct callback and trampoline)")
(report (zerop (imports)) "no import on a Lisp thread" (imports))

;; 2. Python-made threads, through the trampoline, import + release per call.
(defparameter *thread-code* "
import threading, time
N, T = ~D, ~D
errors = []
def work(k):
    try:
        for i in range(N):
            assert lisp_sum(i, k) == i + k
    except BaseException as e:
        errors.append(repr(e))
ts = [threading.Thread(target=work, args=(k,)) for k in range(T)]
t0 = time.perf_counter()
for t in ts: t.start()
for t in ts: t.join()
elapsed = time.perf_counter() - t0
result = 'errors=%d elapsed=%.3fs per-call=%.2fus' % (len(errors), elapsed, elapsed / (N * T) * 1e6)
t0 = time.perf_counter()
for i in range(N * T): lisp_sum(i, 1)
result_main = 'main per-call=%.2fus' % ((time.perf_counter() - t0) / (N * T) * 1e6)
")
(set-keep 0)
(with-gil (%run-simple-string (format nil *thread-code* 2000 4)))
(let ((r (with-gil (main-attr-string "result"))))
  (report (search "errors=0" r) "Python threads → Lisp, import+release per call:" r
          (format nil "imports=~D" (imports)) (with-gil (main-attr-string "result_main"))))

(set-keep 1)
(let ((before (imports)))
  (with-gil (%run-simple-string (format nil *thread-code* 20000 4)))
  (let ((r (with-gil (main-attr-string "result"))))
    (report (search "errors=0" r) "Python threads → Lisp, import once per thread (kept):" r
            (format nil "imports=~D" (- (imports) before)) (format nil "released-at-exit=~D" (releases)))))
;; A GC after those threads died: no dead thread left registered with Boehm.
(sleep 0.5)                             ; Thread.join returns before the pthread exits
(report (= (releases) 4) "released at thread exit (pthread key destructor)" (releases))
(ext:gc t)
(report t "full GC after the kept threads exited: survived")
(report t "ECL process names seen in the callback" (loop for k being the hash-keys of *threads-seen* collect k))
(report t "mp:all-processes after (kept imports stay listed)" (length (mp:all-processes)))
