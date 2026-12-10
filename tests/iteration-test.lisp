(in-package #:python-backend-cffi/tests)

(defun define-iteration-helpers ()
  (py:py-exec "
pbc_gen_log = []
def pbc_gen(n):
    try:
        for i in range(n):
            pbc_gen_log.append(i)
            yield i * i
    finally:
        pbc_gen_log.append('closed')
def pbc_take(it, n):
    out = []
    for x in it:
        if len(out) >= n: break
        out.append(x)
    return out
def pbc_list(it): return list(it)
def pbc_iter_mutating(v, f):
    out = []
    for x in v:
        out.append(x)
        f()
    return out
def pbc_try_iter(o):
    try:
        return ['ok', list(o)]
    except Exception as e:
        return [type(e).__name__, str(e)]
"))

(deftest python-iteration
  (with-python-test
    (define-iteration-helpers)
    (let ((items '()))
      (py:do-python (x (py:py-call "range" 5))
        (push x items))
      (ok (equal (nreverse items) '(0 1 2 3 4)) "do-python over range"))
    (ok (eq (py:do-python (x (py:py-eval "[1, 2]" :raw t) :done) (declare (ignorable x))) :done)
        "RESULT form")
    (py:py-exec "pbc_gen_log.clear()")
    (let ((sum 0))
      (py:do-python (x (py:py-call "pbc_gen" 100))
        (when (> x 10) (return))
        (incf sum x))
      (ok (eql sum (+ 0 1 4 9)) "early exit with RETURN")
      (ok (equal (py:py-eval "pbc_gen_log") '(0 1 2 3 4 "closed"))
          "the generator is closed on early exit (close(): its finally ran)"))
    (py:py-exec "pbc_gen_log.clear()")
    (catch 'out
      (py:do-python (x (py:py-call "pbc_gen" 100))
        (when (= x 4) (throw 'out nil))))
    (ok (equal (py:py-eval "pbc_gen_log[-1]") "closed") "closed on THROW too")
    (let ((next (py:py-iterator (py:py-call "pbc_gen" 2))))
      (ok (equal (multiple-value-list (funcall next)) '(0 t)) "py-iterator: (values item t)")
      (ok (equal (multiple-value-list (funcall next)) '(1 t)))
      (ok (equal (multiple-value-list (funcall next)) '(nil nil)) "then (values nil nil)")
      (ok (equal (multiple-value-list (funcall next)) '(nil nil)) "and stays exhausted"))
    (py:py-exec "pbc_gen_log.clear()")
    (let ((next (py:py-iterator (py:py-call "pbc_gen" 10))))
      (funcall next)
      (funcall next :close)
      (ok (equal (py:py-eval "pbc_gen_log[-1]") "closed") ":close releases (closes) at once")
      (ok (null (funcall next)) "closed: no more items"))
    (let ((py:*convert* nil))
      (let ((next (py:py-iterator (py:py-eval "[[1]]" :raw t))))
        (ok (typep (funcall next) 'py:python-object) "*convert* nil: raw items")))
    (ok (signals (py:do-python (x (py:py-eval "1" :raw t)) (identity x)) 'py:python-error) "not iterable")
    (py:py-exec "def pbc_bad_gen():
    yield 1
    raise ValueError('mid')")
    (let ((seen '()))
      (ok (signals (py:do-python (x (py:py-call "pbc_bad_gen")) (push x seen)) 'py:python-error)
          "an error inside the generator: python-error")
      (ok (equal seen '(1))))))

(deftest lisp-iteration
  (with-python-test
    (define-iteration-helpers)
    (let ((list (list 1 2 3)))
      (ok (equal (py:py-call "pbc_list" (py:py-proxy list)) '(1 2 3)) "a list proxy iterates"))
    (let* ((v (make-array 3 :adjustable t :fill-pointer 3 :initial-contents '(1 2 3))))
      (ok (equal (py:py-call "pbc_iter_mutating" (py:py-proxy v)
                             (lambda () (when (< (length v) 5) (vector-push-extend 9 v))))
                 '(1 2 3 9 9))
          "a vector is walked in place: items added during iteration are seen"))
    (let ((h (make-hash-table)))
      (setf (gethash 1 h) :a (gethash 2 h) :b)
      (ok (equal (sort (py:py-call "pbc_list" (py:py-proxy h)) #'<) '(1 2)) "hash table: keys")
      (ok (equal (first (py:py-call "pbc_try_iter"
                                    (py:py-call "map" (lambda (k) (setf (gethash (+ k 100) h) t) k)
                                                (py:py-proxy h))))
                 "RuntimeError")
          "hash table changed size during iteration: RuntimeError"))
    (let ((n 0))
      (let ((gen (py:py-generator (lambda () (if (< n 4) (values (incf n) t) (values nil nil))))))
        (ok (typep gen 'py:python-object))
        (ok (equal (py:py-call "pbc_list" gen) '(1 2 3 4)) "py-generator: a Lisp closure as an iterator")
        (ok (equal (py:py-call "pbc_list" gen) '()) "exhausted stays exhausted")
        (ok (eql n 4) "the closure is not called after it stopped")))
    (let* ((calls 0)
           (gen (py:py-generator (lambda () (incf calls) (values calls t)))))
      (ok (equal (py:py-call "pbc_take" gen 3) '(1 2 3)) "an infinite Lisp generator, consumed lazily")
      (ok (<= calls 4) "only the items asked for were computed"))
    (ok (equal (py:py-call (py:py-eval "lambda o: type(iter(o)).__name__" :raw t) (py:py-proxy '(1)))
               "Iterator")
        "iter() of a proxy is a lisp.Iterator")
    (ok (equal (first (py:py-call "pbc_try_iter"
                                  (py:py-generator (lambda () (error "boom in generator")))))
               "LispError")
        "a Lisp error in a generator: LispError in Python")
    (ok (signals (py:py-call "list" (py:py-generator (lambda () (error "boom")))) 'simple-error)
        "and the same condition back in the Lisp caller")
    (ok (equal (first (py:py-call "pbc_try_iter" (make-instance 'pbc-point))) "TypeError")
        "a non-sequence: TypeError")))
