(in-package #:python-backend-cffi/async/tests)

;;; Python awaitable → Lisp

(deftest one-coroutine
  (with-async-test
    (ok (eql (pa:py-await (py:py-call "pbc_add" 1 2) :timeout 10) 3) "a coroutine's result")
    (ok (equal (pa:py-await (py:py-call "pbc_thread_name") :timeout 10) "lisp-asyncio")
        "it ran on the backend's loop thread")
    (ok (equal (pa:py-await (py:py-call "pbc_add" '(1) '(2)) :timeout 10) '(1 2))
        "the result converts")
    (let ((py:*convert* nil))
      (ok (typep (pa:py-await (py:py-call "pbc_add" 1 2) :timeout 10) 'py:python-object)
          "*convert* nil: a python-object"))))

(deftest awaitable-kinds
  (with-async-test
    (py:py-exec "
def pbc_make_task(loop):
    async def make():
        return asyncio.ensure_future(pbc_add(20, 22))
    return asyncio.run_coroutine_threadsafe(make(), loop).result(10)
pbc_pool = concurrent.futures.ThreadPoolExecutor(2)
class PbcAwaitable:
    def __await__(self):
        return pbc_add(5, 5).__await__()")
    (let ((py:*convert* nil))
      (let ((task (py:py-call "pbc_make_task" (pa:asyncio-loop))))
        (ok (py:py-isinstance task "asyncio.Task"))
        (ok (eql (let ((py:*convert* t)) (pa:py-await task :timeout 10)) 42) "an asyncio Task")))
    (ok (eql (pa:py-await (let ((py:*convert* nil)) (py:py-call "pbc_pool.submit" (lambda () 7)))
                          :timeout 10)
             7)
        "a concurrent.futures.Future (its work a Lisp function)")
    (ok (eql (pa:py-await (py:py-call "PbcAwaitable") :timeout 10) 10) "an object with __await__")
    (ok (signals (pa:py-await 42) 'py:python-error) "not awaitable: python-error (TypeError)")))

(deftest python-exception-maps-to-python-error
  (with-async-test
    (let ((c (handler-case (pa:py-await (py:py-call "pbc_fail" "bad") :timeout 10)
               (py:python-error (e) e))))
      (ok (typep c 'py:python-error))
      (ok (equal (py:python-error-type-name c) "ValueError"))
      (ok (search "bad" (py:python-error-message c))))
    (let ((p (pa:py-promise (py:py-call "pbc_fail" "rejected"))))
      (ok (signals (evp:wait-promise p :timeout 10) 'py:python-error) "py-promise: rejected")
      (ok (eq (evp:promise-state p) :rejected)))))

(deftest gather-of-100-sleeps
  (with-async-test
    (let ((elapsed (pa:py-await (py:py-call "pbc_gather_sleeps" 100 0.2d0) :timeout 30)))
      (ok (< elapsed 2) (format nil "Python gather: 100 × 0.2 s in ~,2F s" elapsed)))
    ;; 100 promises from Lisp, all waited on: concurrent, not one after another.
    (let* ((start (get-internal-real-time))
           (promises (loop repeat 100 collect (pa:py-promise (py:py-call "asyncio.sleep" 0.2d0 :result 1))))
           (sum (loop for p in promises sum (evp:wait-promise p :timeout 30)))
           (elapsed (seconds-since start)))
      (ok (= sum 100))
      (ok (< elapsed 3) (format nil "100 py-promises in ~,2F s" elapsed)))))

(deftest many-lisp-threads-await
  (with-async-test
    (let* ((threads (loop for k below 8
                          collect (let ((k k))
                                    (bt2:make-thread
                                     (lambda ()
                                       (loop for i below 20
                                             count (eql (pa:py-await (py:py-call "pbc_add" k i) :timeout 20)
                                                        (+ k i))))
                                     :name "py-await caller"))))
           (results (mapcar #'bt2:join-thread threads)))
      (ok (every (lambda (r) (eql r 20)) results) (format nil "8 threads × 20 awaits: ~A" results)))))

(deftest py-await-on-the-loop-thread
  (with-async-test
    ;; A coroutine on the loop calls a plain Lisp function that py-awaits.
    (py:py-exec "
async def pbc_sync_into_lisp(f):
    return f()")
    (let ((inner (lambda () (pa:py-await (py:py-call "pbc_add" 1 1) :timeout 5))))
      (ok (signals (pa:py-await (py:py-call "pbc_sync_into_lisp" inner) :timeout 10)
                   'pa:py-await-on-loop-thread)
          "a typed condition, not a hang; back through Python as itself"))
    (let ((inner (lambda () (evp:promise-state (pa:py-promise (py:py-call "pbc_add" 1 1))))))
      (ok (eq (pa:py-await (py:py-call "pbc_sync_into_lisp" inner) :timeout 10) :pending)
          "py-promise is fine on the loop thread"))))

(deftest caller-supplied-loop
  (with-async-test
   (python-backend-cffi/tests::with-capabilities (:foreign-thread-callbacks)
    (py:py-exec "
pbc_user_loop = asyncio.new_event_loop()
def pbc_user_run():
    asyncio.set_event_loop(pbc_user_loop)
    pbc_user_loop.run_forever()
pbc_user_thread = threading.Thread(target=pbc_user_run, name='user-loop', daemon=True)
pbc_user_thread.start()
while not pbc_user_loop.is_running():
    time.sleep(0.01)")
    (unwind-protect
         (progn
           (pa:use-asyncio-loop (py:py-eval "pbc_user_loop" :raw t))
           (ok (equal (pa:py-await (py:py-call "pbc_thread_name") :timeout 10) "user-loop")
               "scheduled onto the caller's loop")
           (ok (py:py-true-p (py:py-call "operator.is_" (pa:asyncio-loop) (py:py-eval "pbc_user_loop" :raw t)))))
      (pa:use-asyncio-loop nil))
    (ok (equal (pa:py-await (py:py-call "pbc_thread_name") :timeout 10) "lisp-asyncio")
        "back on a loop of our own")
    (ok (py:py-true-p (py:py-eval "pbc_user_loop.is_running()")) "the caller's loop was left running")
    (py:py-exec "
pbc_user_loop.call_soon_threadsafe(pbc_user_loop.stop)
pbc_user_thread.join(10)
pbc_user_loop.close()")
    (ok (signals (pa:use-asyncio-loop (py:py-eval "pbc_user_loop" :raw t)) 'pa:asyncio-loop-error)
        "a loop that does not run is refused"))))
