(in-package #:python-backend-cffi)

;;; Python modules as Lisp packages: DEFINE-PYTHON-MODULE.
;;;
;;; When introspection runs: never at macroexpansion. The expansion is one
;;; EVAL-WHEN (compile, load, execute) call of %DEFINE-PYTHON-MODULE with the
;;; literal options, so a fasl holds no module contents. That call makes the
;;; package, installs stubs for :FUNCTIONS, and hands the introspection to
;;; CALL-WHEN-PYTHON-RUNS: now when Python runs, else at START-PYTHON.
;;; Introspection defines one compiled wrapper per public callable (arglist
;;; from inspect.signature) and an accessor per constant.

;;; Helper module lisp.interop (also used by classes.lisp)

(defparameter *interop-source* "
import abc, importlib, inspect, pkgutil, threading, types

# arm_thread_detach(f): call f() when this thread ends (its threading.local goes).
_thread_tls = threading.local()

class _ThreadDetach:
    __slots__ = ('f',)
    def __init__(self, f):
        self.f = f
    def __del__(self):
        try:
            self.f()
        except BaseException:
            pass

def arm_thread_detach(f):
    _thread_tls.detach = _ThreadDetach(f)

def _signature(obj):
    try:
        sig = inspect.signature(obj)
    except (ValueError, TypeError):
        return None, None
    return [(p.name, int(p.kind), p.default is not inspect.Parameter.empty)
            for p in sig.parameters.values()], str(sig)

def describe(module, only, exclude):
    '''[(name, kind, params, signature, doc, flavour)] for module's public names.
    kind: class, function, constant. flavour: coroutine, asyncgen or None.'''
    if only is not None:
        names = list(only)
    else:
        names = getattr(module, '__all__', None)
        if names is None:
            names = [n for n in dir(module) if not n.startswith('_')]
        names = [n for n in names if isinstance(n, str)]
    out = []
    for n in names:
        if exclude and n in exclude:
            continue
        try:
            obj = getattr(module, n)
        except AttributeError:
            continue
        if inspect.ismodule(obj):
            continue
        if inspect.isclass(obj):
            kind = 'class'
        elif callable(obj):
            kind = 'function'
        else:
            out.append((n, 'constant', None, None, None, None))
            continue
        params, sig = _signature(obj)
        flavour = None
        if kind == 'function':
            if inspect.iscoroutinefunction(obj):
                flavour = 'coroutine'
            elif inspect.isasyncgenfunction(obj):
                flavour = 'asyncgen'
        out.append((n, kind, params, sig, inspect.getdoc(obj), flavour))
    return out

def submodules(module):
    path = getattr(module, '__path__', None)
    if path is None:
        return []
    return sorted(m.name for m in pkgutil.iter_modules(path) if not m.name.startswith('_'))

def fingerprint(module):
    '''What a cached introspection of module depends on, as a string: name,
    versions, its files' mtimes and sizes, the interpreter. None for a module
    with no file that is not built in (made at run time): not cached.'''
    import os, sys, sysconfig
    name = module.__name__
    origin = getattr(getattr(module, '__spec__', None), 'origin', None)
    if not (isinstance(getattr(module, '__file__', None), str)
            or name in sys.builtin_module_names or origin in ('built-in', 'frozen')):
        return None
    top = sys.modules.get(name.partition('.')[0], module)
    version = getattr(module, '__version__', None) or getattr(top, '__version__', None)
    try:
        import importlib.metadata
        dist = importlib.metadata.version(top.__name__)
    except Exception:
        dist = None
    files = []
    if isinstance(getattr(module, '__file__', None), str):
        files.append(module.__file__)
    for d in getattr(module, '__path__', None) or ():
        try:
            files.extend(os.path.join(d, e) for e in sorted(os.listdir(d))
                         if e.endswith(('.py', '.pyi', '.so', '.pyd')))
        except (OSError, TypeError):
            pass
    stats = []
    for f in files:
        try:
            st = os.stat(f)
            stats.append((f, st.st_mtime_ns, st.st_size))
        except OSError:
            stats.append((f, None, None))
    return repr((name, str(version), dist, stats, sys.version, sys.prefix,
                 sysconfig.get_config_var('Py_GIL_DISABLED')))

def cache_digest(text):
    import hashlib
    return hashlib.sha256(text.encode('utf-8')).hexdigest()[:24]

def import_module(name, reload):
    module = importlib.import_module(name)
    return importlib.reload(module) if reload else module

def missing_module(exception, name):
    '''True when exception (a ModuleNotFoundError) is about name or a parent of it.'''
    missing = getattr(exception, 'name', None)
    return bool(missing) and (name == missing or name.startswith(missing + '.'))

def value_or_call(obj, args, kwargs):
    if callable(obj):
        return obj(*args, **kwargs)
    if args or kwargs:
        raise TypeError('%r is not callable' % (obj,))
    return obj

_FALSE_IF_NONE = frozenset(('__eq__', '__ne__', '__lt__', '__le__', '__gt__', '__ge__',
                            '__bool__', '__contains__', '__instancecheck__', '__subclasscheck__'))

def _lisp_method(f, name, qualname, doc):
    if name == '__init__':
        def method(*args, **kwargs):
            f(*args, **kwargs)
    elif name in _FALSE_IF_NONE:
        def method(*args, **kwargs):
            r = f(*args, **kwargs)
            return False if r is None else r
    else:
        def method(*args, **kwargs):
            return f(*args, **kwargs)
    method.__name__ = name
    method.__qualname__ = qualname + '.' + name
    method.__doc__ = doc
    return method

def make_class(name, bases, methods, attributes, doc, metaclass, module):
    '''types.new_class with Lisp callables as methods.
    methods: [(name, callable, lisp_p, kind, setter, setter_lisp_p)]'''
    ns = {'__module__': module, '__qualname__': name}
    if doc is not None:
        ns['__doc__'] = doc
    ns.update(attributes)
    for mname, f, lisp_p, kind, setter, setter_lisp_p in methods or ():
        g = _lisp_method(f, mname, name, getattr(f, '__doc__', None)) if lisp_p else f
        if kind == 'static':
            g = staticmethod(g)
        elif kind == 'class':
            g = classmethod(g)
        elif kind == 'property':
            if setter is not None and setter_lisp_p:
                setter = _lisp_method(setter, mname, name, None)
            g = property(g, setter)
        elif kind == 'abstract':
            g = abc.abstractmethod(g)
        ns[mname] = g
    kwds = {} if metaclass is None else {'metaclass': metaclass}
    return types.new_class(name, tuple(bases or ()), kwds, lambda d: d.update(ns))
")

(defvar *interop* nil "(runtime . lisp.interop module).")
(defvar *interop-lock* (bt2:make-recursive-lock :name "python interop helpers"))

(defun %interop (name)
  "Function NAME of lisp.interop (a PYTHON-OBJECT), made once per interpreter."
  (let ((runtime (current-runtime))
        (*convert* nil))
    (unless runtime (error 'python-not-running))
    (bt2:with-recursive-lock-held (*interop-lock*)
      (unless (eq (car *interop*) runtime)
        (let ((module (py-call "types.ModuleType" "lisp.interop"
                               "Module and class helpers of the embedding Lisp image.")))
          (py-exec *interop-source* :globals (py-attr module "__dict__"))
          (py-call "dict.__setitem__" (py-attr "sys" "modules") "lisp.interop" module)
          (setf *interop* (cons runtime module))))
      (py-attr (cdr *interop*) name))))

;;; Names

(defun python-name-to-lisp (name)
  "Lisp symbol name for the Python NAME: kebab-case, upper case.
zip_longest → ZIP-LONGEST, JSONDecoder → JSON-DECODER, getLogger →
GET-LOGGER. Leading and trailing underscores stay."
  (let* ((n (length name))
         (start (or (position #\_ name :test-not #'char=) n))
         (end (1+ (or (position #\_ name :test-not #'char= :from-end t) -1))))
    (with-output-to-string (out)
      (loop for i below n
            for c = (char name i)
            for prev = (and (> i start) (char name (1- i)))
            for next = (and (< (1+ i) n) (char name (1+ i)))
            do (cond ((and (char= c #\_) (<= start i) (< i end)) (write-char #\- out))
                     ((and prev (upper-case-p c)
                           (or (lower-case-p prev) (digit-char-p prev)
                               (and (upper-case-p prev) next (lower-case-p next))))
                      (write-char #\- out)
                      (write-char c out))
                     (t (write-char (char-upcase c) out)))))))

(defun %module-package-name (module)
  (string-upcase (substitute #\- #\_ module)))

;;; Bindings: one per Lisp package

(defstruct (module-binding (:conc-name %binding-))
  (module "" :type string)              ; "os.path"
  (package "" :type string)
  (options '())                         ; the spec plist
  (object nil)                          ; the module, a PYTHON-OBJECT
  (runtime nil)                         ; OBJECT's interpreter
  (symbols '()))                        ; defined by the last introspection

(defvar *module-bindings* (make-hash-table :test 'equal) "package name → MODULE-BINDING.")

(defun %import-module (binding &key reload)
  "BINDING's module. Missing: PYTHON-MODULE-NOT-FOUND, restarts
INSTALL-PYTHON-PACKAGE (venv known) and ASDF:RETRY."
  (let ((name (%binding-module binding)))
    (loop
      (restart-case
          (return
            (handler-case (let ((*convert* nil))
                            (py-funcall (%interop "import_module") name (and reload t)))
              (python-error (e)
                (if (and (equal (python-error-type-name e) "ModuleNotFoundError")
                         (py-funcall (%interop "missing_module") (python-error-exception e) name))
                    (error 'python-module-not-found
                           :module name
                           :venv (let ((runtime (current-runtime))) (and runtime (runtime-venv runtime)))
                           :cause e)
                    (error e)))))
        (install-python-package (&optional spec)
          :report (lambda (s) (format s "Install a package for ~A into the venv (asdf-python), then import again." name))
          :interactive (lambda ()
                         (format *query-io* "~&Requirement (empty: ~A): " (%top-level-name name))
                         (finish-output *query-io*)
                         (let ((line (string-trim " " (read-line *query-io*))))
                           (list (and (plusp (length line)) line))))
          :test (lambda (c) (declare (ignore c)) (current-runtime))
          (let ((runtime (current-runtime)))
            (ap:install-requirements (list (or spec (%top-level-name name)))
                                     :venv (runtime-venv runtime))
            (py-call "importlib.invalidate_caches")))
        (asdf:retry ()
          :report (lambda (s) (format s "Import ~A again." name))
          nil)))))

(defun %top-level-name (module)
  (subseq module 0 (position #\. module)))

(defun %binding-module-object (binding)
  (let ((runtime (current-runtime)))
    (unless runtime (error 'python-not-running))
    (if (eq (%binding-runtime binding) runtime)
        (%binding-object binding)
        (let ((object (%import-module binding)))
          (setf (%binding-object binding) object
                (%binding-runtime binding) runtime)
          object))))

;;; Calls from wrappers

(defun %python-keywords (keywords names)
  "KEYWORDS (a plist) with keys found in NAMES ((:key . \"pyName\") …) as their Python names."
  (loop for (k v) on keywords by #'cddr
        collect (or (cdr (assoc k names)) k)
        collect v))

(defun %module-call (binding name positional keywords &optional names)
  "BINDING's attribute NAME called with POSITIONAL, then KEYWORDS (a plist)."
  (let ((module (%binding-module-object binding))
        (keywords (%python-keywords keywords names))
        (convert *convert*))
    (with-python
      (with-object-pointer (m module)
        (%with-ref (function (%check-new (%py-object-get-attr-string m name)))
          (%consume (%call-in-frame function positional keywords) convert))))))

(defun %module-call-spread (binding name arguments)
  "As PY-CALL: ARGUMENTS = positional values, then :keyword value pairs."
  (multiple-value-bind (positional keywords) (%split-arguments arguments)
    (%module-call binding name positional keywords)))

(defun %module-value (binding name)
  (py-attr (%binding-module-object binding) name))

(defun %module-dynamic (binding name arguments)
  "Stub of a declared name: call it when callable, else its value."
  (multiple-value-bind (positional keywords) (%split-arguments arguments)
    (let ((attribute (let ((*convert* nil)) (py-attr (%binding-module-object binding) name)))
          (kwargs (make-hash-table :test 'equal)))
      (loop for (k v) on keywords by #'cddr
            do (setf (gethash (%keyword-name k) kwargs) v))
      (py-funcall (%interop "value_or_call") attribute (coerce positional 'vector) kwargs))))

;;; Packages and symbols

(defmacro %named-lambda (name lambda-list &body body)
  "A function named NAME (backtraces, HOST-FUNCTION-NAME), portable."
  `(flet ((,name ,lambda-list ,@body))
     #',name))

(defun %variable-name-taken-p (symbol)
  "True when SYMBOL can't be a plain lexical parameter: a constant, a bound
(special or global) variable, or a symbol macro."
  (or (constantp symbol)
      (boundp symbol)
      (not (eq symbol (macroexpand-1 symbol)))))

(defun %ensure-module-package (name)
  (or (find-package name) (make-package name :use '())))

(defun %module-symbol (package lisp-name)
  "LISP-NAME in PACKAGE, own (shadowing an inherited one) and exported."
  (multiple-value-bind (symbol status) (find-symbol lisp-name package)
    (when (eq status :inherited)
      (shadow lisp-name package))
    (setf symbol (intern lisp-name package))
    (export symbol package)
    symbol))

(defun %parameter-symbol (package python-name)
  "A variable for parameter PYTHON-NAME: PACKAGE's own symbol, unless that
would be inherited or special / constant / a symbol macro (then uninterned)."
  (let ((lisp-name (python-name-to-lisp python-name)))
    (multiple-value-bind (symbol status) (find-symbol lisp-name package)
      (if (or (eq status :inherited)
              (and symbol (%variable-name-taken-p symbol)))
          (make-symbol lisp-name)
          (intern lisp-name package)))))

;;; Wrappers

(defun %qualified-name (binding name)
  (format nil "~A.~A" (%binding-module binding) name))

(defun %wrapper-doc (binding name kind signature doc flavour)
  (let ((coroutine-doc (getf (%binding-options binding) :coroutine-doc)))
    (format nil "~A~A~@[~A~]~:[~*~;~%~A~]~
~:[~;~%Async generator function: the call returns an async generator (py-async:do-python-async).~]~@[~2%~A~]"
            (if (equal kind "class") "Construct " "")
            (%qualified-name binding name) (or signature "(…)")
            (equal flavour "coroutine")
            (or coroutine-doc "Coroutine function: the call returns a coroutine; await it (py-async:py-await).")
            (equal flavour "asyncgen") doc)))

(defun %wrapper-lambda (symbol binding name params doc package &optional result)
  "The NAMED-LAMBDA form calling BINDING's NAME (BINDING: a form giving the
MODULE-BINDING). PARAMS: ((name kind default-p) …) or NIL (no signature:
(&rest args), as PY-CALL). RESULT: NIL, or a function
name called with the raw result and BINDING's options (the async system's
coroutine wrappers, through the spec key :COROUTINE-RESULT)."
  (labels ((call (form)
             (if result
                 `(funcall ',result (let ((*convert* nil)) ,form) (%binding-options ,binding))
                 form))
           (spread (required)
             (let ((rest (gensym "ARGS")))
               `(%named-lambda ,symbol (,@required &rest ,rest)
                  ,doc
                  ,(call `(%module-call-spread ,binding ,name (list* ,@required ,rest)))))))
    (let* ((kinds (mapcar #'second params))
           (variables (mapcar (lambda (p) (%parameter-symbol package (first p))) params))
           (required (loop for (nil kind default-p) in params for v in variables
                           when (and (member kind '(0 1)) (not default-p)) collect v))
           (optional (loop for (nil kind default-p) in params for v in variables
                           when (and (= kind 0) default-p) collect v))
           (keys (loop for (nil kind default-p) in params for v in variables
                       when (or (= kind 3) (and (= kind 1) default-p)) collect v))
           (key-names (loop for (pname kind default-p) in params for v in variables
                            when (or (= kind 3) (and (= kind 1) default-p))
                              collect (cons (intern (symbol-name v) :keyword) pname)))
           (var-keyword (member 4 kinds)))
      (cond ((or (null params)
                 (member 2 kinds)
                 (and optional (or keys var-keyword))
                 (/= (length variables) (length (remove-duplicates variables :key #'symbol-name :test #'string=))))
             (spread (if (and params (member 2 kinds)) required '())))
            (t
             (let* ((supplied (mapcar (lambda (v) (gensym (format nil "~A-P" v))) optional))
                    (rest (gensym "KEYWORDS")))
               (labels ((optionals (vs ss)
                          (and vs `(when ,(first ss) (cons ,(first vs) ,(optionals (rest vs) (rest ss)))))))
                 `(%named-lambda ,symbol
                      (,@required
                       ,@(and optional `(&optional ,@(mapcar (lambda (v s) `(,v nil ,s)) optional supplied)))
                       ,@(and (or keys var-keyword) `(&rest ,rest &key ,@keys))
                       ,@(and var-keyword '(&allow-other-keys)))
                    ,doc
                    ,@(and keys `((declare (ignore ,@keys))))
                    ,(call `(%module-call ,binding ,name
                                          (list* ,@required ,(optionals optional supplied))
                                          ,(if (or keys var-keyword) rest nil)
                                          ',key-names))))))))))

(defun %compile-wrapper (form)
  "The function FORM (a %NAMED-LAMBDA) evaluates to, compiled."
  (funcall (host-compile *host* `(lambda () ,form))))

(defun %wrapper-lambda-list (form)
  "The lambda list of the wrapper FORM (a %NAMED-LAMBDA), or NIL."
  (and (consp form) (eq (first form) '%named-lambda) (third form)))

(defun %define-function (symbol function doc &optional lambda-list)
  (host-define-function *host* symbol function doc lambda-list)
  symbol)

(defun %install-stubs (binding names)
  "Dynamic wrappers for declared NAMES, unless already defined."
  (let ((package (find-package (%binding-package binding)))
        (prefix (getf (%binding-options binding) :prefix)))
    (dolist (name names)
      (let ((symbol (%module-symbol package (%prefixed prefix (python-name-to-lisp name)))))
        (unless (fboundp symbol)
          ;; Compiled, not a closure: SBCL keeps a closure's docstring by name,
          ;; where it would shadow the introspected one.
          (let ((doc (format nil "~A (declared; defined from introspection once Python runs)."
                             (%qualified-name binding name)))
                (arguments (gensym "ARGUMENTS")))
            (%define-function symbol
                              (%compile-wrapper
                               `(%named-lambda ,symbol (&rest ,arguments)
                                  ,doc
                                  (%module-dynamic ,binding ,name ,arguments)))
                              doc
                              `(&rest ,arguments))))))))

(defun %prefixed (prefix lisp-name)
  (if prefix (concatenate 'string (string-upcase prefix) lisp-name) lisp-name))

(defun %entry-list (entry)
  (coerce entry 'list))

(defun %wrapper-definitions (binding module binding-form)
  "((symbol lambda-form doc) …) for MODULE's public names, from introspection.
BINDING-FORM, evaluated, gives BINDING inside the wrappers."
  (let* ((options (%binding-options binding))
         (only (getf options :only))
         (declared (getf options :functions))
         (entries (mapcar #'%entry-list
                          (py-funcall (%interop "describe") module
                                      (and only (coerce (union only declared :test #'string=) 'vector))
                                      (coerce (getf options :except) 'vector))))
         (package (find-package (%binding-package binding)))
         (prefix (getf options :prefix))
         (taken (make-hash-table :test 'equal))
         (definitions '()))
    (dolist (entry entries)
      (destructuring-bind (name kind params signature doc flavour) entry
        (let* ((kebab (%prefixed prefix (python-name-to-lisp name)))
               (lisp-name (if (gethash kebab taken) (%prefixed prefix name) kebab)))
          (unless (gethash lisp-name taken)
            (setf (gethash lisp-name taken) name)
            (let ((symbol (%module-symbol package lisp-name)))
              (push (if (equal kind "constant")
                        (list symbol
                              `(%named-lambda ,symbol ()
                                 (%module-value ,binding-form ,name))
                              (format nil "The value of ~A, read on each call."
                                      (%qualified-name binding name)))
                        (let ((doc (%wrapper-doc binding name kind signature doc flavour)))
                          (list symbol
                                (%wrapper-lambda symbol binding-form name
                                                 (mapcar #'%entry-list params) doc package
                                                 (and (equal flavour "coroutine")
                                                      (getf options :coroutine-result)))
                                doc)))
                    definitions))))))
    (nreverse definitions)))

(defun %introspect (binding)
  "Define BINDING's wrappers: from the module cache when it is valid, else from
the live module (and write the cache). → the symbols."
  (let* ((options (%binding-options binding))
         (reload (getf options :reload))
         (module (if reload
                     (let ((object (%import-module binding :reload t)))
                       (setf (%binding-object binding) object
                             (%binding-runtime binding) (current-runtime))
                       object)
                     (%binding-module-object binding)))
         (cache (and (not reload) (getf options :cache t) (%module-cache-file binding module)))
         (symbols (multiple-value-bind (symbols cached)
                      (if cache (%cached-wrappers binding module cache) (values nil nil))
                    (if cached
                        symbols
                        (loop for (symbol form doc) in (%wrapper-definitions binding module binding)
                              do (%define-function symbol (%compile-wrapper form) doc (%wrapper-lambda-list form))
                              collect symbol)))))
    ;; Names gone since the last introspection (a reload) go too.
    (dolist (old (%binding-symbols binding))
      (unless (member old symbols)
        (fmakunbound old)))
    (setf (%binding-symbols binding) symbols)))

;;; Module cache (#18). Wrapping numpy compiles ~480 wrappers (~0.25 s warm),
;;; at every start, since fasls carry no module contents. The cache keeps the
;;; compiled wrappers in a fasl of their own, one per (package, options,
;;; module files and versions, Python build, library and Lisp version), under
;;; the venv's .asdf-python/. Its first form checks the key; any failure to
;;; load means live introspection again.

(defvar *module-cache* t
  "Cache of DEFINE-PYTHON-MODULE wrappers: T (under the venv's .asdf-python/,
else the user cache dir), a directory, or NIL (off). The :CACHE NIL option
turns it off for one module.")

(defvar *module-cache-stats* (list :hit 0 :miss 0 :stale 0 :write-failed 0)
  "Counters of the module cache, for tests and diagnosis.")

(defconstant +module-cache-format+ 1
  "Bumped when the wrapper code in cache fasls changes shape.")

(defvar *module-cache-key* nil "The key a cache fasl being loaded must carry.")
(defvar *module-cache-symbols* nil "Symbols a cache fasl being loaded defined.")

(defun %count (event)
  (incf (getf *module-cache-stats* event 0)))

(defun %module-cache-directory ()
  (typecase *module-cache*
    (null nil)
    ((or pathname string) (uiop:ensure-directory-pathname *module-cache*))
    (t (let ((venv (runtime-venv (current-runtime))))
         (if venv
             (merge-pathnames ".asdf-python/python-backend-cffi/modules/"
                              (uiop:ensure-directory-pathname venv))
             (uiop:xdg-cache-home "common-lisp/python-backend-cffi/modules/"))))))

(defun %file-safe (name)
  (map 'string (lambda (c) (if (or (alphanumericp c) (find c "-_")) c #\_)) name))

(defun %module-cache-files (dir package-name)
  "Cache fasls of PACKAGE-NAME in DIR."
  (let ((prefix (format nil "~A@" (%file-safe package-name))))
    (remove-if-not (lambda (p)
                     (and (equal (pathname-type p) (host-fasl-type *host*))
                          (eql (mismatch prefix (pathname-name p)) (length prefix))))
                   (uiop:directory-files dir))))

(defun %module-cache-file (binding module)
  "(path . key) of BINDING's cache fasl, or NIL when the cache is off or the
module cannot be fingerprinted (no file, not built in)."
  (let ((dir (%module-cache-directory)))
    (when dir
      (handler-case
          (let* ((options (%binding-options binding))
                 (fingerprint (or (py-funcall (%interop "fingerprint") module)
                                  (return-from %module-cache-file nil)))
                 (key (with-standard-io-syntax
                        (let ((*print-readably* nil)) ; plain "…" for base strings too
                         (prin1-to-string
                         (list +module-cache-format+
                               (asdf:component-version (asdf:find-system "python-backend-cffi"))
                               (lisp-implementation-type) (lisp-implementation-version)
                               (machine-type) (software-type)
                               (%binding-package binding)
                               ;; Every option but these shapes the wrappers.
                               (loop for (k v) on options by #'cddr
                                     unless (member k '(:cache :reload)) append (list k v))
                               fingerprint)))))
                 (digest (py-funcall (%interop "cache_digest") key)))
            (cons (merge-pathnames
                   (make-pathname :name (format nil "~A@~A" (%file-safe (%binding-package binding)) digest)
                                  :type (host-fasl-type *host*))
                   dir)
                  key))
        (error () nil)))))

(defun %module-cache-check (key)
  "First form of a cache fasl."
  (unless (equal key *module-cache-key*)
    (throw '%module-cache-stale nil)))

(defun %module-cache-binding (package-name)
  (or (gethash package-name *module-bindings*)
      (error "No Python module binding for package ~A." package-name)))

(defun %module-cache-define (package-name lisp-name function doc &optional lambda-list)
  "A wrapper form of a cache fasl."
  (let ((symbol (%module-symbol (find-package package-name) lisp-name)))
    (%define-function symbol function doc lambda-list)
    (push symbol *module-cache-symbols*)))

(defun %cached-wrappers (binding module cache)
  "Define BINDING's wrappers through the cache: load it, else write and load
it. → the symbols and T, or NIL NIL (cache unusable: introspect live)."
  (multiple-value-bind (symbols loaded) (%load-module-cache binding cache)
    (cond (loaded (%count :hit) (values symbols t))
          (t (%write-module-cache binding module cache)))))

(defun %load-module-cache (binding cache)
  "Define BINDING's wrappers from the fasl CACHE names. → the symbols and T, or
NIL NIL (no file, stale, unreadable: then it is deleted)."
  (let ((path (car cache)))
    (when (probe-file path)
      (let* ((*module-cache-key* (cdr cache))
             (*module-cache-symbols* '())
             (loaded (handler-case
                         (catch '%module-cache-stale
                           (handler-bind ((warning #'muffle-warning))
                             (load path :verbose nil :print nil))
                           t)
                       (error () nil))))
        (cond (loaded
               (values (reverse *module-cache-symbols*) t))
              (t
               (%count :stale)
               (ignore-errors (delete-file path))
               ;; A half-loaded fasl: its names go unless introspection makes them again.
               (setf (%binding-symbols binding)
                     (union (%binding-symbols binding) *module-cache-symbols*))
               (values nil nil)))))))

(defun %write-module-cache (binding module cache)
  "Introspect, compile the wrappers into the cache fasl and load it. → the
symbols and T, or NIL NIL when the cache could not be written."
  (%count :miss)
  (let* ((path (car cache))
         (dir (uiop:pathname-directory-pathname path))
         (package-name (%binding-package binding))
         (tag (format nil "~36R" (random (expt 36 8) (make-random-state t))))
         (source (merge-pathnames (make-pathname :name (format nil "tmp-~A-~A" tag (%file-safe package-name))
                                                 :type "lisp")
                                  dir))
         (fasl (make-pathname :type (host-fasl-type *host*) :defaults source))
         (definitions (%wrapper-definitions
                       binding module `(load-time-value (%module-cache-binding ,package-name) t))))
    (flet ((cleanup () (ignore-errors (delete-file source)) (ignore-errors (delete-file fasl))))
      (handler-case
          (progn
            (ensure-directories-exist dir)
            (with-open-file (out source :direction :output :if-exists :supersede
                                        :external-format :utf-8)
              (with-standard-io-syntax
                (let ((*print-circle* t) (*print-readably* t))
                  (prin1 `(%module-cache-check ,(cdr cache)) out)
                  (terpri out)
                  (loop for (symbol form doc) in definitions
                        do (prin1 `(%module-cache-define ,package-name ,(symbol-name symbol) ,form ,doc
                                                         ',(%wrapper-lambda-list form))
                                   out)
                           (terpri out)))))
            (with-standard-io-syntax
              (handler-bind ((warning #'muffle-warning))
                (unless (host-compile-file *host* source fasl)
                  (error "compile-file failed"))))
            (ignore-errors (delete-file source))
            ;; Older caches of this package go.
            (dolist (old (%module-cache-files dir package-name))
              (ignore-errors (delete-file old)))
            (rename-file fasl path)
            (multiple-value-bind (symbols loaded) (%load-module-cache binding cache)
              (unless loaded (error "the cache just written does not load"))
              (values symbols t)))
        (error ()
          (%count :write-failed)
          (cleanup)
          (values nil nil))))))

(defun %submodule-names (binding)
  (let ((wanted (getf (%binding-options binding) :submodules)))
    (if (eq wanted t)
        (py-funcall (%interop "submodules") (%binding-module-object binding))
        wanted)))

(defun %materialize (binding)
  (%introspect binding)
  (dolist (sub (%submodule-names binding))
    (let ((options (%binding-options binding)))
      (%define-python-module
       (list* :module (format nil "~A.~A" (%binding-module binding) sub)
              :package (format nil "~A.~A" (%binding-package binding) (%module-package-name sub))
              :prefix (getf options :prefix)
              :reload (getf options :reload)
              ;; Extension keys (the async system's wrappers) carry over.
              (loop for (key value) on options by #'cddr
                    unless (member key '(:module :package :only :except :prefix :reload
                                         :submodules :functions))
                      append (list key value)))
       :register nil)))
  (find-package (%binding-package binding)))

(defun %define-python-module (spec &key (register t))
  "Make SPEC's package and stubs; introspect now when Python runs, and at
every START-PYTHON (REGISTER). → the package."
  (let* ((module (getf spec :module))
         (package-name (or (getf spec :package) (%module-package-name module)))
         (package (%ensure-module-package package-name))
         (binding (or (gethash package-name *module-bindings*)
                      (setf (gethash package-name *module-bindings*)
                            (make-module-binding :module module :package package-name)))))
    (setf (%binding-module binding) module
          (%binding-options binding) spec)
    (%install-stubs binding (getf spec :functions))
    (if register
        (call-when-python-runs (list :python-module package-name)
                               (lambda () (%materialize binding)))
        (when (python-running-p) (%materialize binding)))
    package))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %module-spec (module &key package only except prefix reload submodules functions
                                   (cache t))
    "The literal spec plist of DEFINE-PYTHON-MODULE's options (also used by
the async system's DEFINE-PYTHON-ASYNC-MODULE, which appends its keys)."
    (flet ((names (x) (mapcar #'string x)))
      (list :module module
            :package (and package (string package))
            :only (names only)
            :except (names except)
            :prefix (and prefix (string prefix))
            :reload (and reload t)
            :submodules (if (eq submodules t) t (names submodules))
            :functions (names functions)
            :cache (and cache t)))))

(defmacro define-python-module (module &key package only except prefix reload submodules functions
                                           (cache t))
  "Lisp functions for the Python MODULE's public names, in PACKAGE (a string
designator, default MODULE upcased: \"os.path\" → OS.PATH; created when
missing, symbols exported). Options are literal, not evaluated.

Names: __all__, else those without a leading _; ONLY / EXCEPT: lists of
Python names. Lisp names are kebab-case (zip_longest → ZIP-LONGEST,
OrderedDict → ORDERED-DICT), after PREFIX. Functions get arglists from
inspect.signature (no default → required; default or keyword-only → &key;
positional-only with default → &optional; *args → (&rest args) read as
PY-CALL does; no signature → (&rest args)); classes a constructor; other
values an accessor of no arguments, read on each call. Docstrings from
__doc__. SUBMODULES: a list of names, or T (all public ones, one level),
each in package PACKAGE.SUB. RELOAD: importlib.reload first.

When: the expansion carries only these options. The definitions are made
when Python runs: at load (or compile) time if it already runs, else at
START-PYTHON. FUNCTIONS (Python names) are declared up front: their symbols
and working stubs exist from load time on, so callers compile without
undefined-function warnings and run before introspection. A missing module
signals PYTHON-MODULE-NOT-FOUND (restarts INSTALL-PYTHON-PACKAGE, RETRY,
CONTINUE).

CACHE (default T): the compiled wrappers are kept in a cache fasl per module
version and Python build (see *MODULE-CACHE*), so later starts skip the
introspection; NIL turns that off for this module. RELOAD never uses it."
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (%define-python-module
      ',(%module-spec module :package package :only only :except except :prefix prefix
                             :reload reload :submodules submodules :functions functions
                             :cache cache))))
