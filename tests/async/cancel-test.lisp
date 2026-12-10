(in-package #:python-backend-cffi/async/tests)

;;; Cancellation and timeouts, both ways

(deftest cancel-lisp-to-python
  (with-async-test
    (let ((p (pa:py-promise (py:py-call "pbc_sleep_flag" "c1" 30))))
      (sleep 0.1)
      (evp:cancel-promise p)
      (ok (signals (evp:wait-promise p :timeout 5) 'ev:event-canceled) "the promise is rejected")
      (ok (wait-for (lambda () (flag "c1")) :timeout 5) "the coroutine saw CancelledError"))))

(deftest cancel-python-to-lisp
  (with-async-test
    (py:py-exec "
def pbc_start_task(loop, coro):
    async def make():
        return asyncio.ensure_future(coro)
    return asyncio.run_coroutine_threadsafe(make(), loop).result(10)")
    ;; Python cancels the task Lisp waits on: rejected, token cancelled.
    (let* ((task (let ((py:*convert* nil))
                   (py:py-call "pbc_start_task" (pa:asyncio-loop) (py:py-call "pbc_sleep_flag" "c2" 30))))
           (token (ev:make-cancel-token))
           (p (pa:py-promise task :token token)))
      (sleep 0.05)
      (py:py-method (pa:asyncio-loop) "call_soon_threadsafe" (py:py-attr task "cancel" :raw t))
      (ok (signals (evp:wait-promise p :timeout 5) 'pa:python-task-cancelled) "python-task-cancelled")
      (ok (wait-for (lambda () (ev:cancel-token-canceled-p token)) :timeout 5) "the token was cancelled")
      (ok (typep (ev:cancel-token-reason token) 'pa:python-task-cancelled)))
    ;; Python cancels a coroutine awaiting a Lisp promise: the promise is cancelled.
    (py:py-exec "
async def pbc_cancel_after(aw, s):
    t = asyncio.ensure_future(pbc_await(aw))
    await asyncio.sleep(s)
    t.cancel()
    try:
        await t
    except asyncio.CancelledError:
        return 'cancelled'")
    (let ((token (ev:make-cancel-token)))
      (multiple-value-bind (p resolve) (evp:make-promise)
        (declare (ignore resolve))
        (ok (equal (pa:py-await (py:py-call "pbc_cancel_after" (pa:py-awaitable p :token token) 0.05d0)
                                :timeout 10)
                   "cancelled"))
        (ok (wait-for (lambda () (eq (evp:promise-state p) :rejected)) :timeout 5)
            "the Lisp promise was rejected")
        (ok (signals (evp:wait-promise p :timeout 1) 'pa:python-task-cancelled))
        (ok (ev:cancel-token-canceled-p token) "its token too")))
    ;; Python cancels a Lisp async function: the body sees *cancel-token*.
    (multiple-value-bind (seen resolve-seen) (evp:make-promise)
      (let ((f (pa:py-async-function
                (lambda ()
                  (loop repeat 1000
                        when (ev:cancel-token-canceled-p pa:*cancel-token*)
                          do (funcall resolve-seen :cancelled) (return :stopped)
                        do (sleep 0.01))))))
        (ok (equal (pa:py-await (py:py-call "pbc_cancel_after" (py:py-call "pbc_call" f) 0.1d0) :timeout 10)
                   "cancelled"))
        (ok (eq (evp:wait-promise seen :timeout 10) :cancelled) "the body saw its token cancelled")))))

(deftest timeout-lisp-side
  (with-async-test
    (let ((start (get-internal-real-time)))
      (ok (signals (pa:py-await (py:py-call "pbc_sleep_flag" "t1" 30) :timeout 0.1) 'evp:await-timeout)
          "py-await :timeout → await-timeout")
      (ok (< (seconds-since start) 3)))
    (ok (wait-for (lambda () (flag "t1")) :timeout 5) "the task was cancelled, as wait_for does")))

(deftest timeout-python-side
  (with-async-test
    (py:py-exec "
async def pbc_wait_for(aw, s):
    try:
        return await asyncio.wait_for(aw, s)
    except TimeoutError as e:
        return ['timeout', type(e).__name__]")
    (multiple-value-bind (seen resolve-seen) (evp:make-promise)
      (let ((f (pa:py-async-function
                (lambda ()
                  (loop repeat 1000
                        when (ev:cancel-token-canceled-p pa:*cancel-token*)
                          do (funcall resolve-seen :cancelled) (return)
                        do (sleep 0.01))))))
        (ok (equal (pa:py-await (py:py-call "pbc_wait_for" (py:py-call "pbc_call" f) 0.1d0) :timeout 10)
                   '("timeout" "TimeoutError"))
            "asyncio.wait_for times out on a Lisp async function")
        (ok (eq (evp:wait-promise seen :timeout 10) :cancelled) "the Lisp work's token was cancelled")))
    (multiple-value-bind (p resolve reject) (evp:make-promise)
      (declare (ignore resolve))
      (funcall reject (make-condition 'evp:await-timeout :seconds 1 :message "lisp timeout"))
      (ok (equal (pa:py-await (py:py-call "pbc_wait_for" p 5) :timeout 10) '("timeout" "LispTimeoutError"))
          "a Lisp await-timeout is a TimeoutError in Python (lisp.LispTimeoutError)"))))
