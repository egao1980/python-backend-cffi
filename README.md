# python-backend-cffi

Embedded CPython for Common Lisp, through CFFI only: no C compiler, no
`python3-config`, no shim. The interpreter comes from the venv
[asdf-python](https://github.com/egao1980/asdf-python) made. Status: alpha,
core runtime only (calls into Python). Callbacks, buffers, async and module
wrappers come next.

```lisp
(defsystem "music-analysis"
  :defsystem-depends-on ("python-backend-cffi")       ; brings asdf-python
  :components ((:python-requirements "python" :packages ("numpy>=2"))
               (:cffi-python "python")
               (:file "analysis")))
```

`(asdf:load-system "music-analysis")` installs the packages, then starts
CPython inside the Lisp image, in that venv. `analysis.lisp` (with
`(:local-nicknames (#:py #:python-backend-cffi))`):

```lisp
(py:py-call "math.sqrt" 16)                       ; → 4.0d0
(py:py-eval "[x * x for x in range(4)]")          ; → (0 1 4 9)
(py:py-call "sorted" '(3 1 2) :reverse t)         ; → (3 2 1)
(let ((py:*convert* nil))
  (py:py-call "numpy.linspace" 0 1 :num 3))       ; a PYTHON-OBJECT
```

## Python versions

| Python | Runtime class | Init |
| --- | --- | --- |
| 3.13 | `python-3.13` | `Py_SetProgramName` + `Py_InitializeEx(0)` |
| 3.14, 3.14t | `python-3.14`, `python-3.14t` | PEP 741 `PyInitConfig` |
| 3.15, 3.15t | `python-3.15`, `python-3.15t` | PEP 741 `PyInitConfig` |

`t` = free-threaded build (mixin `free-threaded`). Other versions signal
`unsupported-python-version`. libpython is found from the venv's python
(`sysconfig`: `LIBDIR` + `INSTSONAME`, macOS framework builds, Windows
`python3XY.dll`). uv-managed Pythons ship it; on Debian/Ubuntu system Python
needs `libpython3.x`. To pin one: `ASDF_PYTHON=3.14t` with uv, and
`UV_PYTHON_PREFERENCE=only-managed` to keep uv off system Pythons.

## API

| Function | Does |
| --- | --- |
| `(start-python &optional venv)` | Start CPython in an asdf-python venv (name, path, `nil` = default; created when missing). → runtime |
| `(stop-python)` | Finalize. Final: see below |
| `(python-running-p)`, `(python-version)`, `(free-threaded-p)`, `(current-runtime)` | State |
| `(py-eval code &key globals locals raw)` | Value of an expression (default namespace `__main__`) |
| `(py-exec code &key globals locals)` | Run statements |
| `(py-import name)` | Module object |
| `(py-call callable &rest args)` | Call by name (`"len"`, `"math.sqrt"`, a `__main__` global) or object. Keywords: `:max-size 1` → `max_size=1` |
| `(py-method object name &rest args)` | Call a method |
| `(py-attr object name &key raw)`, `(setf py-attr)` | Attributes |
| `(py-release object)`, `(py-drain-releases)` | Drop a reference now; flush collected ones |

A string as `object` / `callable` is a name to look up, not a str value.
`:none`, `:true`, `:false` are values, so they can be positional.

## Conversions

| Python | Lisp |
| --- | --- |
| `None` | `nil` (to Python: `nil` or `:none`) |
| `bool` | `t` / `nil` (to Python also `:true` / `:false`) |
| `int` | integer, bignums both ways |
| `float`, `complex` | `double-float`, `complex` (other floats coerced) |
| `str` | string (a character goes as a 1-char str) |
| `bytes` | `(vector (unsigned-byte 8))` |
| `list` / `tuple` | list / vector |
| `dict` | `equal` hash table |
| `fractions.Fraction` | ← ratio (one way) |
| anything else, subclasses included | `python-object` |

`:raw t` or `*convert*` `nil` returns the `python-object` instead. A
`python-object` holds one strong reference. When the GC collects it, the
decref is queued and done by the next call into Python, on whatever thread
holds the GIL, never from the GC's thread.

## Threads

Every call masks float traps, attaches the calling thread
(`PyGILState_Ensure`), drains pending decrefs and checks the error indicator.
The GIL is released after start, so any Lisp thread can call Python. On
free-threaded builds calls run in parallel.

## Errors and restarts

| Condition | When | Restarts |
| --- | --- | --- |
| `python-error` (type name, message, traceback, exception object) | Python raised | |
| `python-running-elsewhere` | `start-python` on another venv | `continue` (keep it), `restart-python` (stop, start the new one: unreliable) |
| `python-finalized` | `start-python` after `stop-python` | `continue` (initialise again anyway) |
| `python-not-running` | a call with no interpreter | |
| `python-not-found`, `no-shared-libpython`, `unsupported-python-version`, `python-library-mismatch`, `python-init-failed` | start | |
| `lisp-value-not-convertible`, `python-object-released`, `odd-keyword-arguments` | arguments | |

All are `python-backend-error`. One interpreter per image. CPython does not
re-initialise reliably (extension modules keep state), so treat
`stop-python` as final.

## Tests

```sh
cl-repo test                                     # uv's default Python (3.13+)
PYTHON_BACKEND_CFFI_PYTHON=3.14t UV_PYTHON_PREFERENCE=only-managed cl-repo test
```

The suite starts Python once per process, so run it once per version. It
needs uv: it builds a wheel offline and installs it into a fresh venv through
a fixture system. CI runs three OSes on 3.14 plus Linux × 3.13, 3.14, 3.15,
3.14t, 3.15t, all uv-managed.

## License

MIT
