(in-package #:python-backend-cffi/async)

(define-condition python-task-cancelled (ev:event-canceled py:python-backend-error) ()
  (:documentation "A Python task or future was cancelled (asyncio.CancelledError).
An EVENT-CANCELED, so task groups count it as a cancel, not a failure.")
  (:report (lambda (c s)
             (format s "Python task cancelled~@[: ~A~]" (ev:event-error-message c)))))

(define-condition py-await-on-loop-thread (py:python-backend-error)
  ((awaitable :initarg :awaitable :initform nil :reader py-await-on-loop-thread-awaitable))
  (:documentation "PY-AWAIT on the thread that runs the awaitable's asyncio loop:
blocking there would deadlock. From a coroutine, await instead; from Lisp code
called by one, use PY-PROMISE.")
  (:report (lambda (c s)
             (format s "py-await on the asyncio loop's own thread would deadlock (~A)"
                     (py-await-on-loop-thread-awaitable c)))))

(define-condition asyncio-loop-error (py:python-backend-error)
  ((message :initarg :message :reader asyncio-loop-error-message))
  (:documentation "The backend's asyncio loop could not be started or replaced.")
  (:report (lambda (c s) (format s "asyncio loop: ~A" (asyncio-loop-error-message c)))))
