(in-package #:python-backend-cffi/async/tests)

;;; Lanes that met only at 0.2.0: exported CLOS types (#17), pinned views
;;; (#11), the async pool (#14), async module wrappers (#16), the module
;;; cache (#18).

(defclass pbi-signal ()
  ((samples :initarg :samples :reader pbi-samples)
   (rate :initarg :rate :initform 8000 :accessor pbi-rate)))

(defgeneric pbi-total (signal)
  (:method ((s pbi-signal))
    (py:with-python-view (mv (pbi-samples s))
      (py:py-call "sum" mv))))

(defgeneric pbi-fill (signal value)
  (:method ((s pbi-signal) value)
    (py:with-python-view (mv (pbi-samples s))
      (py:py-call "pbi_fill" mv value)
      (python-backend-cffi/tests::full-gc)
      (py:py-call "sum" mv))))

(defgeneric pbi-np-mean (signal)
  (:method ((s pbi-signal))
    (py:with-python-view (mv (pbi-samples s))
      (py:py-call "pbi_np_mean" mv))))

(defclass pbi-ticket ()
  ((id :initarg :id :reader pbi-ticket-id)
   (owner :initarg :owner :accessor pbi-ticket-owner)))

(defparameter *interaction-helpers* "
def pbi_fill(mv, v):
    for i in range(len(mv)):
        mv[i] = v
def pbi_through(s, mv):
    mv[0] = 10.0
    return s.total()
def pbi_threaded(s, n, name):
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(4) as ex:
        return list(ex.map(lambda _: getattr(s, name)(), range(n)))
def pbi_np_mean(mv):
    import numpy as np
    return float(np.asarray(mv).mean())
def pbi_copy(s):
    return type(s)(samples=s.samples, rate=s.rate * 2)
async def pbi_issue(make, check, id):
    t = await make(id)
    kind = type(t).__name__
    t.owner = 'bob'
    return [kind, await check(t)]
async def pbi_await_kind(aw):
    t = await aw
    return [type(t).__name__, t.id]
")

(defun interaction-helpers ()
  (py:py-exec *interaction-helpers*)
  (py:py-export-class 'pbi-signal :methods '(("total" pbi-total) ("fill" pbi-fill)
                                             ("np_mean" pbi-np-mean)))
  (py:py-export-class 'pbi-ticket))

(defun f64-buffer (n value)
  "A :LISP buffer where the host pins views; else :STATIC (shared without pinning)."
  (if (py:host-capable-p :pinned-views)
      (stack-buffer:make-buffer n :element-type :f64 :initial-element value)
      (stack-buffer:make-buffer n :element-type :f64 :initial-element value :kind :static)))

(deftest exported-class-with-pinned-view
  (with-async-test
    (interaction-helpers)
    (let* ((samples (f64-buffer 8 1d0))
           (s (make-instance 'pbi-signal :samples samples))
           (escapes '()))
      (handler-bind ((py:python-view-escaped (lambda (w) (push w escapes) (muffle-warning w))))
        (ok (eql (py:py-method s "total") 8d0) "a method opens a pinned view of its slot")
        (ok (eql (py:py-method s "fill" 2d0) 16d0) "Python writes the Lisp vector, a full GC in the scope")
        (ok (eql (stack-buffer:buffer-ref samples 7) 2d0) "Lisp sees the writes")
        (ok (eql (py:with-python-view (mv samples) (py:py-call "pbi_through" s mv)) 24d0)
            "a view open in Lisp, a second one of the same vector from the method")
        (python-backend-cffi/tests::with-capabilities (:foreign-thread-callbacks)
          (ok (equal (py:py-call "pbi_threaded" s 16 "total") (make-list 16 :initial-element 24d0))
              "16 calls from 4 Python threads, each pinning the vector"))
        (let ((copy (py:py-call "pbi_copy" s)))
          (ok (typep copy 'pbi-signal) "constructed in Python, back as the CLOS object")
          (ok (eq (pbi-samples copy) samples) "the buffer slot crossed as the same object")
          (ok (eql (pbi-rate copy) 16000)))
        (if (python-backend-cffi/tests::numpy-available-p)
            (progn
              (ok (eql (py:py-method s "np_mean") 3d0) "numpy over the pinned view in a method")
              (python-backend-cffi/tests::with-capabilities (:foreign-thread-callbacks)
                (ok (equal (py:py-call "pbi_threaded" s 8 "np_mean") (make-list 8 :initial-element 3d0))
                    "numpy from 4 Python threads")))
            (skip "numpy not importable")))
      (ok (null escapes) "no view escaped")
      (ok (wait-for (lambda () (eql (py:python-view-pins) 0)) :timeout 5) "nothing pinned afterwards"))))

(defun pbi-nest (n thunk &optional (timeout 30))
  "N levels of Lisp body → Python coroutine → Lisp body, then THUNK."
  (if (zerop n)
      (funcall thunk)
      (pa:py-await (py:py-call "pbc_call" (pa:py-async-function (lambda () (pbi-nest (1- n) thunk timeout))))
                   :timeout timeout)))

(deftest cached-promise-module-in-nested-body
  (with-async-test
    (let ((first (python-backend-cffi/tests::counting (:miss :hit)
                   (pa:define-python-async-module "pyb_demo" :package "PBI-PROMISE" :only ("slow_add")
                                                  :coroutines :promise))))
      (ok (eql (+ (getf first :miss) (getf first :hit)) 1)
          (format nil "first definition goes through the cache (~S)" first)))
    (python-backend-cffi/tests::forget-module "PBI-PROMISE" "pyb_demo")
    (ok (equal (python-backend-cffi/tests::counting (:miss :hit)
                 (pa:define-python-async-module "pyb_demo" :package "PBI-PROMISE" :only ("slow_add")
                                                :coroutines :promise))
               '(:miss 0 :hit 1))
        "as a new process: the :promise wrapper from the cache")
    (let ((slow-add (find-symbol "SLOW-ADD" "PBI-PROMISE")))
      (ok (typep (funcall slow-add 1 2) 'blackbird:promise) "the cached wrapper still returns a promise")
      (with-fresh-pool ((pa:*async-workers* 2) (pa:*async-max-workers* 12) (pa:*async-keep-alive* 0.3))
        (ok (eql (pbi-nest 4 (lambda () (pa:py-await (funcall slow-add 1 2) :timeout 10))) 3)
            "awaited 4 levels deep on a 2-worker pool")
        (ok (< 2 (getf (pool-stats) :peak) 13) "the pool grew for it")))))

(deftest exported-instances-in-async-bodies
  (with-async-test
    (interaction-helpers)
    (let* ((made '())
           (make (pa:py-async-function
                  (lambda (id)
                    (let ((ticket (make-instance 'pbi-ticket :id id :owner "ann")))
                      (push ticket made)
                      ticket))))
           (check (pa:py-async-function
                   (lambda (ticket)
                     (list (eq ticket (first made)) (pbi-ticket-owner ticket))))))
      (ok (equal (pa:py-await (py:py-call "pbi_issue" make check 7) :timeout 10)
                 '("PbiTicket" (t "bob")))
          "a body's instance reaches Python as its type and comes back EQ")
      (with-fresh-pool ((pa:*async-workers* 2) (pa:*async-max-workers* 12) (pa:*async-keep-alive* 0.3))
        (ok (equal (pbi-nest 3 (lambda () (pa:py-await (py:py-call "pbi_issue" make check 8) :timeout 10)))
                   '("PbiTicket" (t "bob")))
            "the same 3 levels deep"))
      (multiple-value-bind (p resolve) (evp:make-promise)
        (bt2:make-thread (lambda () (sleep 0.05) (funcall resolve (make-instance 'pbi-ticket :id 9))))
        (ok (equal (pa:py-await (py:py-call "pbi_await_kind" p) :timeout 10) '("PbiTicket" 9))
            "a Lisp promise of an instance, awaited in Python")))))
