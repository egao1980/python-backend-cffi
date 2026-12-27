(in-package #:python-backend-cffi)

;;; Lifecycle

(defvar *lifecycle-lock* (bt2:make-recursive-lock :name "python lifecycle"))

;; Module dicts, kept for the life of the interpreter (strong references).
(defvar *main-dict* nil "__main__.__dict__.")
(defvar *builtins-dict* nil "builtins.__dict__.")

(defvar *call-frame* nil "The Python function %CALL-IN-FRAME calls through (strong reference).")

(defun %same-directory-p (a b)
  (flet ((key (x)
           (let ((p (uiop:ensure-directory-pathname
                     (if (pathnamep x) x (uiop:parse-native-namestring x)))))
             (uiop:native-namestring (or (uiop:truename* p) p)))))
    (string= (key a) (key b))))

(defun %module-dict (name)
  "Strong reference to module NAME's dict. Under the GIL."
  (let ((module (%check-new (%py-import-import-module name))))
    (unwind-protect
         (let ((dict (%py-module-get-dict module)))
           (%py-incref dict)
           dict)
      (%py-decref module))))

(defun %start (dir)
  (ap:ensure-venv dir)
  (let* ((info (venv-build-info dir))
         ;; Unsupported versions stop here, before libpython loads.
         (class (runtime-class-for (getf info :version-list) (getf info :free-threaded)))
         (library (find-libpython info)))
    (declare (ignore class))
    (host-check-python *host* (getf info :version-list) (getf info :free-threaded))
    (load-libpython library)
    (let ((runtime (detect-runtime info library dir)))
      (with-float-traps-masked
        (initialize-interpreter runtime)
        ;; The initialising thread too (Linux: SBCL's main thread stack).
        (%report-native-stack runtime)
        ;; GIL held here.
        (setf *main-dict* (%module-dict-unchecked "__main__")
              *builtins-dict* (%module-dict-unchecked "builtins"))
        (setf (runtime-main-thread-state runtime) (%py-eval-save-thread)))
      (setf (runtime-state runtime) :running
            *runtime* runtime)
      (let ((prefix (py-eval "__import__('sys').prefix")))
        (setf (runtime-prefix runtime) prefix)
        (unless (%same-directory-p prefix dir)
          (error 'python-init-failed
                 :message (format nil "sys.prefix is ~A, not the venv ~A"
                                  prefix (uiop:native-namestring dir)))))
      (with-python (setf *call-frame* (%make-call-frame)))
      (%install-lisp-module)
      (%run-python-initializers)
      runtime)))

(defun %module-dict-unchecked (name)
  "Before WITH-PYTHON can run: the module dict, or PYTHON-INIT-FAILED."
  (let ((result (catch '%python-failure (%module-dict name))))
    (if (typep result 'condition)
        (error 'python-init-failed
               :message (format nil "import ~A: ~A" name result))
        result)))

(defun start-python (&optional venv)
  "Start CPython in VENV, an asdf-python designator (a name under the venv
root, a path, NIL for the default); the venv is created when missing.
→ the runtime (a PYTHON-RUNTIME subclass picked by the detector).
Running already in VENV: returns that runtime. In another venv:
PYTHON-RUNNING-ELSEWHERE. After STOP-PYTHON: PYTHON-FINALIZED.
The GIL is released on return: any Lisp thread may call Python."
  (let ((dir (ap:venv-directory venv)))
    (bt2:with-recursive-lock-held (*lifecycle-lock*)
      (let ((running (current-runtime)))
        (cond ((null running))
              ((%same-directory-p (runtime-venv running) dir)
               (return-from start-python running))
              (t
               (restart-case (error 'python-running-elsewhere
                                    :running (runtime-venv running) :wanted dir)
                 (continue ()
                   :report "Keep the running Python."
                   (return-from start-python running))
                 (restart-python ()
                   :report "Stop the running Python and start the wanted venv (unreliable: see STOP-PYTHON)."
                   (stop-python))))))
      (when (and *runtime* (eq (runtime-state *runtime*) :finalized))
        (restart-case (error 'python-finalized)
          (continue ()
            :report "Initialise Python again anyway (unreliable)."
            nil)))
      (%start dir))))

;;; Definitions that need a running Python (module wrappers, classes, async
;;; functions): run now when it runs, else at START-PYTHON, in registration
;;; order. A key registered again replaces its entry (reloading a fasl).

(defvar *python-initializers* '() "((key . function) …), oldest first.")
(defvar *initializers-lock* (bt2:make-recursive-lock :name "python initializers"))

(defun %run-initializer (key function)
  (restart-case (funcall function)
    (continue ()
      :report (lambda (s) (format s "Skip ~S." key))
      nil)))

(defun call-when-python-runs (key function)
  "Call FUNCTION (no arguments) now if Python runs, and again whenever it
starts (a saved image started again). KEY (EQUAL) names the
definition: registering it again replaces the earlier one. A failing call
offers CONTINUE (skip it). → FUNCTION's value when called now, else NIL."
  (bt2:with-recursive-lock-held (*initializers-lock*)
    (let ((entry (assoc key *python-initializers* :test #'equal)))
      (if entry
          (setf (cdr entry) function)
          (setf *python-initializers* (append *python-initializers* (list (cons key function)))))))
  (when (python-running-p)
    (%run-initializer key function)))

(defun %run-python-initializers ()
  (dolist (entry (bt2:with-recursive-lock-held (*initializers-lock*)
                   (copy-list *python-initializers*)))
    (%run-initializer (car entry) (cdr entry))))

(defvar *stop-python-hooks* '()
  "Functions of no arguments STOP-PYTHON calls first, while the interpreter
still runs (the async loop stops here). An error in one is warned.")

(defun %run-stop-hooks ()
  (dolist (hook *stop-python-hooks*)
    (handler-case (funcall hook)
      (error (e) (warn "stop-python hook ~S failed: ~A" hook e)))))

(defun stop-python ()
  "Finalize the interpreter. → T if one ran. Final for practical purposes:
CPython does not re-initialise reliably (extension modules such as numpy keep
state), so START-PYTHON afterwards signals PYTHON-FINALIZED. Wrappers made
before are stale. *STOP-PYTHON-HOOKS* run first."
  (bt2:with-recursive-lock-held (*lifecycle-lock*)
    (let ((runtime (current-runtime)))
      (when runtime
        (%run-stop-hooks)
        (with-float-traps-masked
          (%py-gilstate-ensure)
          (%drain-releases)
          (dolist (dict (list *main-dict* *builtins-dict* *call-frame*))
            (when dict (%py-decref dict)))
          (when *numpy-generic-type*
            (%py-decref *numpy-generic-type*)
            (setf *numpy-generic-type* nil))
          (setf *main-dict* nil *builtins-dict* nil *call-frame* nil)
          (finalize-interpreter runtime))
        (%forget-lisp-module)
        (setf (runtime-state runtime) :finalized)
        (%take-releases)
        t))))

(defun python-version ()
  "Version of the running Python, \"3.14.10\", or NIL."
  (let ((runtime (current-runtime)))
    (and runtime (runtime-version runtime))))

(defun free-threaded-p ()
  "True when the running Python is a free-threaded (no-GIL) build."
  (typep (current-runtime) 'free-threaded))

;;; Names: "len", "math.sqrt", "os.path.join", "my_global.attr"

(defun %dict-ref (dict key)
  "New reference to DICT[KEY], or NIL."
  (cffi:with-foreign-object (result :pointer)
    (if (plusp (%check-status (%py-dict-get-item-string-ref dict key result)))
        (cffi:mem-ref result :pointer)
        nil)))

(defun %getattr-or-submodule (object prefix part)
  "New reference to OBJECT.PART; when missing, import PREFIX.PART."
  (let ((attr (%py-object-get-attr-string object part)))
    (cond ((not (cffi:null-pointer-p attr)) attr)
          ((= 1 (%py-err-exception-matches
                 (cffi:mem-ref (%py-exc-attribute-error-cell) :pointer)))
           (%py-err-clear)
           (%check-new (%py-import-import-module (format nil "~A.~A" prefix part))))
          (t (%raise-python-error)))))

(defun %resolve-name (name)
  "New reference to the object NAME designates: a __main__ global, a builtin
or a module, then attributes / submodules after each dot."
  (let* ((parts (uiop:split-string name :separator "."))
         (head (first parts))
         (object (or (%dict-ref *main-dict* head)
                     (%dict-ref *builtins-dict* head)
                     (%check-new (%py-import-import-module head))))
         (prefix head))
    (dolist (part (rest parts) object)
      (let ((next (unwind-protect (%getattr-or-submodule object prefix part)
                    (%py-decref object))))
        (setf object next
              prefix (format nil "~A.~A" prefix part))))))

(defun %object-ref (designator)
  "New reference for DESIGNATOR: a PYTHON-OBJECT, a name string, or any other
Lisp value (converted)."
  (typecase designator
    (string (%resolve-name designator))
    (t (lisp-to-python designator))))

;;; Calls

(defun %keyword-name (keyword)
  "Python keyword name: :max-size → \"max_size\". A name with a lowercase letter
(:|A_ub|) and a string stay as they are."
  (let ((name (string keyword)))
    (if (or (stringp keyword) (some #'lower-case-p name))
        name
        (substitute #\_ #\- (string-downcase name)))))

(defun %split-arguments (arguments)
  "→ positional list, keyword plist. Keywords start at the first keyword
symbol other than :NONE :TRUE :FALSE."
  (let ((start (position-if (lambda (x)
                              (and (keywordp x) (not (member x '(:none :true :false)))))
                            arguments)))
    (if start
        (let ((keywords (subseq arguments start)))
          (when (oddp (length keywords))
            (error 'odd-keyword-arguments :arguments keywords))
          (values (subseq arguments 0 start) keywords))
        (values arguments '()))))

(defun %call (function positional keywords)
  "FUNCTION(*POSITIONAL, **KEYWORDS) → new reference. FUNCTION borrowed."
  (let ((args (lisp-to-python (coerce positional 'vector)))
        (kwargs (cffi:null-pointer)))
    (unwind-protect
         (progn
           (when keywords
             (let ((table (make-hash-table :test 'equal)))
               (loop for (k v) on keywords by #'cddr
                     do (setf (gethash (%keyword-name k) table) v))
               (setf kwargs (lisp-to-python table))))
           (%check-new (%py-object-call function args kwargs)))
      (%py-decref args)
      (unless (cffi:null-pointer-p kwargs)
        (%py-decref kwargs)))))

(defun %make-call-frame ()
  "A Python function that calls its first argument with the others: a frame
with __main__'s globals. New reference."
  (%code-pointer "lambda _lisp_function, /, *_lisp_args, **_lisp_kwargs: _lisp_function(*_lisp_args, **_lisp_kwargs)"
                 +py-eval-input+ nil nil))

(defun %call-in-frame (function positional keywords)
  "%CALL with a Python frame under FUNCTION: code that inspects its caller
(sys._getframe, pandas' DataFrame.query) finds __main__ there. A call made
while Python code runs has its frame already."
  (if (and *call-frame* (cffi:null-pointer-p (%py-eval-get-frame)))
      (let ((framed (%check-new (%py-method-new *call-frame* function))))
        (unwind-protect (%call framed positional keywords)
          (%py-decref framed)))
      (%call function positional keywords)))

(defun %call-designator (designator positional keywords)
  (let ((function (%object-ref designator)))
    (unwind-protect (%call-in-frame function positional keywords)
      (%py-decref function))))

(defun %code-pointer (code start globals locals)
  (let ((compiled (%check-new (%py-compile-string code "<lisp>" start))))
    (unwind-protect
         (let ((g (if globals (python-object-pointer globals) *main-dict*)))
           (%check-new (%py-eval-eval-code compiled g
                                           (if locals (python-object-pointer locals) g))))
      (%py-decref compiled)
      (%keep-alive globals)
      (%keep-alive locals))))

(defun py-eval (code &key globals locals (raw (not *convert*)))
  "Value of the Python expression CODE. GLOBALS / LOCALS: dict PYTHON-OBJECTs
(default: __main__'s). RAW: a PYTHON-OBJECT, not a Lisp value."
  (with-python
    (%consume (%code-pointer code +py-eval-input+ globals locals) (not raw))))

(defun py-exec (code &key globals locals)
  "Run the Python statements CODE (default namespace: __main__). → NIL."
  (with-python
    (%py-decref (%code-pointer code +py-file-input+ globals locals))
    nil))

(defun py-import (name)
  "Import module NAME (dotted: the submodule). → a PYTHON-OBJECT."
  (with-python
    (wrap-pointer (%check-new (%py-import-import-module name)))))

(defun py-call (callable &rest arguments)
  "Call CALLABLE (a PYTHON-OBJECT, or a name: \"len\", \"math.sqrt\", a
__main__ global) with ARGUMENTS: positional values, then keyword arguments as
:NAME value (:max-size → max_size; :|A_ub| → A_ub, as written; an all-capitals
name such as X needs PY-APPLY and a string). :NONE :TRUE :FALSE stay positional.
*CONVERT* NIL: the result as a PYTHON-OBJECT."
  (multiple-value-bind (positional keywords) (%split-arguments arguments)
    (let ((convert *convert*))
      (with-python
        (%consume (%call-designator callable positional keywords) convert)))))

(defun py-method (object name &rest arguments)
  "Call method NAME of OBJECT (a PYTHON-OBJECT or a name) with ARGUMENTS, as PY-CALL."
  (multiple-value-bind (positional keywords) (%split-arguments arguments)
    (let ((convert *convert*))
      (with-python
        (let ((target (%object-ref object)))
          (unwind-protect
               (let ((method (%check-new (%py-object-get-attr-string target name))))
                 (unwind-protect (%consume (%call-in-frame method positional keywords) convert)
                   (%py-decref method)))
            (%py-decref target)))))))

(defun py-attr (object name &key (raw (not *convert*)))
  "Attribute NAME of OBJECT (a PYTHON-OBJECT or a name). RAW: a PYTHON-OBJECT."
  (with-python
    (let ((target (%object-ref object)))
      (unwind-protect
           (%consume (%check-new (%py-object-get-attr-string target name)) (not raw))
        (%py-decref target)))))

(defun (setf py-attr) (value object name)
  "Set attribute NAME of OBJECT to VALUE (converted). → VALUE."
  (with-python
    (let ((target (%object-ref object)))
      (unwind-protect
           (let ((item (lisp-to-python value)))
             (unwind-protect (%check-status (%py-object-set-attr-string target name item))
               (%py-decref item)))
        (%py-decref target))))
  value)
