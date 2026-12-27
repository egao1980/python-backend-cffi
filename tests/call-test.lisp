(in-package #:python-backend-cffi/tests)

(deftest eval-exec-call
  (with-python-test
    (ok (null (py:py-exec "def pbc_add(a, b=10):
    return a + b
class PbcBox:
    def __init__(self, v):
        self.v = v
    def twice(self, k=1):
        return self.v * 2 * k")))
    (ok (eql (py:py-call "pbc_add" 1) 11) "__main__ global by name")
    (ok (eql (py:py-call "pbc_add" 1 :b 2) 3) "keyword argument")
    (ok (eql (py:py-call "len" '(1 2 3)) 3) "builtin")
    (ok (eql (py:py-call "math.sqrt" 16) 4d0) "module attribute")
    (ok (equal (py:py-call "os.path.join" "a" "b") (format nil "a~Ab" (py:py-eval "__import__('os').sep"))) "submodule")
    (let ((table (py:py-call "dict" :max-size 1)))
      (ok (eql (gethash "max_size" table) 1) ":max-size → max_size"))
    (ok (equal (py:py-call "str" :none) "None") ":none stays positional")
    (ok (signals (py:py-call "pbc_add" 1 :b) 'py:odd-keyword-arguments))))

;;; #54
(deftest keyword-names-with-capitals
  (with-python-test
    (flet ((names (&rest arguments)
             (let ((table (apply #'py:py-call "dict" arguments)))
               (sort (loop for name being the hash-keys of table collect name) #'string<))))
      (ok (equal (names :|A_ub| 1 :b-ub 2) '("A_ub" "b_ub"))
          "a name with a lowercase letter goes as written")
      (ok (equal (names :|maxItems| 1 :|a-b| 2 :|n_1| 3) '("a-b" "maxItems" "n_1")))
      (ok (equal (names :max-size 1 :|X| 2 :n-1 3) '("max_size" "n_1" "x"))
          "an all-uppercase name keeps the old rule"))
    (let ((table (py:py-apply "dict" '() '("X" 1 "C" 2 :|A_eq| 3))))
      (ok (eql (gethash "X" table) 1) "a string in PY-APPLY goes as written")
      (ok (eql (gethash "C" table) 2))
      (ok (eql (gethash "A_eq" table) 3)))))

(deftest import-attr-method
  (with-python-test
    (let ((math (py:py-import "math")))
      (ok (typep math 'py:python-object))
      (ok (< (abs (- (py:py-attr math "pi") pi)) 1d-12))
      (ok (eql (py:py-method math "floor" 2.5d0) 2)))
    (ok (typep (py:py-import "os.path") 'py:python-object))
    (ok (< (abs (- (py:py-attr "math" "e") (exp 1d0))) 1d-12) "a name designates the object")
    (let ((box (py:py-call "PbcBox" 21)))
      (ok (typep box 'py:python-object))
      (ok (eql (py:py-attr box "v") 21))
      (ok (eql (py:py-method box "twice") 42))
      (ok (eql (py:py-method box "twice" :k 2) 84))
      (setf (py:py-attr box "v") "ab")
      (ok (equal (py:py-attr box "v") "ab") "setf py-attr")
      (ok (typep (py:py-attr box "twice" :raw t) 'py:python-object)))
    (let ((s (py:py-eval "'abc'" :raw t)))
      (ok (equal (py:py-method s "upper") "ABC")))))

(deftest namespaces
  (with-python-test
    (let ((g (py:py-eval "{'k': 5}" :raw t)))
      (ok (eql (py:py-eval "k * 2" :globals g) 10))
      (py:py-exec "j = k + 1" :globals g)
      (ok (eql (py:py-eval "j" :globals g) 6))
      (ok (signals (py:py-eval "j") 'py:python-error) "__main__ untouched"))))

(deftest python-errors
  (with-python-test
    (let ((c (handler-case (py:py-eval "1/0")
               (py:python-error (c) c))))
      (ok (typep c 'py:python-error))
      (ok (equal (py:python-error-type-name c) "ZeroDivisionError"))
      (ok (search "division" (py:python-error-message c)))
      (ok (search "ZeroDivisionError" (py:python-error-traceback c)))
      (ok (typep (py:python-error-exception c) 'py:python-object))
      (ok (eq (py:py-call "isinstance" (py:python-error-exception c)
                          (py:py-eval "ZeroDivisionError" :raw t))
              t)
          "the exception object")
      (ok (search "ZeroDivisionError" (princ-to-string c))))
    (ok (eql (py:py-eval "2") 2) "the error indicator is clear afterwards")
    (ok (signals (py:py-call "int" "x") 'py:python-error))
    (let ((c (handler-case (py:py-exec "def broken(:") (py:python-error (c) c))))
      (ok (equal (py:python-error-type-name c) "SyntaxError")))
    (let ((c (handler-case (py:py-import "no_such_module_pbc") (py:python-error (c) c))))
      (ok (equal (py:python-error-type-name c) "ModuleNotFoundError")))
    (let ((c (handler-case (py:py-exec "import json; json.loads('{')") (py:python-error (c) c))))
      (ok (equal (py:python-error-type-name c) "json.decoder.JSONDecodeError") "qualified type name"))
    (ok (signals (py:py-call "math.no_such_function") 'py:python-error))
    (ok (signals (py:py-attr "math" "nope") 'py:python-error))))

;;; #55: a call from Lisp has a Python frame under it, __main__'s.
(deftest caller-frame
  (with-python-test
    (py:py-exec "
import sys
def pbc_caller(level=1):
    return sys._getframe(level).f_globals['__name__']
class PbcCaller:
    def name(self, *, function=None):
        return sys._getframe(1).f_globals['__name__'] + (function or '')
pbc_seen = 41
")
    (ok (equal (py:py-call "pbc_caller") "__main__") "py-call")
    (ok (equal (py:py-call "pbc_caller" :level 1) "__main__") "py-call with a keyword")
    (ok (equal (py:py-method (py:py-call "PbcCaller") "name") "__main__") "py-method")
    (ok (equal (py:py-method (py:py-call "PbcCaller") "name" :function "!") "__main__!")
        "a keyword named function goes through")
    (ok (eql (py:py-call "eval" "pbc_seen + 1") 42) "builtins that need a frame")
    (let ((c (handler-case (py:py-call "pbc_caller" 50) (py:python-error (c) c))))
      (ok (equal (py:python-error-type-name c) "ValueError") "past the last frame"))
    (ok (eql (py:py-call "int" "12" :base 8) 10) "a call into C")))
