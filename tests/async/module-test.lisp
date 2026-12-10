(in-package #:python-backend-cffi/async/tests)

;;; Loaded before Python starts: installed into __main__ at START-PYTHON.
(pa:define-python-async-function (pbc-async-double :python-name "pbc_async_double") (x)
  "Twice X, on an executor thread."
  (* 2 x))

(deftest define-python-async-function
  (with-async-test
    (ok (eql (pbc-async-double 21) 42) "the Lisp function")
    (ok (eq (py:py-eval "__import__('inspect').iscoroutinefunction(pbc_async_double)") t))
    (ok (eql (pa:py-await (py:py-call "pbc_async_double" 21) :timeout 5) 42) "awaited from Lisp")
    (ok (eql (pa:py-await (py:py-call "pbc_call" (py:py-eval "pbc_async_double" :raw t) 4) :timeout 5) 8)
        "awaited from a Python coroutine")
    (ok (search "Twice X" (py:py-eval "pbc_async_double.__doc__")))))

(deftest async-module-wrapper
  (with-async-test
    (py:define-python-module "pyb_demo" :package "PBC-ADEMO" :only ("slow_add"))
    (let ((coroutine (funcall (find-symbol "SLOW-ADD" "PBC-ADEMO") 1 2)))
      (ok (typep coroutine 'py:python-object) "a wrapped async def returns a coroutine")
      (ok (eql (pa:py-await coroutine :timeout 5) 3)))))

(deftest async-method-from-lisp
  (with-async-test
    (let* ((class (py:py-make-class
                   "PbcFetcher" '()
                   :attributes '("factor" 2)
                   :methods (list (list "fetch" (pa:py-async-function
                                                 (lambda (self x) (* x (py:py-attr self "factor"))))))))
           (fetcher (py:py-funcall class)))
      (ok (eq (py:py-call "inspect.iscoroutinefunction" (py:py-attr class "fetch" :raw t)) t))
      (ok (eql (pa:py-await (py:py-method fetcher "fetch" 21) :timeout 5) 42) "self arrives first")
      (ok (eql (pa:py-await (py:py-call "pbc_call" (py:py-attr fetcher "fetch" :raw t) 5) :timeout 5) 10)
          "bound method awaited in Python"))))
