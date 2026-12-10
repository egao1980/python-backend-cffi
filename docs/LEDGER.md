# Ledger

Contract: cl-workspace `docs/PYTHON-INTEROP-PLAN-2026-12-10.md` (phases P1–P6),
design issue egao1980/cl-stack#742.

## P1: core runtime (2026-12-10)

Done:

- libpython from the venv's python: one subprocess, key<TAB>value lines
  (`python-build-info`); framework builds, `LIBDIR`/`LIBPL` + `INSTSONAME`/`LDLIBRARY`,
  Windows `python3XY[t].dll` in `base_prefix`.
- Detector: registry of runtime classes per (major minor free-threaded), filled by
  `src/versions/*.lisp`; `Py_GetVersion` cross-checked with sysconfig (version and
  "free-threading build"). Classes `python-3.13`, `python-3.14(t)`, `python-3.15(t)`;
  mixins `free-threaded`, `init-config-runtime` (PEP 741, 3.14+).
- All C symbols resolve on first call (`defpyfun`), never at load.
- Init in the venv, signal handlers off, GIL released after init (`PyEval_SaveThread`).
- `with-python`: float traps masked (float-features), `PyGILState_Ensure/Release`,
  decref queue drained, error indicator checked; `python-error` signalled after the
  GIL is released.
- API, conversions, `python-object` + decref queue, conditions + restarts,
  `:cffi-python` component, tests (154 assertions), CI with the version matrix.

Evidence, local (macOS arm64, SBCL 2.6.11, uv-managed CPython, one process each):

```
3.13: All 1 test passed. (154 assertions passed, 0 failed); Python 3.13.18 (PYTHON-3.13) from ~/.local/share/uv/python/cpython-3.13.18-macos-aarch64-none/lib/libpython3.13.dylib
3.14: All 1 test passed. (154 assertions passed, 0 failed); Python 3.14.10 (PYTHON-3.14) from ~/.local/share/uv/python/cpython-3.14.10-macos-aarch64-none/lib/libpython3.14.dylib
3.15: All 1 test passed. (154 assertions passed, 0 failed); Python 3.15.2 (PYTHON-3.15) from ~/.local/share/uv/python/cpython-3.15.2-macos-aarch64-none/lib/libpython3.15.dylib
3.14t: All 1 test passed. (154 assertions passed, 0 failed); Python 3.14.10 (PYTHON-3.14T) from ~/.local/share/uv/python/cpython-3.14.10+freethreaded-macos-aarch64-none/lib/libpython3.14t.dylib
3.15t: All 1 test passed. (154 assertions passed, 0 failed); Python 3.15.2 (PYTHON-3.15T) from ~/.local/share/uv/python/cpython-3.15.2+freethreaded-macos-aarch64-none/lib/libpython3.15t.dylib
```

Also checked: Homebrew framework build (`/opt/homebrew/bin/python3.14`) starts
(`Python.framework/Versions/3.14/Python`).

CI on main, run 48450745140 (947605f), all green, 154 assertions per leg:

```
ubuntu   3.13   libpython3.13.so.1.0   (uv-managed, ci-base container)
ubuntu   3.14   libpython3.14.so.1.0
ubuntu   3.15   libpython3.15.so.1.0
ubuntu   3.14t  libpython3.14t.so.1.0
ubuntu   3.15t  libpython3.15t.so.1.0
ubuntu   3.14   (three-OS leg)
macOS    3.14   libpython3.14.dylib (self-hosted arm64)
windows  3.14   python314.dll
```

Also PR #1 run 48450297938 (same matrix, green). First push, run 48449735854:
three-OS leg failed because uv picked the runners' system 3.12, which the
detector rejects (correct); PR #1 pins uv-managed 3.14 there.

Deviations from the plan:

- libpython discovery prints key<TAB>value lines, not JSON (asdf-python's format; no
  JSON parser needed for six keys).
- Own sysconfig call (`python-build-info` in `src/library.lisp`) instead of
  asdf-python 0.4.0's `venv-python-info :libpython` (parallel phase A1). Switch there
  once 0.4.0 is published: that function is the only caller.
- Added `src/handles.lisp` (empty, P2 seam). `start-python` / `stop-python` live in
  `src/eval.lisp`.
- `stop-python` is final: `start-python` afterwards signals `python-finalized`
  (restart `continue` tries anyway).
- Exact builtin types convert; subclasses (OrderedDict, IntEnum, namedtuple) stay
  `python-object`.
- cl-repository#397 added the `env` input to `test-system.yml` for the matrix.

For P2:

- Callback boundary goes in `src/gil.lisp` (comment marks the place); handle table in
  `src/handles.lisp`. Lock both: free-threaded builds call in parallel.
- `lisp-to-python` is a generic: add the proxy method on `t` (now it signals
  `lisp-value-not-convertible`).
- `with-python` signals errors after releasing the GIL; nested `with-python` (as in a
  callback calling back into Python) signals from the inner one, still under the
  outer's GIL. A callback must not let Lisp errors escape into C.
- Every call creates and drops a thread state through `PyGILState_Ensure/Release` on
  threads Python doesn't know; a per-thread state would be faster (not needed yet).
- Python never sees Lisp's float traps: keep calling through `with-python`.

Open:

- Windows: no gaps found (python314.dll loads, all tests pass). Free-threaded
  Windows (`python314t.dll`) is not in CI: #3.
- Switch `python-build-info` to asdf-python 0.4.0 `venv-python-info` once A1 ships: #4.

## P2: Python calls Lisp (2026-12-10)

PR #5 (merged, 9fa2e4a). Done:

- `(py-function fn &key name doc)`; any function passed as a value converts the same way.
  `PyCFunction_NewEx` with a cached `PyMethodDef` (METH_VARARGS|METH_KEYWORDS) per
  (name . doc); self = a `lisp.Function` proxy of the function; one callback,
  `%lisp-function-call`. `max_size=1` → `:max-size 1`. GIL released while the body runs.
- `(py-proxy object)`; `lisp-to-python` on `t` now makes a proxy (was
  `lisp-value-not-convertible`, still exported, no longer signalled by default).
  `lisp.Object` (`PyType_FromSpecWithBases`, PEP 697 type data holds the handle) and
  subtype `lisp.Function` (adds `tp_call`). Slots: getattro/setattro → slots
  (snake_case ↔ kebab-case, else generic attribute lookup), mp_length / mp_subscript /
  mp_ass_subscript / tp_iter (snapshot) for sequences and hash tables, nb_bool,
  repr → `prin1`, str → `princ`, hash = handle, ==/!= by `eq`. `tp_dealloc` releases.
- Handle table (`src/handles.lisp`, locked): one handle per object while any proxy
  holds it, counted. Proxies and callables convert back to the `eq` object.
- Boundary `%call-from-python` (`src/gil.lisp`): Lisp float traps inside; serious
  condition → `lisp.LispError(report, condition)`; failed C API call → its own
  exception; `%python-raise` → TypeError / KeyError / IndexError / AttributeError.
  `%fetch-python-error` maps LispError back to the original condition (signalled `eq`).
- Non-local exits (`src/unwind.lisp`, SBCL internals): an unwind leaving the callback
  is stopped by an inline inspect-unwinding cleanup, which reads the (block start count)
  triple the UNWIND routine pushed (checked against the block), copies the values,
  and throws to the boundary. Python sees `lisp.LispUnwind` (BaseException); the outer
  `with-python` calls `resume-exit` → `sb-c:%unwind` to the same block with the same
  values, after the GIL is released. Liveness checked (same thread, block on the
  stack, its uwp on the chain), else `lisp-exit-lost`.
- Module `lisp` in `sys.modules` at start: `eval`, `function`, `symbol_value`,
  `LispError`, `LispUnwind`, `Object`, `Function`.
- Tests: `tests/callback-test.lisp`, `tests/proxy-test.lisp` (235 assertions in all).

Found and fixed on the way (P1 bug): on 3.14+ every deallocation on an SBCL-made thread
was deferred forever (Python compares C stack addresses; SBCL runs C on its own stack,
not the pthread one Python measures). Now a new thread state gets the real bounds
(`PyUnstable_ThreadState_SetStackProtection`, generic `set-thread-stack-limits`,
mixin `stack-limit-runtime` on 3.14/3.15): arm64 = the alien stack, x86-64 = the
control stack, only when the native stack pointer is inside. Test
`deallocation-on-lisp-threads`.

Evidence, local (macOS arm64, SBCL 2.6.11, one process each, sequential):

```
3.13:  All 1 test passed, 235 assertions; Python 3.13.18 (PYTHON-3.13)
3.14:  All 1 test passed, 235 assertions; Python 3.14.10 (PYTHON-3.14)
3.15:  All 1 test passed, 235 assertions; Python 3.15.2 (PYTHON-3.15)
3.14t: All 1 test passed, 235 assertions; Python 3.14.10 (PYTHON-3.14T)
3.15t: All 1 test passed, 235 assertions; Python 3.15.2 (PYTHON-3.15T)
```

Stress, local: ThreadPoolExecutor 8 workers × 80000 Lisp calls, 3.14 (2.0 s) and 3.14t
(1.7 s), all results right. SBCL foreign-thread callbacks stable: no dispatcher thread.

CI, PR #5 head 1343d52, run 48456789769, all 8 legs green, 235 assertions each:

```
ubuntu   3.13 / 3.14 / 3.15 / 3.14t / 3.15t   (x86-64, SBCL 2.6.7)
ubuntu   3.14 (three-OS leg)
macOS    3.14 (self-hosted arm64, SBCL 2.6.11)
windows  3.14 (python314.dll, SBCL 2.6.7)
```

First CI run 48456261675 failed on Linux 3.14+: the init thread's stack was not
reported (deallocations on the main thread deferred); fixed in 1343d52.

Deviations from the plan:

- PyCFunction self is a `lisp.Function` proxy, not a capsule: one release path
  (tp_dealloc) for callables and proxies, and `f.__self__` is callable.
