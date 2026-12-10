(defpackage #:python-backend-cffi/tests
  (:use #:cl #:rove)
  (:local-nicknames (#:py #:python-backend-cffi) (#:ap #:asdf-python)))
(in-package #:python-backend-cffi/tests)

;;; One interpreter per run: the first test that needs Python starts it, in a
;;; fresh venv, through the fixture system's :cffi-python component.
;;; PYTHON_BACKEND_CFFI_PYTHON (e.g. "3.14t") picks the interpreter: it goes to
;;; asdf-python as *PYTHON*, i.e. uv's --python. Unset: uv's choice.

(defparameter *fixture-dir*
  (asdf:system-relative-pathname "python-backend-cffi" "tests/fixture/"))

(defun requested-python ()
  (let ((v (uiop:getenv "PYTHON_BACKEND_CFFI_PYTHON")))
    (and v (plusp (length v)) v)))

(defun fixture-system (name)
  (or (asdf:find-system name nil)
      (progn (asdf:load-asd (merge-pathnames "python-backend-cffi-fixture.asd" *fixture-dir*))
             (asdf:find-system name))))

(defun fresh-directory (tag)
  (let ((d (merge-pathnames
            (format nil "python-backend-cffi-test-~A-~36R/" tag
                    (random (expt 36 8) (make-random-state t)))
            (uiop:ensure-directory-pathname (uiop:temporary-directory)))))
    (ensure-directories-exist d)
    d))

(defun skip-reason ()
  (unless (ap:find-executable "uv") "no uv on this host"))

(defun make-wheelhouse (dir)
  ;; pyb-extra is not installed: the missing-module test installs it.
  (dolist (name '("pyb-demo" "pyb-extra") dir)
    (uiop:run-program (list "uv" "run" "--no-project" "-q" "python"
                            (uiop:native-namestring (merge-pathnames "make_wheel.py" *fixture-dir*))
                            (uiop:native-namestring dir) name "0.1")
                      :output nil :error-output :output)))

(defvar *venv-root* nil "Venv root of this run.")
(defvar *start-error* nil "Why Python did not start, once tried.")

(defun cleanup ()
  "Delete this run's venvs (after STOP-PYTHON)."
  (when *venv-root*
    ;; Windows keeps extension DLLs (numpy's .pyd) locked until the process exits.
    (handler-case (uiop:delete-directory-tree *venv-root* :validate t :if-does-not-exist :ignore)
      (file-error (e) (format t "~&;; venvs left behind: ~A~%" e)))))

(defun %start-for-tests ()
  (setf *venv-root* (fresh-directory "venvs"))
  (let ((wheels (make-wheelhouse (ensure-directories-exist (merge-pathnames "wheels/" *venv-root*)))))
    ;; Global for the run: later tests make more venvs under the root.
    (setf ap:*venv-root* (merge-pathnames "v/" *venv-root*)
          ap:*venv* nil
          ap:*python* (requested-python)
          ap:*installer* :uv
          ap:*install-policy* :install
          ap:*install-args* (list "--no-index" "--find-links" (uiop:native-namestring wheels))
          ap:*verbose* nil)
    (fixture-system "python-backend-cffi-fixture")
    (asdf:load-system "python-backend-cffi-fixture")
    (format t "~&;; Python ~A (~A) from ~A~%" (py:python-version)
            (class-name (class-of (py:current-runtime)))
            (py:runtime-library (py:current-runtime)))))

(defun ensure-python ()
  "Start Python once per run. → :RUNNING, or (:SKIP reason), or (:FAILED reason)."
  (cond ((py:python-running-p) :running)
        (*start-error* (list :failed *start-error*))
        ((skip-reason) (list :skip (skip-reason)))
        (t
         ;; The first test sees the error itself; later ones fail with its text.
         (handler-bind ((error (lambda (c)
                                 (setf *start-error* (format nil "Python did not start: ~A" c)))))
           (%start-for-tests))
         :running)))

(defmacro with-python-test (&body body)
  "BODY with Python running; else a skip (no uv) or a failure."
  (let ((state (gensym)))
    `(let ((,state (ensure-python)))
       (case (if (consp ,state) (first ,state) ,state)
         (:running ,@body)
         (:skip (skip (second ,state)))
         (t (fail (second ,state)))))))

(defun %capability-gate (needed any body)
  "Call BODY when the host has every capability in NEEDED (ANY: one of them);
else an explicit skip naming what is missing."
  (let ((missing (if any
                     (and (notany #'py:host-capable-p needed) needed)
                     (remove-if #'py:host-capable-p needed))))
    (if missing
        (skip (format nil "host ~A lacks ~:[~;one of ~]~{~S~^ ~} (has ~S)"
                      (py:host-name py:*host*) any missing (py:host-capabilities)))
        (funcall body))))

(defmacro with-capabilities ((&rest capabilities) &body body)
  "BODY when the host has all of CAPABILITIES, else a skip that says why."
  `(%capability-gate ',capabilities nil (lambda () ,@body)))

(defmacro with-any-capability ((&rest capabilities) &body body)
  "BODY when the host has one of CAPABILITIES, else a skip that says why."
  `(%capability-gate ',capabilities t (lambda () ,@body)))

(defmacro test-part (&body body)
  "BODY as a function of its own. ABCL 1.9's compiler cannot branch past 32 KiB
inside one method, and a long DEFTEST body (dozens of OK forms) grows past
that: parts keep each method small. The checks are the same."
  `(funcall (identity (lambda () ,@body))))

(defun same-file-p (a b)
  (equal (uiop:truename* (uiop:parse-native-namestring a))
         (uiop:truename* (uiop:parse-native-namestring b))))

(defun full-gc ()
  "A full GC. CCL: register a fresh finalizer first. trivial-garbage keeps a
weak-key table of finalized objects, and CCL's hash tables cache the last key
they saw: without the nudge that object can outlive 100 full GCs (seen without
Python too)."
  #+ccl (trivial-garbage:finalize (list :nudge) (lambda ()))
  (trivial-garbage:gc :full t)
  ;; ECL: the host's finalizer thread runs them after the GC; wait for it.
  #+ecl (loop repeat 2000 until (py::ecl-finalizers-idle-p) do (sleep 0.001))
  ;; ABCL: System.gc() is a request, and ABCL's finalizer thread runs the
  ;; finalizers later: GC until a fresh one has run, twice.
  #+abcl (dotimes (round 2)
           (let ((done (list nil)))
             (trivial-garbage:finalize (list :probe) (lambda () (setf (car done) t)))
             (loop repeat 500 until (car done)
                   do (trivial-garbage:gc :full t) (sleep 0.01)))))

(defun ccl-weak-first-key (table)
  "CCL: the key in the first pair of the weak-key hash table TABLE, else NIL.
CCL 1.14's GC marks that key strongly (lisp-kernel/gc-common.c,
traditional_mark_weak_htabv and ncircle_mark_weak_htabv mark one word past the
vector header), so whatever key sits there is never collected while it stays."
  #+ccl (let ((v (ccl::nhash.vector table)))
          ;; uvref index = header words after the subtag word (15 - 1)
          (let ((k (ccl::uvref v 14)))
            (and (not (symbolp k)) k)))
  #-ccl (progn table nil))
