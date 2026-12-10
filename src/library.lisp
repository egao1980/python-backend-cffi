(in-package #:python-backend-cffi)

;;; Find libpython from the venv's interpreter. First asdf-python's
;;; VENV-PYTHON-INFO (:LIBPYTHON, cached per venv); when that has no answer,
;;; our own sysconfig probe (PYTHON-BUILD-INFO: more candidates, LIBPL too).

(defparameter *build-info-script* "
import os, sys, sysconfig
try:
    sys.stdout.reconfigure(encoding='utf-8')
except Exception:
    pass
v = sysconfig.get_config_var
ft = bool(v('Py_GIL_DISABLED'))
def out(k, x):
    print('%s\\t%s' % (k, '' if x is None else x))
out('version', '%d.%d.%d' % sys.version_info[:3])
out('free_threaded', 1 if ft else 0)
out('executable', sys.executable)
out('prefix', sys.prefix)
out('base_prefix', sys.base_prefix)
names = []
for n in (v('INSTSONAME'), v('LDLIBRARY')):
    if n and not n.endswith('.a') and n not in names:
        names.append(n)
# base_prefix/lib: python-build-standalone may keep build-time paths in sysconfig.
dirs = [d for d in (v('PYTHONFRAMEWORKPREFIX'), v('LIBDIR'), v('LIBPL'),
                    os.path.join(sys.base_prefix, 'lib')) if d]
for d in dirs:
    for n in names:
        out('library', os.path.join(d, n))
if os.name == 'nt':
    dll = 'python%d%d%s.dll' % (sys.version_info[0], sys.version_info[1], 't' if ft else '')
    base = getattr(sys, '_base_executable', '') or sys.executable
    for d in (sys.base_prefix, os.path.dirname(base)):
        out('library', os.path.join(d, dll))
")

(defun %parse-build-info (text)
  (let ((plist '()) (libraries '()))
    (dolist (line (uiop:split-string text :separator '(#\Newline)))
      (let* ((line (string-right-trim '(#\Return) line))
             (tab (position #\Tab line)))
        (when tab
          (let ((key (subseq line 0 tab))
                (value (subseq line (1+ tab))))
            (cond ((string= key "library") (pushnew value libraries :test #'string=))
                  ((string= key "free_threaded")
                   (setf (getf plist :free-threaded) (string= value "1")))
                  (t (setf (getf plist (intern (string-upcase (substitute #\- #\_ key)) :keyword))
                           (and (plusp (length value)) value))))))))
    (let ((version (getf plist :version)))
      (setf (getf plist :version-list)
            (and version (mapcar #'parse-integer (uiop:split-string version :separator ".")))))
    (setf (getf plist :libraries) (nreverse libraries))
    plist))

(defun python-build-info (python)
  "Plist about the interpreter PYTHON (a path): :VERSION \"3.14.10\",
:VERSION-LIST (3 14 10), :FREE-THREADED, :EXECUTABLE, :PREFIX, :BASE-PREFIX,
:LIBRARIES (candidate libpython paths, best first)."
  (let ((python (uiop:native-namestring python)))
    (unless (uiop:file-exists-p python)
      (error 'python-not-found :python python :reason "no such file"))
    (multiple-value-bind (out err code)
        (uiop:run-program (list python "-I" "-c" *build-info-script*)
                          :output :string :error-output :string
                          :external-format :utf-8 :ignore-error-status t)
      (unless (eql code 0)
        (error 'python-not-found :python python
                                 :reason (format nil "exit code ~A~@[: ~A~]" code
                                                 (and (plusp (length err)) (string-trim '(#\Newline #\Return #\Space) err)))))
      (%parse-build-info out))))

(defun find-libpython (info)
  "First existing shared libpython among INFO's :LIBRARIES, as a native namestring.
None: NO-SHARED-LIBPYTHON."
  (let ((tried (getf info :libraries)))
    (or (loop for path in tried
              when (uiop:file-exists-p path)
                return path)
        (error 'no-shared-libpython :python (getf info :executable) :tried tried))))

;; ASDF-PYTHON:VENV-PYTHON-INFO → our plist.
(defun %venv-info-plist (info)
  (let ((version (getf info :version)))
    (list :version version
          :version-list (and version (mapcar #'parse-integer (uiop:split-string version :separator ".")))
          :free-threaded (and (getf info :free-threaded) t)
          :executable (getf info :executable)
          :prefix (getf info :prefix)
          :base-prefix (getf info :base-prefix)
          :libraries (and (getf info :libpython) (list (getf info :libpython))))))

(defun venv-build-info (venv)
  "PYTHON-BUILD-INFO's plist for VENV (a directory) from asdf-python's
VENV-PYTHON-INFO. No :LIBPYTHON there: our own probe of the venv's python."
  (let ((info (handler-case (ap:venv-python-info venv)
                (ap:asdf-python-error (e)
                  (error 'python-not-found :python (uiop:native-namestring (ap:venv-python venv))
                                           :reason (princ-to-string e))))))
    (if (getf info :libpython)
        (%venv-info-plist info)
        (python-build-info (ap:venv-python venv)))))

;;; One libpython per image: it can't be unloaded.
(defvar *library* nil "Native namestring of the loaded libpython, or NIL.")

(defun load-libpython (path)
  "Load libpython at PATH (absolute), once per image. → PATH."
  (cond ((null *library*)
         (cffi:load-foreign-library path)
         (%reset-symbol-cells)
         (setf *library* path))
        ((string= *library* path) path)
        (t (error 'python-init-failed
                  :message (format nil "libpython ~A is loaded in this image; ~A cannot be added." *library* path)))))
