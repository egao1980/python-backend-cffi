(in-package #:python-backend-cffi/tests)

;;; WITH-PYTHON-VIEW: scoped memoryviews, :lisp buffers pinned (#11).

(defun vector-address (buffer)
  "Address of a :lisp BUFFER's first element now."
  (stack-buffer:with-buffer-pointer (p buffer) (cffi:pointer-address p)))

(defun churn ()
  "Allocate and collect, so an unpinned young vector would move."
  (let ((junk '()))
    (dotimes (i 2000) (push (make-array 64 :element-type 'double-float) junk))
    (setf junk nil))
  (full-gc))

(defun wait-for-pins (target)
  "Collect on both sides until PYTHON-VIEW-PINS is TARGET. → the count."
  (loop repeat 100
        do (py:py-exec "import gc; gc.collect()")
           (sleep 0.02)
        until (= (py:python-view-pins) target)
        finally (return (py:python-view-pins))))

(defmacro collecting-escapes ((var) &body body)
  "BODY with PYTHON-VIEW-ESCAPED warnings muffled and collected in VAR."
  `(let ((,var '()))
     (handler-bind ((py:python-view-escaped
                      (lambda (w) (push w ,var) (muffle-warning w))))
       ,@body)))

(deftest pinned-python-view
  (with-python-test
   (with-capabilities (:pinned-views)
    (define-buffer-helpers)
    (py:py-exec "def pbc_addr(mv):
    import ctypes
    return ctypes.addressof(ctypes.c_char.from_buffer(mv.cast('B')))
def pbc_stash(name, value):
    globals()[name] = value")
    ;; plain py-memoryview still refuses :lisp
    (let ((b (stack-buffer:make-buffer 3 :element-type :f64)))
      (ok (signals (py:py-memoryview b) 'py:python-buffer-movable) "py-memoryview refuses :lisp")
      (ok (search "WITH-PYTHON-VIEW"
                  (handler-case (progn (py:py-memoryview b) "")
                    (py:python-buffer-movable (c) (princ-to-string c))))
          "the refusal names WITH-PYTHON-VIEW"))
    ;; both ways through the pinned view, across a full GC
    (let ((b (stack-buffer:make-buffer 6 :element-type :f64)))
      (dotimes (i 6) (setf (stack-buffer:buffer-ref b i) (float i 1d0)))
      (collecting-escapes (escapes)
        (py:with-python-view (mv b :shape '(2 3))
          (ok (equal (py:py-call "pbc_mv_info" mv) (list "d" 8 '(2 3) '(24 8) nil 48))
              "format, shape, strides of a :lisp view")
          (ok (eql (py:py-call "pbc_addr" mv) (vector-address b)) "no copy: the vector's address")
          (py:py-call "pbc_mv_set" mv (vector 0 1) -7d0)
          (ok (eql (stack-buffer:buffer-ref b 1) -7d0) "a Python write is seen by Lisp")
          (setf (stack-buffer:buffer-ref b 5) 99d0)
          (ok (eql (py:py-call "pbc_mv_get" mv (vector 1 2)) 99d0) "a Lisp write is seen by Python")
          (let ((before (vector-address b)))
            (churn)
            (ok (eql (vector-address b) before) "a full GC leaves the vector in place")
            (ok (eql (py:py-call "pbc_addr" mv) before) "Python still sees the same address"))
          (py:py-call "pbc_mv_set" mv (vector 1 0) 3.5d0)
          (ok (eql (stack-buffer:buffer-ref b 3) 3.5d0) "after the GC: Python writes reach Lisp")
          (setf (stack-buffer:buffer-ref b 4) 4.5d0)
          (ok (eql (py:py-call "pbc_mv_get" mv (vector 1 1)) 4.5d0) "and Lisp writes reach Python")
          (ok (equal (coerce (stack-buffer:buffer-to-vector b) 'list) '(0d0 -7d0 2d0 3.5d0 4.5d0 99d0))
              "the data is intact"))
        (ok (null escapes) "a view dropped in the scope: no warning")
        (ok (eql (py:python-view-pins) 0) "nothing pinned after the scope")))
    ;; a memoryview that escapes the scope is released: Python fails cleanly
    (let ((b (stack-buffer:make-buffer 4 :element-type :i32)))
      (collecting-escapes (escapes)
        (py:with-python-view (mv b)
          (py:py-call "pbc_stash" "pbc_escaped" mv)
          (py:py-exec "pbc_exporter = pbc_escaped.obj"))
        (ok (null escapes) "a stashed memoryview is released, so nothing escapes"))
      (ok (equal (first (py:py-eval "pbc_try(lambda: pbc_escaped[0])")) "ValueError")
          "the escaped memoryview raises ValueError")
      (ok (equal (first (py:py-eval "pbc_try(memoryview, pbc_exporter)")) "BufferError")
          "a new export from the revoked exporter raises BufferError")
      (py:py-exec "pbc_escaped = None; pbc_exporter = None")
      (ok (eql (py:python-view-pins) 0)))
    ;; a derived view alive at exit keeps the vector pinned until Python drops it
    (let ((b (stack-buffer:make-buffer 4 :element-type :u8)))
      (collecting-escapes (escapes)
        (py:with-python-view (mv b)
          (py:py-call (py:py-eval "lambda mv: pbc_stash('pbc_tail', mv[1:])" :raw t) mv))
        (ok (eql (length escapes) 1) "PYTHON-VIEW-ESCAPED is signalled")
        (ok (eql (py:python-view-pins) 1) "the vector stays pinned")
        (let ((before (vector-address b)))
          (churn)
          (ok (eql (vector-address b) before) "pinned past the scope, through a full GC"))
        (py:py-exec "pbc_tail[0] = 42")
        (ok (eql (stack-buffer:buffer-ref b 1) 42) "the escaped view still writes the Lisp vector")
        (py:py-exec "pbc_tail = None")
        (ok (eql (wait-for-pins 0) 0) "Python dropping it ends the pin")))
    ;; other kinds work too
    (stack-buffer:with-buffer (b (stack-buffer:make-buffer 2 :element-type :f64 :kind :static))
      (py:with-python-view (mv b)
        (py:py-call "pbc_mv_set" mv 1 2d0))
      (ok (eql (stack-buffer:buffer-ref b 1) 2d0) "a :static buffer through WITH-PYTHON-VIEW"))
    (ok (signals (py:with-python-view (mv (stack-buffer:make-buffer 6)
                                       :shape '(4 2))
                   mv)
                 'py:python-buffer-shape-mismatch)))))

(deftest pinned-python-view-numpy
  (with-python-test
   (with-capabilities (:pinned-views)
    (if (not (numpy-available-p))
        (skip "numpy not importable (set PYTHON_BACKEND_CFFI_NUMPY=1 to install it)")
        (progn
          (py:py-exec "import numpy as np")
          ;; numpy in the scope, both ways, across a full GC
          (let ((b (stack-buffer:make-buffer 6 :element-type :f64)))
            (collecting-escapes (escapes)
              (py:with-python-view (mv b :shape '(2 3))
                (let ((arr (py:py-call "np.asarray" mv)))
                  (ok (equalp (py:py-attr arr "shape") #(2 3)) "np.asarray over a :lisp vector")
                  (setf (py:py-item arr (vector 0 2)) 6.25d0)
                  (ok (eql (stack-buffer:buffer-ref b 2) 6.25d0) "Lisp sees the numpy write")
                  (setf (stack-buffer:buffer-ref b 4) 8d0)
                  (ok (eql (py:py-call "float" (py:py-item arr (vector 1 1))) 8d0) "numpy sees the Lisp write")
                  (churn)
                  (let* ((ctypes (py:py-attr arr "ctypes"))
                         (data (py:py-attr ctypes "data")))
                    (py:py-release ctypes)
                    (ok (eql data (vector-address b)) "numpy's pointer is the vector after a full GC"))
                  (setf (py:py-item arr (vector 1 0)) -1d0)
                  (ok (eql (stack-buffer:buffer-ref b 3) -1d0) "numpy writes still land after the GC")
                  (py:py-release arr)))
              (ok (null escapes) "the array was dropped in the scope: no warning")))
          ;; a numpy array alive at exit keeps the vector pinned
          (let ((b (stack-buffer:make-buffer 4 :element-type :f64)))
            (collecting-escapes (escapes)
              (py:with-python-view (mv b)
                (py:py-call (py:py-eval "lambda mv: pbc_stash('pbc_kept', np.asarray(mv))" :raw t) mv))
              (ok (eql (length escapes) 1) "PYTHON-VIEW-ESCAPED for the numpy array")
              (ok (eql (py:python-view-pins) 1))
              (churn)
              (ok (eql (py:py-eval "int(pbc_kept.ctypes.data)") (vector-address b))
                  "numpy's pointer is still the vector after a full GC")
              (py:py-exec "pbc_kept[3] = 12.0")
              (ok (eql (stack-buffer:buffer-ref b 3) 12d0) "numpy writes still reach Lisp")
              (py:py-exec "pbc_kept = None")
              (ok (eql (wait-for-pins 0) 0) "dropping the array ends the pin"))))))))

;;; :STABLE-LISP-BUFFERS (ECL: Boehm never moves an object): :lisp buffers are
;;; shared as they are, by PY-MEMORYVIEW too; nothing is pinned, and what
;;; Python keeps keeps the vector alive.

(deftest stable-lisp-buffer-views
  (with-python-test
   (with-capabilities (:stable-lisp-buffers)
    (define-buffer-helpers)
    (py:py-exec "def pbc_addr(mv):
    import ctypes
    return ctypes.addressof(ctypes.c_char.from_buffer(mv.cast('B')))
def pbc_stash(name, value):
    globals()[name] = value")
    ;; py-memoryview shares the vector itself, both ways, across full GCs
    (let* ((b (stack-buffer:make-buffer 6 :element-type :f64 :initial-element 1d0))
           (mv (py:py-memoryview b :shape '(2 3))))
      (ok (equal (py:py-call "pbc_mv_info" mv) (list "d" 8 '(2 3) '(24 8) nil 48))
          "format, shape, strides of a :lisp memoryview")
      (ok (eql (py:py-call "pbc_addr" mv) (vector-address b)) "no copy: the vector's address")
      (churn)
      (ok (eql (py:py-call "pbc_addr" mv) (vector-address b)) "the same address after a full GC")
      (py:py-call "pbc_mv_set" mv (vector 0 1) -7d0)
      (ok (eql (stack-buffer:buffer-ref b 1) -7d0) "a Python write is seen by Lisp")
      (setf (stack-buffer:buffer-ref b 5) 99d0)
      (ok (eql (py:py-call "pbc_mv_get" mv (vector 1 2)) 99d0) "a Lisp write is seen by Python")
      ;; Lisp lets go of the buffer; Python's memoryview keeps the vector
      (py:py-call "pbc_stash" "pbc_stable_mv" mv)
      (py:py-release mv)
      (setf b nil mv nil)
      (churn)
      (churn)
      (ok (equal (py:py-eval "pbc_stable_mv.tolist()") '((1d0 -7d0 1d0) (1d0 1d0 99d0)))
          "the vector outlives its Lisp references while Python holds the memoryview")
      (py:py-exec "pbc_stable_mv.release(); pbc_stable_mv = None"))
    ;; with-python-view: an export alive at exit warns nothing and pins nothing
    (let ((b (stack-buffer:make-buffer 4 :element-type :f64 :initial-element 2d0))
          (escapes '()))
      (handler-bind ((py:python-view-escaped (lambda (w) (push w escapes) (muffle-warning w))))
        (py:with-python-view (mv b)
          (py:py-call (py:py-eval "lambda mv: pbc_stash('pbc_stable_kept', memoryview(mv))" :raw t) mv)))
      (ok (null escapes) "no PYTHON-VIEW-ESCAPED: nothing to pin")
      (ok (eql (py:python-view-pins) 0) "no pin thread")
      (churn)
      (ok (eql (py:py-eval "pbc_stable_kept[3]") 2d0) "Python still reads the vector after a full GC")
      (py:py-exec "pbc_stable_kept[0] = 5.0")
      (ok (eql (stack-buffer:buffer-ref b 0) 5d0) "and still writes into it")
      (py:py-exec "pbc_stable_kept.release(); pbc_stable_kept = None")))))
