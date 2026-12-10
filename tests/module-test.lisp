(in-package #:python-backend-cffi/tests)

;;; Loaded before Python starts: these two are made at START-PYTHON (the
;;; deferred path). The declared names compile below without warnings.
(py:define-python-module "math" :package "PBC-MATH" :functions ("sqrt" "gcd"))
(py:define-python-module "pyb_demo" :package "PBC-DEMO" :submodules ("sub") :functions ("add"))

(defun wrapper (package name)
  (let ((symbol (find-symbol name package)))
    (and symbol (fboundp symbol) (fdefinition symbol))))

(defun wcall (package name &rest arguments)
  (apply (or (wrapper package name) (error "No wrapper ~A:~A" package name)) arguments))

(defun arglist (package name)
  (let ((f (wrapper package name)))
    (princ-to-string #+sbcl (sb-kernel:%fun-lambda-list f)
                     #+ccl (ccl:arglist f)
                     #+ecl (ext:function-lambda-list f)
                     #+abcl (ext:arglist f)
                     #-(or sbcl ccl ecl abcl) (error "no lambda lists on ~A" f))))

(defun wdoc (package name)
  (or (documentation (find-symbol name package) 'function) ""))

(defun exported-p (package name)
  (eq (nth-value 1 (find-symbol name package)) :external))

(deftest python-names-to-lisp
  (ok (equal (py:python-name-to-lisp "sqrt") "SQRT"))
  (ok (equal (py:python-name-to-lisp "zip_longest") "ZIP-LONGEST"))
  (ok (equal (py:python-name-to-lisp "JSONDecoder") "JSON-DECODER"))
  (ok (equal (py:python-name-to-lisp "OrderedDict") "ORDERED-DICT"))
  (ok (equal (py:python-name-to-lisp "getLogger") "GET-LOGGER"))
  (ok (equal (py:python-name-to-lisp "PIPE_BUF") "PIPE-BUF"))
  (ok (equal (py:python-name-to-lisp "log1p") "LOG1P"))
  (ok (equal (py:python-name-to-lisp "base64Encode") "BASE64-ENCODE"))
  (ok (equal (py:python-name-to-lisp "lambda_") "LAMBDA_") "trailing _ stays")
  (ok (equal (py:python-name-to-lisp "__init__") "__INIT__")))

(deftest module-defined-at-start
  (with-python-test
    (ok (eql (pbc-math:sqrt 16) 4d0) "declared name, introspected at start")
    (ok (eql (pbc-math:gcd 12 18) 6) "*integers → &rest")
    (ok (exported-p "PBC-MATH" "SQRT"))
    (ok (equal (arglist "PBC-MATH" "SQRT") "(X)") "arglist from inspect.signature")
    (ok (search "math.sqrt(x" (wdoc "PBC-MATH" "SQRT")) "signature in the docstring")
    (ok (search "square root" (wdoc "PBC-MATH" "SQRT")) "__doc__ in the docstring")
    (ok (< (abs (- (wcall "PBC-MATH" "PI") pi)) 1d-12) "constant accessor")
    (ok (exported-p "PBC-MATH" "ISFINITE"))
    (ok (eql (pbc-demo:add 1) 11))))

(deftest module-fixture-wheel
  (with-python-test
    (ok (eql (wcall "PBC-DEMO" "ADD" 1 :b 2 :scale 3) 9) "keywords honoured")
    (ok (search "&KEY B SCALE" (arglist "PBC-DEMO" "ADD")) (arglist "PBC-DEMO" "ADD"))
    (ok (search "Add a and b" (wdoc "PBC-DEMO" "ADD")))
    (ok (signals (wcall "PBC-DEMO" "ADD" 1 :nope 2) 'error) "unknown keyword")
    (ok (equal (wcall "PBC-DEMO" "JOIN-ALL" "a" "b" :sep "+") "a+b") "*parts + keyword")
    (ok (eql (wcall "PBC-DEMO" "MINUS" 5) 3) "positional-only default")
    (ok (eql (wcall "PBC-DEMO" "MINUS" 5 1) 4))
    (ok (search "&OPTIONAL" (arglist "PBC-DEMO" "MINUS")))
    (ok (equal (wcall "PBC-DEMO" "OPTIONS" 1 :zed 1 :alpha 2) '("alpha" "zed")) "**kw")
    (ok (eql (wcall "PBC-DEMO" "GET-TOTAL-COUNT" :max-items 7) 7) "camelCase names both ways")
    (ok (eql (wcall "PBC-DEMO" "GET-TOTAL-COUNT") 3))
    (let ((g (wcall "PBC-DEMO" "GREETER" "bob")))
      (ok (equal (py:py-method g "greet") "hello bob!") "class constructor")
      (ok (equal (py:py-method (wcall "PBC-DEMO" "GREETER" "al" :punct "?") "greet") "hello al?")))
    (ok (search "Greets someone" (wdoc "PBC-DEMO" "GREETER")))
    (ok (search "Coroutine" (wdoc "PBC-DEMO" "SLOW-ADD")) "async def is marked")
    (ok (null (find-symbol "_HIDDEN" "PBC-DEMO")) "private names skipped")
    (ok (null (find-symbol "ASYNCIO" "PBC-DEMO")) "imported modules skipped")
    (ok (equal (wcall "PBC-DEMO" "VALUE") "pyb-demo"))
    (wcall "PBC-DEMO" "SET-VALUE" "changed")
    (ok (equal (wcall "PBC-DEMO" "VALUE") "changed") "constants are read live")
    (wcall "PBC-DEMO" "SET-VALUE" "pyb-demo")
    (ok (eql (wcall "PBC-DEMO.SUB" "TRIPLE" 3) 9) "submodule on request")
    (py:define-python-module "pyb_demo" :package "PBC-DEMO2" :submodules t :prefix "d-")
    (ok (eql (wcall "PBC-DEMO2" "D-ADD" 1) 11) "prefix")
    (ok (eql (wcall "PBC-DEMO2.SUB" "D-TRIPLE" 2) 6) "submodules t")))

(deftest module-stdlib
  (with-python-test
    (py:define-python-module "json" :package "PBC-JSON")
    (let ((table (make-hash-table :test 'equal)))
      (setf (gethash "b" table) 2 (gethash "a" table) 1)
      (ok (equal (wcall "PBC-JSON" "DUMPS" table :sort-keys t) "{\"a\": 1, \"b\": 2}")))
    (ok (search "SORT-KEYS" (arglist "PBC-JSON" "DUMPS")))
    (ok (equal (wcall "PBC-JSON" "LOADS" "[1, 2]") '(1 2)))
    (ok (exported-p "PBC-JSON" "JSON-DECODER") "class")
    (ok (exported-p "PBC-JSON" "JSON-DECODE-ERROR"))
    (py:define-python-module "collections" :package "PBC-COLL")
    (ok (eql (py:py-item (wcall "PBC-COLL" "COUNTER" "abca") "a") 2))
    (ok (typep (wcall "PBC-COLL" "ORDERED-DICT") 'py:python-object))
    (ok (search "&KEY RENAME DEFAULTS" (arglist "PBC-COLL" "NAMEDTUPLE")) (arglist "PBC-COLL" "NAMEDTUPLE"))
    (let ((point (wcall "PBC-COLL" "NAMEDTUPLE" "Point" "x y" :defaults '(0))))
      (ok (eql (py:py-attr (py:py-funcall point 5) "y") 0)))
    (py:define-python-module "os.path" :package "PBC-PATH")
    (ok (equal (wcall "PBC-PATH" "JOIN" "a" "b") (py:py-call "os.path.join" "a" "b")) "*paths")
    (ok (equal (wcall "PBC-PATH" "BASENAME" "/x/y.txt") "y.txt"))
    (ok (equal (arglist "PBC-PATH" "BASENAME") "(P)"))
    (py:define-python-module "itertools" :package "PBC-IT" :only ("count" "islice" "chain"))
    (ok (null (find-symbol "CYCLE" "PBC-IT")) ":only")
    (ok (equal (py:py-call "list" (wcall "PBC-IT" "ISLICE" (wcall "PBC-IT" "COUNT" :start 5) 3)) '(5 6 7)))
    (ok (equal (py:py-call "list" (wcall "PBC-IT" "CHAIN" '(1) '(2))) '(1 2)))
    (py:define-python-module "math" :package "PBC-MATH2" :except ("sqrt"))
    (ok (null (find-symbol "SQRT" "PBC-MATH2")) ":except")))

(deftest module-missing
  (with-python-test
    (let ((c (handler-case (py:define-python-module "pbc_no_such_module" :package "PBC-MISSING")
               (py:python-module-not-found (c) c))))
      (ok (typep c 'py:python-module-not-found))
      (ok (equal (py:python-module-not-found-module c) "pbc_no_such_module"))
      (ok (py:python-module-not-found-venv c) "the venv is known")
      (ok (search "pbc_no_such_module" (princ-to-string c))))
    (ok (packagep (handler-bind ((py:python-module-not-found #'continue))
                    (py:define-python-module "pbc_no_such_module2" :package "PBC-MISSING2")))
        "CONTINUE skips")
    (handler-bind ((py:python-module-not-found
                     (lambda (c) (declare (ignore c)) (invoke-restart 'py:install-python-package "pyb-extra"))))
      (py:define-python-module "pyb_extra" :package "PBC-EXTRA"))
    (ok (equal (wcall "PBC-EXTRA" "VALUE") "pyb-extra") "installed through asdf-python, then imported")))

(deftest module-fasl-reuse
  (with-python-test
    (let* ((dir (fresh-directory "fasl"))
           (source (merge-pathnames "wrappers.lisp" dir))
           (warnings '())
           (fasl nil))
      (with-open-file (out source :direction :output)
        (write-string "(in-package #:cl-user)
(python-backend-cffi:define-python-module \"json\" :package \"PBC-FASL-JSON\" :functions (\"dumps\"))
(defun pbc-fasl-dumps (x) (pbc-fasl-json:dumps x))
" out))
      ;; Loading twice redefines the file's own DEFUN: SBCL's usual style warning.
      (handler-bind (#+sbcl (sb-kernel:redefinition-with-defun #'muffle-warning)
                     (warning (lambda (w) (push w warnings) (muffle-warning w))))
        (setf fasl (compile-file source :output-file (merge-pathnames "wrappers.fasl" dir) :verbose nil :print nil))
        (load fasl)
        (load fasl))
      (ok fasl "compiled")
      (ok (null warnings) (format nil "no warnings: ~{~A~^; ~}" warnings))
      (ok (equal (funcall (find-symbol "PBC-FASL-DUMPS" "CL-USER") '(1 2)) "[1, 2]"))
      (ok (search "&KEY" (arglist "PBC-FASL-JSON" "DUMPS")) "introspected at load")
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(deftest libpython-from-asdf-python
  (with-python-test
    (let ((info (py:venv-build-info (py:runtime-venv (py:current-runtime)))))
      (ok (same-file-p (first (getf info :libraries)) (py:runtime-library (py:current-runtime)))
          "venv-python-info :libpython is the loaded library")
      (ok (equal (getf info :version) (py:python-version)))
      (ok (eq (getf info :free-threaded) (py:free-threaded-p))))))

(defun (setf pbc-setf-target) (value) value)

(deftest lisp-module-package
  (with-python-test
    (ok (equal (py:py-eval "lisp.eval('(cl:package-name cl:*package*)', package='KEYWORD')") "KEYWORD") "package=")
    (ok (eql (py:py-eval "lisp.eval('(+ 1 2)')") 3) "default package")
    (let ((py:*lisp-module-package* "PYTHON-BACKEND-CFFI/TESTS"))
      (ok (eq (py:py-eval "lisp.function('wcall')") #'wcall) "*lisp-module-package*")
      (ok (eql (py:py-eval "lisp.function('(setf pbc-setf-target)')(5)") 5) "(setf name)"))
    (ok (eql (py:py-eval "lisp.symbol_value('*print-base*', package='CL')") 10))
    (ok (signals (py:py-eval "lisp.eval('1', package='PBC-NO-SUCH-PACKAGE')") 'py:python-error))))

(deftest module-numpy
  (with-python-test
    (if (not (numpy-available-p))
        (skip "numpy not importable (set PYTHON_BACKEND_CFFI_NUMPY=1 to install it)")
        (let ((start (get-internal-real-time)))
          (py:define-python-module "numpy" :package "PBC-NP")
          (let ((seconds (/ (- (get-internal-real-time) start) internal-time-units-per-second 1.0))
                (count (let ((n 0)) (do-external-symbols (s "PBC-NP" n) (declare (ignore s)) (incf n)))))
            (format t "~&;; numpy: ~D wrappers in ~,2F s~%" count seconds)
            (ok (> count 100) (format nil "~D wrappers in ~,2F s" count seconds)))
          (ok (< (abs (- (wcall "PBC-NP" "PI") pi)) 1d-12))
          (ok (equal (py:py-call "list" (py:py-method (wcall "PBC-NP" "LINSPACE" 0 1 :num 3) "tolist"))
                     '(0d0 0.5d0 1d0))
              "linspace with a keyword")))))
