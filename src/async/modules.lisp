(in-package #:python-backend-cffi/async)

;;; DEFINE-PYTHON-ASYNC-MODULE: DEFINE-PYTHON-MODULE whose `async def`
;;; wrappers await for you or return a stack promise (#16). The core knows
;;; only the seam: spec keys :COROUTINE-RESULT (a function name, called with
;;; the coroutine and the spec) and :COROUTINE-DOC.

(defun %module-coroutine-result (coroutine options)
  "COROUTINE, a module wrapper's raw result, as OPTIONS (the module spec) ask."
  (ecase (getf options :coroutines)
    (:await (py-await coroutine :timeout (getf options :timeout)))
    (:promise (py-promise coroutine))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %coroutine-doc (coroutines timeout)
    (ecase coroutines
      (:await (format nil "Coroutine function: the wrapper awaits it (py-async:py-await~@[, timeout ~A s~]) ~
and returns its result." timeout))
      (:promise "Coroutine function: the wrapper returns a stack promise of it (py-async:py-promise)."))))

(defmacro define-python-async-module (module &rest options &key (coroutines :await) timeout
                                      &allow-other-keys)
  "As PY:DEFINE-PYTHON-MODULE (same options), and wrappers of `async def`
functions handle the coroutine as COROUTINES says:
  :AWAIT     block this thread for the result (PY-AWAIT, TIMEOUT seconds;
             NIL: no limit). The default.
  :PROMISE   return a stack promise (PY-PROMISE); TIMEOUT is ignored.
  :COROUTINE return the coroutine, as PY:DEFINE-PYTHON-MODULE.
Results convert by *CONVERT* as it is at the call. Async generator functions
are wrapped as in the core. Options are literal, not evaluated."
  (check-type coroutines (member :await :promise :coroutine))
  (check-type timeout (or null (real 0)))
  (let ((core (loop for (key value) on options by #'cddr
                    unless (member key '(:coroutines :timeout))
                      append (list key value))))
    `(eval-when (:compile-toplevel :load-toplevel :execute)
       (py::%define-python-module
        ',(append (apply #'py::%module-spec module core)
                  (unless (eq coroutines :coroutine)
                    (list :coroutines coroutines
                          :timeout timeout
                          :coroutine-result '%module-coroutine-result
                          :coroutine-doc (%coroutine-doc coroutines timeout))))))))