- Exits are resumed exactly, values included, through SBCL internals (no portable
  way); SBCL only, x86-64 and arm64 (#8).
- Errors caught at the boundary are serious conditions; warnings and plain signals
  reach outer handlers live (an outer `handler-case` exit is resumed like any exit).
- Proxy iteration is a snapshot (#6). Names in `lisp.*` read in CL-USER (#7).
- `py-function`'s `PyMethodDef`s are cached per (name . doc) and never freed.

Open: #6, #7, #8; from P1: #3, #4.

## What P3 needs to know

- Boundary: wrap every new C slot in `define-python-callback` (returns NULL / -1 on
  failure); raise specific Python exceptions with `%python-raise`; release the GIL for
  user code with `with-gil-released`. Plain `cffi:defcallback` only for tp_dealloc.
- New proxy slots go in `%make-proxy-types` (`src/callbacks.lisp`); slot ids in
  `src/ffi.lisp`. `lisp.Object` uses PEP 697 negative basicsize: read the handle with
  `PyObject_GetTypeData(o, *proxy-type*)` (`%proxy-handle`), never a fixed offset.
- Iteration (P3 item 2): replace the snapshot `%proxy-iter` with a lazy iterator (#6).
- Context managers / `with-python-context`: an exit through Python is a
  `lisp.LispUnwind` BaseException, so `__exit__` sees it as an exception; on the Lisp
  side `with-python` resumes it after the GIL release.
- Buffers: the handle table can keep a stack buffer alive while Python holds a
  memoryview (one handle per object, counted).
- Every thread a fresh thread state comes from must go through `%call-with-python`
  (stack bounds for 3.14+). Python-made threads already have theirs.
- Tests: helpers `define-callback-helpers` / `define-proxy-helpers`; keep
  `threads-test` (`stop-python-is-final`) last in the .asd.

## P3: object model and zero-copy buffers (2026-12-10)

PR #10. Done:

- Object protocol (`src/protocol.lisp`): `py-funcall`, `py-apply` (list + plist / hash
  table kwargs), `py-item` + setf, `py-delete-item`, `py-length`, `py-contains`,
  `py-str`, `py-repr`, `py-hash`, `py-true-p`, `py-isinstance`, `py-type`, `py-dir`,
  `py-equal`, `py-compare` (one function, `:< :<= := :/= :> :>=`), `py-operator`
  (operator module) + `py+ py- py* py/ py// py% py** py-neg py-abs`. Subject = designator
  (as `py-attr`; non-strings are converted, so `%object-ref` now accepts any value);
  operands are values. `print-object` = repr cut at `*python-print-length*`, `?` on failure.
- Iteration: `py-iterator` (closure, `:close`), `do-python`. Early exit calls `close()`
  when the iterator has one (deterministic, PEP 533 style), then releases.
- Lisp → Python iteration: `lisp.Iterator` (subtype of lisp.Object, tp_iter /
  tp_iternext). Proxies iterate lazily (lists / vectors in place; hash tables: keys taken
  at iter(), converted lazily, size change → RuntimeError). `py-generator fn`. #6 closed.
- `with-python-context` / `call-with-python-context`: __exit__ with (None × 3), the
  Python exception, `lisp.LispError(condition)`, or `lisp.LispUnwind`; a true result
  suppresses errors (form → NIL), never non-local exits.
- Buffers (`src/buffers.lisp`): `py-buffer` (PyObject_GetBuffer, `py-buffer` cstruct,
  PyBUF_RECORDS_RO [+ WRITABLE]) → `stack-buffer:wrap-foreign`; shape / strides / format
  in a weak side table (`py-buffer-shape` / `-strides` / `-format`). Release:
  PyBuffer_Release under the GIL; on SBCL's finalizer thread queued (the release queue
  now takes functions too). `py-memoryview` → `lisp.Buffer` exporter (bf_getbuffer /
  bf_releasebuffer type slots) holding its own `buffer-slice`; freed by
  `%handle-released` when the exporter dies. Conditions `python-buffer-not-contiguous`
  (restart `copy-buffer`), `python-buffer-format-unsupported` (`use-octets`),
  `python-buffer-movable` (`copy-buffer`), `python-buffer-shape-mismatch`.
- Tests: `protocol-test`, `iteration-test`, `context-test`, `buffer-test` (stdlib +
  numpy). 424 assertions per run.

Evidence, local (macOS arm64, SBCL 2.6.11, one process each, sequential,
`PYTHON_BACKEND_CFFI_NUMPY=1`, numpy 2.5.5):

```
3.13:  All 1 test passed, 424 assertions; Python 3.13.18 (PYTHON-3.13)
3.14:  All 1 test passed, 424 assertions; Python 3.14.10 (PYTHON-3.14)
3.15:  All 1 test passed, 424 assertions; Python 3.15.2 (PYTHON-3.15)
3.14t: All 1 test passed, 424 assertions; Python 3.14.10 (PYTHON-3.14T)
3.15t: All 1 test passed, 424 assertions; Python 3.15.2 (PYTHON-3.15T)
```

CI, PR #10 head 2365036, run 48460399313, all 8 legs green, 424 assertions each,
numpy test run on every leg (none skipped):

```
ubuntu   3.13 / 3.14 / 3.15 / 3.14t / 3.15t
ubuntu   3.14 (three-OS leg)
macOS    3.14 (self-hosted arm64)
windows  3.14
```

First run 48459961777: every test passed; Windows failed in the final cleanup (numpy's
.pyd stays locked after finalize, so the venv can't be deleted). Cleanup now reports
instead of failing.

Deviations from the plan:

- Shape / strides are not slots of the stack buffer (buffer-protocol has none): a weak
  side table keyed by the buffer, read with `py-buffer-shape` / `-strides`. No
  buffer-protocol change was needed.
- `:lisp` buffers are refused (restart `copy-buffer`); no pinned dynamic-extent export
  (#11: a consumer can outlive the extent).
- Context managers: an error calls __exit__ when it leaves the body's handlers, before
  outer handlers (Python order, and suppression works under `handler-case`, Rove, …).
  A restart resuming the body afterwards leaves the context exited. Handler is on
  `error`, not `serious-condition`.
- `do-python` closes generators on early exit (Python's `for` does not); a kept-open
  generator needs `py-iterator` without `:close`.
- numpy is not in the fixture (the fixture venv installs offline). The numpy test
  installs it with `uv pip --only-binary` when `PYTHON_BACKEND_CFFI_NUMPY=1` (CI sets
  it; ~1 s locally, wheels exist for all five versions and three OSes), else skips.

Open: #11 (new); from P2: #7, #8; from P1: #3, #4.

## What P4 needs to know

- Calls: `py-apply` / `py-funcall` are the spread forms; `%call-designator` takes a
  keyword plist whose keys may be strings (`%keyword-name`).
- `%object-ref` accepts any designator (string = name, else converted).
- Iteration: `lisp.Iterator` wraps a step function `(values item more-p)` with a
  `user-p` flag (GIL released). An async iterator needs `am_anext` / `am_aiter` slots:
  add them as a new subtype in `%make-proxy-types`, same pattern.
- `call-with-python-context` is the template for `with-python-async-context`
  (`__aenter__` / `__aexit__` awaited instead of called); `%exit-arguments` builds the
  (type, value, traceback) triple for LispError / LispUnwind / python-error.
- Release queue items may be functions (run under the GIL by `%drain-releases`);
  `%finalizer-thread-p` tells when not to call Python.
- `%handle-released` (generic) runs when a handle's last proxy dies, from tp_dealloc:
  no Python calls there except nested `with-python` (GIL held).
- Rove keeps the values of forms inside `ok`: Python objects made only for a check hold
  references until the run ends. Bind and `py-release` them in lifetime tests.
- `PYTHON_BACKEND_CFFI_NUMPY=1` is set on every CI leg.

## P4: async (2026-12-10)

PR #12. Done:

- System `python-backend-cffi/async` (package `python-backend-cffi/async`, nick `py-async`),
  `src/async/`: depends on the core, event-protocol >= 0.7.0 (`event-protocol/promises`),
  cl-stack-executors >= 0.2.0, blackbird. The core gained no event-loop dependency, only
  `*stop-python-hooks*` (run first by `stop-python`) and `%call-with-context` (shared by
  `with` / `async with`; `%exit-result` returns `__exit__`'s raw result).
- Loop (`loop.lisp`): Python module `lisp.aio` made on first use (source in
  `*helper-source*`): `Runner` (owned: `threading.Thread` `lisp-asyncio` running
  `run_forever`; or a caller's loop), `submit`, `would_block`, `lisp_future`, `settle`,
  `async_function`, classes `lisp.Promise`, `lisp.AsyncIterator`, `lisp.LispTimeoutError`.
  `asyncio-loop`, `use-asyncio-loop`, `stop-asyncio-loop`, `*stop-timeout*` (5 s).
  Stop hook: cancel pending tasks (wait `*stop-timeout*`), `shutdown_asyncgens`,
  `shutdown_default_executor`, stop, join, close; then the own executor shuts down
  (`:wait nil :cancel-futures t`). `pa::*last-stop*` = (cancelled joined).
- Python → Lisp (`promise.lisp`): `(py-promise aw &key loop backend token)` → `make-promise`
  promise; `submit` = `run_coroutine_threadsafe` on the awaitable's loop (an asyncio Future's
  own loop, else ours; concurrent Futures as they are); done callback (a Lisp callable, asyncio
  thread) reads `cf.result()` with the caller's `*convert*`. `cancel-promise` → `cf.cancel()`.
  Python cancel → `python-task-cancelled`, token cancelled (`request-cancel-on-loop` with
  `:loop`). `(py-await aw &key timeout)` = `wait-promise`; timeout cancels the task;
  `py-await-on-loop-thread` when the current thread runs the target loop
  (`asyncio._get_running_loop()`). A Lisp promise is waited on directly.
- Lisp → Python (`awaitable.lisp`): every Lisp result travels in a `concurrent.futures.Future`
  settled from any Lisp thread, wrapped as `lisp.Promise` (`__await__` = `asyncio.wrap_future`:
  any running loop). `py-awaitable` (generic: Blackbird promise via `on-settled`, executor
  future via `future-add-done-callback`), and `lisp-to-python` methods for both.
  `(py-async-function fn &key name doc executor loop backend)`: `async def` calling
  `start(*args, **kwargs)` (a Lisp callable) that submits the body to `*async-executor*`
  (default: own 16-thread pool) with `*cancel-token*` bound. Python cancel → token cancelled,
  queued body dropped (`future-cancel`).
- Errors: condition → `lisp.LispError` (await-timeout → `lisp.LispTimeoutError`, also a
  `TimeoutError`; `python-error` → its own exception; `event-canceled` → `cancel()`); back
  through `py-await` the core's `%fetch-python-error` re-signals the original (`eq`).
- Iteration / context (`iteration.lisp`): `py-async-iterator` (closure, `:close` awaits
  `aclose()`), `do-python-async`, `py-async-generator` (Python-side `lisp.AsyncIterator`, step
  = a `py-async-function`), `with-python-async-context` / `call-with-python-async-context`.
- Conditions: `python-task-cancelled` (`event-canceled` + `python-backend-error`),
  `py-await-on-loop-thread`, `asyncio-loop-error`.
- Tests: one test system, file order = core, `tests/async/` (package
  `python-backend-cffi/async/tests`), `tests/final-test.lisp` (stop-python, checks the loop
  stop). 22 async tests, 98 assertions; every wait has a timeout. Real stack backend:
  `event-backend-libuv` (gather of 100 promises, task group cancelling Python siblings).

Stack change: event-protocol 0.7.0 `on-settled` (thread-safe non-blocking observer of a
`make-promise` promise; others via `wake-call` on `:loop`). egao1980/event-protocol#42,
CI 48462654710 green (3 OS + ECL), publish run 48463643790, `cl-repo info
event-protocol:0.7.0` confirmed.

Evidence, local (macOS arm64, SBCL 2.6.11, one process each, sequential,
`PYTHON_BACKEND_CFFI_NUMPY=1`): core 416 + async 98 + final 12 assertions, all green.

```
3.13:  All 3 tests passed; Python 3.13.18 (PYTHON-3.13)
3.14:  All 3 tests passed; Python 3.14.10 (PYTHON-3.14)
3.15:  All 3 tests passed; Python 3.15.2 (PYTHON-3.15)
3.14t: All 3 tests passed; Python 3.14.10 (PYTHON-3.14T)
3.15t: All 3 tests passed; Python 3.15.2 (PYTHON-3.15T)
```

Repeat runs, local: 3.14t × 3 and 3.13 × 3 more, all green (no flakes). Timings on every
run: gather of 100 × 0.2 s sleeps 0.20–0.24 s (Python side and Lisp side); 8 blocking 0.2 s
bodies in parallel 0.20 s.

CI, PR #12 head (run 48464862139), all 8 legs green, 526 assertions each, async + final
suites run on every leg:

```
ubuntu   3.13 / 3.14 / 3.15 / 3.14t / 3.15t
ubuntu   3.14 (three-OS leg)
macOS    3.14 (self-hosted arm64)
windows  3.14 (libuv + asyncio echo server pass on Windows too)
```

Failed first: runs 48464097959, 48464439301 — CI resolved only 15 packages (none of the
async deps), so event-protocol came from the client's tree (0.5.0). Cause: the primary named
the test systems through `(test-op (load-op …))`; CI's install doesn't follow that
(cl-repository#398). Fix: one test system named by `(test-op (test-op …))`.
`client-tree: install` added to the workflow on the way (harmless; did not fix it alone).

Deviations from the plan:

- Python awaitables of Lisp work are `lisp.Promise` over a `concurrent.futures.Future`
  (`asyncio.wrap_future` at await time), not an `asyncio.Future` on the backend loop: works
  from any loop with no loop affinity, and settling is thread-safe without
  `call_soon_threadsafe`. `isinstance(x, asyncio.Future)` is false; `await`, `gather`,
  `wait_for` work.
- Lisp generators → Python: a Python-side `lisp.AsyncIterator` class (step = a Lisp
  coroutine function), not `am_aiter` / `am_anext` slots: the step must run on an executor
  and be awaited, which a C slot can't express without an awaitable type of its own.
- `define-python-async-function`: not built (needs a load-time story): #13.
- Tests folded into one system (Python starts once per process; CI's resolver, #398).
- `py-await :timeout` also cancels the task (as `asyncio.wait_for`).
- No `:asyncio-loop` per call: one default loop (ours or `use-asyncio-loop`'s); an asyncio
  Future runs on its own loop anyway.
- A promise's first value only goes to Python.

Open: #13, #14 (nesting bounded by the pool size); cl-repository#398; from P3: #11; P2: #7,
#8; P1: #3, #4. asdf-python 0.4.0 is published now (#4 can proceed; the lock picks 0.4.0).

## What P5 needs to know

- Async is a separate system; P5 module wrappers stay in the core. A wrapped `async def`
  returns a coroutine (`python-object`): callers `py-await` it, nothing else needed. If P5
  wants async-aware wrappers (`define-python-module` emitting `py-await` calls), make that
  optional and in the async system (or a `/async` sub-feature), not a core dependency.
- Subclassing from Lisp (P5 item 2): an `async def` method implemented in Lisp is
  `py-async-function`'s result put in the class dict (it is a plain Python function, so it
  binds as a method; self arrives as the first argument).
- `lisp-to-python` has methods for `blackbird:promise` and `cl-stack-executors:future`
  once the async system is loaded; `py-proxy` still proxies them.
- New tests: add files to the core part of `python-backend-cffi/tests` before `tests/async/`;
  `final-test.lisp` must stay the last component. Helpers: `with-python-test`; async ones in
  `tests/async/package.lisp` (`with-async-test`, `wait-for`, `flag`).
- `*stop-python-hooks*` exists for anything else that must run before finalize.
- `lisp.aio` is the place for Python-side helper code (one source string, exec'd on first use).

## P5: modules and classes (2026-12-10)

PR #15. Done:

- `define-python-module` (`src/modules.lisp`): `(define-python-module module &key package only
  except prefix reload submodules functions)`, options literal. Package made when missing (uses no
  package), symbols exported, inherited names shadowed. Functions: compiled `named-lambda` per
  callable, arglist from `inspect.signature` (no default → required; default / keyword-only →
  `&key`; positional-only default → `&optional`; `**kwargs` → `&allow-other-keys`; `*args`, no
  signature, or `&optional` + `&key` → `(req… &rest args)` read as `py-call`). Keywords go back by
  their Python names (`:max-items` → `maxItems`). Classes: constructor. Other values: accessor of
  no arguments, read live. Docstring = qualified signature + `__doc__` (+ a coroutine / async
  generator note). Names: `python-name-to-lisp` (kebab-case); a kebab collision keeps the exact
  Python name. Submodules: a list, or `t` (pkgutil, one level), package `PKG.SUB`.
- Load-time design: the expansion is `(eval-when (:compile-toplevel :load-toplevel :execute)
  (%define-python-module '<options>))`. No Python at macroexpansion; the fasl holds only options.
  The call makes the package and compiled `:functions` stubs (dynamic: look the attribute up, call
  it), then `call-when-python-runs` introspects now if Python runs, else at `start-python`.
  Introspection again (reload) redefines through `(setf fdefinition)`: no warnings; names gone are
  fmakunbound.
- `call-when-python-runs key fn` (core, `src/eval.lisp`): keyed registry, run in order at the end
  of `%start`; each run under a `continue` restart (skip).
- `python-module-not-found` (module, venv, cause); restarts `install-python-package` (&optional
  requirement → `asdf-python:install-requirements` into the running venv, then
  `importlib.invalidate_caches`, import again), `retry`, `continue`. Only a ModuleNotFoundError
  naming the module (or a parent) maps; a missing dependency inside stays a `python-error`.
- Classes (`src/classes.lisp`): `py-make-class name bases &key methods attributes doc metaclass
  module` (`types.new_class` in `lisp.interop`; methods `(name callable &key kind setter)`, kinds
  `:method :static :class :property :abstract`; Lisp functions wrapped in a Python function so they
  bind; `__init__`'s value dropped; NIL from comparisons / `__bool__` / `__contains__` → False).
  `define-python-class name (bases…) items…` (sugar; class made via `call-when-python-runs`,
  constructor function `name`, `find-python-class`), `py-super class self`.
  `python-class-undefined`.
- Helper module `lisp.interop` (introspection + make_class), made once per interpreter.
- #4: libpython from `asdf-python:venv-python-info` (`venv-build-info`); our probe
  (`python-build-info`: also `LIBPL`, every candidate) is the fallback when `:libpython` is NIL.
  Never needed on the 8 legs. Dependency `(:version "asdf-python" "0.4.0")`.
- #7: `lisp.eval / function / symbol_value(…, package=None)`, `*lisp-module-package*`
  ("CL-USER"); `lisp.function` takes `(setf name)`; bad package / name → ValueError / TypeError.
- #13: `py-async:define-python-async-function (name &key python-name module) lambda-list body`:
  a defun plus `module.python_name` (default `__main__`) as a `py-async-function` calling the
  current definition, installed through `call-when-python-runs`.
- Fixture wheel: `pyb-demo` gained functions of every parameter shape, a class, an `async def`,
  a submodule; `pyb-extra` is built but not installed (the install-restart test installs it).
- Tests: `tests/module-test.lisp`, `tests/class-test.lisp` (core, before `threads-test`),
  `tests/async/module-test.lisp`. The top-level `define-python-module` / `define-python-class` /
  `define-python-async-function` forms in them load before Python starts (deferred path; on
  repeat runs the test fasls load from the cache in a fresh image). `module-fasl-reuse`:
  compile-file while Python runs, load the fasl twice, no warnings (besides the file's own defun
  redefinition, SBCL's usual style warning). numpy: whole module wrapped.

Evidence, local (macOS arm64, SBCL 2.6.11, one process each, sequential,
`PYTHON_BACKEND_CFFI_NUMPY=1`), all 3 suites green, 650 passed checks per run:

```
3.13:  All 3 tests passed; Python 3.13.18 (PYTHON-3.13);  numpy: 479 wrappers in 0.83 s
3.14:  All 3 tests passed; Python 3.14.10 (PYTHON-3.14);  numpy: 479 wrappers in 0.78 s
3.15:  All 3 tests passed; Python 3.15.2 (PYTHON-3.15);   numpy: 479 wrappers in 0.81 s
3.14t: All 3 tests passed; Python 3.14.10 (PYTHON-3.14T); numpy: 479 wrappers in 1.89 s
3.15t: All 3 tests passed; Python 3.15.2 (PYTHON-3.15T);  numpy: 479 wrappers in 1.96 s
```

CI, PR #15 commit f6c1ec2, run 48468484614, all 8 legs green (numpy wrapped on each):

```
ubuntu   3.13 / 3.14 / 3.15 / 3.14t / 3.15t   numpy 481 wrappers, 0.86–1.45 s
ubuntu   3.14 (three-OS leg)
macOS    3.14 (self-hosted arm64)             479 wrappers, 0.92 s
windows  3.14 (python314.dll)                 479 wrappers, 1.45 s; install restart works
```

Deviations from the plan:

- Constants are accessor functions (`(np:pi)`), not symbol macros: read live, work with `funcall`
  / `#'`, and need no symbol at compile time beyond `:functions`.
- Python parameters with a default are `&key` only: `(count :start 5)`, not `(count 5)`
  (positional-only defaults stay `&optional`). Mixing `&optional` and `&key` would style-warn.
- Classes use `types.new_class`, not `type(name, bases, dict)`: picks the bases' metaclass
  (abc.ABC) and runs `__init_subclass__` the same way.
- Wrappers are compiled at definition (`compile nil`) for real arglists; stubs too (SBCL keeps a
  closure's docstring by name, which would shadow the introspected one).
- Introspection also runs at compile time when the compiling image has Python running, so a
  later form of the same file can name any wrapper. The fasl still holds only options.
- Optional async-aware wrappers not built: #16.

Open: #16 (new); from P4: #14, cl-repository#398; P3: #11; P2: #8; P1: #3.
Closed by PR #15: #4, #7, #13.

## What P6 needs to know

- Version is still 0.0.1 (P5 did not bump). Dependencies: asdf-python 0.4.0 now.
- New core exports: `define-python-module`, `python-name-to-lisp`, `call-when-python-runs`,
  `install-python-package`, `retry`, `py-make-class`, `define-python-class`, `find-python-class`,
  `py-super`, `venv-build-info`, `*lisp-module-package*`, conditions `python-module-not-found`,
  `python-class-undefined`. Async: `define-python-async-function`. Decide before 0.1.0 whether the
  exported restart name `retry` is too generic (conflicts for packages that `:use` this and another
  package exporting `retry`).
- README has "Modules as packages" and "Python classes from Lisp"; the P6 rewrite should keep the
  arglist table (keyword-only use of defaulted parameters surprises py4cl2 users less than it
  surprises plain Python users) and the load-time trade-off paragraph.
- Interop table rows: modules → Lisp packages (done), Lisp subclasses of Python classes (done),
  async methods (done via `py-async-function`), async-aware module wrappers (gap, #16), Lisp CLOS
  classes seen as Python classes (gap: proxies only, no CLOS → Python type mapping).
- `define-python-module` in a library: name the called functions in `:functions`, or callers
  compiled before Python starts get reader errors. Document in the release README example.
- Wrapping numpy costs ~1 s at each start (1.9 s on free-threaded builds locally): no cache by
  design (fasls carry no module contents). A cache keyed by module version could be a later issue.

## P6: release (2026-12-10)

PRs #19 (0.1.0) and #20 (0.1.1). Done:

- API review: the import restart is `asdf:retry` (workspace rule; `retry` no longer exported).
  `lisp-value-not-convertible` removed (nothing signals it since P2). Other names match
  asdf-python and python-backend-py4cl2 (`python-running-elsewhere` + `running` / `wanted`,
  `restart-python`, `continue`). Every export documented: test `exports-documented` checks
  docstrings (condition readers count through their documented condition). Undocumented
  low-level exports got a README table.
- Non-SBCL or another CPU: `src/package.lisp` stops at load with "python-backend-cffi needs
  SBCL on x86-64 or arm64; this is ECL arm64." (checked with ECL).
- README rewritten as one document (example first, interop table, limits, low level).
  `tests/readme-test.lisp` and `tests/async/readme-test.lisp` run its examples;
  `readme-asd-example` evaluates the README's `.asd` form.
- `.asd`: `:properties (:cl-repo (:provides ("python-backend-cffi" "python-backend-cffi/async")))`.
- 0.1.0 published, then 0.1.1: the consumer smoke test failed at `defsystem` because the
  README example (unchanged since P1) named both components `"python"` (ASDF: "multiple
  components are given same name"). Fixed the example, added `readme-asd-example`, bumped.

Evidence, local (macOS arm64, SBCL 2.6.11, one process each, sequential,
`PYTHON_BACKEND_CFFI_NUMPY=1`), 0.1.1 tree, 4 suites, 690 passed checks, no skips:

```
3.13:  All 4 tests passed; Python 3.13.18 (PYTHON-3.13)
3.14:  All 4 tests passed; Python 3.14.10 (PYTHON-3.14)
3.15:  All 4 tests passed; Python 3.15.2 (PYTHON-3.15)
3.14t: All 4 tests passed; Python 3.14.10 (PYTHON-3.14T)
3.15t: All 4 tests passed; Python 3.15.2 (PYTHON-3.15T)
```

CI, all 8 legs green (ubuntu × 3.13 / 3.14 / 3.15 / 3.14t / 3.15t, ubuntu / macOS self-hosted /
windows on 3.14; README tests and numpy ran on every leg): PR #19 run 48470780805, PR #20 run
48471730673.

Publish: 0.1.0 run 48471153204, 0.1.1 run 48472080007.

```
$ cl-repo info python-backend-cffi:0.1.1
Image Index for egao1980/cl-systems/python-backend-cffi:0.1.1
  org.opencontainers.image.version: 0.1.1
  dev.common-lisp.system.provides: python-backend-cffi,python-backend-cffi/async
```

Consumer smoke (scratch dir outside the workspace; `pbc-smoke.asd` with
`:python-requirements` numpy + `:cffi-python`, depends on `python-backend-cffi/async`;
`cl-repo test`, registry only; lock: python-backend-cffi 0.1.1, event-protocol 0.7.0,
cl-stack-executors 0.2.0, blackbird 0.5.2):

```
Installed python-backend-cffi 0.1.1 to ~/.local/share/cl-repository/systems/python-backend-cffi/0.1.1/
python-backend-cffi 0.1.1, Python 3.15.2 (PYTHON-3.15)
from ~/.local/share/cl-repository/systems/python-backend-cffi/0.1.1/
call math.sqrt(16): 4.0d0 ok
callback map(lambda): (10 20 30) ok
numpy sum after a Lisp write: 25.0d0 ok
numpy fill seen by Lisp: 2.0d0 ok
py-await slow_add(1, 2): 3 ok
smoke: all ok
```

cl-workspace `repos.manifest`: egao1980/cl-workspace#203 (merged).

Deviations from the plan:

- Released as 0.1.1 (0.1.0 is published too; its README `.asd` example is wrong).
- `asdf:retry` here; asdf-python uses `asdf:retry` too since 0.4.2 (asdf-python#10, closed).

Open: #3 (free-threaded Windows CI), #8 (SBCL internals recheck), #11 (pinned `:lisp`
buffers), #14 (async nesting bounded by the pool), #16 (async-aware module wrappers),
#17 (new: CLOS classes as Python types), #18 (new: cache module introspection);
cl-repository#398.

## What D1 (docs) needs

- `python-backend-cffi` 0.1.1 (`ghcr.io/egao1980/cl-systems/python-backend-cffi:0.1.1`):
  CPython embedded in SBCL through CFFI only; no C compiler, no shim. Interpreter from uv via
  asdf-python (`:python-requirements` + `:cffi-python` in the `.asd`; `:python-version`).
- Python 3.13, 3.14, 3.15 and free-threaded 3.14t / 3.15t; Linux, macOS, Windows (3.14 tested).
- Calls: `py-call`, `py-eval`, `py-exec`, `py-attr`, `py-method`, object protocol (`py-item`,
  `py+`, …), `do-python`, `with-python-context`.
- Python → Lisp: Lisp functions as callables from any thread, `py-proxy`, the `lisp` module;
  errors map both ways (`eq` condition back), non-local exits cross Python frames.
- Zero-copy arrays both ways through buffer-protocol (`py-buffer`, `py-memoryview`), numpy tested.
- Async system `python-backend-cffi/async`: `py-await`, `py-promise` on event-protocol promises,
  `py-async-function`, async iteration / `async with`.
- Modules as Lisp packages (`define-python-module`), Python classes in Lisp (`define-python-class`).
- Limits: SBCL x86-64 / arm64 only; one interpreter per image, `stop-python` final; numpy
  wrapping ~1 s per start; sibling `python-backend-py4cl2` covers other Lisps (subprocess).

## Lane CLOS: CLOS classes as Python types (#17, 2026-12-10)

- `py-export-class` (src/clos-types.lisp): one Python type per exported
  standard class, a subtype of `lisp.Object` made by `py-make-class`
  (`__slots__ = ()`, `__new__` → `make-instance`, `__lisp_class__`).
- Bases: nearest exported classes in the precedence list; C3 refusal →
  `python-type-mro-conflict`. A class dependent (`sb-mop:add-dependent` on
  each class in the list) resets `__bases__` after a `defclass`.
- `%proxy-type-p` also takes subtypes of `lisp.Object` (`PyType_IsSubtype`,
  only once a type was exported). Getattr / setattr of instances of exported
  classes go through readers / writers; other names → generic lookup.
- Python subclasses: weakref (`PyWeakref_NewRef`) per CLOS object, so the
  same Python object goes back while Python holds it.
- New C symbols (lazy, stable ABI): `PyObject_GenericSetAttr`,
  `PyType_IsSubtype`, `PyWeakref_NewRef`. No version-specific code.
- Tests: tests/clos-type-test.lisp (README example included).

## Lane CACHE+CI: #3, #8, #18 (2026-12-10)

- #3: CI leg `windows-free-threaded` (3.14t, `python314t.dll`): green first run, no library change.
- #8: `tests/unwind-test.lisp` runs throw / return-from (1, 2, 3, 40 values) / go / restart
  through a fake callback boundary, no Python. Each check names the SBCL version; a lost capture
  fails with a hint to recheck `assem-rtns.lisp`, `%continue-unwind`, `%unwind`.
- #8: CI leg `newest-sbcl`: the newest `roswell/sbcl_bin` release, looked up per run (2.6.11
  today), installed on the VM (`ci-image: ""`: ci-base carries the pinned 2.6.7). Green on
  2.6.11 x86-64; local 2.6.11 arm64 green too.
- #18: module cache. Measured first: numpy's `describe` is ~14 ms; compiling its ~480 wrappers
  is ~0.25 s. So the cache holds the compiled wrappers: one fasl per package, options, module
  files and versions (`__version__`, dist version, mtimes and sizes of the module's files),
  Python build, library and SBCL version, in `<venv>/.asdf-python/python-backend-cffi/modules/`
  (no venv: the user cache dir). Fasls of user code still carry no module contents.
- The cache fasl's first form checks the key; a stale, corrupt or unreadable file is deleted and
  introspection runs live, then writes a new one. `:reload` skips it, and so does a module with
  no file that is not built in (made at run time). Off: `*module-cache*` nil or `:cache nil`;
  `*module-cache*` may also name a directory. The key holds every spec key, so async wrappers
  (`:coroutine-result`, `:timeout`) cache too.
- numpy, Apple M-series, 3.14 and 3.14t alike: live 0.25–0.30 s; cache miss (live + write)
  0.32 s; new process from the cache 0.01 s. Fasl ~1.5 MB. CI (new process, live → cache):
  Linux 3.14 0.92 → 0.01 s, Linux 3.14t 0.96 → 0.01 s, Windows 3.14 0.72 → 0.02 s,
  Windows 3.14t 1.28 → 0.03 s, macOS 0.30 → 0.01 s.
- Tests (tests/module-cache-test.lisp, counters in `py::*module-cache-stats*`): hit, miss,
  changed module, corrupt file, both off switches, another directory, and a new SBCL process
  (same ASDF source registry and output translations as the test image) that loads the cache.

## ASYNC lane: growing pool, async module wrappers (2026-12-10)

#14, nesting bounded by the pool:

- New `src/async/pool.lisp`: the default executor of Lisp async bodies is now the
  backend's own pool (it replaces the fixed `cl-stack-executors` thread pool).
- `py-await` (and `call-blocking`) mark a pool thread as blocked; a queued body then gets a
  new thread when fewer than `*async-workers*` (16) are busy and unblocked.
- Cap: `*async-max-workers*` (256) threads. Extra threads exit after `*async-keep-alive*`
  (30 s) idle. All three read when the pool is made.
- An executor in `*async-executor*` is used as before and does not grow.
- Compensation belongs in cl-stack-executors: egao1980/cl-stack-executors#4.
- Tests `tests/async/pool-test.lisp`: 6 levels on a 2-worker pool, peak ≤ cap, shrinks
  back to 2; 20 levels on the default pool; cap 3 holds (the outer wait times out); flat
  load stays at 2 threads; a queued job cancelled never runs.

#16, async-aware module wrappers:

- `py-async:define-python-async-module`: `define-python-module` options plus
  `:coroutines :await | :promise | :coroutine` and `:timeout`.
- Core seam only (no async dependency): spec keys `:coroutine-result` (a function name,
  called with the raw coroutine and the spec) and `:coroutine-doc`; `%module-spec` builds
  the spec for both macros; submodules inherit extension keys.
- Tests in `tests/async/module-test.lisp` and `tests/async/readme-test.lisp`.

## BUFFERS: pinned `:lisp` views, #11 (2026-12-10)

- `with-python-view (mv buffer &key shape)` / `call-with-python-view`: a memoryview for the
  body only, any buffer kind. `:lisp` vectors are pinned with `sb-sys:with-pinned-objects`
  for the body.
- Exit: `mv.release()` (a `BufferError` from exports made off `mv` is ignored), then the
  exporter is revoked under its lock: new exports raise `BufferError`.
- Exports still alive at exit (numpy array, `mv[1:]`) can't be revoked: numpy keeps the raw
  pointer. A "python view pin" thread enters `with-pinned-objects` on the vector and waits
  until the exporter's view count is 0 (notified from `bf_releasebuffer`). Warning
  `python-view-escaped`; `python-view-pins` counts such threads.
- Why that is safe: SBCL's GC pins objects in every thread's pinned extent (conservative
  stack on x86-64, `*pinned-objects*` per thread on arm64), so the vector never moves while
  any Python export exists. Checked: an unpinned 6-double vector moves on `(gc :full t)`;
  pinned, its address and numpy's pointer stay put.
- View count and revocation share a lock per export (free-threaded builds export from
  several threads).
- `py-memoryview` still refuses `:lisp` (`python-buffer-movable`, message names
  `with-python-view`).
- Tests: `tests/view-test.lisp` (both ways, full GC in the scope, escaped memoryview →
  `ValueError`, revoked exporter → `BufferError`, escaped slice / numpy array kept pinned
  through a full GC then released), `readme-pinned-view`.

## Release 0.2.0 (2026-12-10)

Lanes merged since 0.1.2: #25 (CI legs, unwind self-test), #26 (pinned views), #27 (CLOS types),
#28 (async pool, async module wrappers), #30 (module cache).

Consistency pass:

- README: Async moved after the module and class sections (it uses `define-python-module`);
  cache numbers in one table, matching the CI numbers above; Limits and the cache table agree
  (0.3 s Apple, ~1 s GitHub runners live; 0.01–0.03 s cached); a merge-joined line rewrapped.
- Conditions table: `python-view-escaped` (a warning, so not a `python-backend-error`), slots of
  the async conditions, a line on reader names.
- `.asd`: every file listed; new core tests before `tests/async/`, `final-test` last; `:provides`
  both systems. asdf-python stays 0.4.1 (0.4.2 only renames asdf-python's own restart; nothing
  here uses it); buffer-protocol 0.2.0 has every symbol used.

Lane interactions (`tests/async/interaction-test.lisp`, 3 tests, 20 checks):

- An exported CLOS type whose slot holds a `:lisp` buffer; its methods open `with-python-view`
  from Python callbacks: full GC inside, a nested view of the same vector, 16 calls from 4 Python
  threads, numpy in the method; the buffer slot crosses back `eq`; nothing escapes or stays pinned.
- `define-python-async-module` `:coroutines :promise`: the second definition comes from the cache
  and still returns promises; awaited 4 levels deep on a 2-worker pool, which grows.
- Exported instances made in async bodies reach Python as their type and come back `eq`, also
  3 levels deep; a Lisp promise of an instance awaited in Python.
- Nothing broke on any version.

Local matrix (macOS arm64, SBCL 2.6.11, one process each, sequential,
`PYTHON_BACKEND_CFFI_NUMPY=1`), 894 passed checks, no skips:

```
3.13:  All 4 tests passed; Python 3.13.18 (PYTHON-3.13)
3.14:  All 4 tests passed; Python 3.14.10 (PYTHON-3.14)
3.15:  All 4 tests passed; Python 3.15.2 (PYTHON-3.15)
3.14t: All 4 tests passed; Python 3.14.10 (PYTHON-3.14T)
3.15t: All 4 tests passed; Python 3.15.2 (PYTHON-3.15T)
```

CI, PR #31 (merged, 9804df6), run 48524757873: all 10 test legs green (ubuntu × 3.13 / 3.14 / 3.15 /
3.14t / 3.15t; ubuntu / macOS self-hosted / windows on 3.14; windows 3.14t; newest SBCL).

Publish run 48525207324:

```
$ cl-repo info python-backend-cffi:0.2.0
Image Index for egao1980/cl-systems/python-backend-cffi:0.2.0
  org.opencontainers.image.version: 0.2.0
  dev.common-lisp.system.provides: python-backend-cffi,python-backend-cffi/async
```

Consumer smoke (scratch dir outside the workspace; `pbc-smoke.asd` with `:python-requirements`
numpy + `:cffi-python`, depends on `python-backend-cffi/async`; `cl-repo test`, registry only;
lock: python-backend-cffi 0.2.0, asdf-python 0.4.2, event-protocol 0.7.0, cl-stack-executors
0.2.0, blackbird 0.5.2, buffer-protocol 0.2.0). First start in the venv:
`numpy wrapped in 0.92 s; cache HIT 0, MISS 1`. Second start:

```
python-backend-cffi 0.2.0, Python 3.15.2 (PYTHON-3.15)
from ~/.local/share/cl-repository/systems/python-backend-cffi/0.2.0/
Counter from Python: ("Counter" 42) ok
back as the CLOS object: PBC-SMOKE::COUNTER ok
numpy over with-python-view: 8.0d0 ok
Lisp sees numpy's write: 2.0d0 ok
pins left: 0 ok
await 20 levels deep (pool of 16): 3 ok
numpy wrapped in 0.02 s; cache HIT 1, MISS 0, STALE 0, WRITE-FAILED 0
numpy via the wrapper: 6 ok
smoke: all ok
```

- `np.sum` returns `np.int64`, a `python-object` (only exact builtin types convert); the smoke
  calls `int` on it.
- First `cl-repo test` with no lock and 0.1.2 installed failed: the image loaded 0.1.2's fasls,
  then compiled 0.2.0 (struct layout clash). Second run passes. Client bug:
  egao1980/cl-repository#400.

## What D1 (docs) needs, 0.2.0

As for 0.1.1 above, plus:

- `python-backend-cffi` 0.2.0 (`ghcr.io/egao1980/cl-systems/python-backend-cffi:0.2.0`).
- CLOS classes as Python types: `py-export-class` (`from lisp.types import Account`).
- Pinned views: `with-python-view` shows a `:lisp` vector to Python for a scope.
- Async: the pool grows for nested awaits (`*async-max-workers*` 256), `call-blocking`,
  `define-python-async-module` (`:await`, `:promise`, `:coroutine`).
- Module cache: numpy wrapped in 0.01–0.03 s on later starts (0.3 s Apple, ~1 s GitHub runners
  live); `*module-cache*`.
- CI: 10 legs, adds Windows 3.14t and the newest SBCL.
- Limits: SBCL x86-64 / arm64 only; one interpreter per image, `stop-python` final.

## R0: core and host protocol, 0.3.0 (2026-12-10)

Contract: cl-workspace `docs/PYTHON-PORTABILITY-PLAN-2026-12-10.md` (phase R0).

Done:

- Systems: `python-backend-cffi/core` (portable code, no `sb-` symbol, no `#+sbcl`),
  `python-backend-cffi/sbcl` (`src/hosts/sbcl.lisp`), `python-backend-cffi/no-host`
  (`src/hosts/none.lisp`: the "needs SBCL" error). Umbrella `python-backend-cffi` =
  `:feature` deps: no-host first on other Lisps (stops before the core loads), else core +
  sbcl. `:provides` lists all five systems. `/async` and `/tests` depend on the umbrella.
- Host protocol, `src/host.lisp` (docstrings are the spec), class `python-host` = null host,
  `*host*`, `(host-capabilities)`:
  - `host-call-with-foreign-float-traps`: traps around every call (default float-features)
  - `host-call-with-lisp-float-traps`: Lisp's traps in a callback (default none)
  - `host-thread-stack-bounds`: stack CPython may use, guard zones taken off (default nil);
    passed to `set-thread-stack-limits` for a Lisp thread's first call and a foreign
    thread's first callback
  - `host-attach-callback-thread` / `host-detach-callback-thread`: a foreign thread's first
    callback attaches (→ T), the core arms a `threading.local` sentinel (lisp.interop
    `arm_thread_detach`) whose `__del__` calls detach as Python ends the thread
  - `host-make-thread`: core threads (default bt2, `:trap-conditions nil`)
  - `host-finalizer-thread-p` (default nil)
  - `host-call-stopping-exits` / `host-exit-live-p` / `host-resume-exit`: exits at the
    callback boundary, → value, outcome (`nil` / `:exit` state / `:error` condition for a
    host-level failure), datum; no stack-walk assumption (ABCL: catch and rethrow the
    Java `ControlTransfer`). Core keeps `pending-exit` (state + resumed) and
    `resume-exit`; default drops the exit → `lisp-exit-lost`
  - `host-call-with-pinned-vector`: pinned data pointer (default `host-unsupported`)
  - `host-foreign-symbol-pointer`: every libpython symbol (default CFFI)
  - `host-callback-definition` (macro-time) + `host-callback-pointer` (entry point);
    `*python-callbacks*` lists (name return-type arg-types) of every callback
  - `host-function-name` (default `function-lambda-expression`)
  - `host-compile`: module wrappers (SBCL muffles compiler notes)
  - capabilities `:exact-exits :pinned-views :stable-lisp-buffers :foreign-thread-callbacks`
- Moved: `src/unwind.lisp` → `src/hosts/sbcl.lisp` (as methods; PCL's walker refuses
  `%within-cleanup` / `%primitive` inside `defmethod`, so plain functions behind them);
  `gil.lisp` stack bounds, float traps, finalizer thread; `buffers.lisp` pinning;
  `callbacks.lisp` `%fun-name`; `modules.lisp` compiler notes.
- Portability fixes: `closer-mop` for the MOP; `%named-lambda` (flet) for
  `sb-int:named-lambda`; `%variable-name-taken-p` (constantp / boundp / symbol macro) for
  `sb-int:info`; `%make-shared-hash-table` for `:synchronized` / `:weakness` (CCL refused
  the keyword); release queue lock-free (`atomics:cas` on the special, SBCL = `sb-ext:cas`),
  closes #32; pin and pool threads through `host-make-thread`.
- Buffers: `:pinned-views` → as before; `:stable-lisp-buffers` → no pin, `py-memoryview`
  takes `:lisp` (the export keeps the vector); neither → `python-buffer-movable`, restart
  `copy-buffer` in `with-python-view` too.
- Tests: capability gates (`with-capabilities`, `with-any-capability`: explicit skip with
  the host name and what is missing) on exits, Python-thread callbacks, pinned views,
  `py-memoryview` refusal, `unwind-test` (now on `host-call-stopping-exits`).
  New `host-test`: core sources have no `sb-…:` / `#±sbcl`; SBCL host capabilities;
  #32 (a finalizer's push while the release lock is held: 0.2.0 = recursive lock error;
  a push during a drain; 8 threads × 1000 pushes vs a draining thread); a core thread
  survives a signalled condition and a `compile`; null host smoke (callbacks, errors, a
  throw → `lisp-exit-lost` with the cleanup run and Python seeing `LispUnwind`,
  `:lisp` buffers refused, `copy-buffer`, a gate skipping); a host that attaches Python's
  threads gets one detach per thread (4 threads); a host failure at the boundary
  (`:error`) → `LispError` in Python, the same condition (`eq`) in Lisp.
- `docs/spikes/{ccl,ecl,abcl}/`: the S1–S3 experiments and results.

Deviations:

- SBCL reports three capabilities: `:exact-exits :pinned-views :foreign-thread-callbacks`.
  `:stable-lisp-buffers` would be false (SBCL's GC moves vectors), so the test asserts the
  three and the absence of the fourth.
- Some test helpers stay SBCL-only (not core): `module-test` (`%fun-lambda-list`,
  `redefinition-with-defun`), `module-cache-test` (child SBCL). R2/R3 gate or port them.
- Wrapper functions are named `(flet name)` on SBCL now (was `name`), from `%named-lambda`.
- Mid-phase the ABCL spike landed: added `host-attach-callback-thread` /
  `host-detach-callback-thread`, the `:error` outcome of `host-call-stopping-exits`, and
  guard-zone wording for stack bounds, with tests (custom hosts in `host-test`).

Issues: closed #32; filed #35 (ABCL CAS). Related: buffer-protocol#4 (ABCL `:static`).

Evidence:
Local, macOS arm64, SBCL 2.6.11, `PYTHON_BACKEND_CFFI_NUMPY=1`, one process per version.
Checks per run: 894 at 0.2.0 (3.14 baseline, same machine) → 941 after the split → 946
with the ABCL additions (3.14 run). Full matrix on the split (941 each):

```
3.13:  All 4 tests passed; Python 3.13.18 (PYTHON-3.13)
3.14:  All 4 tests passed; Python 3.14.10 (PYTHON-3.14)
3.15:  All 4 tests passed; Python 3.15.2 (PYTHON-3.15)
3.14t: All 4 tests passed; Python 3.14.10 (PYTHON-3.14T)
3.15t: All 4 tests passed; Python 3.15.2 (PYTHON-3.15T)
```

Final tree (PR #37, with the ABCL additions), same machine: 946 checks on each of 3.13,
3.14, 3.15, 3.14t, 3.15t, all 4 suites passed.

One skip per run, on purpose: the null host's capability gate
(`host null host lacks :PINNED-VIEWS (has NIL)`).

Other Lisps, same tree: the core alone loads on CCL 1.14 and ECL 26.5.5 (arm64,
`CORE-LOADED host=null host caps=NIL`); the umbrella stops on both with
`python-backend-cffi needs SBCL on x86-64 or arm64; this is ECL arm64. (CCL, ECL and ABCL
hosts are planned. …)`.

Release 0.3.0:

- PR #34 (spike files) and #37 (R0) merged on green; #37 CI run 48532229046: all 10 test
  legs green (3 OSes on 3.14, Linux × 3.13 / 3.14 / 3.15 / 3.14t / 3.15t, Windows 3.14t,
  newest SBCL).
- Publish run 48532869616 green. `cl-repo info python-backend-cffi:0.3.0`: provides
  `python-backend-cffi,python-backend-cffi/core,python-backend-cffi/sbcl,python-backend-cffi/no-host,python-backend-cffi/async`;
  depends-on adds `closer-mop,atomics`.
- Registry consumer (fresh scratch dir, the 0.2.0 smoke with `(:version "python-backend-cffi"
  "0.3.0")`, `:defsystem-depends-on ("python-backend-cffi")`, `cl-repo test`): lock has
  python-backend-cffi 0.3.0, atomics 1.0.0, closer-mop 1.0.0. First run failed on the known
  struct layout clash (0.2.0's fasls loaded first: `change in instance length of class
  PENDING-EXIT`, cl-repository#400); the rerun passed:

```
python-backend-cffi 0.3.0, Python 3.15.2 (PYTHON-3.15)
from ~/.local/share/cl-repository/systems/python-backend-cffi/0.3.0/
Counter from Python: ("Counter" 42) ok
back as the CLOS object: PBC-SMOKE::COUNTER ok
numpy over with-python-view: 8.0d0 ok
Lisp sees numpy's write: 2.0d0 ok
pins left: 0 ok
await 20 levels deep (pool of 16): 3 ok
numpy wrapped in 1.02 s; cache HIT 0, MISS 1, STALE 0, WRITE-FAILED 0
numpy via the wrapper: 6 ok
smoke: all ok
```

## What R2/R3 (CCL, ECL hosts) need to know

- A host is `src/hosts/<lisp>.lisp` + system `python-backend-cffi/<lisp>` in the `.asd`;
  add its `:feature` to the umbrella's two `:feature` lines and to `:provides`, and drop that
  Lisp from the no-host condition. Subclass `python-host`, `(setf *host* …)` at load.
- Checked 2026-12-10: the core alone loads on CCL 1.14 and ECL 26.5.5 (arm64, null host);
  the umbrella stops there with the "needs SBCL" message.
- Exits: return `(values nil t state)` from `host-call-stopping-exits`; the core wraps the
  state in `pending-exit` and calls `host-exit-live-p` then `host-resume-exit`. The CCL
  spike's `with-exits-stopped` (catch inside, cleanup throws to it) maps one to one; ECL's
  `spike_call_stopping_exits` returns `(:exit …)`, i.e. the state.
- CCL: `host-foreign-symbol-pointer` = dlsym(RTLD_DEFAULT, name) (CFFI's `_` prefix finds
  `_PyErr_Clear`); no `:pinned-views` (only `with-pointer-to-ivector` = without-gcing);
  finalizers run on the Initial process (`host-finalizer-thread-p` can stay nil: queued
  pushes are lock-free now).
- ECL: `:stable-lisp-buffers`, so `host-call-with-pinned-vector` = pointer to
  `vector.self` (`cffi:with-pointer-to-vector-data`). Finalizers run on the allocating
  thread, maybe inside a call into Python: the push is safe (#32), but `%buffer-releaser`
  calls `with-python` unless `host-finalizer-thread-p`: make it true while a finalizer
  runs, or check the GIL. Callbacks need a C trampoline (`ecl_import_current_thread`):
  `host-callback-pointer` returns it, built for every entry of `*python-callbacks*`
  (core callbacks are compiled before the host, so `host-callback-definition` only covers
  later ones). Compile ffi with `cffi-sys:*cffi-ecl-method*` `:dlopen`. `host-make-thread`
  with an 8 MB pthread on macOS. `host-compile`: bind `c::*suppress-compiler-messages*`.
- The release queue uses `atomics:cas` on a special: atomics supports SBCL, CCL, ECL, not
  ABCL (R1 needs a host primitive or an atomics port).
- Module cache fasls are named `.fasl`; fine for `compile-file` everywhere, but the cache
  key should get the implementation (it has type and version already).
- Tests to gate or port per Lisp: `module-test` lambda lists, `module-cache-test` child
  process (spawns SBCL), `sbcl-host-capabilities` (skips on others).
- ABCL (R1, spike `docs/spikes/abcl/`): capabilities `:exact-exits
  :foreign-thread-callbacks`. Exits: `host-call-stopping-exits` catches the Java
  `ControlTransfer` (`pbabcl.Boundary`, made at load by bytecode or javac), copies the
  thread's values, resets special bindings; `host-exit-live-p` = same thread;
  `host-resume-exit` rethrows the same object. A Java `StackOverflowError` at the
  boundary → `:error` with a Lisp condition. Callbacks: JNA `CallbackThreadInitializer`
  (daemon, detach=false) keeps one JVM thread per Python thread;
  `host-attach-callback-thread` → T on the first callback, `host-detach-callback-thread`
  = `Native.detach(true)`. Stack: pthread bounds minus the JVM guard/shadow zones via
  `host-thread-stack-bounds` (3.13 has no API: a deep recursion crashed there, rc 132).
  Float traps: `host-call-with-foreign-float-traps` = funcall. No pinning, `:lisp`
  buffers copy. `:static` buffers of other element types fail (buffer-protocol#4).
  atomics has no ABCL support: the release queue needs a primitive (e.g. an
  `AtomicReference`) through the host or an atomics port (#35).

## R2: the CCL host, 0.4.0 (2026-12-10)

Contract: cl-workspace `docs/PYTHON-PORTABILITY-PLAN-2026-12-10.md` (phase R2).

Done:

- `python-backend-cffi/ccl` (`src/hosts/ccl.lisp`): in the umbrella's `:feature` deps and
  `:provides`; CCL x86-64 / arm64 left the no-host condition.
- Host, per operation:
  - exits (`:exact-exits`): every CCL exit is a throw to a catch frame. The boundary's
    cleanup reads the temp-stack state .SPthrow leaves (arm64 and x86-64 layouts), takes
    the target catch frame, its tag and the values, throws to its own catch. Resume: same
    thread, the frame still on the chain and the first one with an `eq` tag, then throw
    again. Tags are never printed (`ccl-exit` prints the count and frame address).
    Target gone → not live → `lisp-exit-lost`.
  - float traps: x86-64 masks all traps around a call into Python (CCL's ff-call keeps
    Lisp's MXCSR) and restores the caller's mode; callbacks get the loading thread's mode.
    arm64: nothing (CCL has no FP traps there). Both through the protocol.
  - finalizer thread: the process holding `ccl::*termination-population-lock*` (Initial,
    in `drain-termination-queue`).
  - `host-function-name` = `ccl:function-name`. No `:pinned-views`: `:lisp` buffers take
    `copy-buffer`.
  - capabilities: `:exact-exits`, plus `:foreign-thread-callbacks` on Linux / FreeBSD
    x86-64 (see Deviations).
  - CCL fix at load: `process-whostate-cell` on NIL (a foreign thread's first callback
    waiting on the all-processes lock before it has a process).
- Core: `host-forget-weak-key` (new generic, default nothing), called after every use of
  `*buffer-info*` and `*python-wrappers*` through `%weak-gethash` / `%weak-remhash`. CCL:
  its hash tables cache the last key strongly; the method stores and removes a key of its
  own to empty the cache.
- cffi pinned to 0.24.1.1 for the whole library (plain CFFI symbol lookup on CCL). Test
  `libpython-symbols-are-exact`: `PyErr_Clear`, `PyErr_SetString`, `Py_DecRef`,
  `PyErr_GetRaisedException` equal `dlsym(RTLD_DEFAULT, …)` and differ from their `_`
  twin. Closes #36.
- Tests:
  - `ccl-exits-test` (the internals guard): throw / return-from / go / invoke-restart /
    handler-case × 0, 1, 2, 3, 40 values at a fake boundary and through Python; normal
    return; nested boundaries; cleanups once; 300 in a row; a dead target is not live,
    refused, prints safely; a throw from a Python thread to a tag on another thread ends
    in Python. Failure messages name the CCL version and the CCL sources to compare.
  - `ccl-host-capabilities`; `first-callbacks-from-many-threads-at-once` (10 bursts × 32
    Python threads entering Lisp at once).
  - portable: `module-test` lambda lists (`ccl:arglist`), `module-cache-test` child Lisp
    (CCL: kernel + image), stack bounds through the protocol, `full-gc` (CCL: register a
    fresh finalizer first), trap probe uses its quotient (CCL drops an unused division).
  - gates: tests calling Lisp from Python threads need `:foreign-thread-callbacks`;
    `float-traps-in-callbacks` skips where Lisp has no traps; async pinned-view test uses
    `:static` buffers without `:pinned-views`.
- CI: `ccl-linux` (test-system-impl, `ccl-bin` 1.14, 3.14 and 3.14t) and `ccl-macos` (the
  self-hosted Mac only, `ros -L ccl-bin/1.14`; skipped when the Mac is away, never hosted
  macOS: its CCL is x86-64).
- README: CCL column, Limits, Tests, `host-forget-weak-key`, OCI 0.4.0.

Deviations:

- CCL macOS has no `:foreign-thread-callbacks` (#40). CCL kernel hang: a Python thread
  that called Lisp ends during a GC; pthread already cleared the TSD tcr, the suspend
  signal makes a new tcr under `TCR_AREA_LOCK`, which the GC holds. Seen on 3.14t (sample:
  `pthread_exit → shutdown_thread_tcr → lock → _sigtramp → suspend_resume_handler →
  new_tcr → lock`; GC in `suspend_other_threads`). Linux builds keep the tcr in TLS. Eight
  tests skip there with the capability message.
- `buffer-release-from-finalizer` skips on CCL when the one view left is the first key of
  `*buffer-info*` (#41): CCL's GC marks that key strongly (`traditional_mark_weak_htabv` /
  `ncircle_mark_weak_htabv` mark one word past the header). About 1 run in 3; seen on
  Linux x86-64 CI and locally.
- CCL bugs worked around in the host: `process-whostate-cell` on NIL; the hash key cache.

Issues: closed #36; filed #40 (CCL macOS thread-exit hang), #41 (CCL weak-table first key).

Evidence:

SBCL regression, local macOS arm64, SBCL 2.6.11, numpy on, after the core change: 3.13
954 checks, 3.14 955, 3.15 955, 3.14t 955, 3.15t 955; all 4 suites passed each. Skips: the
null host gate and three "not CCL" skips.

CCL 1.14 arm64, local macOS (`ros -L ccl-bin/1.14 … cl-repo.ros test`), numpy on, one
process at a time, final tree:

```
3.13:  All 4 tests passed; 1009 checks; Python 3.13.18 (PYTHON-3.13)
3.14:  All 4 tests passed; 1010 checks; Python 3.14.10 (PYTHON-3.14)
3.15:  All 4 tests passed; 1010 checks; Python 3.15.2 (PYTHON-3.15)
3.14t: All 4 tests passed; 1008 checks; Python 3.14.10 (PYTHON-3.14T)
3.15t: All 4 tests passed; 1010 checks; Python 3.15.2 (PYTHON-3.15T)
```

Skips on each CCL arm64 run, with their messages:

- no float traps on arm64 (1): `Clozure Common Lisp arm64 has no float traps: (/ 1d0 0d0) is 1D++0 in Lisp too`
- no `:foreign-thread-callbacks` on macOS (8), no `:pinned-views` (3), the null host
  gate (1), `not SBCL` (1)
- 3.14t only, this run: the #41 skip (`19 of 20 views released; the last one is the first
  key of a weak table …`)

Before the macOS capability change, with `:foreign-thread-callbacks` on: 3.13, 3.14, 3.15,
3.14t and 3.15t all passed (1026–1028 checks); a 3.14t rerun with the burst test hung
(#40).

CI, PR #39, run 48545149203: all 13 test legs green.

- `ccl-linux` 3.14 (Python 3.14.10) and 3.14t (Python 3.14.10 free-threaded): CCL 1.14
  linuxx8664, all 4 suites, 1029 checks each. Float traps real (`Lisp float traps apply in
  a callback`), x86-64 exit layouts pass the guard, Python-thread callbacks on. Skips:
  `:pinned-views` (3), null host (1), `not SBCL` (1).
- `ccl-macos` (self-hosted Mac, CCL 1.14 darwinarm64, Python 3.14.10): all 4 suites, 1010
  checks, the same skips as local.
- The 10 SBCL legs unchanged and green.

SBCL on the final tree, 3.14: 955 checks, all 4 suites passed.

## What R3 (ECL) and R1 (ABCL) need to know

- A host file plus three `.asd` lines (umbrella `:feature`, `:provides`, the no-host
  condition). `host-test` has a capabilities test per host; copy `ccl-host-capabilities`.
- Test helpers are portable now: `module-test` lambda lists (`#+sbcl` / `#+ccl`, else an
  error: add your Lisp), `module-cache-test` `child-lisp-command` (SBCL, CCL; others skip
  the new-process test until added), `full-gc` in `tests/package.lisp`.
- Weak tables: core weak-key tables go through `%weak-gethash` / `%weak-remhash`, which
  call `host-forget-weak-key`; implement it if your hash tables keep a key alive.
- Python threads: `first-callbacks-from-many-threads-at-once` is the hard test for a
  foreign thread's first entry and its end; run it on free-threaded builds (3.14t, 3.15t)
  several times. Both CCL bugs showed up only there.
- Free-threaded runs also shake out finalizer and GC timing: count stragglers with a weak
  pointer before blaming the core (`buffer-release-from-finalizer` reports how many views
  are still reachable).
- A test helper whose value is unused can be dropped by the compiler (CCL dropped
  `(/ 1d0 0d0)`): probes must use their results.
- CI for another Lisp: `test-system-impl.yml` with `lisp: <roswell name>`, `uv: "true"`
  and the Python env lines works as is (`ccl-linux`). macOS legs: the self-hosted Mac
  only, `ros -L <lisp>/<version>`, never `ros use`.
- The exits guard pattern (`ccl-exits-test`): kinds × value counts, nested, 300 in a row,
  a dead target; messages name the Lisp version and the sources to compare.

## Release 0.4.0 (2026-12-10)

- PR #39 merged on green (run 48546000274: 13 test legs = 10 SBCL + `ccl-linux` 3.14 / 3.14t +
  `ccl-macos`, plus `newest-sbcl-version`). Closed #36.
- Publish run 48546725006 green. `cl-repo info python-backend-cffi:0.4.0`: provides
  `python-backend-cffi,python-backend-cffi/core,python-backend-cffi/sbcl,python-backend-cffi/ccl,python-backend-cffi/no-host,python-backend-cffi/async`;
  depends-on versioned `cffi@>=0.24.1.1`.
- Registry consumer on CCL 1.14 arm64 (fresh scratch dir, the 0.3.0 smoke with
  `(:version "python-backend-cffi" "0.4.0")`; `with-python-view` takes `copy-buffer` on
  CCL). First run failed: 0.3.0 was loaded for `:defsystem-depends-on` before 0.4.0 was
  resolved and stopped with the no-host error, so no lock and a rerun fails the same
  (cl-repository#400, comment added). After `cl-repo install python-backend-cffi:0.4.0`:

```
python-backend-cffi 0.4.0, Python 3.15.2 (PYTHON-3.15)
from ~/.local/share/cl-repository/systems/python-backend-cffi/0.4.0/
Clozure Common Lisp Version 1.14 (v1.14) darwinarm64, host CCL (:EXACT-EXITS)
Counter from Python: ("Counter" 42) ok
back as the CLOS object: PBC-SMOKE::COUNTER ok
numpy over with-python-view: 8.0D0 ok
copy path: the Lisp vector is unchanged: 1.0D0 ok
pins left: 0 ok
await 20 levels deep (pool of 16): 3 ok
numpy wrapped in 0.90 s; cache HIT 0, MISS 1, STALE 0, WRITE-FAILED 0
numpy via the wrapper: 6 ok
smoke: all ok
```

Lock: python-backend-cffi 0.4.0, cffi 0.24.1.1, asdf-python 0.4.2.

## 0.4.1: atomic-protocol for the release queue (2026-12-10)

- `atomics` dropped; `(:version "atomic-protocol" "0.1.0")`: `*release-queue*` is an
  atomic reference, `atomic-push` / `atomic-pop-all` (lock-free on SBCL, CCL, ECL, ABCL).
  Closes #35 (the CAS part of ABCL support); cl-stack#748 entry.
- `release-queue-is-lock-free` also checks `(stack-atomic:atomic-implementation)` is a
  lock-free one.
- Local, macOS arm64, numpy on: SBCL 2.6.11 3.14 956 checks, 3.14t 956; CCL 1.14 3.14
  1011, 3.14t 1009; all 4 suites passed each.
- CI, PR #43: run 48548853446 and 48549431392 failed (SBCL child Lisp found another
  cffi.asd: "Undefined callback: %LISP-FUNCTION-CALL"); `child-asdf-forms` now maps each
  system to the parent's exact .asd. Run 48550164826: all 13 test legs green. Publish run
  48551166847 green; `cl-repo info python-backend-cffi:0.4.1` lists atomic-protocol.

## R3: the ECL host, 0.5.0 (2026-12-10)

ECL 26.5.5 (Homebrew, macOS arm64; Roswell on Linux x86-64 in CI). `src/hosts/ecl.lisp`,
system `python-backend-cffi/ecl`; a C shim in `ffi:clines`, compiled by ECL's C compiler
while the host file compiles.

Per operation:

| Operation | ECL host |
| --- | --- |
| exits | `pbc_call_stopping_exits` pushes an `ECL_PROTECT_TAG` frame; an exit stops there, keeps the target as a frame-stack index plus its tag and the values; `pbc_resume_exit` checks the frame (`host-exit-live-p`) and calls `ecl_unwind`. Index, not pointer: the frame stack may be reallocated meanwhile |
| Python threads | 64 C trampolines (one shape: ≤4 integer-class args, integer/pointer/void). First call imports the thread (`ecl_import_current_thread`), a pthread key destructor releases it. More callbacks or another shape: `host-unsupported` |
| host threads | own pthreads, stack max(8 MiB, C-stack limit + 1 MiB), imported, `ECL_CATCH_ALL` around the function |
| C stack guard | set after each import (`ecl_cs_init`, clamped to the real pthread stack): ECL's import leaves it unset |
| finalizers | Boehm finalize-on-demand plus a notifier; one host thread runs `GC_invoke_finalizers`; `host-finalizer-thread-p` is that thread |
| float traps | `ext:trap-fpe` around Lisp code in callbacks; core masks around Python calls |
| buffers | `si:make-foreign-data-from-array`: Boehm never moves objects |
| function names | `si:compiled-function-name`, else `function-lambda-expression` |
| `host-compile` | bytecodes, `(coerce form 'function)`: keeps names and lambda lists, avoids `compile` (C) in threads |
| module cache | `ext::bc-compile-file` to `.fasc` (new `host-compile-file`, `host-fasl-type`) |
| wrappers | new `host-define-function`: `si::set-documentation` and an `ext:annotate … :lambda-list` |
| weak keys | no `host-forget-weak-key` needed (the weak tests pass) |
| CFFI | core compiles with `cffi-sys:*cffi-ecl-method*` `:dlopen` (`:around-compile`) |

Capabilities: `:exact-exits`, `:stable-lisp-buffers`, `:foreign-thread-callbacks`.

- `:foreign-thread-callbacks`: `first-callbacks-from-many-threads-at-once` (10 bursts of
  32 new threads) ran 3 times in each of 5 processes on 3.14t and 3.15t: 30/30 green each;
  plus once per full suite on all five Pythons.
- `:pinned-views`: not claimed. Nothing needs pinning; its tests assume pin threads and a
  `py-memoryview` refusal. New `stable-lisp-buffer-views` test covers the ECL path (no
  copy, same address after full GCs, writes both ways, vector kept alive by Python, no
  escape warning, no pin).

Core changes (all hosts):

- `host-define-function`, `host-compile-file`, `host-fasl-type`; condition
  `host-build-failed` (missing C compiler names the compiler).
- CLOS type bases refresh at the next call into Python (`*type-bases-stale*`): ECL calls
  `update-dependent` before the redefined class has its new precedence list and slots.
- `bytes` conversion tests the upgraded `(unsigned-byte 8)` element type (ECL: `ext:byte8`).

Tests:

- `ecl-exits-test` (kinds × 0–40 values, nested, 300 in a row, frame stack grown between
  stop and resume, bytecoded code, specials, dead target; through Python too). Failures
  name the ECL version and the ECL sources to compare.
- `ecl-host-capabilities`, `ecl-foreign-threads-released` (imports = releases, deep
  recursion on a Python thread), `ecl-deep-python-recursion-on-host-thread`.
- Portable helpers: `module-test` arglist (`ext:function-lambda-list`),
  `child-lisp-command` (ECL `--norc`, `ext:quit`), `full-gc` waits for the finalizer
  thread. Repr test compares case-insensitively (ECL prints type names in lowercase);
  readme `pi` compares as a double (ECL's `pi` is a long-float).

ECL bugs met (pure-ECL repros in the issue):

- `ecl_import_current_thread` never calls `ecl_cs_init`: imported threads have no C stack
  guard (limit 0); deep recursion crashes. Worked around in the shim.
- ECL threads on macOS get 512 KiB pthread stacks under a guard sized for RLIMIT_STACK
  (8 MiB): deep recursion in `mp:process-run-function` crashes. Host threads avoid it.
- `(setf (documentation sym 'function) …)` stores nothing. Worked around.
- `update-dependent` runs before the class is reinitialized (stale precedence list).
  Worked around (deferred refresh).

Release 0.5.0:

- PR #45, CI run 48558524180: all legs green, `ecl-linux` 3.14 and 3.14t included; the
  macOS SBCL leg failed once on a GHCR 503 while fetching the client and passed on rerun
  (attempt 2). Publish run 48562180160 green; `cl-repo info python-backend-cffi:0.5.0`
  provides `python-backend-cffi/ecl`.
- Registry smoke on ECL (`pbc-smoke-050-ecl`, Python 3.15): all checks ok. Without
  `stop-python` before `ext:quit` it ends with "Attempted to give up lock … not owned"
  from the async pool's idle threads: an ECL bug (pure-ECL repro on #44); README Limits
  says to stop Python first.

## R1: the ABCL host, 0.6.0 (2026-12-10)

ABCL 1.9.3 (Roswell `abcl-bin`), JDK 27 locally, JNA 5.14.0, CFFI over JNA (cffi-abcl).
`src/hosts/abcl.lisp`, system `python-backend-cffi/abcl`. No Java source, no build step: two
helper classes are written with ABCL's own class-file writer while the host loads.

Per operation:

| Operation | ABCL host |
| --- | --- |
| exits | emitted `Call.execute(fn, box)` catches `ControlTransfer` (Throw, Return, Go) after the cleanups between, keeps it plus a copy of the thread's `_values`, undoes the specials bound inside; `Rethrow` sets the values and throws the same object. Live: same LispThread and, for a Throw, its tag still in `LispThread.catchTags` |
| JVM errors | `Call` also catches `VirtualMachineError` and any other Java throwable: `jvm-error-in-callback` (a `storage-condition`) or `java-error-in-callback`. Before that it sets back the thread's frame stack (`stack`, `stackPtr`, `topStackSegment`), `envStack` size and `catchTags` saved on entry |
| Python threads | every callback that runs behind the boundary gets JNA `CallbackThreadInitializer(daemon, detach=false, "Python thread", group)`: one Java thread per Python thread. The core's sentinel calls back at thread end: `Native.detach(true)`. Other callbacks (tp_dealloc) keep JNA's default (attach, detach after) |
| thread table | ABCL never drops `LispThread.map` entries of threads it did not start: dead ones are swept at each new Python thread's first callback |
| host threads | bt2 (Java threads) |
| stack bounds | pthread stack (darwin `pthread_get_stackaddr_np`, Linux `pthread_getattr_np`) minus HotSpot's red, yellow, reserved and shadow zones (MXBean; 384 KiB on macOS arm64), on any thread |
| Python 3.13 | no stack API: needs 8 MiB Java thread stacks (`-Xss8m`); else `host-cannot-run-python` (restart `continue`) at start |
| finalizers | ABCL's "ABCL finalizer" thread; `host-finalizer-thread-p` is that thread |
| float traps | nothing: C code runs with the JVM's FPU state (never traps); ABCL's own checks (overflow, underflow, one global switch) stay on Lisp code |
| buffers | copies: no pinned views, no stable Lisp buffers; `:static` / `:foreign` share without a copy (buffer-protocol 0.3.1) |
| function names | `function-lambda-expression` (default) |
| `host-compile` | `compile`, style warnings muffled |
| module cache | `compile-file` to `.abcl` |
| wrappers | `host-define-function` sets the lambda list (`sys::%set-arglist`): `compile` keeps none |
| slots | new `host-class-slot-names`: structure classes give defstruct slot descriptions |

Capabilities: `:exact-exits`, `:foreign-thread-callbacks`.

- `:exact-exits`: `abcl-exits-test` (kinds × 0/1/2/3/40 values, nested, 300 in a row,
  specials, dead targets, other threads, JVM errors, a raw Java exception, frame stack whole
  after a stack overflow; through Python too). Failures name the ABCL, JNA and Java versions.
- `:foreign-thread-callbacks`: `first-callbacks-from-many-threads-at-once` (10 bursts of 32 new
  threads) ran 3 times in each of 3 processes on 3.14t and 3.15t: 18/18 green; plus
  `abcl-foreign-threads-released` (JNA detaches ended Python threads, the thread table does
  not grow) and the shared thread tests on all Pythons.
- not claimed: `:pinned-views`, `:stable-lisp-buffers` (Java arrays move, no address).

Core changes (all hosts):

- `host-check-python` (+ condition `host-cannot-run-python`), called before libpython loads.
- `host-class-slot-names`; structure slots count as bound in proxies (ABCL's `slot-boundp`
  fails on structures).
- `*boundary-callbacks*`: callbacks defined by `define-python-callback`.
- deps: buffer-protocol 0.3.1, atomic-protocol 0.1.1; trivial-features 1.0.1 (import).

Tests:

- `abcl-exits-test`; `abcl-host-capabilities` (stack bounds on a new thread, zones,
  finalizer thread, 3.13 gate), `abcl-foreign-threads-released`, `abcl-deep-recursion` (deep
  Python, deep C, Python → Lisp → Python, on this thread, a host thread and a Python thread).
- `test-part`: splits three big deftests (ABCL's compiler cannot branch past ±32 KiB in one
  method). Same checks.
- portable helpers: `module-test` arglist (`ext:arglist`), `child-lisp-command` (java +
  the JVM's own arguments + classpath), `full-gc` waits for a finalizer.

Results (local, macOS arm64, one JVM at a time):

| Python | checks | result |
| --- | --- | --- |
| 3.14 | 1071 | all passed |
| 3.14t | 1071 | all passed |
| 3.15 | 1071 | all passed |
| 3.15t | 1071 | all passed |
| 3.13 (`-Xss8m`) | 1062 | all passed (deep recursion skipped: no stack API) |
| 3.13 (default stacks) | n/a | `start-python` signals `host-cannot-run-python` naming `-Xss8m` |

Skips on ABCL: other hosts' tests, `:pinned-views`, `:stable-lisp-buffers`, float traps.

Bugs met (worked around; notes and repros in the report and #49):

- trivial-features 1.0 pushes `:32-bit` on ABCL: CFFI's `:size` is 4 bytes on a 64-bit JVM,
  `Py_buffer` slots shift, the JVM crashes. Fixed upstream (b4f8dbd); imported as 1.0.1
  (cl-stack-systems#130). The host refuses to load with the old one.
- cffi-abcl `with-pointer-to-vector-data` copies `(unsigned-byte 16/32)` back through a
  signed view: type error past the signed range. buffer-protocol 0.3.1 copies itself.
- ABCL: a StackOverflowError inside a finally block of `LispThread.execute` skips a frame
  pop; the next push or backtrace fails (`ClassCastException ... LispThread$StackMarker`).
- ABCL: `slot-boundp` on a structure instance signals a type error.
- ABCL's compiler: a branch past ±32767 bytes asserts (`jvm::offset`).
- JNA: a callback after `Native.detach(true)` attaches the thread again, for good when the
  callback has a detach=false initializer (hence the default for tp_dealloc).

## What R4 (async on new hosts) needs to know

- The async suite runs on ABCL with event-backend-libuv 0.2.8 (CFFI over JNA): green on all
  Pythons above. No event backend change needed.
- Loop threads are bt2 threads; py-promise delivery runs on them; callbacks from asyncio's
  threads attach through JNA like any Python thread.
- Stack overflows in Lisp code on the loop thread come back as `storage-condition`; the
  boundary repairs ABCL's frame stack only for callbacks.
- `gather-on-a-libuv-loop` timed out once in CCL and ECL legs at the same time (#48): a lost
  wake in event-backend-libuv off SBCL, fixed in 0.2.9 (see 0.6.1 below).

## 0.6.1: two flaky CI failures root-caused (#51, #48) (2026-12-10)

#51, garbage release-queue item on ECL macOS arm64 (SIGABRT in `%drain-releases`):

- ECL 26.5.5 `mp:compare-and-swap` is `AO_fetch_compare_and_swap`: relaxed, a plain
  `cas` on arm64 (disassembled, Homebrew and Roswell libecl). A push publishes the cons
  before its car / cdr are visible to the draining core: stale car (garbage item), stale
  cdr (lost or doubled items).
- Pure-ECL repro (8 threads push fresh lists, one drains): 9 of 10 runs bad; with
  `__atomic_thread_fence` around the CAS 0 of 10.
- Fixed in atomic-protocol 0.1.2: full fence each side of every ECL CAS, acquire fence after
  reads. Its new test `pushed-items-arrive-whole` fails 4/4 on ECL arm64 without the fix.
  Pin raised to 0.1.2. x86-64 hides it (TSO): Linux ECL legs never saw it.

#48, `gather-on-a-libuv-loop` await timeout (`ccl-macos`, `ecl-linux 3.14t`, and
`ecl-linux 3.14` in main push run 48582451971: same test, same timeout):

- event-backend-libuv's wake queue was atomic on SBCL only; elsewhere `push` / `shiftf`.
  A `wake-call` from the asyncio thread landing between the loop thread's read and clear
  is dropped, so one of the 100 py-promises never delivers to Blackbird and `all` hangs.
  SBCL legs never failed; CCL and ECL did.
- Its own `many-threads-wake-call-one-running-loop` hangs on CCL arm64 without the fix
  (first try); event-backend-libev had the same code: 12678 of 20000 wakes ran on CCL.
- Fixed with atomic-protocol stacks: event-backend-libuv 0.2.9, event-backend-libev 0.2.5.
  The tests system pins event-backend-libuv 0.2.9.

Side find: Homebrew ECL and Roswell `ecl/26.5.5` share cl-repo's fasl dir and load each
other's fasls (two libecl, SIGABRT in `GC_init`): cl-repository#408.
