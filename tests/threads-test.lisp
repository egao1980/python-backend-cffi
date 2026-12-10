(in-package #:python-backend-cffi/tests)

(deftest calls-from-eight-threads
  (with-python-test
    (py:py-exec "def pbc_work(i):
    return sum(range(i)) + len(str(i))")
    (let* ((rounds 200)
           (threads
             (loop for k below 8
                   collect (let ((k k))
                             (bt2:make-thread
                              (lambda ()
                                (loop for i below rounds
                                      for n = (+ i (* 1000 k))
                                      count (and (eql (py:py-call "pbc_work" n)
                                                      (+ (/ (* n (1- n)) 2) (length (princ-to-string n))))
                                                 (equal (py:py-eval "[1, 'x']") '(1 "x")))))
                              :name (format nil "python caller ~D" k)))))
           (results (mapcar #'bt2:join-thread threads)))
      (ok (every (lambda (r) (eql r rounds)) results)
          (format nil "8 × ~D calls, all right (~A)" rounds results)))))

(defun probe-refcount ()
  (py:py-eval "sys.getrefcount(pbc_probe)"))

(defun make-garbage (n)
  "N wrappers of pbc_probe, dropped, made on a thread that then exits (no
stale references on this thread's stack)."
  (bt2:join-thread
   (bt2:make-thread (lambda ()
                      (dotimes (i n)
                        (py:py-eval "pbc_probe" :raw t))
                      nil))))

(deftest refcount-returns-to-baseline
  (with-python-test
    (py:py-exec "import sys; pbc_probe = object()")
    (let ((base (probe-refcount)))
      (let ((held (py:py-eval "pbc_probe" :raw t)))
        (ok (= (probe-refcount) (1+ base)) "a wrapper holds one reference")
        (py:py-release held)
        (ok (= (probe-refcount) base) "py-release drops it at once"))
      (make-garbage 500)
      (let ((now nil))
        (loop repeat 100
              do (trivial-garbage:gc :full t)
                 (sleep 0.02)
                 (py:py-drain-releases)
                 (setf now (probe-refcount))
              until (= now base))
        (ok (= now base) (format nil "back to ~D after GC + drain (now ~D)" base now))))))

;;; Last: the interpreter is final once stopped.
(deftest stop-python-is-final
  (with-python-test
    (let ((runtime (py:current-runtime)))
      (ok (eq (py:stop-python) t))
      (ok (not (py:python-running-p)))
      (ok (null (py:python-version)))
      (ok (eq (py::runtime-state runtime) :finalized))
      (ok (signals (py:py-eval "1") 'py:python-not-running))
      (ok (signals (py:start-python (ap:system-venv "python-backend-cffi-fixture")) 'py:python-finalized))
      (ok (null (py:stop-python)) "stopping twice: NIL")
      (cleanup))))
