(in-package #:python-backend-cffi/async/tests)

;;; Lisp → Python awaitable

(deftest coroutine-awaits-a-lisp-promise
  (with-async-test
    (multiple-value-bind (p resolve) (evp:make-promise)
      (let ((result (pa:py-promise (py:py-call "pbc_await" p))))
        (sleep 0.05)
        (ok (eq (evp:promise-state result) :pending) "the coroutine waits")
        (bt2:make-thread (lambda () (sleep 0.05) (funcall resolve '(1 "two"))))
        (ok (equal (evp:wait-promise result :timeout 10) '(1 "two")) "resolved from another Lisp thread")))
    (multiple-value-bind (p resolve) (evp:make-promise)
      (funcall resolve 9)
      (ok (eql (pa:py-await (py:py-call "pbc_await" p) :timeout 10) 9) "already settled"))
    (let ((p (pa:py-awaitable (evp:make-promise))))
      (ok (py:py-isinstance p "lisp.Promise") "py-awaitable: a lisp.Promise")
      (ok (py:py-true-p (py:py-call "inspect.isawaitable" p))))))

(deftest coroutine-awaits-an-executor-future
  (with-async-test
    (let* ((pool (ex:make-thread-pool :workers 2 :name "pbc-test-pool"))
           (future (ex:executor-submit pool (lambda () (sleep 0.05) :done))))
      (unwind-protect
           (progn
             (ok (eq (pa:py-await (py:py-call "pbc_await" future) :timeout 10) :done)
                 "a future's value (a keyword round-trips as a proxy)")
             (let ((failing (ex:executor-submit pool (lambda () (error 'type-error :datum 1 :expected-type 'string)))))
               (ok (signals (pa:py-await (py:py-call "pbc_await" failing) :timeout 10) 'type-error)
                   "a failed future: its condition again")))
        (ex:executor-shutdown pool :wait t)))))

(deftest lisp-async-function-from-python
  (with-async-test
    (let* ((threads '())
           (lock (bt2:make-lock))
           (f (pa:py-async-function (lambda (x &key (scale 1))
                                      (bt2:with-lock-held (lock)
                                        (push (bt2:thread-name (bt2:current-thread)) threads))
                                      (sleep 0.05)
                                      (* x scale))
                                    :name "scaled" :doc "x * scale")))
      (ok (py:py-call "inspect.iscoroutinefunction" f) "Python sees a coroutine function")
      (ok (equal (py:py-attr f "__name__") "scaled"))
      (ok (equal (py:py-attr f "__doc__") "x * scale"))
      (ok (eql (pa:py-await (py:py-call "pbc_call" f 3 :scale 2) :timeout 10) 6)
          "awaited from a coroutine on the loop")
      (ok (eql (py:py-call "pbc_run_new_loop" (py:py-eval "pbc_call" :raw t) f 4) 4)
          "awaited from another loop (asyncio.run on this thread)")
      (ok (every (lambda (name) (search "python-async" name)) threads)
          (format nil "the body ran on executor threads: ~A" threads))
      (py:py-exec "
async def pbc_concurrent(f, n):
    t = time.monotonic()
    await asyncio.gather(*[f(i) for i in range(n)])
    return time.monotonic() - t")
      (let ((elapsed (pa:py-await (py:py-call "pbc_concurrent"
                                              (pa:py-async-function (lambda (i) (sleep 0.2) i)) 8)
                                  :timeout 20)))
        (ok (< elapsed 1.2) (format nil "8 blocking bodies of 0.2 s run in parallel: ~,2F s" elapsed))))))

(deftest error-identity-across-await
  (with-async-test
    (let* ((condition (make-condition 'simple-error :format-control "lisp boom"))
           (f (pa:py-async-function (lambda () (sleep 0.01) (error condition)))))
      (ok (eq (handler-case (pa:py-await (py:py-call "pbc_call" f) :timeout 10)
                (simple-error (e) e))
              condition)
          "a Lisp condition in an async body comes back EQ through py-await")
      (py:py-exec "
async def pbc_catch(f):
    try:
        await f()
    except lisp.LispError as e:
        return [type(e).__name__, str(e)]")
      (ok (equal (pa:py-await (py:py-call "pbc_catch" f) :timeout 10) '("LispError" "lisp boom"))
          "Python sees lisp.LispError with the report"))
    (multiple-value-bind (p resolve reject) (evp:make-promise)
      (declare (ignore resolve))
      (let ((c (make-condition 'program-error)))
        (funcall reject c)
        (ok (eq (handler-case (pa:py-await (py:py-call "pbc_await" p) :timeout 10)
                  (program-error (e) e))
                c)
            "a rejected Lisp promise: the same condition back")))
    (multiple-value-bind (p resolve reject) (evp:make-promise)
      (declare (ignore resolve))
      (funcall reject (handler-case (py:py-eval "1/0") (py:python-error (e) e)))
      (py:py-exec "
async def pbc_exc_type(aw):
    try:
        await aw
    except Exception as e:
        return type(e).__name__")
      (ok (equal (pa:py-await (py:py-call "pbc_exc_type" p) :timeout 10) "ZeroDivisionError")
          "a promise rejected with a python-error raises that exception"))))

(deftest reentrancy-lisp-python-lisp-python
  (with-async-test
    ;; Lisp py-awaits outer → outer awaits a Lisp async function → that body
    ;; py-awaits inner. Hard timeout: a deadlock fails.
    (py:py-exec "
async def pbc_outer(f):
    return ['outer', await f()]
async def pbc_inner():
    await asyncio.sleep(0.01)
    return 'inner'")
    (let ((middle (pa:py-async-function
                   (lambda () (list "middle" (pa:py-await (py:py-call "pbc_inner") :timeout 10))))))
      (ok (equalp (pa:py-await (py:py-call "pbc_outer" middle) :timeout 20)
                  '("outer" ("middle" "inner")))
          "nested both ways, no deadlock"))
    ;; Deeper: 5 levels of Lisp ↔ Python.
    (labels ((level (n)
               (if (zerop n)
                   (pa:py-await (py:py-call "pbc_inner") :timeout 10)
                   (pa:py-await (py:py-call "pbc_call" (pa:py-async-function (lambda () (level (1- n)))))
                                :timeout 20))))
      (ok (equal (level 5) "inner") "5 levels"))))
