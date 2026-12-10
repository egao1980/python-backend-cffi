(defpackage #:python-backend-cffi/tests/final
  (:use #:cl #:rove)
  (:local-nicknames (#:py #:python-backend-cffi) (#:pa #:python-backend-cffi/async)
                    (#:ap #:asdf-python) (#:evp #:event-protocol/promises))
  (:import-from #:python-backend-cffi/tests #:with-python-test #:cleanup))
(in-package #:python-backend-cffi/tests/final)

;;; Last file of the test system: the interpreter is final once stopped. STOP-PYTHON stops
;;; the asyncio loop first: pending tasks are cancelled, the thread joined.
(deftest stop-python-is-final
  (with-python-test
    (py:py-exec "
import asyncio
pbc_final = {}
async def pbc_final_pending():
    try:
        await asyncio.sleep(60)
    except asyncio.CancelledError:
        pbc_final['cancelled'] = True
        raise")
    (let ((pending (pa:py-promise (py:py-call "pbc_final_pending")))
          (runtime (py:current-runtime)))
      (sleep 0.1)
      (ok (eq (evp:promise-state pending) :pending) "a task is pending at stop")
      (ok (eq (py:stop-python) t))
      (ok (signals (evp:wait-promise pending :timeout 10) 'pa:python-task-cancelled)
          "the pending task was cancelled; its promise rejected")
      (destructuring-bind (cancelled joined) pa::*last-stop*
        (ok (>= cancelled 1) (format nil "~D task(s) cancelled at stop" cancelled))
        (ok (eq joined t) "the loop thread was joined"))
      (ok (not (py:python-running-p)))
      (ok (null (py:python-version)))
      (ok (eq (py::runtime-state runtime) :finalized))
      (ok (signals (py:py-eval "1") 'py:python-not-running))
      (ok (signals (pa:asyncio-loop) 'py:python-not-running))
      (ok (signals (py:start-python (ap:system-venv "python-backend-cffi-fixture")) 'py:python-finalized))
      (ok (null (py:stop-python)) "stopping twice: NIL")
      (cleanup))))
