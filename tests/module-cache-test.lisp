(in-package #:python-backend-cffi/tests)

;;; #18: the module cache. Counters (py::*module-cache-stats*) say which path a
;;; DEFINE-PYTHON-MODULE took; timings are printed only.

(defun cache-count (event)
  (getf py::*module-cache-stats* event 0))

(defmacro counting ((&rest events) &body body)
  "BODY, then the increase of each counter EVENT, as a plist."
  (let ((before (gensym "BEFORE")))
    `(let ((,before (copy-list py::*module-cache-stats*)))
       ,@body
       (list ,@(loop for e in events
                     collect e
                     collect `(- (cache-count ,e) (getf ,before ,e 0)))))))

(defun cache-files (package-name)
  (let ((dir (py::%module-cache-directory)))
    (and dir (py::%module-cache-files dir package-name))))

(defun write-cache-module (dir source &optional (name "pbc_cache_mod"))
  (with-open-file (out (make-pathname :name name :type "py" :defaults dir)
                       :direction :output :if-exists :supersede)
    (write-string source out)))

(defun forget-module (package-name module)
  "As a new process would see MODULE: not imported, the binding without it."
  (py:py-exec (format nil "import sys; sys.modules.pop('~A', None)" module))
  (setf (py::%binding-runtime (gethash package-name py::*module-bindings*)) nil))

(defun seconds-since (start)
  (/ (- (get-internal-real-time) start) internal-time-units-per-second 1.0))

