(in-package #:python-backend-cffi/tests)

(deftest detector-registry
  (ok (equal (py:supported-python-versions) '("3.13" "3.14" "3.14t" "3.15" "3.15t")))
  (ok (eq (py:runtime-class-for '(3 13 9) nil) 'py:python-3.13))
  (ok (eq (py:runtime-class-for '(3 14 0) nil) 'py:python-3.14))
  (ok (eq (py:runtime-class-for '(3 14 0) t) 'py:python-3.14t))
  (ok (eq (py:runtime-class-for '(3 15 2) t) 'py:python-3.15t))
  (ok (subtypep 'py:python-3.15t 'py:free-threaded))
  (ok (subtypep 'py:python-3.15t 'py:python-runtime))
  (ok (not (subtypep 'py:python-3.15 'py:python-3.14)) "3.15 shares the init mixin, not the 3.14 class")
  (ok (signals (py:runtime-class-for '(3 12 1) nil) 'py:unsupported-python-version))
  (ok (signals (py:runtime-class-for '(3 13 1) t) 'py:unsupported-python-version) "3.13t is not supported")
  (let ((c (handler-case (py:runtime-class-for '(3 11 0) nil)
             (py:unsupported-python-version (c) c))))
    (ok (search "3.11" (princ-to-string c)))
    (ok (search "3.14t" (princ-to-string c)) "the report names the supported versions")))

(deftest py-get-version-parsing
  (ok (equal (multiple-value-list (py::%parse-py-get-version "3.13.18 (main, Oct 26 2026) [Clang]"))
             '("3.13.18" nil)))
  (ok (equal (multiple-value-list
              (py::%parse-py-get-version "3.14.10 free-threading build (main, Oct 26 2026) [Clang]"))
             '("3.14.10" t))))

(deftest libpython-discovery-errors
  (ok (signals (py:python-build-info "/no/such/python") 'py:python-not-found))
  (ok (signals (py:find-libpython '(:executable "/x/python" :libraries ("/no/libpython9.9.so")))
               'py:no-shared-libpython))
  (let ((c (handler-case (py:find-libpython '(:executable "/x/python" :libraries ("/no/a.so")))
             (py:no-shared-libpython (c) c))))
    (ok (equal (py:no-shared-libpython-tried c) '("/no/a.so")))
    (ok (search "uv-managed" (princ-to-string c)) "the report hints at uv")))

(deftest build-info-of-the-venv
  (with-python-test
    (let* ((python (py:runtime-executable (py:current-runtime)))
           (info (py:python-build-info python)))
      (ok (stringp (getf info :version)))
      (ok (= 3 (length (getf info :version-list))))
      (ok (consp (getf info :libraries)))
      (ok (same-file-p (py:find-libpython info) (py:runtime-library (py:current-runtime))))
      (ok (equal (getf info :version) (py:python-version)))
      (ok (eq (getf info :free-threaded) (py:free-threaded-p))))))
