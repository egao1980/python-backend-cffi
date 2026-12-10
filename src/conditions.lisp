(in-package #:python-backend-cffi)

(define-condition python-backend-error (error) ()
  (:documentation "Root of this library's errors."))

(define-condition python-not-found (python-backend-error)
  ((python :initarg :python :reader python-not-found-python)
   (reason :initarg :reason :initform nil :reader python-not-found-reason))
  (:documentation "The venv's interpreter is missing or does not run.")
  (:report (lambda (c s)
             (format s "Python ~A could not be run~@[: ~A~]."
                     (python-not-found-python c) (python-not-found-reason c)))))

(define-condition no-shared-libpython (python-backend-error)
  ((python :initarg :python :reader no-shared-libpython-python)
   (tried :initarg :tried :initform nil :reader no-shared-libpython-tried))
  (:documentation "The interpreter has no shared libpython to embed.")
  (:report (lambda (c s)
             (format s "~A has no shared libpython (looked for: ~{~A~^, ~}). ~
Embedding needs one: a uv-managed Python has it (ASDF-PYTHON:*PYTHON* \"3.14\", ~
UV_PYTHON_PREFERENCE=only-managed); on Debian/Ubuntu install libpython3.x."
                     (no-shared-libpython-python c)
                     (or (no-shared-libpython-tried c) '("nothing"))))))

(define-condition unsupported-python-version (python-backend-error)
  ((version :initarg :version :reader unsupported-python-version-version)
   (supported :initarg :supported :reader unsupported-python-version-supported))
  (:documentation "No runtime class for this Python version / build.")
  (:report (lambda (c s)
             (format s "Python ~A is not supported. Supported: ~{~A~^, ~}."
                     (unsupported-python-version-version c)
                     (unsupported-python-version-supported c)))))

(define-condition python-library-mismatch (python-backend-error)
  ((library :initarg :library :reader python-library-mismatch-library)
   (expected :initarg :expected :reader python-library-mismatch-expected)
   (found :initarg :found :reader python-library-mismatch-found))
  (:documentation "libpython's Py_GetVersion disagrees with the venv's sysconfig.")
  (:report (lambda (c s)
             (format s "libpython ~A reports ~S; the venv's interpreter is ~A."
                     (python-library-mismatch-library c)
                     (python-library-mismatch-found c)
                     (python-library-mismatch-expected c)))))

(define-condition python-init-failed (python-backend-error)
  ((message :initarg :message :reader python-init-failed-message))
  (:documentation "The interpreter did not start, or not in the venv.")
  (:report (lambda (c s)
             (format s "Python did not start: ~A" (python-init-failed-message c)))))

(define-condition python-symbol-missing (python-backend-error)
  ((name :initarg :name :reader python-symbol-missing-name))
  (:documentation "A C API symbol is not in the loaded libpython.")
  (:report (lambda (c s)
             (format s "libpython has no symbol ~A." (python-symbol-missing-name c)))))

(define-condition python-not-running (python-backend-error) ()
  (:documentation "A call into Python while no interpreter runs.")
  (:report "Python is not running: call START-PYTHON, or load a system with a :cffi-python component."))

(define-condition python-finalized (python-backend-error) ()
  (:documentation "START-PYTHON after STOP-PYTHON. Restart: CONTINUE (initialise again anyway).")
  (:report "Python was stopped in this image. CPython does not re-initialise reliably (extension modules keep state). Restart: CONTINUE."))

(define-condition python-running-elsewhere (python-backend-error)
  ((running :initarg :running :reader python-running-elsewhere-running
            :documentation "Venv directory of the running interpreter.")
   (wanted :initarg :wanted :reader python-running-elsewhere-wanted
           :documentation "Venv directory asked for."))
  (:documentation "One interpreter per image, and it runs from another venv.
Restarts: CONTINUE (keep it), RESTART-PYTHON (stop it, start the wanted one;
unreliable, see STOP-PYTHON).")
  (:report (lambda (c s)
             (format s "Python runs from ~A, not ~A. Restarts: CONTINUE, RESTART-PYTHON."
                     (uiop:native-namestring (python-running-elsewhere-running c))
                     (uiop:native-namestring (python-running-elsewhere-wanted c))))))

(define-condition python-object-released (python-backend-error)
  ((object :initarg :object :reader python-object-released-object))
  (:documentation "A PYTHON-OBJECT used after PY-RELEASE.")
  (:report "The Python object was released (PY-RELEASE)."))

(define-condition odd-keyword-arguments (python-backend-error program-error)
  ((arguments :initarg :arguments :reader odd-keyword-arguments-arguments))
  (:documentation "Keyword arguments to PY-CALL / PY-METHOD without a value.")
  (:report (lambda (c s)
             (format s "Keyword arguments need a value each: ~S" (odd-keyword-arguments-arguments c)))))

(define-condition python-error (python-backend-error)
  ((type-name :initarg :type-name :reader python-error-type-name
              :documentation "Exception class, qualified unless builtin: \"ValueError\".")
   (message :initarg :message :reader python-error-message :documentation "str(exception).")
   (traceback :initarg :traceback :initform nil :reader python-error-traceback
              :documentation "traceback.format_exception text.")
   (exception :initarg :exception :initform nil :reader python-error-exception
              :documentation "The exception, a PYTHON-OBJECT."))
  (:documentation "A Python exception raised by a call from Lisp.")
  (:report (lambda (c s)
             (format s "Python ~A: ~A" (python-error-type-name c) (python-error-message c)))))

(define-condition lisp-exit-lost (python-backend-error control-error)
  ((exit :initarg :exit :reader lisp-exit-lost-exit))
  (:documentation "A Lisp non-local exit that crossed Python cannot be resumed: its
target is gone (Python kept the LispUnwind exception and raised it later, or on
another thread), or it was resumed already.")
  (:report "A Lisp non-local exit passed through Python but its target no longer exists."))

(define-condition python-buffer-error (python-backend-error) ()
  (:documentation "Root of the zero-copy buffer errors."))

(define-condition python-buffer-not-contiguous (python-buffer-error)
  ((shape :initarg :shape :reader python-buffer-not-contiguous-shape)
   (strides :initarg :strides :reader python-buffer-not-contiguous-strides))
  (:documentation "PY-BUFFER on an exporter whose memory is not C-contiguous.
Restart: COPY-BUFFER (a C-ordered Lisp-owned copy instead of a view).")
  (:report (lambda (c s)
             (format s "The Python buffer is not C-contiguous (shape ~S, strides ~S). Restart: COPY-BUFFER."
                     (python-buffer-not-contiguous-shape c) (python-buffer-not-contiguous-strides c)))))

(define-condition python-buffer-format-unsupported (python-buffer-error)
  ((format :initarg :format :reader python-buffer-format-unsupported-format)
   (itemsize :initarg :itemsize :reader python-buffer-format-unsupported-itemsize))
  (:documentation "PY-BUFFER on items no stack-buffer element type matches
(:u8 … :f64). Restart: USE-OCTETS (the same memory as :u8).")
  (:report (lambda (c s)
             (format s "No buffer element type for the Python format ~S (itemsize ~D). Restart: USE-OCTETS."
                     (python-buffer-format-unsupported-format c)
                     (python-buffer-format-unsupported-itemsize c)))))

(define-condition python-buffer-movable (python-buffer-error)
  ((buffer :initarg :buffer :reader python-buffer-movable-buffer))
  (:documentation "PY-MEMORYVIEW on a :LISP stack buffer: the GC may move it, so
Python never gets its address. Restart: COPY-BUFFER (export a :STATIC copy).")
  (:report (lambda (c s)
             (format s "~A lives in the Lisp heap and may move: share it inside WITH-PYTHON-VIEW, or use a :static / :foreign buffer. Restart: COPY-BUFFER."
                     (python-buffer-movable-buffer c)))))

(define-condition python-view-escaped (warning)
  ((buffer :initarg :buffer :reader python-view-escaped-buffer)
   (views :initarg :views :reader python-view-escaped-views))
  (:documentation "A WITH-PYTHON-VIEW scope over a :LISP buffer ended while Python
still held exports (a numpy array): the vector stays pinned until they go.")
  (:report (lambda (c s)
             (format s "Python still holds ~D export~:P of ~A after WITH-PYTHON-VIEW; it stays pinned until Python drops them."
                     (python-view-escaped-views c) (python-view-escaped-buffer c)))))

(define-condition python-buffer-shape-mismatch (python-buffer-error)
  ((shape :initarg :shape :reader python-buffer-shape-mismatch-shape)
   (length :initarg :length :reader python-buffer-shape-mismatch-length))
  (:documentation "PY-MEMORYVIEW's SHAPE does not cover the buffer's elements.")
  (:report (lambda (c s)
             (format s "Shape ~S does not hold ~D elements."
                     (python-buffer-shape-mismatch-shape c) (python-buffer-shape-mismatch-length c)))))

(define-condition python-module-not-found (python-backend-error)
  ((module :initarg :module :reader python-module-not-found-module)
   (venv :initarg :venv :initform nil :reader python-module-not-found-venv
         :documentation "The running interpreter's venv, when known.")
   (cause :initarg :cause :initform nil :reader python-module-not-found-cause
          :documentation "The PYTHON-ERROR (ModuleNotFoundError)."))
  (:documentation "DEFINE-PYTHON-MODULE: the module does not import. Restarts:
INSTALL-PYTHON-PACKAGE (&optional requirement; through asdf-python into the
venv), RETRY, CONTINUE (skip the definition).")
  (:report (lambda (c s)
             (format s "Python module ~A is not installed~@[ in ~A~]. Restarts: ~
INSTALL-PYTHON-PACKAGE (asdf-python), RETRY, CONTINUE."
                     (python-module-not-found-module c)
                     (let ((v (python-module-not-found-venv c))) (and v (uiop:native-namestring v)))))))

(define-condition python-class-undefined (python-backend-error)
  ((name :initarg :name :reader python-class-undefined-name))
  (:documentation "FIND-PYTHON-CLASS: no DEFINE-PYTHON-CLASS class of that name in this interpreter.")
  (:report (lambda (c s)
             (format s "No Python class ~S was made in this interpreter (DEFINE-PYTHON-CLASS)."
                     (python-class-undefined-name c)))))

(define-condition host-unsupported (python-backend-error)
  ((host :initarg :host :reader host-unsupported-host)
   (operation :initarg :operation :reader host-unsupported-operation))
  (:documentation "A host protocol operation the running Lisp's host does not
implement (see HOST-CAPABILITIES).")
  (:report (lambda (c s)
             (format s "~A is not available on this Lisp (host: ~A, capabilities: ~S)."
                     (host-unsupported-operation c)
                     (host-name (host-unsupported-host c))
                     (host-capability-list (host-unsupported-host c))))))

(define-condition host-build-failed (python-backend-error)
  ((host :initarg :host :reader host-build-failed-host :documentation "\"ECL\".")
   (reason :initarg :reason :reader host-build-failed-reason))
  (:documentation "A host's native part (ECL: the C shim, built while the host
compiles) could not be built.")
  (:report (lambda (c s)
             (format s "The ~A host of python-backend-cffi could not be built: ~A"
                     (host-build-failed-host c) (host-build-failed-reason c)))))

(define-condition host-cannot-run-python (python-backend-error)
  ((host :initarg :host :reader host-cannot-run-python-host)
   (version :initarg :version :reader host-cannot-run-python-version
            :documentation "The Python version, a list (3 13 …).")
   (reason :initarg :reason :reader host-cannot-run-python-reason))
  (:documentation "START-PYTHON: the host cannot run this Python safely as the
Lisp is set up now (HOST-CHECK-PYTHON). Restart CONTINUE starts it anyway.")
  (:report (lambda (c s)
             (format s "The ~A host cannot run Python ~{~D~^.~} safely here: ~A"
                     (host-name (host-cannot-run-python-host c))
                     (subseq (host-cannot-run-python-version c) 0 2)
                     (host-cannot-run-python-reason c)))))