(defmacro timed (&body body)
  (let ((start (gensym "START")))
    `(let ((,start (get-internal-real-time)))
       ,@body
       (seconds-since ,start))))

(deftest module-cache-in-process
  (with-python-test
    (let ((dir (fresh-directory "modcache")))
      (write-cache-module dir "def first(a, b=1):
    '''First.'''
    return a + b
")
      (py:py-call "sys.path.insert" 0 (uiop:native-namestring dir))
      (ok (equal (counting (:miss :hit) (py:define-python-module "pbc_cache_mod" :package "PBC-CACHE"))
                 '(:miss 1 :hit 0))
          "first definition: introspected, cache written")
      (ok (= (length (cache-files "PBC-CACHE")) 1) "one cache file")
      (ok (eql (wcall "PBC-CACHE" "FIRST" 1) 2))
      (ok (search "&KEY B" (arglist "PBC-CACHE" "FIRST")) (arglist "PBC-CACHE" "FIRST"))
      (ok (equal (counting (:miss :hit) (py:define-python-module "pbc_cache_mod" :package "PBC-CACHE"))
                 '(:miss 0 :hit 1))
          "same module again: from the cache")
      (ok (eql (wcall "PBC-CACHE" "FIRST" 1 :b 5) 6) "the cached wrapper works")
      (ok (search "First." (wdoc "PBC-CACHE" "FIRST")) "with its docstring")
      ;; The module changes on disk: new file contents, later mtime.
      (write-cache-module dir "def first(a, b=1):
    return a + b

def second(x):
    return x * 2
")
      (py:py-exec (format nil "import os, time; p = os.path.join(~S, 'pbc_cache_mod.py'); t = time.time() + 5; os.utime(p, (t, t))"
                          (uiop:native-namestring dir)))
      (forget-module "PBC-CACHE" "pbc_cache_mod")
      (ok (equal (counting (:miss :hit) (py:define-python-module "pbc_cache_mod" :package "PBC-CACHE"))
                 '(:miss 1 :hit 0))
          "a changed module invalidates the cache")
      (ok (eql (wcall "PBC-CACHE" "SECOND" 4) 8) "the new name is there")
      (ok (= (length (cache-files "PBC-CACHE")) 1) "the old cache file is gone")
      ;; A corrupt cache file is ignored, then replaced.
      (with-open-file (out (first (cache-files "PBC-CACHE")) :direction :output :if-exists :supersede
                                                               :element-type '(unsigned-byte 8))
        (write-sequence (map '(vector (unsigned-byte 8)) #'char-code "not a fasl at all") out))
      (ok (equal (counting (:stale :miss :hit) (py:define-python-module "pbc_cache_mod" :package "PBC-CACHE"))
                 '(:stale 1 :miss 1 :hit 0))
          "a corrupt cache file: ignored, introspected again")
      (ok (eql (wcall "PBC-CACHE" "SECOND" 4) 8))
      (ok (equal (counting (:hit) (py:define-python-module "pbc_cache_mod" :package "PBC-CACHE"))
                 '(:hit 1))
          "and cached again")
      ;; Off: the special variable, the option.
      (ok (equal (let ((py:*module-cache* nil))
                   (counting (:miss :hit :stale) (py:define-python-module "pbc_cache_mod" :package "PBC-CACHE-OFF")))
                 '(:miss 0 :hit 0 :stale 0))
          "*module-cache* nil: no cache")
      (ok (eql (wcall "PBC-CACHE-OFF" "SECOND" 1) 2))
      (ok (equal (counting (:miss :hit) (py:define-python-module "pbc_cache_mod" :package "PBC-CACHE-OFF2" :cache nil))
                 '(:miss 0 :hit 0))
          ":cache nil: no cache")
      (ok (null (cache-files "PBC-CACHE-OFF2")))
      ;; A module made at run time has nothing to check a cache against.
      (py:py-exec "import sys, types
pbc_cache_dyn = types.ModuleType('pbc_cache_dyn')
exec('def dyn(x):\\n    return x + 1', pbc_cache_dyn.__dict__)
sys.modules['pbc_cache_dyn'] = pbc_cache_dyn")
      (ok (equal (counting (:miss :hit) (py:define-python-module "pbc_cache_dyn" :package "PBC-CACHE-DYN"))
                 '(:miss 0 :hit 0))
          "a module with no file: not cached")
      (ok (eql (wcall "PBC-CACHE-DYN" "DYN" 1) 2))
      ;; Async-aware wrappers (spec keys of the async system) go through the cache too.
      (write-cache-module dir "async def later(x):
    return x * 10
" "pbc_cache_async")
      (ok (equal (counting (:miss :hit :write-failed)
                   (py-async:define-python-async-module "pbc_cache_async" :package "PBC-CACHE-ASYNC" :timeout 5))
                 '(:miss 1 :hit 0 :write-failed 0))
          "async module: cache written")
      (ok (equal (counting (:miss :hit)
                   (py-async:define-python-async-module "pbc_cache_async" :package "PBC-CACHE-ASYNC" :timeout 5))
                 '(:miss 0 :hit 1))
          "async module: from the cache")
      (ok (eql (wcall "PBC-CACHE-ASYNC" "LATER" 4) 40) "the cached wrapper awaits")
      (ok (search "awaits it" (wdoc "PBC-CACHE-ASYNC" "LATER")))
      ;; Another directory.
      (let ((other (merge-pathnames "cache/" dir)))
        (let ((py:*module-cache* other))
          (py:define-python-module "pbc_cache_mod" :package "PBC-CACHE-DIR")
          (ok (= (length (cache-files "PBC-CACHE-DIR")) 1) "*module-cache* a directory: the cache is there"))))))

;;; A new SBCL process loads python-backend-cffi from the same fasls, starts
;;; Python in this venv and defines the same packages.

(defun child-asdf-forms ()
  "Forms that give a new Lisp this image's systems: the same .asd file for each
(two package directories can both hold a cffi.asd; the directory order must
not pick the other version), the directories as a fallback, the same fasls."
  (let* ((files (loop for name in (asdf:registered-systems)
                      for file = (ignore-errors (asdf:system-source-file (asdf:find-system name nil)))
                      when (and file (string= name (asdf:primary-system-name name)))
                        collect (cons name (uiop:native-namestring file))))
         (dirs (remove-duplicates
                (loop for entry in files
                      collect (uiop:native-namestring (uiop:pathname-directory-pathname (cdr entry))))
                :test #'string=))
         (translations (loop for entry in (first asdf::*output-translations*)
                             when (every (lambda (x) (or (eq x t) (pathnamep x))) entry)
                               collect entry)))
    (with-standard-io-syntax
      (list "(require :asdf)"
            (format nil "(asdf:initialize-source-registry '~S)"
                    `(:source-registry ,@(loop for d in dirs collect (list :directory d))
                                       :inherit-configuration))
            (format nil "(let ((files '~S))
  (push (lambda (name)
          (let ((file (cdr (assoc (asdf:primary-system-name name) files :test (function string=)))))
            (and file (probe-file file))))
        asdf:*system-definition-search-functions*))" files)
            (format nil "(asdf:initialize-output-translations '~S)"
                    `(:output-translations ,@translations :inherit-configuration))))))

(defun child-lisp-command (forms)
  "Command line that runs this Lisp (same runtime and image) on FORMS, or NIL."
  (let ((evals (loop for f in forms append (list "--eval" f))))
    #+sbcl (append (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                         "--core" (uiop:native-namestring sb-ext:*core-pathname*)
                         "--noinform" "--non-interactive" "--no-sysinit" "--no-userinit")
                   evals)
    #+ccl (append (list (uiop:native-namestring (ccl::kernel-path))
                        "--image-name" (uiop:native-namestring ccl::*heap-image-name*)
                        "--no-init" "--batch" "--quiet")
                  evals (list "--eval" "(ccl:quit 0)"))
    #+ecl (append (list (ecl-program-path) "--norc")
                  evals (list "--eval" "(ext:quit 0)"))
    #+abcl (append (abcl-java-command) (list "--noinit" "--noinform")
                   evals (list "--eval" "(ext:quit :status 0)"))
    #-(or sbcl ccl ecl abcl) (progn evals nil)))

#+abcl
(defun abcl-jna-jar ()
  "The jar this image has JNA from. ADD-TO-CLASSPATH leaves java.class.path as
it was, and a child without JNA downloads it (#66)."
  (let* ((class (java:jclass "com.sun.jna.Native"))
         (source (java:jcall "getCodeSource" (java:jcall "getProtectionDomain" class)))
         (uri (java:jcall "toURI" (java:jcall "getLocation" source))))
    (java:jcall "getPath" (java:jnew "java.io.File" uri))))

#+abcl
(defun abcl-java-command ()
  "java, this JVM's options and class path (JNA included), ABCL's main class."
  (let* ((system "java.lang.System")
         (home (java:jstatic "getProperty" system "java.home"))
         (runtime (java:jstatic "getRuntimeMXBean" "java.lang.management.ManagementFactory"))
         (options (java:jcall (java:jmethod "java.lang.management.RuntimeMXBean" "getInputArguments")
                              runtime)))
    (append (list (uiop:native-namestring
                   (merge-pathnames "bin/java" (uiop:ensure-directory-pathname home))))
            (loop for i below (java:jcall "size" options)
                  collect (java:jcall "get" options i))
            (list "-cp" (concatenate 'string (java:jstatic "getProperty" system "java.class.path")
                                     (java:jfield "java.io.File" "pathSeparator")
                                     (abcl-jna-jar))
                  "org.armedbear.lisp.Main"))))

#+ecl
(defun ecl-program-path ()
  "This ECL's executable: argv[0], looked up on PATH when it has no directory."
  (let ((argv0 (first (ext:command-args))))
    (if (find #\/ argv0)
        argv0
        (or (loop for dir in (uiop:split-string (or (uiop:getenv "PATH") "") :separator ":")
                  for file = (and (plusp (length dir))
                                  (probe-file (merge-pathnames argv0 (uiop:ensure-directory-pathname dir))))
                  when file return (uiop:native-namestring file))
            argv0))))

(defun run-child-lisp (forms)
  "Output and exit code of a new process of this Lisp evaluating FORMS
(strings) in order."
  (multiple-value-bind (out err code)
      (uiop:run-program (child-lisp-command forms)
                        :output :string :error-output :output :ignore-error-status t)
    (declare (ignore err))
    (values out code)))

(defun child-failure-excerpt (output)
  "The part of a failed child's OUTPUT that says why: from the first
\"Unhandled\" / \"debugger invoked\" / \"Error\" line, else the tail."
  (let ((at (let ((found (remove nil (mapcar (lambda (marker) (search marker output))
                                             '("Unhandled" "debugger invoked" "Error")))))
              (and found (reduce #'min found)))))
    (if at
        (subseq output at (min (length output) (+ at 2000)))
        (subseq output (max 0 (- (length output) 2000))))))

(defun child-result (output)
  "The form after the PBC-CHILD-RESULT marker in OUTPUT, or NIL."
  (let ((at (search "PBC-CHILD-RESULT " output)))
    (and at (with-standard-io-syntax
              (let ((*read-eval* nil))
                (read-from-string output t nil :start (+ at (length "PBC-CHILD-RESULT "))))))))

(deftest module-cache-new-process
  (if (null (child-lisp-command (list)))
      (skip (format nil "no child-process command line for ~A yet" (lisp-implementation-type)))
  (with-python-test
    (let* ((dir (fresh-directory "modcache2"))
           (numpy (numpy-available-p))
           (venv (py:runtime-venv (py:current-runtime))))
      (write-cache-module dir "def third(x):
    return x + 3
" "pbc_cache_new")
      (py:py-call "sys.path.insert" 0 (uiop:native-namestring dir))
      (py:define-python-module "pbc_cache_new" :package "PBC-CACHE-NEW")
      (when numpy
        (let ((live (timed (py:define-python-module "numpy" :package "PBC-NP-CACHE-LIVE" :cache nil)))
              (miss (timed (py:define-python-module "numpy" :package "PBC-NP-CACHE"))))
          (format t "~&;; numpy here: wrapping ~,2F s live, ~,2F s live + writing the cache (~D KiB)~%"
                  live miss (round (with-open-file (in (first (cache-files "PBC-NP-CACHE")))
                                     (file-length in))
                                   1024))))
      (multiple-value-bind (output code)
          (run-child-lisp
           (append
            (child-asdf-forms)
            (list "(asdf:load-system \"python-backend-cffi\")"
                  (with-standard-io-syntax
                    (format nil "(python-backend-cffi:start-python ~S)" (uiop:native-namestring venv)))
                  (with-standard-io-syntax
                    (format nil "(python-backend-cffi:py-call \"sys.path.insert\" 0 ~S)"
                            (uiop:native-namestring dir)))
                  (format nil "(let ((r (list)))
  (python-backend-cffi:define-python-module \"pbc_cache_new\" :package \"PBC-CACHE-NEW\")
  (push (funcall (find-symbol \"THIRD\" \"PBC-CACHE-NEW\") 1) r)
  (push (copy-list python-backend-cffi::*module-cache-stats*) r)
  (when ~:[nil~;t~]
    (flet ((secs (f) (let ((s (get-internal-real-time))) (funcall f)
                       (/ (- (get-internal-real-time) s) internal-time-units-per-second 1.0))))
      (push (secs (lambda () (python-backend-cffi:py-exec \"import numpy\"))) r)
      (push (secs (lambda () (python-backend-cffi:define-python-module \"numpy\" :package \"PBC-NP-LIVE\" :cache nil))) r)
      (push (secs (lambda () (python-backend-cffi:define-python-module \"numpy\" :package \"PBC-NP-CACHE\"))) r)
      (push (copy-list python-backend-cffi::*module-cache-stats*) r)))
  (with-standard-io-syntax (format t \"~~&PBC-CHILD-RESULT ~~S~~%\" (reverse r)))
  (finish-output))" numpy))))
        (let ((result (child-result output)))
          (ok (and (eql code 0) result)
              (format nil "the new process ran (exit ~A)~@[: ~A~]" code
                      (and (not (and (eql code 0) result))
                           (child-failure-excerpt output))))
          (when result
            (destructuring-bind (third stats &optional import live cached stats2) result
              (ok (eql third 4) "the cached wrapper works there")
              (ok (and (eql (getf stats :hit) 1) (eql (getf stats :miss) 0))
                  (format nil "a new process uses the cache: ~S" stats))
              (when stats2
                (ok (eql (getf stats2 :hit) 2) (format nil "numpy from the cache: ~S" stats2))
                (format t "~&;; numpy in a new process: import ~,2F s, wrapping ~,2F s live, ~,2F s from the cache~%"
                        import live cached))))))))))
