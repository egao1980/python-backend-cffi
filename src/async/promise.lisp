(in-package #:python-backend-cffi/async)

;;; Python awaitable → Lisp. PY-PROMISE schedules the awaitable on its loop
;;; (run_coroutine_threadsafe) and settles a MAKE-PROMISE promise from the
;;; future's done callback, a Lisp callable run on the asyncio thread.
;;;   result          → resolve (converted by *CONVERT* as it was at the call)
;;;   exception       → reject: PYTHON-ERROR, or the original condition for
;;;                     lisp.LispError
;;;   cancelled       → reject with PYTHON-TASK-CANCELLED; the token, if any,
;;;                     is cancelled (REQUEST-CANCEL-ON-LOOP with LOOP)
;;;   CANCEL-PROMISE  → cf.cancel(): task.cancel() on the loop thread

(defun %cancel-token (token loop backend reason)
  "Cancel TOKEN: on LOOP's thread when given, else here."
  (when (and token (not (ev:cancel-token-canceled-p token)))
    (if loop
        (ev:request-cancel-on-loop token loop :backend backend :reason reason)
        (ev:request-cancel token reason))))

(defun %cancelled-condition (what)
  (make-condition 'python-task-cancelled :message what))

(defun %deliver (future convert resolve reject token loop backend)
  "Settle from the done concurrent future FUTURE (a PYTHON-OBJECT)."
  (if (py:py-true-p (py:py-method future "cancelled"))
      (let ((reason (%cancelled-condition "the Python task was cancelled")))
        (when (funcall reject reason)
          (%cancel-token token loop backend reason)))
      (handler-case
          (let ((value (let ((py:*convert* convert)) (py:py-method future "result"))))
            (funcall resolve value))
        (serious-condition (c) (funcall reject c)))))

(defun %python-awaitable (awaitable)
  (typep awaitable 'py:python-object))

(defun py-promise (awaitable &key loop (backend ev:*event-backend*) token)
  "A stack promise (MAKE-PROMISE) of AWAITABLE: a coroutine, an asyncio Task
or Future, a concurrent.futures.Future, or any object with __await__ (a
PYTHON-OBJECT; a Lisp promise or future converts too). Scheduled at once on
its loop (an asyncio Future's own loop, else ASYNCIO-LOOP). The promise is
resolved with the result (converted by *CONVERT* as it is now) or rejected
with PYTHON-ERROR, the original condition (lisp.LispError), or
PYTHON-TASK-CANCELLED. LOOP / BACKEND: Blackbird callbacks run on that stack
loop; without, on the asyncio thread. CANCEL-PROMISE cancels the task (the
coroutine sees CancelledError); a cancel from Python rejects the promise and
cancels TOKEN."
  (let ((convert py:*convert*)
        (cf nil))
    (multiple-value-bind (promise resolve reject)
        (evp:make-promise :loop loop :backend backend :token token
                          :on-cancel (lambda (reason)
                                       (declare (ignore reason))
                                       (when cf (py:py-method cf "cancel"))))
      (let ((on-done (lambda (future)
                       (%deliver future convert resolve reject token loop backend)
                       nil)))
        (setf cf (let ((py:*convert* nil))
                   (py:py-funcall (%helper "submit") (asyncio-loop) awaitable on-done))))
      promise)))

(defun %check-not-on-loop (awaitable)
  (when (and (%python-awaitable awaitable)
             (py:py-true-p (py:py-funcall (%helper "would_block") (asyncio-loop) awaitable)))
    (error 'py-await-on-loop-thread :awaitable awaitable)))

(defun py-await (awaitable &key timeout)
  "Block this thread until AWAITABLE (as for PY-PROMISE) is done; → its result
(converted by *CONVERT*). A Python exception signals PYTHON-ERROR; a Lisp
condition that crossed Python as lisp.LispError is signalled again (EQ);
cancelled: PYTHON-TASK-CANCELLED. TIMEOUT (seconds): EVENT-PROTOCOL/PROMISES:
AWAIT-TIMEOUT, and the task is cancelled (as asyncio.wait_for). A Lisp
promise is waited on directly (WAIT-PROMISE). On the thread running the
awaitable's loop: PY-AWAIT-ON-LOOP-THREAD (it would deadlock). In a Lisp
async body the backend's pool counts this thread as blocked meanwhile."
  (if (typep awaitable 'blackbird:promise)
      (call-blocking (lambda () (evp:wait-promise awaitable :timeout timeout)))
      (progn
        (%check-not-on-loop awaitable)
        (let ((promise (py-promise awaitable)))
          (handler-bind ((evp:await-timeout (lambda (c)
                                              (declare (ignore c))
                                              (evp:cancel-promise promise))))
            (call-blocking (lambda () (evp:wait-promise promise :timeout timeout))))))))
