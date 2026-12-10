(defsystem "python-backend-cffi"
  :version "0.0.1"
  :description "Embedded CPython for Common Lisp through CFFI, in the venv asdf-python made: 3.13, 3.14, 3.15 and free-threaded builds, no C compiler"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "asdf-python" "0.3.1")
               (:version "cffi" "0.24.1")
               "bordeaux-threads"
               "trivial-garbage"
               "float-features")
  :pathname "src"
  :serial t
  :components ((:file "package")
               (:file "conditions")
               (:file "library")
               (:file "ffi")
               (:file "runtime")
               (:module "versions"
                :serial t
                :components ((:file "python-3-13")
                             (:file "python-3-14")
                             (:file "python-3-15")))
               (:file "unwind")
               (:file "gil")
               (:file "objects")
               (:file "handles")
               (:file "errors")
               (:file "convert")
               (:file "callbacks")
               (:file "eval")
               (:file "lisp-module")
               (:file "component"))
  :in-order-to ((test-op (test-op "python-backend-cffi/tests"))))

(defsystem "python-backend-cffi/tests"
  :depends-on ("python-backend-cffi" "rove" "bordeaux-threads" "trivial-garbage" "float-features")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "library-test")
               (:file "runtime-test")
               (:file "convert-test")
               (:file "call-test")
               (:file "callback-test")
               (:file "proxy-test")
               (:file "threads-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "Tests failed: ~A" (component-name c)))))
