(in-package #:python-backend-cffi/async/tests)

;;; README.md's async examples (opening + Async section).

(deftest readme-async
  (with-async-test
    (py:py-exec "import asyncio
async def slow_add(a, b):
    await asyncio.sleep(0.1)
    return a + b")
    (ok (eql (pa:py-await (py:py-call "slow_add" 1 2) :timeout 5) 3))
    (let ((p (pa:py-promise (py:py-call "slow_add" 1 2))))
      (ok (eql (evp:wait-promise p :timeout 5) 3) "a stack promise"))
    (py:py-exec "async def twice(f, x): return 2 * await f(x)")
    (ok (eql (pa:py-await (py:py-call "twice" (pa:py-async-function (lambda (x) (sleep 0.1) x)) 21)
                          :timeout 5)
             42))))

(deftest readme-async-pool-and-modules
  (with-async-test
    ;; call-blocking around another wait in a body
    (multiple-value-bind (p resolve) (evp:make-promise)
      (let ((f (pa:py-async-function
                (lambda () (pa:call-blocking (lambda () (evp:wait-promise p :timeout 5)))))))
        (let ((result (pa:py-promise (py:py-call "pbc_call" f))))
          (funcall resolve 7)
          (ok (eql (evp:wait-promise result :timeout 5) 7) "call-blocking"))))
    ;; define-python-async-module
    (pa:define-python-async-module "pyb_demo" :package "DEMO-AWAIT" :only ("slow_add") :timeout 5)
    (ok (eql (funcall (find-symbol "SLOW-ADD" "DEMO-AWAIT") 1 2) 3) "awaited for you")
    (pa:define-python-async-module "pyb_demo" :package "DEMO-PROMISE" :only ("slow_add")
                                   :coroutines :promise)
    (ok (eql (evp:wait-promise (funcall (find-symbol "SLOW-ADD" "DEMO-PROMISE") 1 2) :timeout 5) 3)
        "a stack promise of 3")))
