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
