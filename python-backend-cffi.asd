(defsystem "python-backend-cffi"
  :version "0.6.3"
  :description "Embedded CPython for Common Lisp through CFFI, in the venv asdf-python made: 3.13, 3.14, 3.15 and free-threaded builds; SBCL, CCL, ECL and ABCL hosts; no C compiler beyond the one ECL has"
  :author "Nikolai Matiushev"
  :license "MIT"
  ;; The core plus the host for the running Lisp (src/host.lisp). A Lisp with
  ;; no host stops in python-backend-cffi/no-host, before the core loads.
  :depends-on ((:feature (:not (:or (:and :sbcl (:or :x86-64 :arm64))
                                    (:and :ccl (:or :x86-64 :arm64))
                                    (:and :ecl (:or :x86-64 :x86_64 :arm64 :aarch64))
                                :abcl))
                         "python-backend-cffi/no-host")
               "python-backend-cffi/core"
               (:feature (:and :sbcl (:or :x86-64 :arm64)) "python-backend-cffi/sbcl")
               (:feature (:and :ccl (:or :x86-64 :arm64)) "python-backend-cffi/ccl")
               ;; ECL names arm64 :aarch64 and x86-64 :x86_64 until trivial-features loads.
               (:feature (:and :ecl (:or :x86-64 :x86_64 :arm64 :aarch64)) "python-backend-cffi/ecl")
               (:feature :abcl "python-backend-cffi/abcl"))
  :in-order-to ((test-op (test-op "python-backend-cffi/tests")))
  :properties
  (:cl-repo (:provides ("python-backend-cffi" "python-backend-cffi/core" "python-backend-cffi/sbcl"
                        "python-backend-cffi/ccl" "python-backend-cffi/ecl" "python-backend-cffi/abcl"
                        "python-backend-cffi/no-host"
                        "python-backend-cffi/async"))))

(defsystem "python-backend-cffi/core"
  :version "0.6.3"
  :description "python-backend-cffi without a host: portable code and the host protocol (src/host.lisp)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "asdf-python" "0.4.1")
               (:version "cffi" "0.24.1.1")
               (:version "buffer-protocol" "0.3.1")
               "bordeaux-threads"
               "trivial-garbage"
               "float-features"
               "closer-mop"
               (:version "atomic-protocol" "0.1.2"))
  ;; ECL: CFFI's foreign calls compile to inline C calls (:dlopen), ~80x
  ;; faster than its libffi calls (:dffi, ECL's default). Other Lisps: no-op.
  :around-compile (lambda (compile)
                    (let ((method (and (find-package "CFFI-SYS")
                                       (find-symbol "*CFFI-ECL-METHOD*" "CFFI-SYS"))))
                      (if method
                          (progv (list method) (list :dlopen) (funcall compile))
                          (funcall compile))))
  :pathname "src"
  :serial t
  :components ((:file "package")
               (:file "conditions")
               (:file "host")
               (:file "library")
               (:file "ffi")
               (:file "runtime")
               (:module "versions"
                :serial t
                :components ((:file "python-3-13")
                             (:file "python-3-14")
                             (:file "python-3-15")))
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
               (:file "component")))

(defsystem "python-backend-cffi/sbcl"
  :version "0.6.3"
  :description "The SBCL host of python-backend-cffi (x86-64, arm64)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("python-backend-cffi/core")
  :pathname "src/hosts"
  :components ((:file "sbcl")))

(defsystem "python-backend-cffi/ccl"
  :version "0.6.3"
  :description "The CCL host of python-backend-cffi (Clozure CL 1.14, x86-64, arm64)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("python-backend-cffi/core")
  :pathname "src/hosts"
  :components ((:file "ccl")))

(defsystem "python-backend-cffi/ecl"
  :version "0.6.3"
  :description "The ECL host of python-backend-cffi (ECL 26.5, x86-64, arm64): a C shim ECL builds while it compiles"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("python-backend-cffi/core")
  :pathname "src/hosts"
  :components ((:file "ecl")))

(defsystem "python-backend-cffi/abcl"
  :version "0.6.3"
  :description "The ABCL host of python-backend-cffi (ABCL 1.9, JDK 21+, CFFI over JNA 5): no Java source, no build step"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("python-backend-cffi/core")
  :pathname "src/hosts"
  :components ((:file "abcl")))

(defsystem "python-backend-cffi/no-host"
  :description "Stops loading python-backend-cffi on a Lisp it has no host for"
  :author "Nikolai Matiushev"
  :license "MIT"
  :pathname "src/hosts"
  :components ((:file "none")))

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
               "buffer-protocol" "closer-mop" "cffi" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2") "bordeaux-threads" "trivial-garbage" "float-features"
               "event-protocol" "event-protocol/promises" "cl-stack-executors"
               (:version "event-backend-libuv" "0.2.9") "blackbird")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "library-test")
               (:file "runtime-test")
               (:file "convert-test")
               (:file "call-test")
               (:file "callback-test")
               (:file "host-test")
               (:file "unwind-test")
               (:file "ccl-exits-test")
               (:file "ecl-exits-test")
               (:file "abcl-exits-test")
               (:file "proxy-test")
               (:file "protocol-test")
               (:file "iteration-test")
               (:file "context-test")
               (:file "buffer-test")
               (:file "numpy-scalar-test")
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
