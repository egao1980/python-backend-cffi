# python-backend-cffi

Embedded CPython for Common Lisp, through CFFI only: no C compiler, no
`python3-config`, no shim. The interpreter comes from the venv
[asdf-python](https://github.com/egao1980/asdf-python) made. Status: alpha:
calls into Python, Python calling Lisp (callbacks, proxies), the object
protocol, iteration, context managers, zero-copy arrays, asyncio (system
`python-backend-cffi/async`), modules as Lisp packages and Python classes
written in Lisp. SBCL only (x86-64, arm64).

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
`python3XY.dll`), asked of asdf-python's `venv-python-info` (`:libpython`),
with our own probe as the fallback when that has no answer. uv-managed Pythons ship it; on Debian/Ubuntu system Python
needs `libpython3.x`. To pin one: `ASDF_PYTHON=3.14t` with uv, and
`UV_PYTHON_PREFERENCE=only-managed` to keep uv off system Pythons.

## API

| Function | Does |
| --- | --- |
| `(start-python &optional venv)` | Start CPython in an asdf-python venv (name, path, `nil` = default; created when missing). → runtime |
| `(stop-python)` | Finalize. Final: see below. `*stop-python-hooks*` run first (the async loop stops there) |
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

## Modules as packages

```lisp
(py:define-python-module "math" :package "PY-MATH" :functions ("sqrt"))
(py-math:sqrt 16)                                ; → 4.0d0
(py-math:pi)                                     ; → 3.141592653589793d0, read live
(py:define-python-module "json" :package "PY-JSON")
(py-json:dumps table :sort-keys t :indent 2)     ; arglist (obj &rest kw &key skipkeys … sort-keys …)
(py:define-python-module "numpy" :package "NP" :submodules ("linalg"))
(np:linspace 0 1 :num 5)  (np.linalg:norm v)
```

`(define-python-module module &key package only except prefix reload submodules functions)`
(options literal, not evaluated):

| Option | Does |
| --- | --- |
| `:package` | Lisp package (default: the module upcased, `"os.path"` → `OS.PATH`); made when missing, using no other package; symbols exported |
| `:only`, `:except` | Python names to keep / drop. Default: `__all__`, else names without a leading `_`; submodules and imported modules are left out |
| `:prefix` | Put before every Lisp name |
| `:submodules` | Names (`("linalg")`), or `t` for every public submodule, one level; each in `PACKAGE.SUB`. Not recursive |
| `:reload` | `importlib.reload` before introspection |
| `:functions` | Python names declared up front: symbols and working stubs exist from load time on |

What gets defined:

