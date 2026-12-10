;;; Q4: CPython 3.14+ checks recursion against C stack addresses. ECL runs C on
;;; the thread's own pthread stack, so Python's own bounds should hold on Lisp
;;; threads without PyUnstable_ThreadState_SetStackProtection. Checks:
;;; deallocation is immediate on ECL-made threads; deep Python recursion ends
;;; in RecursionError (no crash) on the main thread, an ECL thread and inside a
;;; callback; ECL's own C-stack guard next to Python's.
(in-package #:spike)

(defparameter *dealloc-code* "
import weakref
class C: pass
flag = []
c = C()
r = weakref.ref(c, lambda _: flag.append(1))
del c
dealloc_now = 'immediate' if flag else 'DEFERRED'
")

(defparameter *recursion-code* "
import sys
sys.setrecursionlimit(1000000)
depth = 0
def f(n):
    global depth
    depth = n
    return next(map(f, [n + 1]))   # through a C builtin: uses the C stack
try:
    f(0)
    rec = 'no error'
except RecursionError as e:
    rec = 'RecursionError at depth %d (%s)' % (depth, e)
")

(defun py-check (label code var good)
  (let ((v (with-gil (%run-simple-string code) (main-attr-string var))))
    (report (search good v) label v)))

(defun on-ecl-thread (thunk)
  (mp:process-join (mp:process-run-function "ecl-worker" thunk)))

(start)
(report (or (string= *version* "3.13") (cffi:foreign-symbol-pointer "PyUnstable_ThreadState_SetStackProtection"))
        "PyUnstable_ThreadState_SetStackProtection exported" (if (string= *version* "3.13") "(n/a on 3.13)" "") )
(py-check "dealloc on the main (init) thread" *dealloc-code* "dealloc_now" "immediate")
(on-ecl-thread (lambda () (py-check "dealloc on an ECL-made thread (no stack report)" *dealloc-code* "dealloc_now" "immediate")))
(on-ecl-thread (lambda () (bt2:join-thread (bt2:make-thread (lambda () (py-check "dealloc on a bt2 thread inside an ECL thread" *dealloc-code* "dealloc_now" "immediate"))))))
(py-check "deep Python recursion, main thread" *recursion-code* "rec" "RecursionError")
;; 3.13 counts depth (C recursion limit sized for 8 MB stacks): on macOS an ECL
;; thread's 512 KB stack overflows first and the process dies. Skipped there.
(if (string= *version* "3.13")
    (report t "deep Python recursion, ECL thread: SKIPPED on 3.13 (512 KB ECL thread stack < 3.13's fixed C limit; crashes)")
    (on-ecl-thread (lambda () (py-check "deep Python recursion, ECL thread" *recursion-code* "rec" "RecursionError"))))

;; ECL's view of the thread stack vs the real one.
(defun stack-view ()
  (list :ecl-c-stack-limit (ext:get-limit 'ext:c-stack)
        :pthread-stack (ffi:c-inline () () :unsigned-long "pthread_get_stacksize_np(pthread_self())" :one-liner t)))
(report t "main thread: ECL c-stack limit vs pthread stack" (stack-view))
(report t "ECL thread: ECL c-stack limit vs pthread stack" (on-ecl-thread #'stack-view))

;; ECL's own guard: deep Lisp recursion → STORAGE-CONDITION, on main and ECL threads.
(defun lisp-deep (n) (if (zerop n) 0 (1+ (lisp-deep (1- n)))))
(defun lisp-overflow ()
  (handler-case (progn (lisp-deep 100000000) "no overflow")
    (storage-condition (e) (format nil "~A" (type-of e)))))
(report t "deep Lisp recursion, main thread →" (lisp-overflow))
;; Not run: on macOS an ECL thread has a 512 KB pthread stack while ECL's guard
;; assumes RLIMIT_STACK (8 MB): the process dies (ecl-thread-stack-repro.lisp).
(report t "deep Lisp recursion, ECL thread: SKIPPED (ECL bug, see ecl-thread-stack-repro.lisp)")

;; Lisp recursion inside a callback, Python recursion around it.
(cffi:defcallback lisp-deep-cb :pointer ((self :pointer) (args :pointer) (kw :pointer))
  (declare (ignore self args kw))
  (%long-from-long (if (search "STACK" (lisp-overflow)) 1 0)))
(with-gil (install-function "lisp_deep" (cffi:callback lisp-deep-cb)))
(py-check "Lisp stack overflow inside a callback 300 Python frames deep: caught, Python fine"
          "
def g(n): return lisp_deep() if n == 0 else g(n - 1)
cb = 'caught' if g(300) == 1 else 'not caught'
" "cb" "caught")
(py-check "Python still sane after" "ok = str(sum(range(10)))" "ok" "45")
