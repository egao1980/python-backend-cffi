(in-package #:python-backend-cffi/async/tests)

;;; The backend's own pool grows while bodies wait in PY-AWAIT (#14).

(defun nest (n &optional (timeout 60))
  "N levels of Lisp body → Python coroutine → Lisp body …, then a Python sleep."
  (if (zerop n)
      (pa:py-await (py:py-call "pbc_add" 1 1) :timeout 10)
      (pa:py-await (py:py-call "pbc_call" (pa:py-async-function (lambda () (nest (1- n) timeout))))
                   :timeout timeout)))

(defun pool-stats ()
  (pa::%pool-stats (pa::%executor)))

(defmacro with-fresh-pool ((&rest bindings) &body body)
  "BODY with a new own pool made under BINDINGS; afterwards a default one."
  `(progn
     (pa::%shutdown-executor)
     (unwind-protect
          (let (,@bindings)
            (pa::%executor)              ; made here: the bindings are read now
            ,@body)
       (pa::%shutdown-executor))))

(deftest pool-nesting-deeper-than-the-pool
  (with-async-test
    (with-fresh-pool ((pa:*async-workers* 2) (pa:*async-max-workers* 12) (pa:*async-keep-alive* 0.3))
      (ok (eql (nest 6) 2) "6 levels on a 2-worker pool")
      (let ((peak (getf (pool-stats) :peak)))
        (ok (< 2 peak 13) (format nil "grew past 2, stayed within 12 (peak ~D)" peak)))
      (ok (wait-for (lambda () (<= (getf (pool-stats) :threads) 2)) :timeout 10)
          (format nil "shrinks back to 2 once idle (now ~D)" (getf (pool-stats) :threads)))
      (ok (eql (getf (pool-stats) :blocked) 0) "nothing counted as blocked")
      (ok (eql (nest 3) 2) "works again after shrinking"))))

(deftest pool-default-deeper-than-16
  (with-async-test
    (with-fresh-pool ()
      (ok (eql (nest 20) 2) "20 levels on the default pool (16 workers)")
      (ok (<= (getf (pool-stats) :peak) pa:*async-max-workers*)))))

(deftest pool-stays-bounded
  (with-async-test
    (with-fresh-pool ((pa:*async-workers* 2) (pa:*async-max-workers* 3) (pa:*async-keep-alive* 0.3))
      ;; 4 nested bodies need 4 threads: the cap holds, the outer wait times out.
      (ok (signals (pa:py-await (py:py-call "pbc_call" (pa:py-async-function (lambda () (nest 3 3))))
                                :timeout 2)
                   'evp:await-timeout)
          "past *async-max-workers*: waits (here: times out)")
      (ok (<= (getf (pool-stats) :peak) 3) "never more than 3 threads"))))

(deftest pool-cancel-and-flat-load
  (with-async-test
    (with-fresh-pool ((pa:*async-workers* 2) (pa:*async-max-workers* 8) (pa:*async-keep-alive* 0.3))
      ;; Bodies that do not py-await: never more than 2 threads.
      (let ((f (pa:py-async-function (lambda (x) (sleep 0.05) x))))
        (py:py-exec "
async def pbc_gather_calls(f, n):
    return sum(await asyncio.gather(*[f(i) for i in range(n)]))")
        (ok (eql (pa:py-await (py:py-call "pbc_gather_calls" f 10) :timeout 20) 45) "10 calls")
        (ok (<= (getf (pool-stats) :peak) 2) "flat load stays at *async-workers*"))
      ;; A queued job dropped before it starts.
      (let* ((pool (pa::%executor))
             (ran nil)
             (gate (bt2:make-semaphore))
             (blockers (loop repeat 2 collect (pa::%submit pool (lambda () (bt2:wait-on-semaphore gate :timeout 10)))))
             (drop (pa::%submit pool (lambda () (setf ran t)))))
        (declare (ignore blockers))
        (ok (funcall drop) "cancelled while queued")
        (bt2:signal-semaphore gate :count 2)
        (sleep 0.2)
        (ok (not ran) "a cancelled job never runs")
        (ok (eql (getf (pool-stats) :queued) 0))))))
