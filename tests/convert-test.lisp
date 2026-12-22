(in-package #:python-backend-cffi/tests)

(defun identity-function ()
  (py:py-eval "lambda x: x" :raw t))

(defun round-trip (value)
  (py:py-call (identity-function) value))

(defun python-type (value)
  (py:py-call (py:py-eval "lambda x: type(x).__name__" :raw t) value))

(deftest conversion-does-not-import-numpy
  (with-python-test
    (ok (null (py:py-eval "'numpy' in __import__('sys').modules")))
    (ok (typep (py:py-eval "object()") 'py:python-object))
    (ok (null (py:py-eval "'numpy' in __import__('sys').modules"))
        "converting an unknown object checked sys.modules without importing numpy")))

(deftest scalars
  (with-python-test
    (ok (null (py:py-eval "None")))
    (ok (eq (py:py-eval "True") t))
    (ok (null (py:py-eval "False")))
    (ok (equal (python-type nil) "NoneType"))
    (ok (equal (python-type t) "bool"))
    (ok (equal (python-type :false) "bool"))
    (ok (equal (python-type :none) "NoneType"))
    (ok (eql (py:py-eval "1 + 2") 3))
    (dolist (n (list 0 -1 (1- (expt 2 63)) (- (expt 2 63)) (expt 2 63) (- (expt 2 63) )
                     (expt 2 64) (- (expt 3 200)) (expt 7 333)))
      (ok (eql (round-trip n) n) (format nil "int ~A" n)))
    (ok (eql (py:py-eval "2**200") (expt 2 200)))
    (ok (eql (py:py-eval "-(2**200) - 1") (- (- (expt 2 200)) 1)))
    (ok (eql (py:py-eval "1.5") 1.5d0))
    (ok (eql (round-trip 0.25) 0.25d0) "single-float goes as a double")
    (ok (eql (py:py-eval "complex(1, -2)") #C(1d0 -2d0)))
    (ok (eql (round-trip #C(0.5d0 3d0)) #C(0.5d0 3d0)))
    (ok (equal (py:py-call "str" 1/3) "1/3") "ratio → fractions.Fraction")))

(deftest float-traps-are-masked
  (with-python-test
    (ok (> (py:py-eval "float('inf')") most-positive-double-float))
    (ok (> (py:py-eval "1e308 * 10") most-positive-double-float) "overflow inside Python")
    (ok (float-features:float-nan-p (py:py-eval "float('nan')")))
    (ok (eql (py:py-eval "__import__('math').fsum([0.1] * 10)") 1d0))))

(deftest strings-and-bytes
  (with-python-test
    (dolist (s (list "" "abc" "héllo ✓ 漢字" (string (code-char #x1F600))))
      (ok (equal (round-trip s) s) (format nil "str ~S" s)))
    (ok (equal (py:py-eval "len('漢字')") 2))
    (ok (equal (python-type #\x) "str"))
    (let ((bytes (make-array 4 :element-type '(unsigned-byte 8) :initial-contents '(0 1 254 255))))
      (ok (equalp (round-trip bytes) bytes))
      (ok (equal (python-type bytes) "bytes"))
      (let ((back (round-trip bytes)))
        (ok (and (typep back '(simple-array * (4)))
                 (equal (array-element-type back) (upgraded-array-element-type '(unsigned-byte 8))))
            (format nil "an octet vector back (~S)" (type-of back)))))
    (ok (equalp (py:py-eval "b''") (make-array 0 :element-type '(unsigned-byte 8))))))

(deftest containers
  (with-python-test
    (ok (equal (py:py-eval "[1, 'a', [2.5, None]]") '(1 "a" (2.5d0 nil))))
    (ok (equalp (py:py-eval "(1, (2, 3))") #(1 #(2 3))))
    (ok (equal (python-type '(1 2)) "list"))
    (ok (equal (python-type #(1 2)) "tuple"))
    (ok (equalp (round-trip '(1 (2 "x") #(3))) '(1 (2 "x") #(3))))
    (let ((table (py:py-eval "{'a': 1, 2: [3], (1, 2): 'k'}")))
      (ok (hash-table-p table))
      (ok (eq (hash-table-test table) 'equal))
      (ok (eql (gethash "a" table) 1))
      (ok (equal (gethash 2 table) '(3)))
      (ok (= 3 (hash-table-count table))))
    (let ((table (make-hash-table :test 'equal)))
      (setf (gethash "x" table) 1 (gethash "y" table) '(2))
      (ok (equal (python-type table) "dict"))
      (ok (equal (py:py-call "sorted" table) '("x" "y")))
      (let ((back (round-trip table)))
        (ok (and (eql (gethash "x" back) 1) (equal (gethash "y" back) '(2))))))))

(deftest wrappers
  (with-python-test
    (ok (typep (py:py-eval "object()") 'py:python-object) "no Lisp counterpart: a wrapper")
    (ok (typep (py:py-eval "[1]" :raw t) 'py:python-object) ":raw t")
    (ok (typep (let ((py:*convert* nil)) (py:py-call "list" '(1 2))) 'py:python-object) "*convert* nil")
    (let ((list (py:py-eval "[1, 2]" :raw t)))
      (ok (equal (round-trip list) '(1 2)) "a wrapper passes back as itself")
      (ok (search "[1, 2]" (princ-to-string list)) "print-object shows the repr")
      (py:py-release list)
      (ok (search "released" (princ-to-string list)))
      (ok (signals (round-trip list) 'py:python-object-released)))
    (ok (typep (py:py-eval "__import__('collections').OrderedDict(a=1)") 'py:python-object)
        "subclasses stay wrappers")
    (let ((symbol (make-symbol "X"))
          (function (lambda ())))
      (ok (eq (round-trip symbol) symbol) "a symbol goes as a proxy and comes back EQ")
      (let ((back (round-trip (list 1 function))))
        (ok (and (eql (first back) 1) (eq (second back) function)) "a function comes back EQ")))
    (ok (eql (py:py-eval "7") 7) "still fine")))
