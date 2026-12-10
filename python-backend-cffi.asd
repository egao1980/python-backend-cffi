(defsystem "python-backend-cffi"
  :version "0.0.1"
  :description "Embedded CPython for Common Lisp through CFFI, in the venv asdf-python made: 3.13, 3.14, 3.15 and free-threaded builds, no C compiler"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "asdf-python" "0.3.1")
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
               (:file "component"))
  ;; One interpreter per process: core, async, then the final stop, in order.
  :in-order-to ((test-op (load-op "python-backend-cffi/tests"
                                  "python-backend-cffi/async/tests"
                                  "python-backend-cffi/tests/final")))
  :perform (test-op (o c)
             (let ((results (mapcar (lambda (s) (symbol-call :rove :run s))
                                    '("python-backend-cffi/tests"
                                      "python-backend-cffi/async/tests"
                                      "python-backend-cffi/tests/final"))))
               (unless (every #'identity results)
                 (error "Tests failed: ~A" (component-name c))))))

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
               (:file "promise")
               (:file "awaitable")
               (:file "iteration"))
  :in-order-to ((test-op (test-op "python-backend-cffi"))))

(defsystem "python-backend-cffi/tests"
  :depends-on ("python-backend-cffi" "buffer-protocol" "cffi" "rove" "bordeaux-threads" "trivial-garbage" "float-features")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "library-test")
               (:file "runtime-test")
               (:file "convert-test")
               (:file "call-test")
               (:file "callback-test")
               (:file "proxy-test")
               (:file "protocol-test")
               (:file "iteration-test")
               (:file "context-test")
               (:file "buffer-test")
               (:file "threads-test")))

(defsystem "python-backend-cffi/async/tests"
  :depends-on ("python-backend-cffi/tests" "python-backend-cffi/async"
               "event-protocol" "event-protocol/promises" "cl-stack-executors"
               "event-backend-libuv" "blackbird" "rove" "bordeaux-threads")
  :pathname "tests/async"
  :serial t
  :components ((:file "package")
               (:file "await-test")
               (:file "awaitable-test")
               (:file "cancel-test")
               (:file "iteration-test")
               (:file "stack-test")
               (:file "echo-test")))

;;; Last: stops the interpreter (final), checks the asyncio loop stopped first.
(defsystem "python-backend-cffi/tests/final"
  :depends-on ("python-backend-cffi/async/tests")
  :pathname "tests"
  :components ((:file "final-test")))
