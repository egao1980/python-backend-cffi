(in-package #:python-backend-cffi/tests)

(deftest component-wiring
  (let ((c (asdf:find-component (fixture-system "python-backend-cffi-fixture/named") "python-cffi")))
    (ok (typep c 'py:cffi-python))
    (ok (equal (asdf:component-name (py:cffi-python-source c)) "second") ":from picks the component")
    (ok (member (list 'asdf:load-op (py:cffi-python-source c))
                (asdf:component-depends-on (asdf:make-operation 'asdf:load-op) c)
                :test #'equal)
        "starts after the requirements are installed"))
  (let ((c (asdf:find-component (fixture-system "python-backend-cffi-fixture") "python-cffi")))
    (ok (equal (asdf:component-name (py:cffi-python-source c)) "python") "default: the first one"))
  (let ((c (asdf:find-component (fixture-system "python-backend-cffi-fixture/none") "python-cffi")))
    (ok (signals (py:cffi-python-source c)) "no :python-requirements component: an error")))

(deftest runs-in-the-venv
  (with-python-test
    (let ((runtime (py:current-runtime))
          (venv (ap:system-venv "python-backend-cffi-fixture")))
      (ok (py:python-running-p))
      (ok (py::%same-directory-p (py:py-eval "__import__('sys').prefix") venv) "sys.prefix is the venv")
      (ok (same-file-p (py:py-eval "__import__('sys').executable") (py:runtime-executable runtime))
          "sys.executable is the venv's python")
      (ok (equal (py:py-eval "__import__('pyb_demo').VALUE") "pyb-demo")
          "a package asdf-python installed is importable")
      (ok (equal (py:python-version) (py:py-eval "__import__('platform').python_version()")))
      (ok (eq (py:free-threaded-p)
              (py:py-eval "bool(__import__('sysconfig').get_config_var('Py_GIL_DISABLED'))"))))))

(deftest detector-picks-the-class
  (with-python-test
    (let* ((runtime (py:current-runtime))
           (requested (requested-python))
           (label (format nil "~{~D~^.~}~:[~;t~]"
                          (subseq (py:runtime-version-list runtime) 0 2) (py:free-threaded-p))))
      (ok (typep runtime 'py:python-runtime))
      (ok (eq (class-name (class-of runtime))
              (find-symbol (format nil "PYTHON-~:@(~A~)" label) '#:python-backend-cffi))
          (format nil "class for ~A" label))
      ;; A version request ("3.14t"), not a path: that build runs.
      (when (and requested (every (lambda (ch) (or (digit-char-p ch) (find ch ".t"))) requested))
        (ok (equal label requested) (format nil "PYTHON_BACKEND_CFFI_PYTHON=~A is what runs" requested))))))

(deftest one-interpreter-per-image
  (with-python-test
    (let ((runtime (py:current-runtime)))
      (ok (eq (py:start-python (ap:system-venv "python-backend-cffi-fixture")) runtime)
          "same venv: the running runtime")
      (let ((other (ap:ensure-venv "other")))
        (ok (signals (py:start-python other) 'py:python-running-elsewhere))
        (ok (eq (handler-bind ((py:python-running-elsewhere
                                 (lambda (c) (declare (ignore c)) (invoke-restart 'continue))))
                  (py:start-python other))
                runtime)
            "CONTINUE keeps the running Python")
        (ok (block offered
              (handler-bind ((py:python-running-elsewhere
                               (lambda (c)
                                 (return-from offered (and (find-restart 'py:restart-python c) t)))))
                (py:start-python other)))
            "RESTART-PYTHON is offered")))))
