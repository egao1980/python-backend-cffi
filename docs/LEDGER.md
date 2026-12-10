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