| Python | Lisp |
| --- | --- |
| function | a function, arglist from `inspect.signature`; docstring = signature + `__doc__` |
| class | a constructor function (arglist from the class's signature) |
| anything else (constants, objects) | an accessor of no arguments, reading the attribute on each call |
| `async def` | a function returning a coroutine: `(py-async:py-await (my-mod:fetch …))`; docstring says so |

Names are kebab-case: `zip_longest` → `zip-longest`, `JSONDecoder` →
`json-decoder`, `getLogger` → `get-logger`. Two Python names with one
kebab name: the second keeps its exact name (`|Counter|`).

Arglists:

| Python parameter | Lisp |
| --- | --- |
| positional, no default | required |
| default (positional or keyword), keyword-only | `&key` (`(count :start 5)`, not `(count 5)`) |
| positional-only with default (`f(a, b=2, /)`) | `&optional` |
| `**kwargs` | `&allow-other-keys` |
| `*args`, or `&optional` and `&key` together, or no signature (many builtins) | `(required… &rest args)`, read as `py-call` reads arguments |

Keywords go back by their Python names (`:max-items` → `maxItems`). Wrappers
are compiled at definition (numpy: ~480 wrappers in 0.8 s, 1.9 s on
free-threaded builds).

When introspection runs. The expansion holds only the options, so a fasl
never carries one machine's module contents. It is an `eval-when`
(compile, load, execute) call that makes the package and the `:functions`
stubs, then defines the wrappers from the live module when Python runs:
right away if it runs (at load, or at compile time in the compiling image),
else at `start-python` (`call-when-python-runs`). So a fasl loads in a fresh
image with or without Python running. The trade-off: a caller compiled
before introspection can only name the `:functions` symbols (the reader
needs them); other names exist once Python started. List the names you call
from compiled code in `:functions`; they work even before introspection
(they look the attribute up at call time) and get their exact arglist once
it ran. Loading the same fasl again redefines without warnings.

A module that does not import signals `python-module-not-found` (slots
`module`, `venv`, `cause`). Restarts: `install-python-package` (optional
requirement, default the top-level module name; installs through
asdf-python into the running venv, then imports again), `retry`,
`continue` (skip the definition).

`(call-when-python-runs key function)` is the hook underneath: FUNCTION runs
now if Python runs, else at `start-python`; KEY replaces an earlier entry.

## Python classes from Lisp

```lisp
(py:define-python-class bag ("collections.abc.Sized")
  (:doc "A bag of items.")
  (__init__ (self &rest items) (setf (py:py-attr self "items") items))
  (__len__ (self) (py:py-length (py:py-attr self "items" :raw t)))
  (add (self x) (py:py-method (py:py-attr self "items" :raw t) "append" x) self)
  (:property size (self) (py:py-length self)))

(py:define-python-class counted-bag (bag)
  (add (self x)
    (py:py-method (py:py-super 'counted-bag self) "add" x)))

(py:py-length (bag 1 2 3))                        ; → 3; BAG is the constructor
(py:py-make-class "Square" '("Shape")             ; the functional form
  :methods (list (list "area" (lambda (self) (expt (py:py-attr self "side") 2)))))
```

| Function | Does |
| --- | --- |
| `(py-make-class name bases &key methods attributes doc metaclass module)` | A class by `types.new_class`, so the bases' metaclass applies (`abc.ABC`). Bases: Python names, class objects, `define-python-class` names; none = `object`. `methods`: `((name callable &key kind setter) …)`; `attributes`: plist or alist; `module`: `__module__` (`"__main__"`) |
| `(define-python-class name (bases…) items…)` | Sugar: the class `MyName` (or `(:name "…")`) and the constructor function `name`. Items: `(method (self …) body…)`, `(:static / :class / :abstract / :property method (…) body…)`, `(:value method form)`, `(:attribute name form)`, `(:doc …)`, `(:module …)`, `(:metaclass form)`. Made when Python runs, as for modules |
| `(find-python-class name)` | The class object of a `define-python-class` |
| `(py-super class self)` | `super(class, self)`; zero-argument `super()` cannot work (no `__class__` cell) |

- Methods are Python functions calling the Lisp function, so they bind:
  `self` comes first, as a `python-object`; keywords as for `py-function`.
  Method names: a string, or a symbol (`get-name` → `get_name`, `__len__`).
- Kinds: `:method` (default), `:static`, `:class` (gets the class first),
  `:property` (getter; `:setter`), `:abstract` (`abc.abstractmethod`).
- Dunder methods work (`__len__`, `__iter__`, `__call__`, `__eq__`,
  `__enter__` / `__exit__`, …). `__init__`'s value is dropped; NIL from
  `__eq__`, the other comparisons, `__bool__` and `__contains__` is `False`.
  `__iter__` must return an iterator (`(py:py-call "iter" …)`, `py-generator`).
- An `async def` method: put a `py-async:py-async-function` result in
  `methods` (or `(:value name …)`); it binds the same way.
- Instances are ordinary Python objects: Python code calls their methods,
  `isinstance` works, they round-trip as the same object. Abstract base
  classes from Python can be implemented in Lisp; one with a missing
  abstract method fails to instantiate, as in Python.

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
`lisp.eval("(+ 1 2)")`, `lisp.function("cl:list")` (also `"(setf foo)"`),
`lisp.symbol_value("*print-base*")`; names are read in the `package=`
argument, else in `*lisp-module-package*` (`"CL-USER"`);
`lisp.LispError`, `lisp.LispUnwind`, `lisp.Object`, `lisp.Function`,
`lisp.Iterator`, `lisp.Buffer`.

## Async

A separate system, `python-backend-cffi/async` (package
`python-backend-cffi/async`, nickname `py-async`), on the stack's promises
([event-protocol](https://github.com/egao1980/event-protocol) 0.7.0
`event-protocol/promises`) and
[cl-stack-executors](https://github.com/egao1980/cl-stack-executors). The
core system has no event-loop dependency.

```lisp
(py:py-exec "async def add(a, b):
    await asyncio.sleep(0.1)
    return a + b")
(py-async:py-await (py:py-call "add" 1 2) :timeout 5)          ; → 3, this thread blocks
(py-async:py-promise (py:py-call "add" 1 2) :loop *event-loop*) ; a stack promise
(py:py-exec "async def twice(f, x): return 2 * await f(x)")
(py-async:py-await (py:py-call "twice" (py-async:py-async-function (lambda (x) (sleep 1) x)) 21))  ; → 42
```

| asyncio | Lisp |
| --- | --- |
| `await aw` (from sync code) | `(py-await aw &key timeout)`: blocks the calling thread, → the result (converted) |
| `asyncio.ensure_future(aw)` / `run_coroutine_threadsafe` | `(py-promise aw &key loop backend token)` → a `make-promise` promise; `gather`, `with-task-group` compose with it |
| coroutine, `Task`, asyncio / concurrent `Future`, `__await__` | all accepted by both |
| a Lisp promise or executor future, awaited in Python | passed as an argument it converts to `lisp.Promise` (awaitable on any loop); `(py-awaitable x &key loop backend token)` |
| `async def` implemented in Lisp | `(py-async-function fn &key name doc executor loop backend)`: a coroutine function; `fn` runs on an executor thread |
| a named `async def` from Lisp | `(define-python-async-function (name &key python-name module) lambda-list body…)`: a Lisp function, and `module.python_name` (default `__main__`) as its coroutine function, installed when Python runs (now or at `start-python`) |
| `task.cancel()` from Lisp | `(cancel-promise p)`: the coroutine sees `CancelledError` |
| `task.cancel()` / `wait_for` timeout in Python | the Lisp promise is rejected with `python-task-cancelled`, its token cancelled; in a Lisp async function `*cancel-token*` is cancelled |
| `asyncio.wait_for(aw, s)` from Lisp | `:timeout s` → `await-timeout`; the task is cancelled |
| `async for x in ai` | `(do-python-async (x ai) …)`, `(py-async-iterator ai &key timeout)` → closure; early exit awaits `aclose()` |
| async generator implemented in Lisp | `(py-async-generator fn &key close executor)`: `fn` → `(values item more-p)`, may block |
| `async with m as x` | `(with-python-async-context ((x m)) …)`, `call-with-python-async-context`; exits as `with-python-context` |
| the loop | `(asyncio-loop)`, `(use-asyncio-loop loop)` (a caller's running loop; `nil`: our own again), `(stop-asyncio-loop)` |

Errors cross await points as in the sync path:

| Raised in | Seen as |
| --- | --- |
| a coroutine (Python exception) | `python-error` from `py-await`, or the promise's rejection |
| a Lisp async function body (a condition) | `lisp.LispError` in Python; back in a Lisp `py-await`, the same condition (`eq`) |
| a Lisp promise rejected with `await-timeout` | `lisp.LispTimeoutError` (a `LispError` and a `TimeoutError`) |
| a Lisp promise rejected with an `event-canceled` | the awaiting Python task is cancelled |
| a cancelled Python task | `python-task-cancelled` (an `event-canceled`: task groups count it as a cancel, not a failure) |

Threading model:

- One asyncio loop per interpreter, made on first use: a Python thread
  (`lisp-asyncio`) runs `loop.run_forever()`. Lisp schedules onto it only with
  `run_coroutine_threadsafe` / `call_soon_threadsafe`.
- Python → Lisp: a done callback (a Lisp function) runs on the asyncio thread
  and settles the `make-promise` promise. With `:loop`, Blackbird callbacks
  then hop to that stack loop (`wake-call`); without, they run on the asyncio
  thread. `py-await` waits on the promise's condition variable.
- Lisp → Python: Lisp settles a `concurrent.futures.Future` from any thread;
  `lisp.Promise.__await__` is `asyncio.wrap_future`, so any running loop can
  await it. A cancel from Python reaches Lisp through that future's done
  callback.
- Lisp async function bodies and Lisp generator steps run on
  `*async-executor*` (default: a 16-thread pool), never on the asyncio thread.
  The asyncio thread only converts arguments and submits.

Limits:

- `stop-python` stops the loop first: pending tasks are cancelled and given
  `*stop-timeout*` (5 s), async generators and the default executor are shut
  down, the thread joined. Pending `py-promise`s are rejected with
  `python-task-cancelled`. Queued Lisp async bodies are dropped; running
  ones finish on their own, and their results are dropped. A loop given to
  `use-asyncio-loop` is left alone: stop it before `stop-python`.
- `py-await` on the thread running the awaitable's loop (a sync Lisp callback
  called from a coroutine) signals `py-await-on-loop-thread` instead of
  deadlocking. Use `py-promise` there, or make the callback a
  `py-async-function`.
- Cancel is cooperative. A blocking Lisp body on an executor thread is not
  interrupted: it sees `*cancel-token*` cancelled when it checks
  (`check-cancel`). A running `concurrent.futures` work item cannot be
  cancelled either.
- Lisp async bodies that `py-await` hold an executor thread while they wait:
  nesting deeper than the pool size deadlocks (the re-entrancy test nests 5).
- Without `:loop`, tokens are cancelled on the asyncio thread
  (`request-cancel`); give `:loop` when the token has loop-bound callbacks.
- A result takes the promise's first value only.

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
| `python-task-cancelled`, `py-await-on-loop-thread`, `asyncio-loop-error` | async, see above | |
| `python-module-not-found` | `define-python-module`: the module does not import | `install-python-package`, `retry`, `continue` |
| `python-class-undefined` | `find-python-class` before the class was made | |

All are `python-backend-error`. One interpreter per image. CPython does not
re-initialise reliably (extension modules keep state), so treat
`stop-python` as final.

## Tests

```sh
cl-repo test                                     # uv's default Python (3.13+)
PYTHON_BACKEND_CFFI_PYTHON=3.14t UV_PYTHON_PREFERENCE=only-managed cl-repo test
```

The suite starts Python once per process, so run it once per version. One
test system, `python-backend-cffi/tests`, runs in file order in one process:
the core suite, the async suite (package `python-backend-cffi/async/tests`;
it loads `event-backend-libuv` for the gather / task group tests), then the
final `stop-python` test (package `python-backend-cffi/tests/final`). Every async wait has
a timeout, so a deadlock fails instead of hanging.
`PYTHON_BACKEND_CFFI_NUMPY=1` installs numpy (binary wheel) into the test venv
for the numpy tests; without it they are skipped (CI sets it). It
needs uv: it builds two wheels offline (`pyb-demo`, installed; `pyb-extra`,
installed by the missing-module test through the restart) and makes a fresh
venv through a fixture system. CI runs three OSes on 3.14 plus Linux × 3.13, 3.14, 3.15,
3.14t, 3.15t, all uv-managed.

## License

MIT
