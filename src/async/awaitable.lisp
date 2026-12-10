(in-package #:python-backend-cffi/async)

;;; Lisp → Python awaitable. A concurrent.futures.Future that Lisp settles from
;;; any thread (lisp.aio.settle), wrapped as lisp.Promise (__await__ =
;;; asyncio.wrap_future: works on any running loop). A cancel from Python (the
;;; awaiting task cancelled, asyncio.wait_for timing out) reaches Lisp through
;;; the future's done callback: the promise is cancelled, the token too.
;;;   Lisp value      → set_result (converted)
;;;   condition       → lisp.LispError(report, condition) (await-timeout:
;;;                     lisp.LispTimeoutError, a TimeoutError); PYTHON-ERROR:
;;;                     its own exception; EVENT-CANCELED: cancel()

(defvar *cancel-token* nil
  "Inside a PY-ASYNC-FUNCTION body: its CANCEL-TOKEN, cancelled when the
Python side cancels the call (task.cancel(), wait_for timing out). The body
checks it (EVENT-PROTOCOL:CHECK-CANCEL); nothing interrupts it.")

(defvar *async-executor* nil
  "Executor for PY-ASYNC-FUNCTION bodies. NIL: a thread pool of
*ASYNC-WORKERS*, made on first use and shut down by STOP-PYTHON.")

(defvar *async-workers* 16)
(defvar *own-executor* nil)

(defun %executor ()
  (or *async-executor*
      (bt2:with-recursive-lock-held (*async-lock*)
        (or *own-executor*
            (setf *own-executor* (ex:make-thread-pool :workers *async-workers*
                                                      :name "python-async"))))))

(defun %shutdown-executor ()
  (let ((pool (bt2:with-recursive-lock-held (*async-lock*) (shiftf *own-executor* nil))))
    (when pool
      (ex:executor-shutdown pool :wait nil :cancel-futures t))))

(defun %exception-for (condition)
  "The Python exception (a PYTHON-OBJECT) standing for CONDITION, or NIL for a cancel."
  (let ((py:*convert* nil))
    (cond ((and (typep condition 'py:python-error) (py:python-error-exception condition)))
          ((typep condition 'ev:event-canceled) nil)
          (t (py:py-funcall (if (typep condition 'evp:await-timeout)
                                (%helper "LispTimeoutError")
                                "lisp.LispError")
                            (py::%condition-text condition) condition)))))

(defun %settle (cf ok value)
  "Settle the concurrent future CF from any thread. Dropped once Python is gone."
  (when (py:python-running-p)
    (if ok
        (handler-case (py:py-funcall (%helper "settle") cf t value)
          ;; The value did not convert: the caller gets that error.
          (serious-condition (c) (%settle cf nil c)))
        (py:py-funcall (%helper "settle") cf nil (%exception-for value))))
  nil)

(defun %lisp-future (on-cancel)
  "A fresh concurrent future; ON-CANCEL (no arguments) when Python cancels it."
  (let ((py:*convert* nil))
    (py:py-funcall (%helper "lisp_future") (lambda () (funcall on-cancel) nil))))

(defun %promise-object (cf)
  (let ((py:*convert* nil))
    (py:py-funcall (%helper "Promise") cf)))

(defgeneric py-awaitable (object &key loop backend token)
  (:documentation "OBJECT as a Python awaitable (a lisp.Promise PYTHON-OBJECT),
awaitable from any asyncio loop. Passing a promise or a future to Python
converts this way (with *EVENT-LOOP* / *EVENT-BACKEND*)."))

(defmethod py-awaitable ((promise blackbird:promise)
                         &key (loop ev:*event-loop*) (backend ev:*event-backend*) token)
  "A stack promise: settled through ON-SETTLED (thread-safe for MAKE-PROMISE
promises; others attach on LOOP). Python cancelling it → CANCEL-PROMISE (on
LOOP when given) and TOKEN cancelled."
  (let* ((reason nil)
         (cf (%lisp-future
              (lambda ()
                (when (eq (evp:promise-state promise) :pending)
                  (setf reason (%cancelled-condition "cancelled from Python"))
                  (if (and loop (not (typep promise 'evp::shared-promise)))
                      (ev:wake-call backend loop (lambda () (evp:cancel-promise promise reason)))
                      (evp:cancel-promise promise reason))
                  (%cancel-token token loop backend reason))))))
    (evp:on-settled promise
                    (lambda (state result)
                      (if (eq state :resolved)
                          (%settle cf t (first result))
                          (%settle cf nil result)))
                    :loop loop :backend backend)
    (%promise-object cf)))

(defmethod py-awaitable ((future ex:future) &key loop backend token)
  "An executor future: settled from the thread that finishes it; Python
cancelling it → FUTURE-CANCEL (a running task is not interrupted) and TOKEN."
  (let ((cf (%lisp-future (lambda ()
                            (ex:future-cancel future)
                            (%cancel-token token loop backend
                                           (%cancelled-condition "cancelled from Python"))))))
    (ex:future-add-done-callback
     future
     (lambda (f)
       (case (ex:future-state f)
         (:done (%settle cf t (ex:future-value f)))
         (:failed (%settle cf nil (ex:future-condition f)))
         (t (%settle cf nil (%cancelled-condition "future cancelled"))))))
    (%promise-object cf)))

(defun %new-reference (object)
  "A new reference to OBJECT's PyObject*. Under the GIL."
  (py::with-object-pointer (pointer object)
    (py::%py-incref pointer)
    pointer))

(defmethod py:lisp-to-python ((value blackbird:promise))
  (%new-reference (py-awaitable value)))

(defmethod py:lisp-to-python ((value ex:future))
  (%new-reference (py-awaitable value)))

;;; Lisp functions as coroutine functions

(defun %run-body (function arguments cf token)
  "On an executor thread: FUNCTION's value or condition into CF."
  (let ((outcome (handler-case
                     (let ((*cancel-token* token))
                       (cons t (apply function arguments)))
                   (serious-condition (c) (cons nil c)))))
    (%settle cf (car outcome) (cdr outcome))))

(defun py-async-function (function &key name doc executor loop (backend ev:*event-backend*))
  "A Python coroutine function (a PYTHON-OBJECT) calling FUNCTION: each call
returns a coroutine; awaiting it runs FUNCTION with the converted arguments
(keywords as for PY-FUNCTION) on EXECUTOR (default *ASYNC-EXECUTOR*), never
on the asyncio thread. Its value is the result; a condition is raised as
lisp.LispError (signalled again, EQ, if it gets back to a Lisp PY-AWAIT).
Cancelling the call from Python (task.cancel(), wait_for) cancels
*CANCEL-TOKEN* inside the body (on LOOP's thread with LOOP / BACKEND) and
drops a body that has not started; a running body is not interrupted."
  (check-type function function)
  (let ((start
          (lambda (&rest arguments)
            (let* ((token (ev:make-cancel-token))
                   (job nil)
                   (cf (%lisp-future
                        (lambda ()
                          (when job (ex:future-cancel job))
                          (%cancel-token token loop backend
                                         (%cancelled-condition "cancelled from Python"))))))
              (setf job (ex:executor-submit (or executor (%executor))
                                            (lambda () (%run-body function arguments cf token))))
              cf))))
    (let ((py:*convert* nil))
      (py:py-funcall (%helper "async_function")
                     (py:py-function start :name "start")
                     (or name (py::%default-function-name function))
                     (or doc (documentation function 'function))))))

;;; DEFINE-PYTHON-ASYNC-FUNCTION: a Lisp function, installed as a Python
;;; coroutine function whenever Python runs (at load if it runs, else at
;;; START-PYTHON).

(defmacro define-python-async-function (name-and-options lambda-list &body body)
  "Define the Lisp function NAME and install it in Python as the coroutine
function MODULE.PYTHON-NAME (a PY-ASYNC-FUNCTION: the body runs on an
executor). NAME-AND-OPTIONS: NAME or (NAME &key python-name module), default
python-name from NAME (fetch-page → fetch_page), module \"__main__\". The
Python side is made when Python runs: now if it runs, else at START-PYTHON;
it calls NAME's current definition."
  (destructuring-bind (name &key python-name (module "__main__"))
      (if (consp name-and-options) name-and-options (list name-and-options))
    (let ((python-name (or python-name (substitute #\_ #\- (string-downcase (symbol-name name))))))
      `(progn
         (defun ,name ,lambda-list ,@body)
         (py:call-when-python-runs
          '(:python-async-function ,module ,python-name)
          (lambda () (%install-async-function ',name ,python-name ,module)))
         ',name))))

(defun %install-async-function (name python-name module)
  (let ((function (py-async-function (lambda (&rest arguments) (apply name arguments))
                                     :name python-name
                                     :doc (documentation name 'function)))
        (target (let ((py:*convert* nil)) (py:py-import module))))
    (setf (py:py-attr target python-name) function)))
