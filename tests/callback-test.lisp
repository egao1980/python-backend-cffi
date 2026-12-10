(in-package #:python-backend-cffi/tests)

(defun define-callback-helpers ()
  (py:py-exec "
import threading, sys
def pbc_apply(f, *a, **kw):
    return f(*a, **kw)

def pbc_identity(x):
    return x

def pbc_threads(f, n):
    out = [None] * n
    def run(i):
        out[i] = f(i)
    ts = [threading.Thread(target=run, args=(i,)) for i in range(n)]
    for t in ts: t.start()
    for t in ts: t.join()
    return out

def pbc_pool(f, n, workers=8):
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(workers) as ex:
        return list(ex.map(f, range(n)))

def pbc_catch(f):
    import lisp
    try:
        f()
        return 'no error'
    except lisp.LispError as e:
        return [str(e), e.condition]

pbc_finally_ran = False
def pbc_with_finally(f):
    global pbc_finally_ran
    pbc_finally_ran = False
    try:
        return f()
    finally:
        pbc_finally_ran = True

def pbc_swallow(f):
    try:
        return f()
    except Exception:
        return 'swallowed'
"))

(define-condition pbc-error (error) ((tag :initarg :tag :reader pbc-error-tag))
  (:report (lambda (c s) (format s "pbc failure ~A" (pbc-error-tag c)))))

(deftest lisp-functions-as-callables
  (with-python-test
    (define-callback-helpers)
    (ok (eql (py:py-call "pbc_apply" (lambda (x) (* x x)) 7) 49) "a lambda is converted to a callable")
    (ok (equal (py:py-call "pbc_apply" (lambda (a &key (max-size 1) other) (list a max-size other))
                           1 :max-size 5)
               '(1 5 nil))
        "keyword arguments: max_size → :max-size")
    (ok (equal (py:py-call "pbc_apply" #'list "a" 2.5d0 '(1 2) :none) '("a" 2.5d0 (1 2) nil))
        "arguments converted with the usual rules")
    (ok (null (py:py-call "pbc_apply" (lambda () (values)))) "no values → None")
    (let ((f (py:py-function (lambda (x) (1+ x)) :name "succ" :doc "Add one.")))
      (ok (typep f 'py:python-object))
      (ok (equal (py:py-attr f "__name__") "succ"))
      (ok (equal (py:py-attr f "__doc__") "Add one."))
      (ok (eql (py:py-call f 41) 42) "callable from Lisp too"))
    (ok (equal (py:py-attr (py:py-function #'string-upcase) "__name__") "string_upcase") "default name")
    (let ((fn (lambda () 1)))
      (ok (eq (py:py-call "pbc_identity" fn) fn) "a function round-trips EQ"))
    (ok (eql (py:py-call "pbc_apply" (lambda () (py:py-call "pbc_apply" (lambda () (py:py-eval "6 * 7"))))) 42)
        "Lisp → Python → Lisp → Python → Lisp")
    (ok t)))

(defun zero-double ()
  "0d0, out of the compiler's sight."
  (declare (notinline identity))
  (identity 0d0))

(defun lisp-traps-division-by-zero-p ()
  "True when plain Lisp code (no Python) traps (/ 1d0 0d0). CCL on arm64 has no
float traps at all. The quotient is used: CCL drops a division whose value is
unused, so it would never trap."
  (handler-case (not (plusp (/ 1d0 (zero-double))))
    (division-by-zero () t)))

(deftest float-traps-in-callbacks
  (with-python-test
    (define-callback-helpers)
    (if (lisp-traps-division-by-zero-p)
        (ok (signals (py:py-call "pbc_apply" (lambda (x) (/ 1d0 x)) 0d0) 'division-by-zero)
            "Lisp float traps apply in a callback")
        (skip (format nil "~A ~A has no float traps: (/ 1d0 0d0) is ~A in Lisp too"
                      (lisp-implementation-type) (machine-type) (/ 1d0 (zero-double)))))
    (ok (eql (py:py-eval "float('inf') > 0") t) "Python still computes with traps masked")))

(deftest callbacks-from-python-threads
  (with-python-test
   (with-capabilities (:foreign-thread-callbacks)
    (define-callback-helpers)
    (let* ((lock (bt2:make-lock))
           (threads (make-hash-table :test 'eq))
           (calls 0)
           (f (lambda (i)
                (bt2:with-lock-held (lock)
                  (incf calls)
                  (setf (gethash (bt2:current-thread) threads) t))
                (* i i))))
      (ok (equal (py:py-call "pbc_threads" f 16) (loop for i below 16 collect (* i i)))
          "threading.Thread × 16")
      (let ((n 4000))
        (ok (equal (py:py-call "pbc_pool" f n) (loop for i below n collect (* i i)))
            (format nil "ThreadPoolExecutor, 8 workers × ~D calls" n)))
      (ok (= calls 4016) (format nil "every call ran (~D)" calls)))
    (ok (signals (py:py-call "pbc_pool" (lambda (i) (if (= i 5) (error 'pbc-error :tag i) i)) 16)
                 'pbc-error)
        "an error in a worker thread reaches the Lisp caller")
    (ok (eql (py:py-eval "3") 3)))))

;;; Many Python threads entering Lisp for the first time at once (CCL 1.14
;;; died here on 3.15t: the foreign-thread start waited on a lock with no
;;; process yet, src/hosts/ccl.lisp).
(deftest first-callbacks-from-many-threads-at-once
  (with-python-test
    (with-capabilities (:foreign-thread-callbacks)
      (py:py-exec "import threading
def pbc_burst(f, n):
    gate = threading.Barrier(n)
    out = [None] * n
    def run(k):
        gate.wait()
        out[k] = f(k)
    ts = [threading.Thread(target=run, args=(k,)) for k in range(n)]
    for t in ts: t.start()
    for t in ts: t.join()
    return out")
      (let ((bad 0))
        (dotimes (round 10)
          (unless (equal (py:py-call "pbc_burst" (lambda (k) (+ k 1)) 32)
                         (loop for k from 1 to 32 collect k))
            (incf bad)))
        (ok (zerop bad) (format nil "10 bursts of 32 new threads behind a barrier (~D wrong)" bad))))))

(deftest callback-errors
  (with-python-test
    (define-callback-helpers)
    (let* ((signalled nil)
           (caught (handler-case
                       (py:py-call "pbc_apply" (lambda ()
                                                 (error (setf signalled (make-condition 'pbc-error :tag 1)))))
                     (pbc-error (c) c))))
      (ok (and signalled (eq caught signalled)) "the original condition comes back, EQ"))
    (destructuring-bind (text condition)
        (py:py-call "pbc_catch" (lambda () (error 'pbc-error :tag 2)))
      (ok (equal text "pbc failure 2") "Python catches lisp.LispError, str() is the report")
      (ok (and (typep condition 'pbc-error) (eql (pbc-error-tag condition) 2)) ".condition is the condition"))
    (ok (equal (py:py-call "pbc_swallow" (lambda () (error "x"))) "swallowed")
        "except Exception catches it like any exception")
    (ok (signals (py:py-call "pbc_apply" (lambda () (py:py-eval "1/0"))) 'py:python-error)
        "a Python error inside a callback stays a python-error")
    (ok (equal (py:python-error-type-name
                (handler-case (py:py-call "pbc_apply" (lambda () (py:py-eval "1/0")))
                  (py:python-error (c) c)))
               "ZeroDivisionError"))
    (ok (eql (py:py-eval "1 + 1") 2) "Python fine afterwards")))

(deftest non-local-exits-through-python
  (with-python-test
   (with-capabilities (:exact-exits)
    (define-callback-helpers)
    (let* ((log '())
           (result (catch 'pbc-tag
                     (unwind-protect
                          (py:py-call "pbc_with_finally"
                                      (lambda ()
                                        (unwind-protect (throw 'pbc-tag 42)
                                          (push :inner log))))
                       (push :outer log)))))
      (ok (eql result 42) "throw through Python frames arrives with its value")
      (ok (equal log '(:outer :inner)) "unwind-protect cleanups ran, inner first")
      (ok (eq (py:py-eval "pbc_finally_ran") t) "Python finally ran")
      (ok (eql (py:py-eval "2 + 3") 5) "Python works after"))
    (ok (equal (multiple-value-list
                (block outer
                  (py:py-call "pbc_apply" (lambda () (return-from outer (values 1 :two "three"))))
                  :not-here))
               '(1 :two "three"))
        "return-from with several values")
    (ok (eql (block outer (+ 1 (py:py-call "pbc_apply" (lambda () (return-from outer 10))))) 10)
        "return-from with one value")
    (ok (eq (block b (tagbody (py:py-call "pbc_apply" (lambda () (go done))) done (return-from b :went)))
            :went)
        "go")
    (ok (equal (restart-case (py:py-call "pbc_apply" (lambda () (invoke-restart 'pbc-restart 1 2)))
                 (pbc-restart (a b) (list :restarted a b)))
               '(:restarted 1 2))
        "invoke-restart of a restart outside")
    (ok (equal (handler-case (py:py-call "pbc_apply" (lambda () (signal 'simple-condition :format-control "s")))
                 (simple-condition (c) (list :handled (type-of c))))
               '(:handled simple-condition))
        "handler-case outside, non-error signal inside")
    (ok (eq (catch 'deep
              (py:py-call "pbc_apply"
                          (lambda ()
                            (py:py-call "pbc_apply"
                                        (lambda () (py:py-call "pbc_apply" (lambda () (throw 'deep :bottom))))))))
            :bottom)
        "throw through three Python levels")
    (ok (eql (catch 'swallowed
               (py:py-call "pbc_swallow" (lambda () (throw 'swallowed 1)))
               2)
             1)
        "except Exception does not stop a Lisp exit (LispUnwind is a BaseException)")
    (dotimes (i 300)
      (assert (eql i (block b (py:py-call "pbc_apply" (lambda () (return-from b i)))))))
    (ok t "300 exits in a row")
    (ok (eql (py:py-eval "7 * 6") 42) "Python works after"))))
