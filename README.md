# python-backend-cffi

Embedded CPython for Common Lisp, through CFFI: no `python3-config`, and no
C compiler except on ECL (a small C shim, built at load). Python runs inside the Lisp image, in the venv
[asdf-python](https://github.com/egao1980/asdf-python) made. Calls go both
ways, arrays are shared without a copy, and asyncio meets the stack's
promises. Runs on SBCL, CCL and ECL (x86-64, arm64) and on ABCL (JVM, through
JNA); see [Lisp implementations](#lisp-implementations). Alpha: the API may
still change.

```lisp
(defsystem "music-analysis"
  :defsystem-depends-on ("python-backend-cffi")       ; brings asdf-python
  :depends-on ("python-backend-cffi" "python-backend-cffi/async" "buffer-protocol")
  :components ((:python-requirements "python" :packages ("numpy>=2"))
               (:cffi-python "python-cffi")              ; starts Python in that venv
               (:file "analysis" :depends-on ("python-cffi"))))
```

`(asdf:load-system "music-analysis")` installs numpy into the venv, then
starts CPython in the image.

- A file that calls Python at load names `"python-cffi"` in `:depends-on`
  (or the system is `:serial t`). `:cffi-python` itself waits for
  `:python-requirements`.
- Venvs are shared between systems. If the shared one already runs another
  Python, `:python-version` signals `python-version-mismatch`; give the
  system its own with `:venv "music-analysis"`.

`analysis.lisp`:

```lisp
(defpackage #:music-analysis
  (:use #:cl)
  (:local-nicknames (#:py #:python-backend-cffi) (#:pa #:python-backend-cffi/async)))
(in-package #:music-analysis)

(py:py-call "math.sqrt" 16)                       ; → 4.0d0
(py:py-eval "[x * x for x in range(4)]")          ; → (0 1 4 9)
(py:py-call "sorted" '(3 1 2) :reverse t)         ; → (3 2 1)

;; Python calls a Lisp function
(py:py-call "list" (py:py-call "map" (lambda (x) (* x 10)) '(1 2 3)))   ; → (10 20 30)

;; numpy's memory, written from Lisp, no copy
(py:py-exec "import numpy as np; a = np.arange(6.0).reshape(2, 3)")
(stack-buffer:with-buffer (b (py:py-buffer "a" :writable t))
  (setf (stack-buffer:buffer-ref b 0) 10d0))
(py:py-eval "float(a.sum())")                     ; → 25.0d0

;; await a coroutine
(py:py-exec "import asyncio
async def slow_add(a, b):
    await asyncio.sleep(0.1)
    return a + b")
(pa:py-await (py:py-call "slow_add" 1 2) :timeout 5)   ; → 3
```

## Install

```sh
cl-repo install python-backend-cffi
```

Or name it in `:depends-on` and run `cl-repo sync`. It needs
[uv](https://docs.astral.sh/uv/) (or pip) for asdf-python, and a Python with
a shared libpython: uv-managed Pythons have one; on Debian/Ubuntu the system
Python needs the `libpython3.x` package.

`(:cffi-python "name" :from "python")` starts Python at load in the venv of
the system's `:python-requirements` component `:from` (default: the first
one). It needs a name of its own (ASDF wants distinct names). It loads
after that component, so `:serial` is not needed. From the REPL: `(py:start-python venv)` with an asdf-python venv name or path (`nil`
= the default venv, made when missing).

## Python versions

| Python | Runtime class | Init |
| --- | --- | --- |
| 3.13 | `python-3.13` | `Py_SetProgramName` + `Py_InitializeEx(0)` |
| 3.14, 3.14t | `python-3.14`, `python-3.14t` | PEP 741 `PyInitConfig` |
| 3.15, 3.15t | `python-3.15`, `python-3.15t` | PEP 741 `PyInitConfig` |

`t` = free-threaded build (mixin `free-threaded`): Lisp threads call Python
in parallel. Other versions signal `unsupported-python-version`.

At start a detector asks the venv's python for its version and libpython
(`sysconfig`), and picks the runtime class; each version has one file in
`src/versions/`, and the common code never checks version numbers.

To pick the version, give asdf-python `:python-version`:

```lisp
(:python-requirements "python" :packages ("numpy") :python-version "3.14t")
```

or set `ASDF_PYTHON_VERSION=3.14t`. With a version given, uv uses a
uv-managed Python and fetches it when missing.

## Calling Python

| Function | Does |
| --- | --- |
| `(py-eval code &key globals locals raw)` | Value of an expression (namespace `__main__`) |
| `(py-exec code &key globals locals)` | Run statements |
| `(py-import name)` | The module object |
| `(py-call callable &rest args)` | Call by name (`"len"`, `"math.sqrt"`, a `__main__` global) or object. Keywords: `:max-size 1` → `max_size=1`; a name with a lowercase letter goes as written, `:|A_ub|` → `A_ub` |
| `(py-funcall callable &rest args)` | Positional arguments only (keywords are values) |
| `(py-apply callable args &optional kwargs)` | `callable(*args, **kwargs)`: `kwargs` a plist or hash table; a string key goes as written, which an all-capitals name needs (`'("X" 1)`: `:x` and `:|X|` are one keyword) |
| `(py-method object name &rest args)` | Call a method |
| `(py-attr object name &key raw)`, `(setf py-attr)` | Attributes |

A string as `object` or `callable` is a name to look up (modules are
imported on the way), not a `str` value. `:none`, `:true`, `:false` are
values, so they can be positional.

A call from Lisp runs under a Python frame of `__main__`, so code that
inspects its caller works: `(py-method df "query" "age > @limit")` in pandas
finds the `__main__` global `limit`.

```lisp
(py:py-apply "max" '(3 9 4))                      ; → 9
(py:py-apply "sorted" '((3 1 2)) '(:reverse t))   ; → (3 2 1)
(py:py-attr (py:py-import "sys") "maxsize")       ; → 9223372036854775807
```

Lifecycle:

| Function | Does |
| --- | --- |
| `(start-python &optional venv)` | Start CPython in an asdf-python venv. → the runtime |
| `(stop-python)` | Finalize. Final for this image (see Limits). `*stop-python-hooks*` run first |
| `(python-running-p)`, `(python-version)`, `(free-threaded-p)`, `(current-runtime)` | State |
| `(supported-python-versions)` | `("3.13" "3.14" "3.14t" "3.15" "3.15t")` |
| `(call-when-python-runs key function)` | Call now if Python runs, else at `start-python`; `key` replaces an earlier entry |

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
| `numpy.generic` (`np.float64`, `np.int64`, `np.bool_`, `np.complex128`, …) | its `.item()` converts once to a `double-float`, integer, `t` / `nil` or complex. A result that is still a NumPy scalar (`longdouble`, `clongdouble`) stays a `python-object` to preserve precision. Checked only when `numpy` is already in `sys.modules` (never imported by the backend); `:raw t` / `*convert*` `nil` keep the `python-object` |
| callable | ← a Lisp function; back as the same function |
| `lisp.Object` proxy | ← any other Lisp object (CLOS instance, structure, symbol …); back as the `eq` object |
| `lisp.Promise` | ← a Blackbird promise or executor future (async system loaded) |

`:raw t` or `*convert*` `nil` keeps the `python-object`. Both directions are
generic functions: `lisp-to-python` and `python-to-lisp` take new methods.

## Objects

A `python-object` holds one strong reference. When the GC collects it, the
decref is queued and done by the next call into Python, never from the GC's
thread. `(py-release o)` drops it now; `(py-drain-releases)` flushes the
queue.

The first argument is a designator, as for `py-attr`: a `python-object`, a
name, or another Lisp value (converted). Operands, keys and items are values
(a string is a `str`).

| Function | Python |
| --- | --- |
| `(py-item o key &key raw)`, `(setf py-item)`, `(py-delete-item o key)` | `o[key]`, `o[key] = v`, `del o[key]` |
| `(py-length o)`, `(py-contains o x)` | `len(o)`, `x in o` |
| `(py-str o)`, `(py-repr o)` | `str(o)`, `repr(o)` |
| `(py-hash o)`, `(py-true-p o)` | `hash(o)`, `bool(o)` |
| `(py-equal a b)` | `a == b` as T / NIL |
| `(py-compare op a b &key raw)` | `:< :<= := :/= :> :>=` (numpy gives an array) |
| `(py-operator op a &optional b)` | `:+ :- :* :/ :// :% :** :@ :<< :>> :& :\| :^`, unary `:neg :pos :invert :abs` |
| `py+ py- py* py/ py// py% py** py-neg py-abs` | the same, named |
| `(py-isinstance o class)`, `(py-type o)`, `(py-dir o)` | `isinstance`, `type`, `dir` |

```lisp
(py:py-item (py:py-eval "{'a': 1}" :raw t) "a")   ; → 1
(py:py+ "a" "b")                                  ; → "ab"
(py:py-compare :< 1 2)                            ; → T
```

`print-object` shows `repr`, cut at `*python-print-length*` (120)
characters; a failing `repr` prints `?`.

## Iteration

```lisp
(py:do-python (x (py:py-call "range" 3)) (print x))    ; as DOLIST
(let ((next (py:py-iterator (py:py-call "iter" '(1 2)))))
  (funcall next)                                       ; → 1, T … then NIL, NIL
  (funcall next :close))                               ; stop early
(py:py-call "list" (py:py-generator (let ((i 0)) (lambda () (if (< i 3) (values (incf i) t) (values nil nil))))))   ; → (1 2 3)
```

- `do-python` and `py-iterator` take any iterable. Leaving `do-python` early
  (`return`, `throw`, an error) calls the iterator's `close()`, so a
  generator's `finally` runs then, not at a later GC.
- From Python, `iter()` of a Lisp list, vector or hash table proxy is lazy:
  lists and vectors are walked in place; hash tables yield keys taken at
  `iter()` time; a size change raises `RuntimeError`, as for `dict`.
- `py-generator` turns a closure returning `(values item more-p)` into a
  Python iterator. It runs without the GIL.

## Context managers

```lisp
(py:with-python-context ((f (py:py-call "open" "notes.txt")))
  (py:py-method f "read"))
```

`with-python-context` is `with`; several bindings nest;
`call-with-python-context` is the function form.

| Body leaves by | `__exit__` gets | A true result |
| --- | --- | --- |
| normal return | `None, None, None` | ignored |
| `python-error` | that exception | suppresses it (the form returns NIL) |
| a Lisp error | `lisp.LispError` (`.condition`) | suppresses it |
| `throw`, `return-from`, `go`, a restart | `lisp.LispUnwind` | ignored: the exit goes on |

An error calls `__exit__` when it leaves the body's own handlers, before
outer handlers run (as in Python).

## Python calls Lisp

```lisp
(py:py-exec "def apply(f, *a, **kw): return f(*a, **kw)")
(py:py-call "apply" (lambda (x &key (scale 1)) (* x scale)) 3 :scale 2)   ; → 6
(py:py-function #'string-upcase :name "upcase")   ; a named callable
(py:py-proxy (vector 1 2 3))                      ; shared, not copied
```

A Lisp function passed to Python becomes a callable: positional arguments,
then keywords (`max_size=1` → `:max-size 1`). It works from any Python
thread, on GIL and free-threaded builds; the GIL is released while the Lisp
body runs.

Other Lisp objects go as `lisp.Object` proxies: attributes are slots
(`p.first_name` ↔ `first-name`), `len` / `[]` / iteration for sequences and
hash tables, `repr` is `prin1`, `==` and `hash` by identity. The object stays
alive while Python holds a proxy.

| In the callback | In Python | Back in the Lisp caller |
| --- | --- | --- |
| a serious condition | `lisp.LispError` (`str` = report, `.condition`) | the same condition (`eq`) signalled again |
| `throw`, `return-from`, `go`, an outer restart or `handler-case` | `lisp.LispUnwind` (a `BaseException`; `finally` runs) | the exit completes, values and all |
| a Python error from a nested call | that exception | `python-error` |

Exits are stopped at the callback boundary and finished on the Lisp side, so
no Lisp unwind crosses C frames (the host's job: SBCL internals in
`src/hosts/sbcl.lisp`, CCL catch frames in `src/hosts/ccl.lisp`). A host without `:exact-exits` drops the exit: Python
still sees `lisp.LispUnwind`, the Lisp caller gets `lisp-exit-lost`.

The module `lisp` is importable in Python: `lisp.eval("(+ 1 2)")`,
`lisp.function("cl:list")` (also `"(setf foo)"`),
`lisp.symbol_value("*print-base*")`. Names are read in the `package=`
argument, else in `*lisp-module-package*` (`"CL-USER"`). Also there:
`LispError`, `LispUnwind`, `Object`, `Function`, `Iterator`, `Buffer`.

```lisp
(py:py-eval "__import__('lisp').eval('(+ 1 2)')")   ; → 3
```

## Zero-copy arrays

Both ways go through [buffer-protocol](https://github.com/egao1980/buffer-protocol)
(package `stack-buffer`).

```lisp
;; Python → Lisp
(stack-buffer:with-buffer (b (py:py-buffer (py:py-eval "np.zeros((2, 3))" :raw t) :writable t))
  (setf (stack-buffer:buffer-ref b 4) 1d0)      ; numpy sees it
  (py:py-buffer-shape b))                       ; → (2 3)

;; Lisp → Python
(let ((b (stack-buffer:make-buffer 6 :element-type :f64 :kind :static)))
  (py:py-call "numpy.asarray" (py:py-memoryview b :shape '(2 3))))   ; float64 (2, 3), same memory
```

A `:lisp` buffer lives in the moving heap. Share it for a scope:

```lisp
(let ((b (stack-buffer:make-buffer 3 :element-type :f64 :initial-element 1d0)))
  (py:with-python-view (mv b)                   ; the vector is pinned here
    (setf (py:py-item mv 0) 5d0)                ; Python writes the Lisp vector
    (py:py-method mv "tolist")))                ; → (5.0d0 1.0d0 1.0d0)
```

| Function | Does |
| --- | --- |
| `(py-buffer o &key writable)` | A `:foreign` stack buffer over `o`'s memory (`PyObject_GetBuffer`) |
| `(py-buffer-shape b)`, `(py-buffer-strides b)`, `(py-buffer-format b)` | Dimensions, byte strides, struct format |
| `(py-memoryview b &key shape)` | A `memoryview` over a `:static` / `:foreign` stack buffer, C order |
| `(with-python-view (mv b &key shape) body…)` | A `memoryview` for the body only, any kind (`:lisp` pinned); `call-with-python-view` |
| `(python-view-pins)` | `:lisp` vectors still pinned after their scope (see below) |

| Format | Element type |
| --- | --- |
| `b h i l q n` / `B H I L Q N c ?` | `:i8 … :i64` / `:u8 … :u64`, by item size |
| `f`, `d` | `:f32`, `:f64` |

Native byte order only.

Lifetimes:

- `py-buffer`: the view holds the exporter. A `bytearray` can't resize until
  the stack buffer is released (`stack-buffer:release`, `with-buffer`). A view
  the GC collects is released through the decref queue.
- `py-memoryview`: a `lisp.Buffer` exporter holds its own slice of the stack
  buffer, kept alive by every memoryview or numpy array made from it. So Lisp
  may release its buffer first: the memory lives until Python is done.
- `:lisp` buffers live in the moving heap: `py-memoryview` refuses them.
  `with-python-view` shares them:
  - the vector is pinned by the host (SBCL: `sb-sys:with-pinned-objects`; CCL can't pin, see below) for the body, so a GC
    can't move it;
  - at exit the memoryview is released: Python raises `ValueError` on it, and
    a new export from its `lisp.Buffer` raises `BufferError`;
  - an export still alive at exit (a numpy array or a slice made in the body)
    can't be revoked. A pin thread keeps the vector pinned until Python drops
    it, with the warning `python-view-escaped`. Python may still write the
    vector meanwhile. One thread per such buffer: drop arrays inside the body.
  - writes go both ways, with no locking: don't write the same elements from
    Lisp and Python at once.
  - a host without `:pinned-views` (CCL) can't pin: `with-python-view` of a
    `:lisp` buffer signals `python-buffer-movable`; restart `copy-buffer`
    shares a copy (Python's writes don't reach the vector). Use `:static`
    buffers there for zero-copy.
- a host with `:stable-lisp-buffers` (ECL: Boehm never moves objects)
  shares `:lisp` buffers as they are: `py-memoryview` accepts them,
  `with-python-view` pins nothing and warns about nothing, and what Python
  keeps keeps the vector alive.

| Condition | When | Restart |
| --- | --- | --- |
| `python-buffer-not-contiguous` | not C-contiguous (`a.T`, `mv[::2]`) | `copy-buffer`: a C-ordered copy |
| `python-buffer-format-unsupported` | other formats (`e`, structs) | `use-octets`: the same memory as `:u8` |
| `python-buffer-movable` | `py-memoryview` of a `:lisp` buffer; `with-python-view` of one without `:pinned-views` | `copy-buffer`: export a `:static` copy |
| `python-view-escaped` (warning) | a `with-python-view` scope ends while Python holds exports | |
| `python-buffer-shape-mismatch` | `:shape` does not hold the elements | |

The four errors are `python-buffer-error`.

## Modules as packages

```lisp
(py:define-python-module "math" :package "PY-MATH" :functions ("sqrt" "pi"))
(py-math:sqrt 16)                                ; → 4.0d0
(py-math:pi)                                     ; → 3.141592653589793d0, read live
(py:define-python-module "json" :package "PY-JSON" :functions ("dumps"))
(py-json:dumps (vector 1 2) :sort-keys t)       ; → "[1, 2]"
```

`(define-python-module module &key package only except prefix reload submodules functions cache)`
(options literal, not evaluated):

| Option | Does |
| --- | --- |
| `:package` | Lisp package (default: the module upcased, `"os.path"` → `OS.PATH`); made when missing, using no other package; symbols exported |
| `:only`, `:except` | Python names to keep / drop. Default: `__all__`, else names without a leading `_` |
| `:prefix` | Put before every Lisp name |
| `:submodules` | Names (`("linalg")`), or `t` for every public submodule, one level; each in `PACKAGE.SUB` |
| `:reload` | `importlib.reload` before introspection |
| `:functions` | Python names declared up front: symbols and working stubs exist from load time on |
| `:cache` | `nil`: skip the module cache for this module (default `t`) |

| Python | Lisp |
| --- | --- |
| function | a function, arglist from `inspect.signature`; docstring = signature + `__doc__` |
| class | a constructor function |
| anything else | an accessor of no arguments, reading the attribute on each call |
| `async def` | a function returning a coroutine: `(pa:py-await (my-mod:fetch …))` |

Names are kebab-case (`zip_longest` → `zip-longest`, `getLogger` →
`get-logger`, `python-name-to-lisp`). Two Python names with one kebab name:
the second keeps its exact name.

| Python parameter | Lisp |
| --- | --- |
| positional, no default | required |
| default (positional or keyword), keyword-only | `&key` (`(count :start 5)`, not `(count 5)`) |
| positional-only with default (`f(a, b=2, /)`) | `&optional` |
| `**kwargs` | `&allow-other-keys` |
| `*args`, or `&optional` and `&key` together, or no signature (many builtins) | `(required… &rest args)`, read as `py-call` reads arguments |

Keywords go back by their Python names (`:max-items` → `maxItems`).

When introspection runs: the macro expands to an `eval-when` call holding
only the options, so a fasl never carries one machine's module contents. The
call makes the package and the `:functions` stubs, then defines the wrappers
from the live module when Python runs: right away (at load, or at compile
time if the compiling image runs Python), else at `start-python`. The
trade-off: code compiled before introspection can only name the
`:functions` symbols (the reader needs them). So list every name you call
from compiled code in `:functions`, as above; those work before
introspection and get their exact arglist after it.

Module cache: the compiled wrappers go into a cache fasl under the venv's
`.asdf-python/python-backend-cffi/modules/`, one per package, options,
module version and files (mtimes, sizes), Python build, library, Lisp
implementation and version. Later starts load it after a key check; a stale or unreadable file
means live introspection, silently, and a new file. `*module-cache*`: `t`
(default), a directory, or `nil` (off). `:reload` never uses it, nor does a
module made at run time (no file, not built in).

numpy, 3.14 and 3.14t alike:

| Machine | Live | From the cache |
| --- | --- | --- |
| Apple M-series | 0.25–0.30 s (first time up to 0.07 s more: writes ~1.5 MB) | 0.01 s |
| GitHub Linux runner | 0.9–1.0 s | 0.01 s |
| GitHub Windows runner | 0.7–1.3 s | 0.02–0.03 s |

A module that does not import signals `python-module-not-found`. Restarts:
`install-python-package` (optional requirement; installs into the running
venv through asdf-python, then imports again), `asdf:retry`, `continue`
(skip the definition).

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
(py:py-make-class "Square" '()                    ; the function form
  :methods (list (list "area" (lambda (self) (expt (py:py-attr self "side") 2)))))
```

| Function | Does |
| --- | --- |
| `(py-make-class name bases &key methods attributes doc metaclass module)` | A class by `types.new_class` (the bases' metaclass applies). `methods`: `((name callable &key kind setter) …)`; `attributes`: plist or alist |
| `(define-python-class name (bases…) items…)` | The class `Name` (or `(:name "…")`) and the constructor function `name`. Items: `(method (self …) body…)`, `(:static / :class / :abstract / :property method (…) body…)`, `(:value method form)`, `(:attribute name form)`, `(:doc …)`, `(:module …)`, `(:metaclass form)`. Made when Python runs |
| `(find-python-class name)` | The class object of a `define-python-class` |
| `(py-super class self)` | `super(class, self)` (zero-argument `super()` can't work) |

- Methods are Python functions calling the Lisp function, so they bind:
  `self` comes first, as a `python-object`.
- Kinds: `:method` (default), `:static`, `:class`, `:property` (`:setter`),
  `:abstract`.
- Dunder methods work. `__init__`'s value is dropped; NIL from comparisons,
  `__bool__` and `__contains__` is `False`.
- An `async def` method: a `py-async-function` result in `methods`.
- Instances are ordinary Python objects: `isinstance` works, they round-trip
  as the same object.

## CLOS classes as Python types

```lisp
(defclass account ()
  ((owner :initarg :owner :accessor account-owner)
   (balance :initarg :balance :initform 0 :accessor account-balance)))
(defgeneric deposit (account amount)
  (:method ((a account) amount) (incf (account-balance a) amount)))

(py:py-export-class 'account :methods '(deposit))  ; before or after start-python
```

```python
import lisp
from lisp.types import Account
a = Account(owner="ann")    # make-instance 'account :owner "ann"
a.deposit(10)               # (deposit a 10)
a.balance += 5              # through the accessors
isinstance(a, lisp.Object)  # True
```

`(py-export-class class &key name module methods slots doc)`: instances of
`class` and its subclasses then cross as the type `name` (default
`account` → `Account`) in `module` (default `lisp.types`).
`(find-python-type class)` gives the type.

- Bases: the nearest exported classes in the class precedence list, else
  `lisp.Object`. Diamonds work; when C3 refuses, `python-type-mro-conflict`.
- Slots: attributes (`x-pos` → `x_pos`), read and written through the slot's
  reader / writer when it has one, looked up at each access. Unbound →
  `AttributeError`; `del` → `slot-makunbound`. `:slots`: a list hides the rest.
- `:methods`: generic function names, or `(python-name gf &key kind)` with
  `:kind :property`. Looked up at each call; dunders work (`("__lt__" less)`).
- `T(**kw)` → `make-instance` with `:kw` initargs; positional → `TypeError`.
- `repr` from `print-object`; `==` and `hash` by identity; back as the `eq`
  object. `py-proxy` still gives a plain `lisp.Object`.
- `defclass` again: bases follow; slots and methods are read at access time.
- Python subclasses: in Lisp the instance is the CLOS object (generic
  functions see the Lisp class only). While Python holds it, it goes back to
  Python as the same Python object, with its attributes and overrides; once
  Python drops it, as the exported type. A subclass with other constructor
  arguments overrides `__new__` and calls `super().__new__(cls, **initargs)`.

## Async

A separate system, `python-backend-cffi/async` (package
`python-backend-cffi/async`, nickname `py-async`), on
[event-protocol](https://github.com/egao1980/event-protocol) promises
(`event-protocol/promises`) and
[cl-stack-executors](https://github.com/egao1980/cl-stack-executors). The
core system has no event-loop dependency.

```lisp
(pa:py-await (py:py-call "slow_add" 1 2) :timeout 5)            ; → 3, this thread blocks
(pa:py-promise (py:py-call "slow_add" 1 2))                      ; a stack promise
(py:py-exec "async def twice(f, x): return 2 * await f(x)")
(pa:py-await (py:py-call "twice" (pa:py-async-function (lambda (x) (sleep 0.1) x)) 21))   ; → 42
```

The stack's `gather` runs on an event loop, so it needs a backend
(`event-backend-libuv`), and each `py-promise` is told the loop:

```lisp
(event-protocol/promises:run-promise
 (lambda ()
   (apply #'event-protocol/promises:gather
          (loop for i below 100
                collect (pa:py-promise (py:py-call "asyncio.sleep" 0.2d0 :result i)
                                       :loop event-protocol:*event-loop*))))
 :backend (make-instance 'event-backend-libuv:libuv-backend) :timeout 20)
;; → (0 1 … 99), in about 0.2 s
```

| asyncio | Lisp |
| --- | --- |
| `await aw` (from sync code) | `(py-await aw &key timeout)`: blocks the calling thread |
| `asyncio.ensure_future(aw)` | `(py-promise aw &key loop backend token)` → a promise; `gather`, `with-task-group` compose with it |
| coroutine, `Task`, asyncio / concurrent `Future` | all accepted by both |
| a Lisp promise or executor future, awaited in Python | passed as an argument it becomes a `lisp.Promise`, awaitable on any loop; `(py-awaitable x &key loop backend token)` |
| `async def` written in Lisp | `(py-async-function fn &key name doc executor loop backend)`; `fn` runs on `*async-executor*` |
| a named `async def` from Lisp | `(define-python-async-function (name &key python-name module) lambda-list body…)` |
| `task.cancel()` from Lisp | `(cancel-promise p)`: the coroutine sees `CancelledError` |
| `task.cancel()` in Python | the promise is rejected with `python-task-cancelled`; a Lisp body sees `*cancel-token*` cancelled |
| `asyncio.wait_for(aw, s)` | `:timeout s` → `await-timeout`; the task is cancelled |
| `async for x in ai` | `(do-python-async (x ai) …)`, `(py-async-iterator ai &key timeout)` (call it with `:close` to stop early) |
| async generator written in Lisp | `(py-async-generator fn &key close executor)`: `fn` → `(values item more-p)` |
| `async with m as x` | `(with-python-async-context ((x m)) …)`, `call-with-python-async-context` |
| the loop | `(asyncio-loop)`, `(use-asyncio-loop loop)`, `(stop-asyncio-loop)`, `*stop-timeout*` |
| a module of `async def`s | `(define-python-async-module module &key coroutines timeout …)`: see below |

| Raised in | Seen as |
| --- | --- |
| a coroutine | `python-error` from `py-await`, or the promise's rejection |
| a Lisp async body (a condition) | `lisp.LispError` in Python; back in Lisp, the same condition (`eq`) |
| a Lisp promise rejected with `await-timeout` | `lisp.LispTimeoutError` (also a `TimeoutError`) |
| a Lisp promise rejected with an `event-canceled` | the awaiting task is cancelled |
| a cancelled Python task | `python-task-cancelled` (an `event-canceled`) |

Threading model:

- One asyncio loop per interpreter, made on first use: a Python thread
  (`lisp-asyncio`) runs `loop.run_forever()`. Lisp schedules onto it with
  `run_coroutine_threadsafe`. `use-asyncio-loop` takes a caller's loop instead.
- Python → Lisp: a done callback on the asyncio thread settles the promise.
  With `:loop`, promise callbacks then hop to that stack loop.
- Lisp → Python: Lisp settles a `concurrent.futures.Future` from any thread;
  `lisp.Promise.__await__` wraps it for whatever loop awaits it.
- Lisp async bodies and generator steps run on `*async-executor*`, never on
  the asyncio thread. Default: the backend's own pool, see below.

Limits:

- `stop-python` stops the loop first: pending tasks are cancelled and get
  `*stop-timeout*` (5 s); pending `py-promise`s are rejected. Queued Lisp
  bodies are dropped, running ones finish and their results are dropped.
- `py-await` on the thread that runs the awaitable's loop signals
  `py-await-on-loop-thread` instead of deadlocking: use `py-promise` there.
- Cancel is cooperative: a blocking Lisp body sees `*cancel-token*`
  cancelled only when it checks.
- Nesting Lisp ↔ Python deeper than `*async-max-workers*` (256) waits for a
  thread forever: use a `:timeout`. An executor of your own in
  `*async-executor*` does not grow: there the limit is its worker count.

The default pool grows while bodies wait (#14):

- Up to `*async-workers*` (16) bodies run at once.
- A body inside `py-await` counts as blocked: a queued body then gets a new
  thread, up to `*async-max-workers*` (256) threads in all.
- Threads beyond `*async-workers*` exit after `*async-keep-alive*` (30) idle
  seconds. The three are read when the pool is made (first use).
- `(call-blocking fn)` marks any other wait in a body the same way, e.g.
  `(call-blocking (lambda () (wait-promise p)))`.

Module wrappers that await (#16): `define-python-async-module` takes the
options of `define-python-module`, plus `:coroutines` and `:timeout`. Plain
functions are wrapped as in the core.

```lisp
(pa:define-python-async-module "pyb_demo" :package "DEMO-AWAIT" :only ("slow_add") :timeout 5)
(demo-await:slow-add 1 2)                       ; → 3, awaited for you
(pa:define-python-async-module "pyb_demo" :package "DEMO-PROMISE" :only ("slow_add")
                               :coroutines :promise)
(demo-promise:slow-add 1 2)                     ; a stack promise of 3
```

| `:coroutines` | an `async def` wrapper returns |
| --- | --- |
| `:await` (default) | its result: `py-await` with `:timeout` seconds (`nil`: no limit) |
| `:promise` | a stack promise (`py-promise`) |
| `:coroutine` | the coroutine, as `define-python-module` |

## Low level

For extending the library or debugging a start.

| Name | Is |
| --- | --- |
| `python-runtime`, mixins `free-threaded`, `init-config-runtime`; `python-3.13` … `python-3.15t` | Runtime classes. Readers `runtime-version` (`"3.14.10"`), `runtime-version-list`, `runtime-library`, `runtime-executable`, `runtime-prefix`, `runtime-venv` |
| `(runtime-class-for version-list free-threaded)` | The class the detector picks |
| `initialize-interpreter`, `finalize-interpreter` | Generics a version file specialises |
| `(venv-build-info venv)`, `(python-build-info python)`, `(find-libpython info)` | What the detector reads: version, free-threaded, candidate libpython paths |
| `(with-python body…)` | A raw call: float traps masked, thread attached, GIL held, errors checked |
| `(wrap-pointer pointer &key class)`, `(python-object-pointer o)` | A new reference as a `python-object`, and back |
| `cffi-python`, `cffi-python-from`, `(cffi-python-source component)` | The ASDF component class, its `:from`, and the `:python-requirements` component it uses |

## Conditions and restarts

| Condition | When | Restarts |
| --- | --- | --- |
| `python-error` (type name, message, traceback, exception) | Python raised | |
| `python-running-elsewhere` (running, wanted) | `start-python` on another venv | `continue` (keep it), `restart-python` (stop, start the new one: unreliable) |
| `python-finalized` | `start-python` after `stop-python` | `continue` (initialise again anyway) |
| `python-not-running` | a call with no interpreter | |
| `python-not-found`, `no-shared-libpython`, `unsupported-python-version`, `python-library-mismatch`, `python-init-failed`, `python-symbol-missing` | start | |
| `python-object-released`, `odd-keyword-arguments` | arguments | |
| `python-buffer-error` and subtypes | zero-copy arrays | `copy-buffer`, `use-octets` |
| `lisp-exit-lost` | a `lisp.LispUnwind` raised again after its target is gone, or on a host without `:exact-exits` | |
| `host-unsupported` (host, operation) | a host protocol operation the running Lisp's host lacks | |
| `python-module-not-found` (module, venv, cause) | `define-python-module` | `install-python-package`, `asdf:retry`, `continue` |
| `python-class-undefined` | `find-python-class` before the class was made | |
| `python-type-mro-conflict` (class, bases, cause) | `py-export-class`: Python's MRO refuses the bases | `continue` at start |
| `python-task-cancelled`, `py-await-on-loop-thread` (awaitable), `asyncio-loop-error` (message) | async | |
| `python-view-escaped` (buffer, views), a warning | a `with-python-view` scope ends while Python holds exports | |

All but the warning are `python-backend-error`. Readers are named
`<condition>-<slot>` (`python-error-message`). Restart names match asdf-python and
python-backend-py4cl2 (`python-running-elsewhere`, `restart-python`).

## Interop

| Feature | Lisp → Python | Python → Lisp |
| --- | --- | --- |
| calls, keywords | done | done (callables, any thread) |
| values (numbers, strings, lists, dicts …) | done | done |
| other objects | done (`lisp.Object` proxies) | done (`python-object`) |
| errors | done (`lisp.LispError`, `eq` back) | done (`python-error`) |
| non-local exits through Python frames | done where the host has `:exact-exits` (SBCL, CCL, ECL, ABCL; recheck per release: #8, `ccl-exits-test`, `ecl-exits-test`, `abcl-exits-test`) | n/a |
| iteration | done (lazy proxies, `py-generator`) | done (`do-python`, `py-iterator`) |
| context managers | n/a | done (`with-python-context`) |
| zero-copy arrays | done (`py-memoryview`; `:lisp` buffers in `with-python-view`) | done (`py-buffer`) |
| async | done (`py-async-function`, `lisp.Promise`); nesting grows the pool | done (`py-await`, `py-promise`) |
| async iteration, async with | done | done |
| modules as packages | n/a | done; async-aware wrappers in `define-python-async-module` |
| subclass a Python class | n/a | done (`define-python-class`) |
| CLOS classes as Python types | done, opt in (`py-export-class`) | n/a |
| free-threaded builds | done on Linux, macOS and Windows | done |

## Lisp implementations

`python-backend-cffi` is the system to depend on everywhere. It loads
`python-backend-cffi/core` (portable code) plus the host for the running Lisp
(`python-backend-cffi/sbcl` …, through `:feature` dependencies). Same
packages, same API.

| | SBCL | CCL | ECL | ABCL |
| --- | --- | --- | --- | --- |
| status | done (x86-64, arm64) | done, 1.14 (x86-64, arm64) | done, 26.5.5 (x86-64, arm64; a C shim, needs a C compiler) | done, 1.9.3 on JDK 21+ (CFFI over JNA 5; no Java source, no build step) |
| `:exact-exits` | yes | yes (the exit's catch frame; `ccl-exits-test` guards the internals) | yes (ECL frame stack, in the C shim; `ecl-exits-test` guards the internals) | yes (a helper class catches the Java `ControlTransfer` and throws it again later; `abcl-exits-test` guards the internals) |
| `:pinned-views` | yes | no (only a GC-wide lock) | no, not needed (`:stable-lisp-buffers`) | no |
| `:stable-lisp-buffers` | no (moving GC) | no | yes (Boehm does not move) | no (copies) |
| `:foreign-thread-callbacks` | yes | Linux, FreeBSD x86-64 only (macOS: a CCL hang, see Limits) | yes, through C trampolines (thread imported at its first call, released when it ends) | yes (JNA attaches a Python thread once, detaches it when Python ends it) |
| zero-copy `:static` / `:foreign` | yes | yes | yes | yes (buffer-protocol 0.3.1: `:static` past `:u8 :u16 :u32` is foreign memory) |
| float traps | masked around calls | masked around calls (x86-64); none on arm64 | masked around calls | nothing to mask: C code runs with the JVM's FPU state, which never traps |
| stack bounds for CPython 3.14+ | SBCL's own C stack | nothing needed | nothing needed (host threads get 8 MiB+ stacks) | pthread stack minus the JVM guard zones |
| tested (CI) | Linux, macOS, Windows × 3.13–3.15t | Linux x86-64 × 3.14, 3.14t; macOS arm64 × 3.14 (local: 3.13–3.15t) | Linux x86-64 × 3.14, 3.14t; macOS arm64 × 3.14 (self-hosted Mac; local: 3.13, 3.14, 3.15, 3.14t, 3.15t) | Linux x86-64 × 3.14, 3.14t (local macOS arm64: 3.14, 3.15, 3.14t, 3.15t; 3.13 with `-Xss8m`) |

`(py:host-capabilities)` lists what the running host has. Without a
capability: exits end as `lisp-exit-lost`; `:lisp` buffers signal
`python-buffer-movable` (restart `copy-buffer`); everything else works.
Spike experiments: `docs/spikes/ccl/`, `docs/spikes/ecl/`, `docs/spikes/abcl/`.

### Writing a host

The host protocol is `src/host.lisp`; its docstrings are the spec. A host is
one file, `src/hosts/<lisp>.lisp` (system `python-backend-cffi/<lisp>`): a
subclass of `python-host`, methods for what it does better than the
defaults, `host-capability-list`, and `(setf *host* (make-instance …))` at
load. The null host (`python-host` itself) runs every default.

| Generic | Does | Default |
| --- | --- | --- |
| `host-capability-list`, `host-name` | capabilities, a name | `()`, `"null host"` |
| `host-call-with-foreign-float-traps` | traps around every call into Python | float-features, all masked |
| `host-call-with-lisp-float-traps` | Lisp's traps inside a callback | no change |
| `host-thread-stack-bounds` | the stack CPython may use on a thread (3.14+), less any guard zones | `nil` |
| `host-attach-callback-thread`, `host-detach-callback-thread` | a foreign thread's first callback; its end | `nil`, nothing |
| `host-make-thread` | threads the core starts | bt2, no condition trapping |
| `host-finalizer-thread-p` | a thread that must not call Python | `nil` |
| `host-call-stopping-exits`, `host-exit-live-p`, `host-resume-exit` | stop an exit at the callback boundary (or turn a host failure into a condition), check it, finish it | drop the exit |
| `host-call-with-pinned-vector` | a vector's data, pinned | `host-unsupported` |
| `host-foreign-symbol-pointer` | resolve libpython symbols | `cffi:foreign-symbol-pointer` |
| `host-callback-definition`, `host-callback-pointer` | define a C callback, its entry point (trampolines) | `cffi:defcallback`, `cffi:get-callback` |
| `host-function-name` | a compiled function's name | `function-lambda-expression` |
| `host-compile` | compile module wrappers quietly | `compile` |
| `host-compile-file`, `host-fasl-type` | compile the module cache file; its file type | `compile-file`, `"fasl"` |
| `host-define-function` | install a module wrapper with its docstring (and lambda list) | `(setf fdefinition)`, `(setf documentation)` |
| `host-forget-weak-key` | after each use of a core weak-key table: drop the key the table may cache | nothing |

## Limits

- SBCL, CCL and ECL on x86-64 and arm64, and ABCL: other Lisps need a host
  (see [Lisp implementations](#lisp-implementations)). Loading on another
  Lisp stops with "needs SBCL, CCL or ECL on x86-64 or arm64, or ABCL".
- CCL limits:
  - no pinned views: `with-python-view` of a `:lisp` buffer takes
    `copy-buffer`; use `:static` buffers for zero-copy;
  - no float traps on arm64 (CCL has none there);
  - macOS: no `:foreign-thread-callbacks`. A Python thread that called Lisp
    and ends while a GC starts can hang the image (CCL kernel: thread exit
    and GC suspend take the same lock). Calls from Python threads still run;
  - the first key slot of a weak-key hash table is never collected (CCL GC),
    so one leaked `py-buffer` or proxy at a time can miss its finalizer;
  - `ccl-exits-test` checks the CCL internals behind exits; recheck it on
    each CCL release.
- ECL limits:
  - loading compiles a C shim: ECL's C compiler (`c::*cc*`) must run, else
    loading signals `host-build-failed`;
  - the host moves ECL's finalizers to one thread of its own (Boehm
    finalize-on-demand), for the whole image: finalizers no longer run on
    the thread that allocates;
  - module wrappers are bytecompiled (`.fasc` cache files), so they keep
    their lambda lists; they run a little slower than C-compiled code;
  - `ecl-exits-test` checks the ECL internals behind exits (frame stack,
    `ecl_unwind`); recheck it on each ECL release.
  - call `stop-python` before `ext:quit` once async code has run: `ext:quit`
    kills threads that wait on a condition variable, and ECL then fails to
    unwind them (the async pool's idle threads; #44).
- ABCL limits:
  - JDK 21 or later, started with `--enable-native-access=ALL-UNNAMED`
    (JNA); needs trivial-features 1.0.1+ (1.0 makes CFFI's `:size` 4 bytes
    on a 64-bit JVM: loading the host stops with `host-build-failed`);
  - no pinned views and no stable Lisp buffers (Java arrays move and have no
    address): `with-python-view` of a `:lisp` buffer takes `copy-buffer`;
  - Python 3.13 has no stack bounds API and counts C recursion instead: it
    needs Java thread stacks of 8 MiB (`-Xss8m`). Without them `start-python`
    signals `host-cannot-run-python` (restart `continue` starts it anyway);
  - Lisp code in callbacks keeps ABCL's own float checks (overflow and
    underflow only, one switch for all threads; division by zero gives an
    infinity);
  - finalizers run on ABCL's finalizer thread (`host-finalizer-thread-p`);
  - a stack overflow inside a callback reaches the caller as a
    `storage-condition`; the host repairs ABCL's frame stack after it.
    Outside callbacks a stack overflow can still damage that stack and a
    later backtrace fails (an ABCL bug, #49);
  - `abcl-exits-test` checks the ABCL and JNA internals the host uses
    (LispThread fields, control transfers, `Native.detach`); recheck it on
    each ABCL or JNA release.
- One interpreter per image. `stop-python` is final: CPython does not
  re-initialise reliably (extension modules keep state).
- Python code that catches `lisp.LispUnwind` (a bare `except BaseException`)
  drops the Lisp exit.
- Wrapping a large module costs time at its first start in a venv (numpy
  0.3 s on Apple M-series, ~1 s on GitHub runners); later starts load the
  module cache (0.01–0.03 s).
- Windows keeps extension DLLs (numpy's `.pyd`) locked until the process
  exits: a venv can't be deleted from the image that used it.

## Tests

```sh
cl-repo test                                     # uv's default Python (3.13+)
PYTHON_BACKEND_CFFI_PYTHON=3.14t PYTHON_BACKEND_CFFI_NUMPY=1 cl-repo test
```

Python starts once per process, so run once per version. One test system,
`python-backend-cffi/tests`, runs in file order: the core suite (with
`readme-test`, which runs this file's examples), the async suite, then the
final `stop-python` test. `PYTHON_BACKEND_CFFI_NUMPY=1` installs numpy for
the numpy tests; without it they are skipped. The tests need uv: they build
two wheels offline and make fresh venvs. CI runs three OSes on 3.14, plus
Linux × 3.13, 3.14, 3.15, 3.14t, 3.15t, Windows × 3.14t, and Linux on the
newest SBCL release (`unwind-test` checks the host's internals behind
non-local exits; its failures name the Lisp version). CCL 1.14 runs on Linux
x86-64 × 3.14, 3.14t and on a self-hosted Mac (arm64) × 3.14; on CCL,
`ccl-exits-test` guards the exit internals. Run CCL locally with
`ros -L ccl-bin/1.14 +Q -- <client>/roswell/cl-repo.ros test`. ECL 26.5.5
runs on Linux x86-64 × 3.14, 3.14t and on the self-hosted Mac × 3.14
(`ecl-exits-test` guards its exit internals); locally run `cl-repo ecl`, then `(asdf:test-system
"python-backend-cffi/tests")`. ABCL 1.9.3 runs on Linux x86-64 × 3.14,
3.14t (`abcl-exits-test` guards the ABCL and JNA internals); locally run
`cl-repo abcl` with JNA on the classpath and `--enable-native-access=ALL-UNNAMED`,
and `-Xss8m` for Python 3.13. Tests that need a host
capability skip with a message naming it; `host-test` checks the core has no
`sb-` symbols and runs a null host (defaults only) next to the real one.

## OCI

`ghcr.io/egao1980/cl-systems/python-backend-cffi:0.6.5` (provides
`python-backend-cffi`, `python-backend-cffi/core`, `python-backend-cffi/sbcl`,
`python-backend-cffi/ccl`, `python-backend-cffi/ecl`, `python-backend-cffi/abcl`,
`python-backend-cffi/no-host` and
`python-backend-cffi/async`).

## License

MIT
