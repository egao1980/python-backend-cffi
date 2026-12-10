(in-package #:python-backend-cffi/async)

;;; The asyncio loop. One per interpreter, made on first use: a Python thread
;;; (`lisp-asyncio`) runs loop.run_forever(). Everything is scheduled onto it
;;; with run_coroutine_threadsafe / call_soon_threadsafe. STOP-PYTHON stops it
;;; first (a *STOP-PYTHON-HOOKS* entry): pending tasks are cancelled, async
;;; generators and the default executor shut down, the thread joined.
;;;
;;; Lisp → Python results travel through concurrent.futures.Future objects
;;; (thread-safe to settle from any Lisp thread) wrapped as lisp.Promise, whose
;;; __await__ is asyncio.wrap_future: awaitable from any running loop.

(defparameter *helper-source* "
import asyncio, concurrent.futures, inspect, threading
import lisp

class LispTimeoutError(lisp.LispError, TimeoutError):
    '''A Lisp await-timeout seen from Python: a TimeoutError carrying the condition.'''

class Promise:
    '''A Lisp promise or future, awaitable from any asyncio loop.
    .future: the concurrent.futures.Future the Lisp side settles.'''
    __slots__ = ('future', '__weakref__')
    def __init__(self, future):
        self.future = future
    def __await__(self):
        return asyncio.wrap_future(self.future).__await__()
    def cancel(self):
        return self.future.cancel()
    def done(self):
        return self.future.done()
    def __repr__(self):
        return '<lisp.Promise %s>' % self.future._state.lower()

class AsyncIterator:
    '''A Lisp generator as an async iterator. Each step runs on a Lisp thread.'''
    def __init__(self, step, close=None):
        self._step, self._close, self._done = step, close, False
    def __aiter__(self):
        return self
    async def __anext__(self):
        if self._done:
            raise StopAsyncIteration
        more, item = await self._step()
        if not more:
            self._done = True
            raise StopAsyncIteration
        return item
    async def aclose(self):
        if not self._done:
            self._done = True
            if self._close is not None:
                await self._close()

for _c in (LispTimeoutError, Promise, AsyncIterator):
    _c.__module__ = 'lisp'

class Runner:
    '''The loop Lisp schedules onto: a new one on its own thread (owned), or a
    caller's running loop.'''
    def __init__(self, loop=None):
        self.owned = loop is None
        self.thread = None
        if loop is None:
            loop = asyncio.new_event_loop()
            started = threading.Event()
            def run():
                asyncio.set_event_loop(loop)
                loop.call_soon(started.set)
                loop.run_forever()
            self.thread = threading.Thread(target=run, name='lisp-asyncio', daemon=True)
            self.thread.start()
            if not started.wait(60):
                raise RuntimeError('the asyncio loop thread did not start')
        self.loop = loop

    def stop(self, timeout):
        '''Owned loop: cancel pending tasks (waiting up to timeout s), shut down
        async generators and the default executor, stop, join. → (cancelled, joined).'''
        if not self.owned:
            return (0, True)
        loop, cancelled = self.loop, 0
        if loop.is_running():
            async def drain():
                tasks = [t for t in asyncio.all_tasks() if t is not asyncio.current_task()]
                for t in tasks:
                    t.cancel()
                if tasks:
                    await asyncio.wait(tasks, timeout=timeout)
                await loop.shutdown_asyncgens()
                await loop.shutdown_default_executor(timeout)
                return len(tasks)
            try:
                cancelled = asyncio.run_coroutine_threadsafe(drain(), loop).result(3 * timeout)
            except Exception:
                cancelled = -1
            loop.call_soon_threadsafe(loop.stop)
        self.thread.join(timeout)
        joined = not self.thread.is_alive()
        if joined:
            loop.close()
        return (cancelled, joined)

async def _await(aw):
    return await aw

def target_loop(default, aw):
    return aw.get_loop() if isinstance(aw, asyncio.Future) else default

def submit(default, aw, on_done):
    '''Run AW (coroutine, Task / Future, concurrent Future, any awaitable);
    on_done(cf) once done. → the concurrent.futures.Future.'''
    if isinstance(aw, concurrent.futures.Future):
        cf = aw
    else:
        if asyncio.iscoroutine(aw):
            coro = aw
        elif inspect.isawaitable(aw):
            coro = _await(aw)
        else:
            raise TypeError('not awaitable: %s' % type(aw).__qualname__)
        cf = asyncio.run_coroutine_threadsafe(coro, target_loop(default, aw))
    cf.add_done_callback(on_done)
    return cf

def would_block(default, aw):
    '''True on the thread running the loop AW needs: waiting there deadlocks.'''
    running = asyncio._get_running_loop()
    return running is not None and running is target_loop(default, aw)

def lisp_future(on_cancel):
    '''A future the Lisp side settles; on_cancel() when Python cancels it.'''
    cf = concurrent.futures.Future()
    def done(f):
        if f.cancelled():
            on_cancel()
    cf.add_done_callback(done)
    return cf

def settle(cf, ok, value):
    '''From any thread: the result (ok), the exception, or cancel (value None).'''
    try:
        if ok:
            cf.set_result(value)
        elif value is None:
            cf.cancel()
        else:
            cf.set_exception(value)
    except concurrent.futures.InvalidStateError:
        pass

def async_function(start, name, doc):
    '''A coroutine function: start(*args, **kwargs) → the future to await.'''
    async def f(*args, **kwargs):
        return await Promise(start(*args, **kwargs))
    f.__name__ = f.__qualname__ = name
    f.__doc__ = doc
    return f
"
  "Module lisp.aio, made on first use.")

(defvar *stop-timeout* 5
  "Seconds STOP-PYTHON gives pending asyncio tasks to finish once cancelled
(and the loop thread to exit).")

(defvar *async-lock* (bt2:make-recursive-lock :name "python asyncio"))

(defvar *helpers* nil "(runtime . lisp.aio module), for the running interpreter.")
(defvar *runner* nil "The Runner (a PYTHON-OBJECT) of the running interpreter, or NIL.")
(defvar *loop* nil "Its loop (a PYTHON-OBJECT).")
(defvar *last-stop* nil "What the last stop reported: (cancelled-count joined-p).")

(defun %helpers ()
  "The lisp.aio module, made once per interpreter."
  (let ((runtime (py:current-runtime)))
    (unless runtime (error 'py:python-not-running))
    (bt2:with-recursive-lock-held (*async-lock*)
      (if (eq (car *helpers*) runtime)
          (cdr *helpers*)
          (let* ((py:*convert* nil)
                 (module (py:py-call "types.ModuleType" "lisp.aio"
                                     "asyncio bridge of the embedding Lisp image.")))
            (py:py-exec *helper-source* :globals (py:py-attr module "__dict__"))
            (py:py-call "dict.__setitem__" (py:py-attr "sys" "modules") "lisp.aio" module)
            (let ((lisp-module (py:py-import "lisp")))
              (setf (py:py-attr lisp-module "aio") module)
              (dolist (name '("Promise" "LispTimeoutError" "AsyncIterator"))
                (setf (py:py-attr lisp-module name) (py:py-attr module name))))
            (setf *helpers* (cons runtime module))
            module)))))

(defun %helper (name)
  "Function NAME of lisp.aio (a PYTHON-OBJECT)."
  (let ((py:*convert* nil))
    (py:py-attr (%helpers) name)))

(defun %runner ()
  (bt2:with-recursive-lock-held (*async-lock*)
    (%helpers)                          ; resets state after a new interpreter
    (or *runner*
        (let ((runner (handler-case (let ((py:*convert* nil)) (py:py-funcall (%helper "Runner")))
                        (py:python-error (e)
                          (error 'asyncio-loop-error :message (princ-to-string e))))))
          (setf *loop* (py:py-attr runner "loop" :raw t)
                *runner* runner)))))

(defun asyncio-loop ()
  "The asyncio loop Lisp schedules onto (a PYTHON-OBJECT), started on first
use on its own thread, or the one given to USE-ASYNCIO-LOOP."
  (%runner)
  *loop*)

(defun stop-asyncio-loop (&key (timeout *stop-timeout*))
  "Stop the backend's own loop now: pending tasks are cancelled (and given
TIMEOUT seconds), async generators closed, the thread joined. A loop from
USE-ASYNCIO-LOOP is only forgotten. The next use starts a fresh loop.
→ the number of tasks cancelled, and whether the thread exited."
  (bt2:with-recursive-lock-held (*async-lock*)
    (let ((runner (shiftf *runner* nil)))
      (setf *loop* nil)
      (if (and runner (py:python-running-p))
          (let ((report (coerce (py:py-method runner "stop" timeout) 'list)))
            (setf *last-stop* report)
            (values-list report))
          (values 0 t)))))

(defun use-asyncio-loop (loop)
  "Schedule onto LOOP (a PYTHON-OBJECT, a running asyncio loop on another
thread) from now on; NIL: back to a loop of our own (started on next use). A
loop of our own still running is stopped first. STOP-PYTHON leaves a caller's
loop alone: stop it (and join its thread) before. → LOOP."
  (bt2:with-recursive-lock-held (*async-lock*)
    (stop-asyncio-loop)
    (when loop
      (unless (py:py-true-p (py:py-method loop "is_running"))
        (error 'asyncio-loop-error :message "use-asyncio-loop: the loop is not running"))
      (let ((runner (let ((py:*convert* nil)) (py:py-funcall (%helper "Runner") loop))))
        (setf *loop* (py:py-attr runner "loop" :raw t)
              *runner* runner)))
    loop))

(defun %stop-hook ()
  "Run by STOP-PYTHON before finalizing."
  (bt2:with-recursive-lock-held (*async-lock*)
    (when (eq (car *helpers*) (py:current-runtime))
      (stop-asyncio-loop))
    (%shutdown-executor)
    (setf *helpers* nil)))

(pushnew '%stop-hook py:*stop-python-hooks*)
