(in-package #:python-backend-cffi/async/tests)

;;; async for, async with

(deftest python-async-generator-from-lisp
  (with-async-test
    (py:py-exec "
async def pbc_agen(n):
    pbc['agen_closed'] = False
    try:
        for i in range(n):
            await asyncio.sleep(0)
            yield i
    finally:
        pbc['agen_closed'] = True")
    (ok (equal (let ((items '()))
                 (pa:do-python-async (x (py:py-call "pbc_agen" 4) (nreverse items))
                   (push x items)))
               '(0 1 2 3))
        "do-python-async collects every item")
    (ok (flag "agen_closed"))
    (ok (eql (pa:do-python-async (x (py:py-call "pbc_agen" 100))
               (when (= x 2) (return x)))
             2)
        "early return")
    (ok (eq (flag "agen_closed") t) "aclose() ran on early exit (finally)")
    (let ((next (pa:py-async-iterator (py:py-call "pbc_agen" 2))))
      (ok (equal (multiple-value-list (funcall next)) '(0 t)))
      (ok (equal (multiple-value-list (funcall next)) '(1 t)))
      (ok (equal (multiple-value-list (funcall next)) '(nil nil)) "StopAsyncIteration → NIL, NIL")
      (ok (equal (multiple-value-list (funcall next)) '(nil nil)) "stays done"))
    (py:py-exec "
async def pbc_agen_fail():
    yield 1
    raise KeyError('k')")
    (ok (signals (pa:do-python-async (x (py:py-call "pbc_agen_fail")) (declare (ignore x)))
                 'py:python-error)
        "an error in the generator: python-error")))

(deftest lisp-generator-as-async-iterator
  (with-async-test
    (py:py-exec "
async def pbc_collect(ai):
    return [x async for x in ai]
async def pbc_take(ai, n):
    out = []
    async for x in ai:
        out.append(x)
        if len(out) == n:
            break
    await ai.aclose()
    return out")
    (let ((i 0))
      (ok (equal (pa:py-await (py:py-call "pbc_collect"
                                          (pa:py-async-generator
                                           (lambda ()
                                             (sleep 0.01) ; may block: not on the loop thread
                                             (if (< i 3) (values (incf i) t) (values nil nil)))))
                              :timeout 10)
                 '(1 2 3))
          "async for over a Lisp generator"))
    (multiple-value-bind (closed resolve-closed) (evp:make-promise)
      (let* ((i 0)
             (gen (pa:py-async-generator (lambda () (values (incf i) t))
                                         :close (lambda () (funcall resolve-closed :closed)))))
        (ok (py:py-isinstance gen "lisp.AsyncIterator"))
        (ok (equal (pa:py-await (py:py-call "pbc_take" gen 2) :timeout 10) '(1 2)) "break early")
        (ok (eq (evp:wait-promise closed :timeout 5) :closed) "aclose() called the close function")))
    (let ((gen (pa:py-async-generator (lambda () (error "generator failed")))))
      (ok (signals (pa:py-await (py:py-call "pbc_collect" gen) :timeout 10) 'simple-error)
          "an error in a Lisp generator comes back as itself"))))

(deftest async-context-manager
  (with-async-test
    (py:py-exec "
pbc_actx_log = []
class PbcActx:
    def __init__(self, name, suppress=False):
        self.name, self.suppress = name, suppress
    async def __aenter__(self):
        await asyncio.sleep(0)
        pbc_actx_log.append(('enter', self.name))
        return self.name + '-value'
    async def __aexit__(self, t, v, tb):
        await asyncio.sleep(0)
        pbc_actx_log.append(('exit', self.name, None if t is None else t.__name__))
        return self.suppress")
    (flet ((actx-log () (prog1 (map 'list (lambda (e) (coerce e 'list)) (py:py-eval "pbc_actx_log"))
                     (py:py-exec "pbc_actx_log.clear()"))))
      (ok (eql (pa:with-python-async-context ((v (py:py-call "PbcActx" "a")))
                 (ok (equal v "a-value") "__aenter__'s awaited value")
                 1)
               1))
      (ok (equal (actx-log) '(("enter" "a") ("exit" "a" nil))))
      (pa:with-python-async-context ((a (py:py-call "PbcActx" "a")) (b (py:py-call "PbcActx" "b")))
        (ok (equal (list a b) '("a-value" "b-value"))))
      (ok (equal (actx-log) '(("enter" "a") ("enter" "b") ("exit" "b" nil) ("exit" "a" nil))) "nested")
      (ok (signals (pa:with-python-async-context ((nil (py:py-call "PbcActx" "e")))
                     (error "lisp error"))
                   'simple-error))
      (ok (equal (second (actx-log)) '("exit" "e" "LispError")) "__aexit__ gets lisp.LispError")
      (ok (null (pa:with-python-async-context ((nil (py:py-call "PbcActx" "s" t)))
                  (py:py-eval "1/0")))
          "a true __aexit__ suppresses")
      (ok (equal (second (actx-log)) '("exit" "s" "ZeroDivisionError")))
      (ok (eq (catch 'out
                (pa:with-python-async-context ((nil (py:py-call "PbcActx" "t")))
                  (throw 'out :thrown)))
              :thrown))
      (ok (equal (second (actx-log)) '("exit" "t" "LispUnwind")) "a throw: LispUnwind"))
    ;; stdlib: an asyncio.Lock
    (let ((lock (py:py-call "asyncio.Lock")))
      (pa:with-python-async-context ((nil lock))
        (ok (py:py-true-p (py:py-method lock "locked")) "asyncio.Lock held inside"))
      (ok (not (py:py-true-p (py:py-method lock "locked"))) "released after"))))
