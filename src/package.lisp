;;; SBCL internals (stack bounds, non-local exits) on x86-64 and arm64 only.
#-(and sbcl (or x86-64 arm64))
(error "python-backend-cffi needs SBCL on x86-64 or arm64; this is ~A ~A."
       (lisp-implementation-type) (machine-type))

(defpackage #:python-backend-cffi
  (:use #:cl)
  (:local-nicknames (#:ap #:asdf-python))
  (:export
   ;; lifecycle
   #:start-python
   #:stop-python
   #:python-running-p
   #:python-version
   #:free-threaded-p
   #:current-runtime
   #:restart-python
   #:*stop-python-hooks*
   ;; runtimes (detector)
   #:python-runtime
   #:free-threaded
   #:init-config-runtime
   #:python-3.13
   #:python-3.14
   #:python-3.14t
   #:python-3.15
   #:python-3.15t
   #:runtime-version
   #:runtime-version-list
   #:runtime-library
   #:runtime-executable
   #:runtime-prefix
   #:runtime-venv
   #:initialize-interpreter
   #:finalize-interpreter
   #:supported-python-versions
   #:runtime-class-for
   ;; libpython
   #:python-build-info
   #:venv-build-info
   #:find-libpython
   ;; calls
   #:py-eval
   #:py-exec
   #:py-import
   #:py-call
   #:py-attr
   #:py-method
   ;; object protocol (P3)
   #:py-funcall
   #:py-apply
   #:py-item
   #:py-delete-item
   #:py-length
   #:py-contains
   #:py-str
   #:py-repr
   #:py-hash
   #:py-true-p
   #:py-isinstance
   #:py-type
   #:py-dir
   #:py-compare
   #:py-equal
   #:py-operator
   #:py+ #:py- #:py* #:py/ #:py// #:py% #:py** #:py-neg #:py-abs
   #:*python-print-length*
   ;; iteration, context managers
   #:py-iterator
   #:do-python
   #:py-generator
   #:with-python-context
   #:call-with-python-context
   ;; zero-copy buffers
   #:py-buffer
   #:py-buffer-shape
   #:py-buffer-strides
   #:py-buffer-format
   #:py-memoryview
   #:with-python-view
   #:call-with-python-view
   #:python-view-pins
   #:copy-buffer
   #:use-octets
   ;; Python calls Lisp
   #:py-function
   #:py-proxy
   ;; objects + conversions
   #:python-object
   #:python-object-pointer
   #:py-release
   #:py-drain-releases
   #:*convert*
   #:lisp-to-python
   #:python-to-lisp
   ;; low level, for later phases
   #:with-python
   #:wrap-pointer
   ;; conditions
   #:python-backend-error
   #:python-not-found
   #:python-not-found-python
   #:python-not-found-reason
   #:no-shared-libpython
   #:no-shared-libpython-python
   #:no-shared-libpython-tried
   #:unsupported-python-version
   #:unsupported-python-version-version
   #:unsupported-python-version-supported
   #:python-library-mismatch
   #:python-init-failed
   #:python-init-failed-message
   #:python-symbol-missing
   #:python-not-running
   #:python-finalized
   #:python-running-elsewhere
   #:python-running-elsewhere-running
   #:python-running-elsewhere-wanted
   #:python-object-released
   #:odd-keyword-arguments
   #:lisp-exit-lost
   #:lisp-exit-lost-exit
   #:python-buffer-error
   #:python-buffer-not-contiguous
   #:python-buffer-not-contiguous-shape
   #:python-buffer-not-contiguous-strides
   #:python-buffer-format-unsupported
   #:python-buffer-format-unsupported-format
   #:python-buffer-format-unsupported-itemsize
   #:python-buffer-movable
   #:python-buffer-movable-buffer
   #:python-view-escaped
   #:python-view-escaped-buffer
   #:python-view-escaped-views
   #:python-buffer-shape-mismatch
   #:python-error
   #:python-error-type-name
   #:python-error-message
   #:python-error-traceback
   #:python-error-exception
   ;; modules and classes (P5)
   #:define-python-module
   #:*module-cache*
   #:python-name-to-lisp
   #:call-when-python-runs
   #:install-python-package
   #:py-make-class
   #:define-python-class
   #:find-python-class
   #:py-super
   #:python-module-not-found
   #:python-module-not-found-module
   #:python-module-not-found-venv
   #:python-module-not-found-cause
   #:python-class-undefined
   #:python-class-undefined-name
   ;; CLOS classes as Python types (#17)
   #:py-export-class
   #:find-python-type
   #:python-type-mro-conflict
   #:python-type-mro-conflict-class
   #:python-type-mro-conflict-bases
   #:python-type-mro-conflict-cause
   #:*lisp-module-package*
   ;; component
   #:cffi-python
   #:cffi-python-from
   #:cffi-python-source))
