(in-package #:python-backend-cffi/tests)

;;; The host protocol (src/host.lisp): the core is portable, the SBCL host
;;; reports its capabilities, the release queue takes pushes from finalizers
;;; anywhere (#32), core threads outlive stray conditions, and a null host
;;; (defaults only) runs the core with the documented fallbacks.

(defun core-source-files ()
  (let ((files '()))
    (labels ((walk (c)
               (typecase c
                 (asdf:cl-source-file (push (asdf:component-pathname c) files))
                 (asdf:parent-component (mapc #'walk (asdf:component-children c))))))
      (walk (asdf:find-system "python-backend-cffi/core")))
    (nreverse files)))

(defun sbcl-tokens (text)
  "Package-qualified sb-… symbols and #+/#-sbcl in TEXT (downcased)."
  (let ((found '()) (text (string-downcase text)))
    (loop for start = 0 then (1+ i)
          for i = (search "sb-" text :start2 start)
          while i
          do (let ((before (if (plusp i) (char text (1- i)) #\Space))
                   (colon (position-if-not (lambda (ch) (or (alphanumericp ch) (char= ch #\-)))
                                           text :start (+ i 3))))
               (when (and colon (char= (char text colon) #\:)
                          (not (or (alphanumericp before) (member before '(#\- #\*)))))
                 (push (subseq text i (min (length text) (+ colon 20))) found))))
    (dolist (feature '("#+sbcl" "#-sbcl") found)
      (when (search feature text) (push feature found)))))

(deftest core-is-portable
  (let ((files (core-source-files)))
    (ok (> (length files) 20) (format nil "~D core source files" (length files)))
    (dolist (file files)
      (let ((tokens (sbcl-tokens (uiop:read-file-string file :external-format :utf-8))))
        (ok (null tokens)
            (format nil "~A: no sb-* symbols, no #+sbcl~@[ (found ~S)~]"
                    (file-namestring file) tokens))))
    (ok (not (member "src/hosts/" (mapcar #'namestring files) :test #'search))
        "host files are not in the core")))

(deftest sbcl-host-capabilities
  (if (string= (lisp-implementation-type) "SBCL")
      (progn
        (ok (eq (type-of py:*host*) 'py::sbcl-host) "the umbrella loaded the SBCL host")
        (ok (equal (py:host-name py:*host*) "SBCL"))
        (ok (equal (sort (copy-list (py:host-capabilities)) #'string<)
                   '(:exact-exits :foreign-thread-callbacks :pinned-views))
            (format nil "SBCL: ~S" (py:host-capabilities)))
        (ok (not (py:host-capable-p :stable-lisp-buffers)) "SBCL's GC moves vectors")
        (ok (py:host-function-name py:*host* #'core-source-files) "function names")
        ;; A new thread runs C on its own SBCL stack (the main thread may not).
        (destructuring-bind (start size)
            (bt2:join-thread (bt2:make-thread
                              (lambda () (multiple-value-list (py:host-thread-stack-bounds py:*host*)))))
          (ok (and (integerp start) (plusp size)) "C stack bounds of a new thread")))
      (skip (format nil "not SBCL (~A)" (lisp-implementation-type)))))

(deftest ccl-host-capabilities
  (if (equal (lisp-implementation-type) "Clozure Common Lisp")
      (progn
        (ok (eq (type-of py:*host*) 'py::ccl-host) "the umbrella loaded the CCL host")
        (ok (equal (py:host-name py:*host*) "CCL"))
        (ok (equal (sort (copy-list (py:host-capabilities)) #'string<)
                   #+(and x86-64 (or linux freebsd)) '(:exact-exits :foreign-thread-callbacks)
                   #-(and x86-64 (or linux freebsd)) '(:exact-exits))
            (format nil "CCL on ~A: ~S" (software-type) (py:host-capabilities)))
        (ok (not (py:host-capable-p :pinned-views)) "no pinned views: :lisp buffers take COPY-BUFFER")
        (ok (eq (py:host-function-name py:*host* #'core-source-files) 'core-source-files)
            "function names")
        (ok (null (py:host-thread-stack-bounds py:*host*))
            "C runs on the pthread stack: no bounds to report")
        (ok (not (py:host-finalizer-thread-p py:*host*)) "this thread is no finalizer thread"))
      (skip (format nil "not CCL (~A)" (lisp-implementation-type)))))

(defun ecl-lisp-depth (n)
  (if (zerop n) 0 (1+ (ecl-lisp-depth (1- n)))))

(defun ecl-deep-lisp-recursion ()
  "Recurse until ECL's C stack guard stops it: the condition's type, or :NONE."
  (handler-case (progn (ecl-lisp-depth 100000000) :none)
    (storage-condition (c) (type-of c))))

(defun on-host-thread (function)
  "FUNCTION's value, called on a thread the host made (HOST-MAKE-THREAD)."
  (let ((lock (bt2:make-lock)) (cv (bt2:make-condition-variable)) (done nil) (value nil))
    (py:host-make-thread py:*host*
                         (lambda ()
                           (let ((v (funcall function)))
                             (bt2:with-lock-held (lock)
                               (setf value v done t)
                               (bt2:condition-notify cv))))
                         "pbc host thread test")
    (bt2:with-lock-held (lock)
      (loop until done do (bt2:condition-wait cv lock :timeout 60)))
    value))

(deftest ecl-host-capabilities
  #-ecl (skip (format nil "not ECL (~A)" (lisp-implementation-type)))
  #+ecl
  (progn
      (progn
        (ok (eq (type-of py:*host*) 'py::ecl-host) "the umbrella loaded the ECL host")
        (ok (equal (py:host-name py:*host*) "ECL"))
        (ok (equal (sort (copy-list (py:host-capabilities)) #'string<)
                   '(:exact-exits :foreign-thread-callbacks :stable-lisp-buffers))
            (format nil "ECL: ~S" (py:host-capabilities)))
        (ok (not (py:host-capable-p :pinned-views))
            "no :pinned-views: :lisp buffers need no pin thread (:stable-lisp-buffers)")
        (ok (eq (py:host-function-name py:*host* #'core-source-files) 'core-source-files)
            "function names")
        (ok (null (py:host-thread-stack-bounds py:*host*))
            "C runs on the pthread stack: no bounds to report")
        (ok (null (py::%ecl-c-compiler-problem)) "the C compiler runs")
        (ok (let ((c::*cc* "pbc-no-such-compiler"))
              (search "pbc-no-such-compiler" (py::%ecl-c-compiler-problem)))
            "a missing C compiler is named in the build error")
        (ok (equal (py:host-fasl-type py:*host*) "fasc") "module cache: bytecodes")
        ;; Host threads get a full stack: deep recursion meets ECL's guard
        ;; (macOS gives ECL's own threads 512 KiB under a guard sized for 8 MiB).
        (ok (subtypep (on-host-thread #'ecl-deep-lisp-recursion) 'storage-condition)
            "deep Lisp recursion on a host thread: a STORAGE-CONDITION")
        ;; Finalizers run on the host's finalizer thread.
        (ok (not (py:host-finalizer-thread-p py:*host*)) "this thread is no finalizer thread")
        (let ((lock (bt2:make-lock)) (seen '()))
          (dotimes (i 200)
            (trivial-garbage:finalize (make-array 50)
                                      (lambda ()
                                        (let ((fin (py:host-finalizer-thread-p py:*host*)))
                                          (bt2:with-lock-held (lock) (push fin seen))))))
          (loop repeat 50 until (bt2:with-lock-held (lock) seen) do (full-gc))
          (let ((seen (bt2:with-lock-held (lock) (copy-list seen))))
            (ok (and seen (every #'identity seen))
                (format nil "~D finalizers ran, all on the finalizer thread" (length seen))))))
      ))

(deftest ecl-foreign-threads-released
  #-ecl (skip (format nil "not ECL (~A)" (lisp-implementation-type)))
  #+ecl
  (progn
      (with-python-test
        (with-capabilities (:foreign-thread-callbacks)
          (py:py-exec "import threading
def pbc_ecl_threads(f, n):
    out = [None] * n
    def run(k): out[k] = f(k)
    ts = [threading.Thread(target=run, args=(k,)) for k in range(n)]
    for t in ts: t.start()
    for t in ts: t.join()
    return out")
          (multiple-value-bind (imports0 releases0) (py::ecl-thread-imports)
            (ok (equal (py:py-call "pbc_ecl_threads" (lambda (k) (* k k)) 8)
                       '(0 1 4 9 16 25 36 49))
                "8 Python threads call Lisp")
            ;; Thread.join returns before the pthread has run its destructors.
            (loop repeat 200
                  until (multiple-value-bind (i r) (py::ecl-thread-imports)
                          (= (- i imports0) (- r releases0)))
                  do (sleep 0.01))
            (multiple-value-bind (imports releases) (py::ecl-thread-imports)
              (ok (= (- imports imports0) 8) (format nil "each imported once (~D)" (- imports imports0)))
              (ok (= (- releases releases0) 8)
                  (format nil "and released as it ended (~D)" (- releases releases0)))))
          ;; An imported thread gets a C stack guard too (sized to its real stack).
          (ok (equal (py:py-call "pbc_ecl_threads"
                                 (lambda (k) (declare (ignore k))
                                   (let ((c (ecl-deep-lisp-recursion))) (and (subtypep c 'storage-condition) t)))
                                 2)
                     '(t t))
              "deep Lisp recursion in a callback on a Python thread: a STORAGE-CONDITION")
          (full-gc)
          (ok t "a full GC after the imported threads ended")))
      ))

(deftest ecl-deep-python-recursion-on-host-thread
  #-ecl (skip (format nil "not ECL (~A)" (lisp-implementation-type)))
  #+ecl
  (progn
      (with-python-test
        (py:py-exec "import sys
def pbc_deep_python():
    sys.setrecursionlimit(1000000)
    def f(n):
        return next(map(f, [n + 1]))
    try:
        f(0)
        return 'no error'
    except RecursionError:
        return 'RecursionError'")
        (ok (equal (on-host-thread (lambda () (py:py-call "pbc_deep_python"))) "RecursionError")
            "deep Python recursion on a host thread: RecursionError"))
      ))

;;; ABCL

(defmacro with-abcl (&body body)
  `(if (equal (py:host-name py:*host*) "ABCL")
       (progn ,@body)
       (skip (format nil "not the ABCL host (~A)" (py:host-name py:*host*)))))

(defun python-thread-count ()
  "Live Java threads in the host's Python thread group."
  #+abcl (java:jcall "activeCount" py::*python-thread-group*)
  #-abcl 0)

(defparameter *deep-mixed-recursion* "import sys
def pbc_mixed_depth(lisp_step, n):
    # Python -> Lisp -> Python ... until RecursionError or a Lisp error ends it.
    try:
        return lisp_step(n)
    except RecursionError:
        return 'RecursionError'
def pbc_deep_python():
    sys.setrecursionlimit(1000000)
    def f(n):
        return next(map(f, [n + 1]))
    try:
        f(0)
        return 'no error'
    except RecursionError:
        return 'RecursionError'
def pbc_deep_repr():
    x = []
    for _ in range(1000000):
        x = [x]
    try:
        repr(x)
        return 'no error'
    except RecursionError:
        return 'RecursionError'
def pbc_in_thread(f):
    import threading
    out = []
    t = threading.Thread(target=lambda: out.append(f())); t.start(); t.join()
    return out[0]")

(defun mixed-recursion-step (n)
  "One Lisp level of Python -> Lisp -> Python recursion; → how it ended."
  (handler-case (py:py-call "pbc_mixed_depth" #'mixed-recursion-step (1+ n))
    (py:python-error (e) (if (search "RecursionError" (princ-to-string e)) "RecursionError" (princ-to-string e)))
    (storage-condition () "storage-condition")))

(defun python-stack-ok-p (result)
  (member result '("RecursionError" "storage-condition") :test #'equal))

(deftest abcl-host-capabilities
  (with-abcl
    #+abcl
    (progn
      (ok (eq (type-of py:*host*) 'py::abcl-host) "the umbrella loaded the ABCL host")
      (ok (equal (sort (copy-list (py:host-capabilities)) #'string<)
                 '(:exact-exits :foreign-thread-callbacks))
          (format nil "ABCL: ~S" (py:host-capabilities)))
      (ok (not (py:host-capable-p :pinned-views)) "no pinned views: :lisp buffers take COPY-BUFFER")
      (ok (not (py:host-capable-p :stable-lisp-buffers)) "Java arrays move")
      (ok (eq (py:host-function-name py:*host* #'core-source-files) 'core-source-files) "function names")
      (ok (= 8 (cffi:foreign-type-size :size)) "CFFI's :size is 8 bytes (trivial-features 1.0.1+)")
      (ok (equal (py:host-fasl-type py:*host*) "abcl") "module cache: ABCL fasls")
      ;; Stack bounds: the pthread stack minus the JVM's zones, on a new thread too.
      (destructuring-bind (start size low high)
          (bt2:join-thread (bt2:make-thread
                            (lambda ()
                              (multiple-value-bind (start size) (py:host-thread-stack-bounds py:*host*)
                                (multiple-value-bind (low high) (py::pthread-stack)
                                  (list start size low high))))))
        (ok (and (integerp start) (= start (+ low py::*jvm-stack-reserve*)) (= (+ start size) high))
            (format nil "stack bounds: pthread [#x~X, #x~X) minus ~D KiB" low high
                    (floor py::*jvm-stack-reserve* 1024))))
      (ok (<= (* 64 1024) py::*jvm-stack-reserve* (* 4 1024 1024))
          (format nil "JVM zones: ~D KiB" (floor py::*jvm-stack-reserve* 1024)))
      ;; Finalizers run on ABCL's finalizer thread.
      (ok (not (py:host-finalizer-thread-p py:*host*)) "this thread is no finalizer thread")
      (let ((lock (bt2:make-lock)) (seen '()))
        (dotimes (i 200)
          (trivial-garbage:finalize (make-array 50)
                                    (lambda ()
                                      (let ((fin (py:host-finalizer-thread-p py:*host*)))
                                        (bt2:with-lock-held (lock) (push fin seen))))))
        (loop repeat 50 until (bt2:with-lock-held (lock) seen) do (full-gc))
        (let ((seen (bt2:with-lock-held (lock) (copy-list seen))))
          (ok (and seen (every #'identity seen))
              (format nil "~D finalizers ran, all on the finalizer thread" (length seen)))))
      ;; Python 3.13 with small Java thread stacks: a clear condition, CONTINUE.
      (let ((py::*python-3.13-thread-stack-kib* most-positive-fixnum))
        (ok (signals (py:host-check-python py:*host* '(3 13 5) nil) 'py:host-cannot-run-python)
            "Python 3.13 with small Java stacks: HOST-CANNOT-RUN-PYTHON")
        (ok (null (handler-bind ((py:host-cannot-run-python #'continue))
                    (py:host-check-python py:*host* '(3 13 5) nil)))
            "CONTINUE starts it anyway")
        (ok (null (py:host-check-python py:*host* '(3 14 0) nil)) "3.14: no condition")))))

(deftest abcl-foreign-threads-released
  (with-abcl
    (with-python-test
      (with-capabilities (:foreign-thread-callbacks)
        (py:py-exec "import threading
def pbc_abcl_threads(f, n):
    out = [None] * n
    def run(k): out[k] = f(k)
    ts = [threading.Thread(target=run, args=(k,)) for k in range(n)]
    for t in ts: t.start()
    for t in ts: t.join()
    return out")
        (let ((before (python-thread-count))
              (seen (make-hash-table :test 'eq))
              (lock (bt2:make-lock)))
          (ok (equal (py:py-call "pbc_abcl_threads"
                                 (lambda (k)
                                   (bt2:with-lock-held (lock) (setf (gethash (bt2:current-thread) seen) t))
                                   (* k k))
                                 8)
                     '(0 1 4 9 16 25 36 49))
              "8 Python threads call Lisp")
          (ok (= 8 (hash-table-count seen)) (format nil "one Lisp thread each (~D)" (hash-table-count seen)))
          ;; Thread.join returns before JNA detaches the thread.
          (loop repeat 300 until (<= (python-thread-count) before) do (sleep 0.01))
          (ok (<= (python-thread-count) before)
              (format nil "JNA detached them as they ended (~D attached, ~D before)" (python-thread-count) before))
          #+abcl
          (progn
            (py::sweep-ended-lisp-threads)
            (let ((n (py::lisp-thread-count)))
              (dotimes (i 3) (py:py-call "pbc_abcl_threads" (lambda (k) k) 8))
              (loop repeat 300 until (<= (python-thread-count) before) do (sleep 0.01))
              (py::sweep-ended-lisp-threads)
              (ok (<= (py::lisp-thread-count) n)
                  (format nil "ABCL's thread table does not grow: ~D after 24 more Python threads (~D before)"
                          (py::lisp-thread-count) n)))))))))

(deftest abcl-deep-recursion
  (with-abcl
    (with-python-test
      (if (eql 0 (search "3.13." (py:python-version)))
          (skip "Python 3.13 has no stack bounds API: deep C recursion depends on -Xss (see README Limits)")
          (progn
            (py:py-exec *deep-mixed-recursion*)
            (ok (equal (py:py-call "pbc_deep_python") "RecursionError") "deep Python recursion: RecursionError")
            (ok (equal (py:py-call "pbc_deep_repr") "RecursionError") "deep C recursion (repr): RecursionError")
            (ok (python-stack-ok-p (mixed-recursion-step 0))
                "deep Python -> Lisp -> Python recursion on this thread ends cleanly")
            (ok (equal (on-host-thread (lambda () (py:py-call "pbc_deep_repr"))) "RecursionError")
                "deep C recursion on a host thread: RecursionError")
            (ok (python-stack-ok-p (on-host-thread (lambda () (mixed-recursion-step 0))))
                "deep Python -> Lisp -> Python recursion on a host thread ends cleanly")
            (with-capabilities (:foreign-thread-callbacks)
              (ok (equal (py:py-call "pbc_in_thread" (lambda () (py:py-call "pbc_deep_repr")))
                         "RecursionError")
                  "deep C recursion on a Python thread attached by a callback: RecursionError")
              (ok (python-stack-ok-p (py:py-call "pbc_in_thread" (lambda () (mixed-recursion-step 0))))
                  "deep Python -> Lisp -> Python recursion on a Python thread ends cleanly"))
            (ok (eql (py:py-eval "1 + 1") 2) "Python works after"))))))

(defun dlsym-default (name)
  "dlsym(RTLD_DEFAULT, NAME) as an address, or NIL."
  (let ((p (cffi:foreign-funcall "dlsym"
                                 :pointer (cffi:make-pointer #+darwin (ldb (byte 64 0) -2) #-darwin 0)
                                 :string name :pointer)))
    (and (not (cffi:null-pointer-p p)) (cffi:pointer-address p))))

;;; #36: CFFI before 0.24.1.1 prepended "_" on CCL/Darwin, and CCL found
;;; libpython's internal twin (_PyErr_Clear takes a thread state): a crash.
(deftest libpython-symbols-are-exact
  (with-python-test
    #+windows (skip "no dlsym on Windows")
    #-windows
    (dolist (name '("PyErr_Clear" "PyErr_SetString" "Py_DecRef" "PyErr_GetRaisedException"))
      (let ((ours (let ((p (py:host-foreign-symbol-pointer py:*host* name)))
                    (and p (cffi:pointer-address p))))
            (exact (dlsym-default name))
            (twin (dlsym-default (concatenate 'string "_" name))))
        (ok (and ours (eql ours exact))
            (format nil "~A resolves to dlsym's address (~@[#x~X~] vs ~@[#x~X~])" name ours exact))
        (when twin
          (ok (not (eql ours twin)) (format nil "~A is not its twin _~A" name name)))))))

(deftest release-queue-is-lock-free
  (with-python-test
    (py:py-exec "import sys; pbc_q_probe = object()")
    (flet ((refs () (py:py-eval "sys.getrefcount(pbc_q_probe)")))
      (let ((base (refs)))
        (ok (member (stack-atomic:atomic-implementation) '(:sbcl :ccl :ecl :abcl))
            (format nil "atomic-protocol is lock-free here (~S)" (stack-atomic:atomic-implementation)))
        ;; #32: a finalizer run synchronously while the release lock is held
        ;; (ECL runs finalizers on the allocating thread). 0.2.0 took that lock
        ;; to push: a recursive lock error, or a deadlock.
        (let* ((o (py:py-eval "pbc_q_probe" :raw t))
               (pointer (py:python-object-pointer o)))
          (trivial-garbage:cancel-finalization o)
          (setf (slot-value o 'py::pointer) nil)
          (ok (eq :queued (bt2:with-lock-held (py::*release-lock*)
                            (py::%enqueue-release pointer)
                            :queued))
              "the finalizer's push under the held lock")
          (py:py-drain-releases)
          (ok (= (refs) base) "and its decref happened"))
        ;; A finalizer that runs while the queue is drained.
        (let* ((o (py:py-eval "pbc_q_probe" :raw t))
               (pointer (py:python-object-pointer o)))
          (trivial-garbage:cancel-finalization o)
          (setf (slot-value o 'py::pointer) nil)
          (py::%enqueue-release (lambda () (py::%enqueue-release pointer)))
          (py:py-drain-releases)
          (py:py-drain-releases)
          (ok (= (refs) base) "a push during the drain is drained next"))
        ;; Pushes from 8 threads while another thread drains: none lost.
        (let* ((lock (bt2:make-lock)) (count 0) (stop nil)
               (drainer (bt2:make-thread (lambda () (loop until stop do (py:py-drain-releases))))))
          (mapc #'bt2:join-thread
                (loop repeat 8
                      collect (bt2:make-thread
                               (lambda ()
                                 (dotimes (i 1000)
                                   (py::%enqueue-release
                                    (lambda () (bt2:with-lock-held (lock) (incf count)))))))))
          (setf stop t)
          (bt2:join-thread drainer)
          (py:py-drain-releases)
          (ok (= count 8000) (format nil "8 × 1000 pushes, ~D drained" count)))))))

(deftest core-threads-outlive-conditions
  (let ((lock (bt2:make-lock)) (log '()))
    (py::%make-thread
     (lambda ()
       (signal 'simple-condition :format-control "a note")
       (handler-bind ((warning #'muffle-warning))
         (funcall (compile nil '(lambda (x) (let ((unused 1)) x))) 1))
       (bt2:with-lock-held (lock) (push :done log)))
     :name "pbc condition thread")
    (loop repeat 200 until (bt2:with-lock-held (lock) log) do (sleep 0.01))
    (ok (equal (bt2:with-lock-held (lock) log) '(:done))
        "a core thread goes on after a signalled condition and a compile")))

(defun null-host ()
  (make-instance 'py:python-host))

(deftest null-host-smoke
  (with-python-test
    (py:py-exec "def pbc_null_apply(f):
    global pbc_null_log
    pbc_null_log = []
    try:
        return f()
    except BaseException as e:
        pbc_null_log.append(type(e).__name__)
        raise")
    (let ((py:*host* (null-host)))
      (ok (null (py:host-capabilities)) "the null host has no capability")
      (ok (eql (py:py-call "pbc_null_apply" (lambda () 41)) 41) "callbacks work")
      (ok (signals (py:py-call "pbc_null_apply" (lambda () (error "boom"))) 'simple-error)
          "errors still come back")
      (let ((cleanup nil))
        (ok (signals (catch 'pbc-null
                       (py:py-call "pbc_null_apply"
                                   (lambda () (unwind-protect (throw 'pbc-null :lost)
                                                (setf cleanup t)))))
                     'py:lisp-exit-lost)
            "without :exact-exits a throw through Python ends as lisp-exit-lost")
        (ok cleanup "the cleanup inside the callback ran")
        (ok (equal (py:py-eval "pbc_null_log") '("LispUnwind")) "Python saw lisp.LispUnwind"))
      (let ((b (stack-buffer:make-buffer 3 :element-type :f64 :initial-element 1d0)))
        (ok (signals (py:py-memoryview b) 'py:python-buffer-movable) "py-memoryview: :lisp refused")
        (ok (signals (py:with-python-view (mv b) mv) 'py:python-buffer-movable)
            "with-python-view: :lisp refused without :pinned-views")
        (ok (equal (handler-bind ((py:python-buffer-movable
                                    (lambda (c) (declare (ignore c)) (invoke-restart 'py:copy-buffer))))
                     (py:with-python-view (mv b)
                       (setf (py:py-item mv 0) 5d0)
                       (py:py-method mv "tolist")))
                   '(5d0 1d0 1d0))
            "copy-buffer shares a copy")
        (ok (eql (stack-buffer:buffer-ref b 0) 1d0) "the Lisp vector is not written"))
      (let ((ran nil))
        (with-capabilities (:pinned-views) (setf ran t))
        (ok (not ran) "a capability gate skips its body on the null host")))))

;;; Attach / detach of foreign threads (ABCL keeps one JVM thread per Python
;;; thread): a host that attaches Python's threads on their first callback
;;; gets one detach per thread when Python ends it.

(defclass attach-counting-mixin ()
  ((main :initarg :main :reader counting-main)
   (lock :initform (bt2:make-lock) :reader counting-lock)
   (attached :initform (make-hash-table) :reader counting-attached)
   (detaches :initform 0 :accessor counting-detaches)))

(defun native-thread-id ()
  "The OS thread of the caller, without calling Python (the detach callback runs
while Python tears the thread down)."
  #-windows (cffi:pointer-address (cffi:foreign-funcall "pthread_self" :pointer))
  #+windows (cffi:foreign-funcall "GetCurrentThreadId" :uint32))

(defmethod py:host-attach-callback-thread ((host attach-counting-mixin))
  (let ((id (native-thread-id)))
    (unless (eql id (counting-main host))
      (bt2:with-lock-held ((counting-lock host))
        (unless (gethash id (counting-attached host))
          (setf (gethash id (counting-attached host)) t))))))

(defmethod py:host-detach-callback-thread ((host attach-counting-mixin))
  (bt2:with-lock-held ((counting-lock host))
    (incf (counting-detaches host))))

(defun attach-counting-host (main)
  (make-instance (c2mop:ensure-class (gensym "ATTACH-COUNTING-HOST")
                                     :direct-superclasses (list (find-class 'attach-counting-mixin)
                                                                (class-of py:*host*)))
                 :main main))

(deftest foreign-threads-attach-and-detach
  (with-python-test
   (with-capabilities (:foreign-thread-callbacks)
    (py:py-exec "import threading
def pbc_attach_run(f, n):
    out = []
    ts = [threading.Thread(target=lambda k=k: out.append(f(k) + f(k))) for k in range(n)]
    for t in ts: t.start()
    for t in ts: t.join()
    return sorted(out)")
    (let* ((real py:*host*)
           (host (attach-counting-host (native-thread-id))))
      (unwind-protect
           (progn
             (setf py:*host* host)       ; global: Python's threads see it
             (ok (equal (py:py-call "pbc_attach_run" (lambda (k) (* 10 k)) 4) '(0 20 40 60))
                 "4 Python threads, 2 callbacks each")
             (ok (= 4 (hash-table-count (counting-attached host))) "attached once per thread")
             (loop repeat 100
                   until (= 4 (bt2:with-lock-held ((counting-lock host)) (counting-detaches host)))
                   do (py:py-exec "import gc; gc.collect()")
                      (sleep 0.02))
             (ok (= 4 (counting-detaches host))
                 (format nil "one detach per thread as Python ended it (~D)" (counting-detaches host))))
        (setf py:*host* real))))))

;;; A host-level failure at the boundary (ABCL: a Java StackOverflowError)
;;; becomes lisp.LispError in Python and that condition in the Lisp caller.

(defclass failing-boundary-host (py:python-host)
  ((condition :initarg :condition :reader failing-condition)))

(defmethod py:host-call-stopping-exits ((host failing-boundary-host) function)
  (declare (ignore function))
  (values nil :error (failing-condition host)))

(deftest host-failure-at-the-boundary
  (with-python-test
    (py:py-exec "def pbc_fail_apply(f):
    try:
        return f()
    except Exception as e:
        return type(e).__name__
def pbc_apply_raw(f):
    return f()")
    (let* ((failure (make-condition 'simple-error :format-control "host stack overflow"))
           (py:*host* (make-instance 'failing-boundary-host :condition failure)))
      (ok (equal (py:py-call "pbc_fail_apply" (lambda () :never)) "LispError")
          "Python sees lisp.LispError")
      (ok (eq (handler-case (py:py-call "pbc_apply_raw" (lambda () :never))
                (error (c) c))
              failure)
          "the Lisp caller gets the host's condition, EQ"))))
