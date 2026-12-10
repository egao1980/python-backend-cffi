(in-package #:python-backend-cffi)

;;; Runtime classes and the detector. Version files register a class per
;;; (major minor free-threaded); common code dispatches on the instance and
;;; never compares version numbers.

(defclass python-runtime ()
  ((version :initarg :version :reader runtime-version :documentation "\"3.14.10\".")
   (version-list :initarg :version-list :reader runtime-version-list :documentation "(3 14 10).")
   (library :initarg :library :reader runtime-library :documentation "libpython path.")
   (executable :initarg :executable :reader runtime-executable :documentation "The venv's python.")
   (venv :initarg :venv :reader runtime-venv :documentation "Venv directory (pathname).")
   (prefix :initarg :prefix :initform nil :accessor runtime-prefix :documentation "sys.prefix.")
   (state :initform :new :accessor runtime-state :documentation ":NEW, :RUNNING or :FINALIZED.")
   (main-thread-state :initform nil :accessor runtime-main-thread-state
                      :documentation "PyThreadState* saved after init (GIL released)."))
  (:documentation "One embedded CPython. Subclasses per version (PYTHON-3.13 …);
the mixin FREE-THREADED marks no-GIL builds."))

(defclass free-threaded () ()
  (:documentation "Mixin: a free-threaded (no-GIL) build, 3.14t and later."))

(defmethod print-object ((r python-runtime) stream)
  (print-unreadable-object (r stream :type t :identity t)
    (format stream "~A ~(~A~)" (runtime-version r) (runtime-state r))))

(defvar *runtime-classes* '()
  "((major minor free-threaded-p) . class-name), filled by the version files.")

(defmacro define-python-runtime (name (major minor &key free-threaded) superclasses &optional documentation)
  "Define runtime class NAME and register it for MAJOR.MINOR (FREE-THREADED build)."
  `(progn
     (defclass ,name ,superclasses ()
       ,@(when documentation `((:documentation ,documentation))))
     (let ((key (list ,major ,minor ,(and free-threaded t))))
       (setf *runtime-classes*
             (cons (cons key ',name) (remove key *runtime-classes* :key #'car :test #'equal))))
     ',name))

(defun %version-label (major minor free-threaded)
  (format nil "~D.~D~:[~;t~]" major minor free-threaded))

(defun supported-python-versions ()
  "Version labels with a runtime class: (\"3.13\" \"3.14\" \"3.14t\" …)."
  (mapcar (lambda (key) (apply #'%version-label key))
          (sort (mapcar #'car *runtime-classes*)
                (lambda (a b)
                  (or (< (first a) (first b))
                      (and (= (first a) (first b))
                           (or (< (second a) (second b))
                               (and (= (second a) (second b))
                                    (not (third a)) (third b)))))))))

(defun runtime-class-for (version-list free-threaded)
  "Runtime class name for VERSION-LIST (3 14 …) and FREE-THREADED, or
UNSUPPORTED-PYTHON-VERSION."
  (destructuring-bind (major minor &rest more) version-list
    (declare (ignore more))
    (or (cdr (assoc (list major minor (and free-threaded t)) *runtime-classes* :test #'equal))
        (error 'unsupported-python-version
               :version (%version-label major minor free-threaded)
               :supported (supported-python-versions)))))

(defun %parse-py-get-version (string)
  "Py_GetVersion text → version string, free-threaded-p."
  (values (subseq string 0 (or (position #\Space string) (length string)))
          (and (search "free-threading build" string) t)))

(defun check-library-version (info library)
  "Detector cross-check: the loaded libpython must be the build INFO describes."
  (let ((text (%py-get-version)))
    (multiple-value-bind (version free-threaded) (%parse-py-get-version text)
      (unless (and (string= version (getf info :version))
                   (eq free-threaded (getf info :free-threaded)))
        (error 'python-library-mismatch
               :library library :found text
               :expected (format nil "~A~:[~; free-threaded~]"
                                 (getf info :version) (getf info :free-threaded)))))))

(defun detect-runtime (info library venv)
  "A runtime instance for INFO (PYTHON-BUILD-INFO) once LIBRARY is loaded."
  (check-library-version info library)
  (make-instance (runtime-class-for (getf info :version-list) (getf info :free-threaded))
                 :version (getf info :version)
                 :version-list (getf info :version-list)
                 :library library
                 :executable (uiop:native-namestring (ap:venv-python venv))
                 :venv venv))

(defgeneric initialize-interpreter (runtime)
  (:documentation "Start CPython for RUNTIME in its venv. Float traps are masked
by the caller; the GIL is held on return."))

(defgeneric finalize-interpreter (runtime)
  (:documentation "Stop CPython. The caller holds the GIL."))

(defmethod finalize-interpreter ((runtime python-runtime))
  (%py-finalize-ex))

(defgeneric set-thread-stack-limits (runtime start size)
  (:documentation "Tell Python the C stack of the calling thread (START address,
SIZE bytes, from HOST-THREAD-STACK-BOUNDS: the host's stack for C, or the
pthread stack minus the host's guard zones). The thread state is attached. Default: nothing (3.13 counts depth).")
  (:method ((runtime python-runtime) start size)
    (declare (ignore start size))
    nil))
