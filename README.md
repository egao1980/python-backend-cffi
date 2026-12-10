# python-backend-cffi

Embedded CPython for Common Lisp, through CFFI only: no C compiler, no
`python3-config`, no shim. The interpreter comes from the venv
[asdf-python](https://github.com/egao1980/asdf-python) made. Status: alpha:
calls into Python, Python calling Lisp (callbacks, proxies), the object
protocol, iteration, context managers and zero-copy arrays. Async and module
wrappers come next. SBCL only (x86-64, arm64).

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
| `(py-funcall callable &rest args)` | Call with positional arguments only (keywords are values) |
| `(py-apply callable args &optional kwargs)` | `callable(*args, **kwargs)`: `args` a list, `kwargs` a plist or hash table (keys keywords or strings) |
| `(py-function fn &key name doc)` | A Python callable calling `fn` |
| `(py-proxy object)` | `object` as a `lisp.Object` proxy, even a list or hash table |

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
| callable (`builtin_function_or_method`) | ← function; back as the same function |
| `lisp.Object` proxy | ← any other Lisp object (CLOS instance, structure, symbol …); back as the `eq` object |

`:raw t` or `*convert*` `nil` returns the `python-object` instead. A
`python-object` holds one strong reference. When the GC collects it, the
decref is queued and done by the next call into Python, on whatever thread
holds the GIL, never from the GC's thread.

## Objects

The first argument is a designator, as for `py-attr`: a `python-object`, a
name string, or another Lisp value (converted). Operands, keys and items are
values (a string is a `str`). Results convert by the rules above; `:raw t` or
`*convert*` `nil` keep the `python-object`.

| Function | Python |
| --- | --- |
| `(py-item o key &key raw)`, `(setf py-item)`, `(py-delete-item o key)` | `o[key]`, `o[key] = v`, `del o[key]` |
| `(py-length o)`, `(py-contains o x)` | `len(o)`, `x in o` |
| `(py-str o)`, `(py-repr o)` | `str(o)`, `repr(o)` (Lisp strings) |
| `(py-hash o)`, `(py-true-p o)` | `hash(o)`, `bool(o)` |
| `(py-equal a b)` | `a == b` as T / NIL |
| `(py-compare op a b &key raw)` | `:< :<= := :/= :> :>=`, rich comparison (numpy gives an array) |
| `(py-operator op a &optional b)` | `:+ :- :* :/ :// :% :** :@ :<< :>> :& :\| :^`, unary `:neg :pos :invert :abs` |
| `py+ py- py* py/ py// py% py** py-neg py-abs` | the same, named |
| `(py-isinstance o class)`, `(py-type o)`, `(py-dir o)` | `isinstance` (class: a designator, `"int"`), `type`, `dir` |

`print-object` shows `repr`, cut at `*python-print-length*` (120)
characters; a failing `repr` prints `?`, never an error.

```lisp
(py:py-item (py:py-eval "{'a': 1}" :raw t) "a")   ; → 1
(py:py+ "a" "b")                                  ; → "ab"
(py:py-compare :< 1 2)                            ; → T
(py:py-apply "max" '(3 9 4))                      ; → 9
(py:py-apply "sorted" '((3 1 2)) '(:reverse t))   ; → (3 2 1)
```

## Iteration

```lisp
(py:do-python (x (py:py-call "range" 3)) (print x))   ; as DOLIST
(let ((next (py:py-iterator "my_generator")))          ; a closure
  (funcall next)                                       ; → item, T … then NIL, NIL
  (funcall next :close))                               ; stop early
(py:py-generator (let ((i 0)) (lambda () (if (< i 3) (values (incf i) t) (values nil nil)))))
```

- `do-python` and `py-iterator` take any iterable. Leaving `do-python` early
  (`return`, `throw`, an error) calls the iterator's `close()` when it has one,
  so a generator's `finally` runs then, not at a later GC. `:close` does the
  same for `py-iterator`.
- From Python, `iter()` of a Lisp list, vector or hash table proxy is a lazy
  `lisp.Iterator`: lists and vectors are walked in place (items added during
  the loop are seen), hash tables yield keys taken at `iter()` time, converted
  one by one; a size change raises `RuntimeError`, as for `dict`.
- `py-generator` turns a closure returning `(values item more-p)` into a Python
  iterator; it is not called again once it stopped, and runs without the GIL.

## Context managers

```lisp
(py:with-python-context ((f (py:py-call "open" "data.txt")))
  (py:py-method f "read"))
```

`with-python-context` = `with`. `var` gets `__enter__`'s value; several
bindings nest. Exits:

| Body leaves by | `__exit__` gets | A true result |
| --- | --- | --- |
| normal return | `None, None, None` | ignored |
| `python-error` | that exception | suppresses it (the form returns NIL) |
| a Lisp error | `lisp.LispError` (`.condition`) | suppresses it |
| `throw`, `return-from`, `go`, a restart | `lisp.LispUnwind` | ignored: the exit always goes on |

An error calls `__exit__` when it leaves the body's own handlers, before
outer handlers run (as in Python). If an outer handler then resumes the body
through a restart, the context stays exited.

## Zero-copy arrays

Both ways go through [buffer-protocol](https://github.com/egao1980/buffer-protocol)
(package `stack-buffer`), with no copy.

```lisp
;; Python → Lisp
(stack-buffer:with-buffer (b (py:py-buffer (py:py-eval "np.zeros((2, 3))" :raw t) :writable t))
  (setf (stack-buffer:buffer-ref b 4) 1d0)      ; numpy sees it
  (py:py-buffer-shape b))                       ; → (2 3)

;; Lisp → Python
(let ((b (stack-buffer:make-buffer 6 :element-type :f64 :kind :static)))
  (py:py-call "numpy.asarray" (py:py-memoryview b :shape '(2 3))))   ; float64 (2, 3), same memory
```

| Function | Does |
| --- | --- |
| `(py-buffer o &key writable)` | A `:foreign` stack buffer over `o`'s memory (`PyObject_GetBuffer`). `bytes` give a read-only one |
| `(py-buffer-shape b)`, `(py-buffer-strides b)`, `(py-buffer-format b)` | Dimensions, byte strides, struct format |
| `(py-memoryview b &key shape)` | A `memoryview` over a `:static` / `:foreign` stack buffer, C order |

| Format | Element type |
| --- | --- |
| `b h i l q n` / `B H I L Q N c ?` | `:i8 … :i64` / `:u8 … :u64`, by itemsize |
| `f`, `d` | `:f32`, `:f64` |
| native byte order only (`@ =` or no prefix, `<` / `>` when it is the host's) | |

Lifetimes:

- `py-buffer`: the view holds the exporter. A `bytearray` can't resize until
  the stack buffer is released (`stack-buffer:release`, `with-buffer`); then
  `PyBuffer_Release` runs at once. A view the GC collects (`buffer-leaked`
  warning) is released through the decref queue, never from the finalizer
  thread.
- `py-memoryview`: a `lisp.Buffer` exporter (type slots `bf_getbuffer` /
  `bf_releasebuffer`) holds its own slice of the stack buffer. Every
  memoryview, slice or numpy array made from it keeps the exporter alive;
  when Python drops the last one, the slice is released. So the Lisp side may
  release its buffer first: the memory lives until Python is done.
- `:lisp` buffers live in the moving heap: `py-memoryview` refuses them.

| Condition | When | Restart |
| --- | --- | --- |
| `python-buffer-not-contiguous` | not C-contiguous (`a.T`, `mv[::2]`) | `copy-buffer`: a C-ordered Lisp-owned copy |
| `python-buffer-format-unsupported` | other formats (`e`, structs) | `use-octets`: the same memory as `:u8` |
| `python-buffer-movable` | `py-memoryview` of a `:lisp` buffer | `copy-buffer`: export a `:static` copy |
| `python-buffer-shape-mismatch` | `:shape` does not hold the elements | |

## Python calls Lisp

```lisp
(py:py-exec "def apply(f, *a, **kw): return f(*a, **kw)")
(py:py-call "apply" (lambda (x &key (scale 1)) (* x scale)) 3 :scale 2)   ; → 6
(py:py-function #'string-upcase :name "upcase")   ; an explicit callable
(py:py-proxy my-vector)                           ; share it, don't copy it
```

A Lisp function passed to Python becomes a callable: positional arguments,
then keywords (`max_size=1` → `:max-size 1`), converted as above; the value
goes back converted. It works from any Python thread (`threading`,
`ThreadPoolExecutor`), on GIL and free-threaded builds; the GIL is released
while the Lisp body runs. Lisp float traps apply inside the callback.

Other Lisp objects go as `lisp.Object` proxies: attributes are slots
(`p.first_name` ↔ `first-name`), `len` / `[]` / iteration for sequences and
hash tables (lazy; keys for hash tables, see Iteration), `repr` is
`prin1`, `==` and `hash` by identity, calling a `lisp.Function` funcalls. The
object stays alive while Python holds a proxy.

Errors and exits:

| In the callback | In Python | Back in the Lisp caller |
| --- | --- | --- |
| a serious condition | `lisp.LispError` (`str` = report, `.condition`) | the same condition (`eq`) signalled again |
| `throw`, `return-from`, `go`, an outer restart or `handler-case` | `lisp.LispUnwind` (a `BaseException`; `finally` runs) | the exit completes, values and all; `unwind-protect` cleanups run |
| a Python error from a nested call | that exception | `python-error` |

Python can catch `lisp.LispError` like any exception. Catching
`LispUnwind` drops the exit. Exits are stopped at the callback boundary and
restarted on the Lisp side (SBCL internals; see `src/unwind.lisp`), so no Lisp
unwind ever crosses C frames.

The module `lisp` is importable inside the interpreter:
`lisp.eval("(+ 1 2)")`, `lisp.function("cl:list")`,
`lisp.symbol_value("*print-base*")` (names read in `CL-USER`),
`lisp.LispError`, `lisp.LispUnwind`, `lisp.Object`, `lisp.Function`,
`lisp.Iterator`, `lisp.Buffer`.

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
| `python-object-released`, `odd-keyword-arguments` | arguments | |
| `python-buffer-*` | zero-copy arrays, see above | `copy-buffer`, `use-octets` |
| `lisp-exit-lost` | a `lisp.LispUnwind` raised again after its target is gone | |

All are `python-backend-error`. One interpreter per image. CPython does not
re-initialise reliably (extension modules keep state), so treat
`stop-python` as final.

## Tests

```sh
cl-repo test                                     # uv's default Python (3.13+)
PYTHON_BACKEND_CFFI_PYTHON=3.14t UV_PYTHON_PREFERENCE=only-managed cl-repo test
```

The suite starts Python once per process, so run it once per version.
`PYTHON_BACKEND_CFFI_NUMPY=1` installs numpy (binary wheel) into the test venv
for the numpy test; without it that test is skipped (CI sets it). It
needs uv: it builds a wheel offline and installs it into a fresh venv through
a fixture system. CI runs three OSes on 3.14 plus Linux × 3.13, 3.14, 3.15,
3.14t, 3.15t, all uv-managed.

## License

MIT
