(defsystem "python-backend-cffi"
  :version "0.2.0"
  :description "Embedded CPython for Common Lisp through CFFI, in the venv asdf-python made: 3.13, 3.14, 3.15 and free-threaded builds, no C compiler"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "asdf-python" "0.4.1")
               (:version "cffi" "0.24.1")
               (:version "buffer-protocol" "0.2.0")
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
               (:file "protocol")
               (:file "buffers")
               (:file "lisp-module")
               (:file "modules")
               (:file "classes")
               (:file "clos-types")
               (:file "component"))
  :in-order-to ((test-op (test-op "python-backend-cffi/tests")))
  :properties
  (:cl-repo (:provides ("python-backend-cffi" "python-backend-cffi/async"))))

(defsystem "python-backend-cffi/async"
  :description "asyncio <-> stack promises (event-protocol) for python-backend-cffi"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("python-backend-cffi"
               (:version "event-protocol" "0.7.0")
               "event-protocol/promises"
               (:version "cl-stack-executors" "0.2.0")
               "blackbird"
               "bordeaux-threads")
  :pathname "src/async"
  :serial t
  :components ((:file "package")
               (:file "conditions")
               (:file "loop")
               (:file "pool")
               (:file "promise")
               (:file "awaitable")
               (:file "iteration")
               (:file "modules"))
  :in-order-to ((test-op (test-op "python-backend-cffi/tests"))))

(defsystem "python-backend-cffi/tests"
  ;; One interpreter per process, so one system, run in file order: the core
  ;; suite, the async suite (own package), then the final stop-python.
  :depends-on ("python-backend-cffi" "python-backend-cffi/async"
               "buffer-protocol" "cffi" "rove" "bordeaux-threads" "trivial-garbage" "float-features"
               "event-protocol" "event-protocol/promises" "cl-stack-executors"
               "event-backend-libuv" "blackbird")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "library-test")
               (:file "runtime-test")
               (:file "convert-test")
               (:file "call-test")
               (:file "callback-test")
               (:file "unwind-test")
               (:file "proxy-test")
               (:file "protocol-test")
               (:file "iteration-test")
               (:file "context-test")
               (:file "buffer-test")
               (:file "module-test")
               (:file "module-cache-test")
               (:file "class-test")
               (:file "clos-type-test")
               (:file "readme-test")
               (:file "threads-test")
               (:file "view-test")
               (:module "async"
                :serial t
                :components ((:file "package")
                             (:file "await-test")
                             (:file "awaitable-test")
                             (:file "pool-test")
                             (:file "cancel-test")
                             (:file "iteration-test")
                             (:file "stack-test")
                             (:file "module-test")
                             (:file "interaction-test")
                             (:file "readme-test")
                             (:file "echo-test")))
               (:file "final-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "Tests failed: ~A" (component-name c)))))
