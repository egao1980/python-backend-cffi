(load (merge-pathnames "common.lisp" *load-truename*))
(in-package :spike)
(start)
(defmacro step* (name form) `(progn (format t "~&~A ...~%" ,name) (force-output) (format t "~&~A → ~S~%" ,name ,form) (force-output)))
(step* "addr PyErr_Clear" (cffi:foreign-symbol-pointer "PyErr_Clear"))
(step* "addr _Py_Dealloc" (cffi:foreign-symbol-pointer "_Py_Dealloc"))
(with-gil
  (step* "clear-empty" (cffi:foreign-funcall "PyErr_Clear" :void))
  (step* "list" (py-eval-raw "[1,2,3]"))
  (step* "decref list" (decref (py-eval-raw "[object() for _ in range(3)]")))
  (step* "raise+clear via python" (py-exec "try:
    raise RuntimeError('x')
except RuntimeError:
    pass"))
  (step* "dealloc exception" (decref (py-eval-raw "RuntimeError('x')"))))
(ccl:quit 0)
