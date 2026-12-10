(in-package #:python-backend-cffi/tests)

(defclass pbc-point ()
  ((x-coord :initarg :x :accessor pbc-x)
   (y-coord :initarg :y)
   (label :initform nil)))

(defstruct pbc-pair left right)

(defun define-proxy-helpers ()
  (py:py-exec "
def pbc_get(o, name): return getattr(o, name)
def pbc_set(o, name, v): setattr(o, name, v)
def pbc_has(o, name): return hasattr(o, name)
def pbc_eq(a, b): return [a == b, a != b, hash(a) == hash(b), a is a]
def pbc_len(o): return len(o)
def pbc_item(o, k): return o[k]
def pbc_set_item(o, k, v): o[k] = v
def pbc_del_item(o, k): del o[k]
def pbc_iter(o): return [x for x in o]
def pbc_repr(o): return [repr(o), str(o)]
def pbc_bool(o): return bool(o)
def pbc_types(o):
    import lisp
    return [isinstance(o, lisp.Object), isinstance(o, lisp.Function), callable(o), type(o).__name__]
def pbc_try(f, *a):
    try:
        return ['ok', f(*a)]
    except Exception as e:
        return [type(e).__name__, str(e)]
"))

(deftest proxies
  (with-python-test
    (define-callback-helpers)
    (define-proxy-helpers)
    (test-part
      (let ((p (make-instance 'pbc-point :x 1 :y 2)))
        (ok (eq (py:py-call "pbc_identity" p) p) "a CLOS instance round-trips EQ")
        (ok (equal (py:py-call "pbc_types" p) '(t nil nil "Object")) "lisp.Object, not callable")
        (ok (eql (py:py-call "pbc_get" p "x_coord") 1) "getattr → slot (snake_case → kebab-case)")
        (py:py-call "pbc_set" p "y_coord" 20)
        (ok (eql (slot-value p 'y-coord) 20) "setattr → slot")
        (ok (equal (first (py:py-call "pbc_try" (py:py-eval "pbc_get" :raw t) p "nope"))
                   "AttributeError")
            "missing slot: AttributeError")
        (ok (equal (py:py-call "pbc_try" (py:py-eval "pbc_set" :raw t) p "nope" 1)
                   '("AttributeError" "Lisp pbc-point has no slot nope"))
            "setattr of a missing slot: AttributeError")
        (ok (eq (py:py-call "pbc_has" p "nope") nil))
        (ok (eq (py:py-call "pbc_get" p "label") nil) "NIL slot → None")
        (ok (search "PBC-POINT" (first (py:py-call "pbc_repr" p))) "repr → prin1")
        (ok (equal (subseq (py:py-call "pbc_eq" p p) 0 3) '(t nil t)) "== and hash by identity")
        (ok (equal (subseq (py:py-call "pbc_eq" p (make-instance 'pbc-point)) 0 2) '(nil t))
            "another object: not equal")
        (ok (eq (py:py-call "pbc_bool" p) t) "truthy")))
    (test-part
      (let ((s (make-pbc-pair :left 'a :right "b")))
        (ok (eq (py:py-call "pbc_identity" s) s) "a structure round-trips EQ")
        (ok (equal (py:py-call "pbc_get" s "right") "b") "structure slot"))
      (let ((v (vector 10 20 30)))
        (ok (eql (py:py-call "pbc_len" (py:py-proxy v)) 3) "len of a vector proxy")
        (ok (eql (py:py-call "pbc_item" (py:py-proxy v) -1) 30) "getitem, negative index")
        (ok (equal (py:py-call "pbc_iter" (py:py-proxy v)) '(10 20 30)) "iter")
        (py:py-call "pbc_set_item" (py:py-proxy v) 0 11)
        (ok (eql (aref v 0) 11) "setitem writes the Lisp vector")
        (ok (equal (first (py:py-call "pbc_try" (py:py-eval "pbc_item" :raw t) (py:py-proxy v) 5))
                   "IndexError"))
        (ok (eq (py:py-call "pbc_identity" (py:py-proxy v)) v) "the proxy comes back as the vector, EQ"))
      (ok (eq (py:py-call "pbc_bool" (py:py-proxy '())) nil) "an empty sequence is falsy")
      (let ((h (make-hash-table :test 'equal)))
        (setf (gethash "a" h) 1 (gethash "b" h) 2)
        (ok (eql (py:py-call "pbc_len" (py:py-proxy h)) 2) "len of a hash table proxy")
        (ok (eql (py:py-call "pbc_item" (py:py-proxy h) "b") 2) "getitem")
        (ok (equal (sort (py:py-call "pbc_iter" (py:py-proxy h)) #'string<) '("a" "b")) "iter: keys")
        (ok (equal (first (py:py-call "pbc_try" (py:py-eval "pbc_item" :raw t) (py:py-proxy h) "zz"))
                   "KeyError"))
        (py:py-call "pbc_set_item" (py:py-proxy h) "c" 3)
        (py:py-call "pbc_del_item" (py:py-proxy h) "a")
        (ok (and (eql (gethash "c" h) 3) (null (gethash "a" h))) "setitem / delitem"))
      (let* ((f (lambda (x) (* 2 x)))
             (callable (py:py-function f)))
        (ok (equal (py:py-call "pbc_types" (py:py-attr callable "__self__" :raw t))
                   '(t t t "Function"))
            "a function's proxy is a callable lisp.Function")
        (ok (eql (py:py-call (py:py-attr callable "__self__" :raw t) 4) 8) "call → funcall")))
    (ok (equal (first (py:py-call "pbc_try" (py:py-eval "pbc_len" :raw t) (make-instance 'pbc-point)))
               "TypeError")
        "len of a non-sequence: TypeError")
    (ok (equal (py:py-call "pbc_identity" (list :some-keyword 'some-symbol)) '(:some-keyword some-symbol))
        "keywords and symbols round-trip EQ")))

(deftest lisp-module
  (with-python-test
    (py:py-exec "import lisp")
    (ok (eql (py:py-eval "lisp.eval('(+ 1 2)')") 3) "lisp.eval")
    (ok (equal (py:py-eval "lisp.function('cl:list')(1, 'a')") '(1 "a")) "lisp.function")
    (ok (eql (py:py-eval "lisp.symbol_value('*print-base*')") 10) "lisp.symbol_value")
    (ok (eq (py:py-eval "issubclass(lisp.LispError, Exception)") t))
    (ok (eq (py:py-eval "issubclass(lisp.LispUnwind, BaseException) and not issubclass(lisp.LispUnwind, Exception)") t))
    (ok (equal (py:py-eval "lisp.LispError.__module__") "lisp"))
    (py:py-exec "
try:
    lisp.function('no-such-function-pbc')
    pbc_r = 'no'
except lisp.LispError as e:
    pbc_r = type(e.condition).__name__
")
    (ok (equal (py:py-eval "pbc_r") "Object") "an undefined function: LispError carrying the condition")
    (ok (typep (py:py-eval "lisp.eval('(make-condition (quote simple-error))')") 'simple-error)
        "a condition goes back EQ-style as itself")))

(defun proxy-garbage (n)
  "N proxies and callables made and dropped on both sides, on a thread that exits."
  (bt2:join-thread
   (bt2:make-thread
    (lambda ()
      (dotimes (i n)
        (py:py-call "pbc_identity" (make-instance 'pbc-point :x i))
        (py:py-proxy (list i))
        (py:py-function (lambda () i)))
      (py:py-exec "pbc_keep = [lisp.eval('(list 1)') for _ in range(10)]")
      (py:py-exec "del pbc_keep")
      nil))))

(defun handle-ids ()
  (bt2:with-lock-held (py::*handle-lock*)
    (loop for id being the hash-keys of py::*handles* collect id)))

(defun new-handle-objects (before)
  "Objects of handles not in BEFORE, for a failure message."
  (let ((*print-length* 5) (*print-level* 2))
    (loop for id in (set-difference (handle-ids) before)
          collect (prin1-to-string (py::%handle-object id)))))

(deftest handle-table-returns-to-baseline
  (with-python-test
    (py:py-exec "import gc, lisp")
    (flet ((settle ()
             (loop repeat 100
                   do (py:py-exec "gc.collect()")
                      (full-gc)
                      (sleep 0.02)
                      (py:py-drain-releases)
                   until (<= (py::handle-count) 0)
                   finally (return (py::handle-count)))))
      (let* ((base (progn (settle) (py::handle-count)))
             (before (handle-ids)))
        (proxy-garbage 300)
        (let ((now (loop repeat 100
                         do (py:py-exec "gc.collect()")
                            (full-gc)
                            (sleep 0.02)
                            (py:py-drain-releases)
                         until (<= (py::handle-count) base)
                         finally (return (py::handle-count)))))
          (ok (<= now base)
              (format nil "handles back to ~D after GC on both sides (now ~D~@[, new: ~{~S~^ ~}~])"
                      base now (and (> now base) (new-handle-objects before)))))))))

(deftest deallocation-on-lisp-threads
  ;; 3.14+ checks the C stack by address; a host whose threads run C off the
  ;; pthread stack (SBCL) reports it, or every deallocation there is deferred
  ;; forever. CCL runs C on the pthread stack: nothing to report (NIL).
  (with-python-test
    (py:py-exec "
pbc_deleted = 0
class PbcDel:
    def __del__(self):
        global pbc_deleted
        pbc_deleted += 1
")
    (format t "~&;; C stack here: ~{~A~^ ~}~%" (multiple-value-list (py:host-thread-stack-bounds py:*host*)))
    (py:py-exec "x = PbcDel(); del x")
    (ok (eql (py:py-eval "pbc_deleted") 1) "__del__ ran on this thread")
    (bt2:join-thread (bt2:make-thread (lambda ()
                                        (format t "~&;; C stack on a thread: ~{~A~^ ~}~%"
                                                (multiple-value-list (py:host-thread-stack-bounds py:*host*)))
                                        (py:py-exec "x = PbcDel(); del x"))))
    (ok (eql (py:py-eval "pbc_deleted") 2) "__del__ ran on a Lisp thread")
    (let ((base (py::handle-count)))
      (bt2:join-thread (bt2:make-thread (lambda () (dotimes (i 20) (py:py-call "id" (make-instance 'pbc-point))))))
      (ok (= (py::handle-count) base) "proxies freed on the Lisp thread that dropped them"))))
