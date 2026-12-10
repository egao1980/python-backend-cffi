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
import abc, importlib, inspect, pkgutil, types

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
          (%consume (%call function positional keywords) convert))))))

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
              (and symbol (not (eq (sb-int:info :variable :kind symbol) :unknown))))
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
  "The NAMED-LAMBDA form calling BINDING's NAME. PARAMS: ((name kind default-p) …)
or NIL (no signature: (&rest args), as PY-CALL). RESULT: NIL, or a function
name called with the raw result and BINDING's options (the async system's
coroutine wrappers, through the spec key :COROUTINE-RESULT)."
  (labels ((call (form)
             (if result
                 `(funcall ',result (let ((*convert* nil)) ,form) (%binding-options ,binding))
                 form))
           (spread (required)
             (let ((rest (gensym "ARGS")))
               `(sb-int:named-lambda ,symbol (,@required &rest ,rest)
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
                 `(sb-int:named-lambda ,symbol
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
  (handler-bind ((sb-ext:compiler-note #'muffle-warning))
    (compile nil form)))

(defun %define-function (symbol function doc)
  (setf (fdefinition symbol) function)
  (setf (documentation symbol 'function) doc)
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
                               `(sb-int:named-lambda ,symbol (&rest ,arguments)
                                  ,doc
                                  (%module-dynamic ,binding ,name ,arguments)))
                              doc)))))))

(defun %prefixed (prefix lisp-name)
  (if prefix (concatenate 'string (string-upcase prefix) lisp-name) lisp-name))

(defun %entry-list (entry)
  (coerce entry 'list))

(defun %introspect (binding)
  "Define BINDING's wrappers from the live module. → the symbols."
  (let* ((options (%binding-options binding))
         (reload (getf options :reload))
         (module (if reload
                     (let ((object (%import-module binding :reload t)))
                       (setf (%binding-object binding) object
                             (%binding-runtime binding) (current-runtime))
                       object)
                     (%binding-module-object binding)))
         (only (getf options :only))
         (declared (getf options :functions))
         (entries (mapcar #'%entry-list
                          (py-funcall (%interop "describe") module
                                      (and only (coerce (union only declared :test #'string=) 'vector))
                                      (coerce (getf options :except) 'vector))))
         (package (find-package (%binding-package binding)))
         (prefix (getf options :prefix))
         (taken (make-hash-table :test 'equal))
         (symbols '()))
    (dolist (entry entries)
      (destructuring-bind (name kind params signature doc flavour) entry
        (let* ((kebab (%prefixed prefix (python-name-to-lisp name)))
               (lisp-name (if (gethash kebab taken) (%prefixed prefix name) kebab)))
          (unless (gethash lisp-name taken)
            (setf (gethash lisp-name taken) name)
            (let ((symbol (%module-symbol package lisp-name)))
              (if (equal kind "constant")
                  (%define-function symbol
                                    (%compile-wrapper
                                     `(sb-int:named-lambda ,symbol ()
                                        (%module-value ,binding ,name)))
                                    (format nil "The value of ~A, read on each call."
                                            (%qualified-name binding name)))
                  (let ((doc (%wrapper-doc binding name kind signature doc flavour)))
                    (%define-function symbol
                                      (%compile-wrapper
                                       (%wrapper-lambda symbol binding name
                                                        (mapcar #'%entry-list params) doc package
                                                        (and (equal flavour "coroutine")
                                                             (getf options :coroutine-result))))
                                      doc)))
              (push symbol symbols))))))
    ;; Names gone since the last introspection (a reload) go too.
    (dolist (old (%binding-symbols binding))
      (unless (member old symbols)
        (fmakunbound old)))
    (setf (%binding-symbols binding) (nreverse symbols))))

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
  (defun %module-spec (module &key package only except prefix reload submodules functions)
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
            :functions (names functions)))))

(defmacro define-python-module (module &key package only except prefix reload submodules functions)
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
CONTINUE)."
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (%define-python-module
      ',(%module-spec module :package package :only only :except except :prefix prefix
                             :reload reload :submodules submodules :functions functions))))
