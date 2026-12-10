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
   #:find-libpython
   ;; calls
   #:py-eval
   #:py-exec
   #:py-import
   #:py-call
   #:py-attr
   #:py-method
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
   #:lisp-value-not-convertible
   #:lisp-value-not-convertible-value
   #:lisp-exit-lost
   #:lisp-exit-lost-exit
   #:python-error
   #:python-error-type-name
   #:python-error-message
   #:python-error-traceback
   #:python-error-exception
   ;; component
   #:cffi-python
   #:cffi-python-from
   #:cffi-python-source))
