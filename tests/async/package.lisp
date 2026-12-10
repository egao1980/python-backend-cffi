(defpackage #:python-backend-cffi/async/tests
  (:use #:cl #:rove)
  (:local-nicknames (#:py #:python-backend-cffi) (#:pa #:python-backend-cffi/async)
                    (#:ev #:event-protocol) (#:evp #:event-protocol/promises)
                    (#:ex #:cl-stack-executors))
  (:import-from #:python-backend-cffi/tests #:with-python-test))
(in-package #:python-backend-cffi/async/tests)

;;; Runs after the core suite, in the same process (one interpreter per
;;; process). Every wait has a timeout: a deadlock fails, never hangs.

(defparameter *helpers* "
import asyncio, concurrent.futures, inspect, threading, time
import lisp
pbc = {}
async def pbc_add(a, b):
    await asyncio.sleep(0.01)
    return a + b
async def pbc_fail(message):
    await asyncio.sleep(0)
    raise ValueError(message)
async def pbc_thread_name():
    return threading.current_thread().name
async def pbc_gather_sleeps(n, s):
    t = time.monotonic()
    await asyncio.gather(*[asyncio.sleep(s) for _ in range(n)])
    return time.monotonic() - t
async def pbc_await(aw):
    return await aw
async def pbc_call(f, *args, **kwargs):
    return await f(*args, **kwargs)
async def pbc_sleep_flag(key, s):
    try:
        await asyncio.sleep(s)
        return 'slept'
    except asyncio.CancelledError:
        pbc[key] = True
        raise
def pbc_run_new_loop(coro_fn, *args):
    return asyncio.run(coro_fn(*args))
")

(defvar *helpers-loaded* nil)

(defun helpers ()
  (unless (eq *helpers-loaded* (py:current-runtime))
    (py:py-exec *helpers*)
    (setf *helpers-loaded* (py:current-runtime))))

(defmacro with-async-test (&body body)
  `(with-python-test (helpers) ,@body))

(defun flag (key)
  (py:py-call "pbc.get" key))

(defun wait-for (predicate &key (timeout 10))
  "Poll PREDICATE every 10 ms up to TIMEOUT seconds. → its value or NIL."
  (loop with deadline = (+ (get-internal-real-time) (* timeout internal-time-units-per-second))
        for value = (funcall predicate)
        when value return value
        while (< (get-internal-real-time) deadline)
        do (sleep 0.01)))

(defun seconds-since (start)
  (/ (- (get-internal-real-time) start) internal-time-units-per-second))
