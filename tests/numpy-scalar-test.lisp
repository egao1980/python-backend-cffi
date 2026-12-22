(in-package #:python-backend-cffi/tests)

;;; #53: numpy scalars (numpy.generic instances) convert through .item() when
;;; numpy is already imported; :raw t / *convert* nil keep the object.

(deftest numpy-scalars-convert-through-item
  (with-python-test
    (if (not (numpy-available-p))
        (skip "numpy not importable (set PYTHON_BACKEND_CFFI_NUMPY=1 to install it)")
        (progn
          (py:py-exec "import numpy as np")
          (ok (eql (py:py-eval "np.float64(1.5)") 1.5d0))
          (ok (eql (py:py-eval "np.float32(2.5)") 2.5d0))
          (ok (eql (py:py-eval "np.int64(42)") 42))
          (ok (eql (py:py-eval "np.int8(-7)") -7))
          (ok (eql (py:py-eval "np.uint64(18446744073709551615)")
                   (1- (expt 2 64))))
          (ok (eql (py:py-eval "np.complex128(1+2j)") #C(1d0 2d0)))
          (ok (eq (py:py-eval "np.bool_(True)") t))
          (ok (null (py:py-eval "np.bool_(False)")))
          (ok (equal (py:py-eval "list(np.array([1.5, 2.5], dtype=np.float64))")
                     '(1.5d0 2.5d0))
              "container elements convert too")
          (let ((array (py:py-eval "np.array([1.5, 2.5])" :raw t)))
            (ok (eql (py:py-item array 1) 2.5d0)
                "an ndarray element is an np.float64 and converts")
            (py:py-release array))
          (let ((raw (py:py-eval "np.float64(1.5)" :raw t)))
            (ok (typep raw 'py:python-object))
            (ok (eql (py:py-call "float" raw) 1.5d0))
            (py:py-release raw))
          (let ((saved (let ((py:*convert* nil))
                         (py:py-eval "np.int64(7)"))))
            (ok (typep saved 'py:python-object))
            (ok (eql (py:py-call "int" saved) 7))
            (py:py-release saved))
          (py:py-exec "def np_double_first(a, f): return f(a[0])")
          (ok (eql (py:py-call "np_double_first"
                               (py:py-eval "np.array([3.5])" :raw t)
                               (lambda (x) x))
                   3.5d0)
              "a numpy scalar handed to a Lisp callback converts")))))

(deftest numpy-extended-scalars-retain-precision
  (with-python-test
    (if (not (numpy-available-p))
        (skip "numpy not importable")
        (progn
          (py:py-exec "import numpy as np")
          (dolist (expr '("np.longdouble('1.25')" "np.clongdouble(1+2j)"))
            (let ((value (py:py-eval expr)))
              (ok (typep value 'py:python-object))
              (when (typep value 'py:python-object)
                (unwind-protect
                     (progn
                       (ok (equal (py:py-call "repr" value)
                                  (py:py-eval (format nil "repr(~A)" expr))))
                       (ok (equal (py:py-call "str" value)
                                  (py:py-eval (format nil "str(~A)" expr)))))
                  (py:py-release value)))))))))
