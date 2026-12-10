(in-package #:python-backend-cffi/tests)

(defun define-buffer-helpers ()
  (py:py-exec "
import array, gc
def pbc_try(f, *a):
    try:
        return ['ok', f(*a)]
    except Exception as e:
        return [type(e).__name__, str(e)]
def pbc_extend(ba, n):
    ba.extend(b'x' * n)
    return len(ba)
def pbc_mv_info(mv):
    return [mv.format, mv.itemsize, list(mv.shape), list(mv.strides), mv.readonly, mv.nbytes]
def pbc_mv_set(mv, i, v):
    mv[i] = v
def pbc_mv_get(mv, i):
    return mv[i]
"))

(defun settle-reference-count (buffer target)
  "Collect garbage on both sides until BUFFER's owner count is TARGET. → the count."
  (loop repeat 100
        do (py:py-exec "import gc; gc.collect()")
           (full-gc)
           (sleep 0.02)
           (py:py-drain-releases)
        until (<= (stack-buffer:buffer-reference-count buffer) target)
        finally (return (stack-buffer:buffer-reference-count buffer))))

(defun address-of (buffer)
  (cffi:pointer-address (stack-buffer:buffer-pointer buffer)))

(deftest python-to-lisp-buffers
  (with-python-test
    (define-buffer-helpers)
    (test-part
      ;; array.array('d'): f64, shared both ways, same address
      (py:py-exec "pbc_a = array.array('d', [1.5, 2.5, 3.5])")
      (stack-buffer:with-buffer (b (py:py-buffer "pbc_a"))
        (ok (eq (stack-buffer:buffer-kind b) :foreign))
        (ok (eq (stack-buffer:buffer-element-type b) :f64) "format 'd' → :f64")
        (ok (eql (stack-buffer:buffer-length b) 3))
        (ok (eql (stack-buffer:buffer-ref b 1) 2.5d0) "Lisp reads Python's data")
        (ok (eql (address-of b) (py:py-eval "pbc_a.buffer_info()[0]")) "no copy: the same address")
        (setf (stack-buffer:buffer-ref b 0) 42d0)
        (ok (eql (py:py-eval "pbc_a[0]") 42d0) "a Lisp write is seen by Python")
        (py:py-exec "pbc_a[2] = -1.0")
        (ok (eql (stack-buffer:buffer-ref b 2) -1d0) "a Python write is seen by Lisp")
        (ok (equal (py:py-buffer-shape b) '(3)))
        (ok (equal (py:py-buffer-strides b) '(8)))
        (ok (equal (py:py-buffer-format b) "d")))
      (loop for (code type) in '(("array.array('i', [1, -2])" :i32) ("array.array('H', [1, 2])" :u16)
                                 ("array.array('b', [-1])" :i8) ("array.array('q', [-5])" :i64)
                                 ("array.array('f', [0.5])" :f32) ("array.array('Q', [7])" :u64))
            do (stack-buffer:with-buffer (b (py:py-buffer (py:py-eval code :raw t)))
                 (ok (eq (stack-buffer:buffer-element-type b) type) (format nil "~A → ~S" code type))))
      (stack-buffer:with-buffer (b (py:py-buffer (py:py-eval "array.array('i', [1, -2])" :raw t)))
        (ok (eql (stack-buffer:buffer-ref b 1) -2) "signed i32 values")))
    (test-part
      ;; bytearray: writable, locks resizing until released
      (py:py-exec "pbc_ba = bytearray(b'hello')")
      (let ((b (py:py-buffer "pbc_ba" :writable t)))
        (ok (not (stack-buffer:buffer-read-only-p b)))
        (setf (stack-buffer:buffer-ref b 0) (char-code #\j))
        (ok (equalp (py:py-eval "bytes(pbc_ba)") (map '(vector (unsigned-byte 8)) #'char-code "jello"))
            "bytearray sees the Lisp write")
        (ok (equal (first (py:py-call "pbc_try" (py:py-eval "pbc_extend" :raw t) (py:py-eval "pbc_ba" :raw t) 3))
                   "BufferError")
            "Python can't resize while Lisp holds the view")
        (stack-buffer:release b)
        (ok (equal (py:py-call "pbc_try" (py:py-eval "pbc_extend" :raw t) (py:py-eval "pbc_ba" :raw t) 3)
                   '("ok" 8))
            "after release it can"))
      ;; bytes: read-only
      (let ((b (py:py-buffer (py:py-eval "b'abc'" :raw t))))
        (ok (stack-buffer:buffer-read-only-p b) "bytes give a read-only buffer")
        (ok (eql (stack-buffer:buffer-ref b 2) (char-code #\c)))
        (ok (signals (setf (stack-buffer:buffer-ref b 0) 1) 'stack-buffer:buffer-read-only-error))
        (stack-buffer:release b))
      (ok (signals (py:py-buffer (py:py-eval "b'abc'" :raw t) :writable t) 'py:python-error)
          ":writable on bytes: BufferError")
      ;; memoryview of a bytearray, and 2-D through memoryview.cast
      (py:py-exec "pbc_ba2 = bytearray(24); pbc_mv2 = memoryview(pbc_ba2).cast('i', (2, 3))")
      (stack-buffer:with-buffer (b (py:py-buffer "pbc_mv2"))
        (ok (eq (stack-buffer:buffer-element-type b) :i32))
        (ok (equal (py:py-buffer-shape b) '(2 3)) "2-D shape")
        (ok (equal (py:py-buffer-strides b) '(12 4)) "2-D strides")
        (setf (stack-buffer:buffer-ref b 4) 77)        ; row 1, column 1
        (ok (eql (py:py-eval "pbc_mv2[1, 1]") 77) "row-major element order"))
      (py:py-exec "pbc_mv2.release()"))
    ;; not contiguous: condition, restart COPY-BUFFER
    (py:py-exec "pbc_strided = memoryview(bytearray(range(10)))[::2]")
    (ok (signals (py:py-buffer "pbc_strided") 'py:python-buffer-not-contiguous))
    (let ((copy (handler-bind ((py:python-buffer-not-contiguous
                                 (lambda (c) (declare (ignore c)) (invoke-restart 'py:copy-buffer))))
                  (py:py-buffer "pbc_strided"))))
      (ok (equal (coerce (stack-buffer:buffer-to-vector copy) 'list) '(0 2 4 6 8)) "COPY-BUFFER: a C-ordered copy")
      (ok (equal (py:py-buffer-shape copy) '(5)))
      (stack-buffer:release copy))
    (ok (null (py:py-exec "pbc_strided.release(); pbc_strided = None"))
        "refused and copied requests leave no export behind (release() works)")
    ;; unsupported format: condition, restart USE-OCTETS
    (py:py-exec "pbc_half = memoryview(bytearray(4)).cast('e')")
    (ok (signals (py:py-buffer "pbc_half") 'py:python-buffer-format-unsupported))
    (let ((octets (handler-bind ((py:python-buffer-format-unsupported
                                   (lambda (c) (declare (ignore c)) (invoke-restart 'py:use-octets))))
                    (py:py-buffer "pbc_half"))))
      (ok (and (eq (stack-buffer:buffer-element-type octets) :u8) (eql (stack-buffer:buffer-length octets) 4))
          "USE-OCTETS: the same memory as :u8")
      (stack-buffer:release octets))
    (ok (signals (py:py-buffer (py:py-eval "'text'" :raw t)) 'py:python-error) "str has no buffer: TypeError")))

(defun refcount-of (name)
  (py:py-eval (format nil "sys.getrefcount(~A)" name)))

(deftest buffer-release-from-finalizer
  (with-python-test
    (define-buffer-helpers)
    (py:py-exec "import sys; pbc_fa = bytearray(16)")
    (let ((base (refcount-of "pbc_fa"))
          (weak (list)))
      (bt2:join-thread (bt2:make-thread
                        (lambda ()
                          (dotimes (i 20) (push (tg:make-weak-pointer (py:py-buffer "pbc_fa")) weak))
                          nil)))
      (ok (> (refcount-of "pbc_fa") base) "unreleased views hold the exporter")
      (let ((now nil))
        (handler-bind ((stack-buffer:buffer-leaked #'muffle-warning))
          (loop repeat 100
                do (full-gc)
                   (sleep 0.02)
                   (py:py-drain-releases)
                   (setf now (refcount-of "pbc_fa"))
                until (= now base)))
        (if (and (= now (1+ base))
                 (let ((pinned (ccl-weak-first-key py::*buffer-info*)))
                   (and pinned (find pinned weak :key 'tg:weak-pointer-value))))
            (skip (format nil "~A ~A: 19 of 20 views released; the last one is the first key of a weak table, which its GC never collects (CCL bug)"
                          (lisp-implementation-type) (lisp-implementation-version)))
            (progn
              (ok (= now base)
                  (format nil "collected views are released through the queue~:[ (~D of 20 views still reachable)~;~]"
                          (= now base) (count-if 'tg:weak-pointer-value weak)))
              (ok (equal (py:py-call "pbc_try" (py:py-eval "pbc_extend" :raw t) (py:py-eval "pbc_fa" :raw t) 1)
                         '("ok" 17))
                  "and the bytearray can resize again")))))))

(deftest lisp-to-python-buffers
  (with-python-test
    (define-buffer-helpers)
    (let ((b (stack-buffer:make-buffer 6 :element-type :f64 :kind :static)))
      (dotimes (i 6) (setf (stack-buffer:buffer-ref b i) (float i 1d0)))
      (let ((mv (py:py-memoryview b :shape '(2 3))))
        (ok (equal (py:py-call "pbc_mv_info" mv) (list "d" 8 '(2 3) '(24 8) nil 48))
            "format, itemsize, shape, strides, writable")
        (ok (eql (stack-buffer:buffer-reference-count b) 2) "the export holds a reference")
        (ok (eql (py:py-call "pbc_mv_get" mv (vector 1 2)) 5d0) "Python reads Lisp's data")
        (py:py-call "pbc_mv_set" mv (vector 0 1) -7d0)
        (ok (eql (stack-buffer:buffer-ref b 1) -7d0) "a Python write is seen by Lisp")
        (setf (stack-buffer:buffer-ref b 5) 99d0)
        (ok (eql (py:py-call "pbc_mv_get" mv (vector 1 2)) 99d0) "a Lisp write is seen by Python")
        (py:py-exec "def pbc_addr(mv):
    import ctypes
    return ctypes.addressof(ctypes.c_char.from_buffer(mv))")
        ;; Rove keeps the values of forms inside OK: Python objects made only
        ;; for a check are bound and released, or they would hold the memory.
        (let ((flat (py:py-method mv "cast" "B")))
          (ok (eql (py:py-call "pbc_addr" flat) (address-of b)) "no copy: the same address")
          (py:py-release flat))
        ;; Lisp lets go first: Python still holds the memory
        (stack-buffer:release b)
        (ok (eql (stack-buffer:buffer-reference-count b) 1) "Lisp's release leaves the export's")
        (ok (eql (py:py-call "pbc_mv_get" mv (vector 1 2)) 99d0) "the memory is still alive")
        (py:py-exec "pbc_keep = None")
        (py:py-call (py:py-eval "lambda mv: globals().__setitem__('pbc_keep', mv[1:])" :raw t) mv)
        (py:py-release mv)
        (py:py-exec "gc.collect()")
        (ok (eql (stack-buffer:buffer-reference-count b) 1) "a derived view keeps it alive")
        (py:py-exec "pbc_keep = None; gc.collect()")
        (ok (eql (settle-reference-count b 0) 0) "Python dropping the views frees it")))
    ;; read-only, foreign, the integer types
    (let ((b (stack-buffer:make-buffer 4 :element-type :i32 :kind :foreign :read-only t)))
      (let ((mv (py:py-memoryview b)))
        (ok (equal (py:py-call "pbc_mv_info" mv) (list "i" 4 '(4) '(4) t 16)) "a read-only i32 view")
        (ok (equal (first (py:py-call "pbc_try" (py:py-eval "pbc_mv_set" :raw t) mv 0 1)) "TypeError")
            "Python can't write a read-only view")
        (py:py-release mv))
      (stack-buffer:release b))
    (loop for (type format) in '((:u8 "B") (:i8 "b") (:u16 "H") (:i16 "h") (:u32 "I")
                                 (:u64 "Q") (:i64 "q") (:f32 "f"))
          do (stack-buffer:with-buffer (b (stack-buffer:make-buffer 2 :element-type type :kind :foreign))
               (let ((mv (py:py-memoryview b)))
                 (ok (equal (first (py:py-call "pbc_mv_info" mv)) format) (format nil "~S → ~A" type format))
                 (py:py-release mv))))
    ;; a view of Python memory exported back
    (py:py-exec "pbc_rt = array.array('d', [1.0, 2.0])")
    (stack-buffer:with-buffer (b (py:py-buffer "pbc_rt"))
      (let ((mv (py:py-memoryview b)))
        (py:py-call "pbc_mv_set" mv 1 5d0)
        (ok (eql (py:py-eval "pbc_rt[1]") 5d0) "Python memory → Lisp view → memoryview: one memory")
        (py:py-release mv)))
    ;; refused / wrong shapes
    (let ((lisp-buffer (stack-buffer:make-buffer 3 :element-type :f64)))
      (if (py:host-capable-p :stable-lisp-buffers)
          (skip "host has :stable-lisp-buffers: py-memoryview shares :lisp buffers")
          (ok (signals (py:py-memoryview lisp-buffer) 'py:python-buffer-movable) ":lisp buffers are refused"))
      (let ((mv (handler-bind ((py:python-buffer-movable
                                 (lambda (c) (declare (ignore c)) (invoke-restart 'py:copy-buffer))))
                  (py:py-memoryview lisp-buffer))))
        (ok (equal (py:py-call "pbc_mv_info" mv) (list "d" 8 '(3) '(8) nil 24)) "COPY-BUFFER exports a copy")))
    (stack-buffer:with-buffer (b (stack-buffer:make-buffer 6 :kind :foreign))
      (ok (signals (py:py-memoryview b :shape '(4 2)) 'py:python-buffer-shape-mismatch)))))

(defun numpy-available-p ()
  "numpy importable in the test venv; with PYTHON_BACKEND_CFFI_NUMPY=1 it is
installed first (binary wheels, from the index)."
  (or (py:py-eval "__import__('importlib.util').util.find_spec('numpy') is not None")
      (let ((want (uiop:getenv "PYTHON_BACKEND_CFFI_NUMPY")))
        (when (equal want "1")
          (uiop:run-program (list "uv" "pip" "install" "-q" "--only-binary" ":all:"
                                  "--python" (py:runtime-executable (py:current-runtime)) "numpy")
                            :output nil :error-output :output)
          (py:py-exec "import importlib; importlib.invalidate_caches()")
          (py:py-eval "__import__('importlib.util').util.find_spec('numpy') is not None")))))

(deftest numpy-zero-copy
  (with-python-test
    (if (not (numpy-available-p))
        (skip "numpy not importable (set PYTHON_BACKEND_CFFI_NUMPY=1 to install it)")
        (progn
          (py:py-exec "import numpy as np")
          ;; Python → Lisp, 2-D f64 and i32
          (py:py-exec "pbc_np = np.arange(6, dtype=np.float64).reshape(2, 3)")
          (stack-buffer:with-buffer (b (py:py-buffer "pbc_np" :writable t))
            (ok (eq (stack-buffer:buffer-element-type b) :f64))
            (ok (equal (py:py-buffer-shape b) '(2 3)))
            (ok (equal (py:py-buffer-strides b) '(24 8)))
            (setf (stack-buffer:buffer-ref b 5) 50d0)
            (ok (eql (py:py-eval "float(pbc_np[1, 2])") 50d0) "numpy sees the Lisp write")
            (py:py-exec "pbc_np[0, 1] = -3")
            (ok (eql (stack-buffer:buffer-ref b 1) -3d0) "Lisp sees the numpy write")
            (ok (eql (address-of b) (py:py-eval "int(pbc_np.ctypes.data)")) "same address"))
          (py:py-exec "pbc_npi = np.array([[1, 2], [3, 4]], dtype=np.int32)")
          (stack-buffer:with-buffer (b (py:py-buffer "pbc_npi"))
            (ok (eq (stack-buffer:buffer-element-type b) :i32))
            (ok (equal (coerce (stack-buffer:buffer-to-vector b) 'list) '(1 2 3 4))))
          (ok (signals (py:py-buffer (py:py-eval "pbc_npi.T" :raw t)) 'py:python-buffer-not-contiguous)
              "a transposed array is not C-contiguous")
          (let ((copy (handler-bind ((py:python-buffer-not-contiguous
                                       (lambda (c) (declare (ignore c)) (invoke-restart 'py:copy-buffer))))
                        (py:py-buffer (py:py-eval "pbc_npi.T" :raw t)))))
            (ok (equal (coerce (stack-buffer:buffer-to-vector copy) 'list) '(1 3 2 4)) "copied in C order")
            (stack-buffer:release copy))
          ;; Lisp → Python
          (let ((b (stack-buffer:make-buffer 6 :element-type :f64 :kind :static)))
            (let ((arr (py:py-call "np.asarray" (py:py-memoryview b :shape '(2 3)))))
              (ok (equalp (py:py-attr arr "shape") #(2 3)) "np.asarray: shape, no cast")
              (ok (equal (py:py-str (py:py-attr arr "dtype")) "float64"))
              (setf (stack-buffer:buffer-ref b 4) 8d0)
              (ok (eql (py:py-call "float" (py:py-item arr (vector 1 1))) 8d0) "numpy sees the Lisp write")
              (setf (py:py-item arr (vector 0 0)) 2.5d0)
              (ok (eql (stack-buffer:buffer-ref b 0) 2.5d0) "Lisp sees the numpy write")
              (let ((ctypes (py:py-attr arr "ctypes")))
                (ok (eql (py:py-attr ctypes "data") (address-of b)) "same address")
                (py:py-release ctypes))
              (stack-buffer:release b)
              (ok (eql (stack-buffer:buffer-reference-count b) 1) "numpy's array keeps the memory")
              (py:py-release arr)
              (ok (eql (settle-reference-count b 0) 0) "freed when numpy drops it")))
          (let ((b (stack-buffer:make-buffer 4 :element-type :i32 :kind :foreign)))
            (dotimes (i 4) (setf (stack-buffer:buffer-ref b i) (* 10 i)))
            (let ((arr (py:py-call "np.frombuffer" (py:py-memoryview b) :dtype "int32")))
              (ok (equal (py:py-method arr "tolist") '(0 10 20 30)) "np.frombuffer, i32")
              (py:py-release arr))
            (stack-buffer:release b))))))
