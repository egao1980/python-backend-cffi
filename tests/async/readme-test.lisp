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
