(in-package #:python-backend-cffi/tests)

;;; Guard for the ABCL and JNA internals the ABCL host uses
;;; (src/hosts/abcl.lisp): the Java ControlTransfer classes (Throw, Return,
;;; Go), LispThread's _values, markSpecialBindings / resetSpecialBindings,
;;; catchTags and map, ABCL's class-file writer (package JVM) for the two
;;; boundary classes, JNA's Native.detach and CallbackThreadInitializer.
;;; Every exit kind × value count (the kinds of ccl-exits-test), nested
;;; boundaries, cleanups run once, 300 exits in a row, special bindings, a
;;; JVM error, a dead THROW target; at a fake boundary (no Python) and through
;;; Python. Run it on each new ABCL and JNA release: a failure means one of
;;; them changed.

(defun abcl-host-p ()
  (equal (py:host-name py:*host*) "ABCL"))

(defun abcl-versions ()
  "ABCL, JNA and Java versions, for failure messages."
  #+abcl (format nil "~A ~A, JNA ~A, Java ~A"
                 (lisp-implementation-type) (lisp-implementation-version)
                 (or (ignore-errors (java:jfield "com.sun.jna.Native" "VERSION")) "?")
                 (java:jstatic "getProperty" "java.lang.System" "java.version"))
  #-abcl (lisp-implementation-type))

(defun abcl-note (what &optional (ok t))
  "WHAT; when OK is false, also the ABCL and JNA versions and where to look."
  (if ok
      what
      (format nil "~A. ~A: ABCL's control transfers or LispThread, or JNA's thread ~
attach, may have changed. Compare src/hosts/abcl.lisp (%emit-call, %emit-rethrow, ~
%abcl-exit-live-p, host-attach-callback-thread) with this ABCL's ~
org/armedbear/lisp/{ControlTransfer,Throw,Return,Go,LispThread,SpecialBindingsMark}.java ~
and jvm-class-file.lisp, and with JNA's Native.detach and CallbackThreadInitializer."
              what (abcl-versions))))

(defmacro abcl-ok (form what)
  "OK with WHAT; a failure also names the ABCL and JNA versions and where to look."
  (let ((v (gensym)))
    `(let ((,v ,form))
       (ok ,v (abcl-note ,what ,v)))))

(defmacro with-abcl-host (&body body)
  `(if (abcl-host-p)
       (with-capabilities (:exact-exits) ,@body)
       (skip (format nil "not the ABCL host (~A)" (py:host-name py:*host*)))))

(defun abcl-check-exit-kinds (boundary where)
  (dolist (n *ccl-value-counts*)
    (loop for (name . run) in (ccl-exit-kinds boundary n)
          do (let* ((log (list '()))
                    (got (handler-case (funcall run log)
                           (error (e) (list :error (princ-to-string e))))))
               (abcl-ok (equal got (values-of n))
                        (format nil "~A, ~A, ~D value~:P: ~:[got ~S~;ok~]"
                                where name n (equal got (values-of n)) got))
               (abcl-ok (equal (car log) '(:outer :inner))
                        (format nil "~A, ~A, ~D value~:P: cleanups once each, inner first (~S)"
                                where name n (reverse (car log))))))))

(defun abcl-stopped-exit (thunk)
  "The exit state THUNK leaves at a boundary (its target must be live), or NIL."
  (nth-value 2 (py:host-call-stopping-exits py:*host* thunk)))

(defun abcl-dead-throw-state ()
  "The state of a THROW stopped at a fake boundary whose CATCH has ended."
  (catch 'pbc-abcl-dead
    (nth-value 2 (py:host-call-stopping-exits py:*host* (lambda () (throw 'pbc-abcl-dead :x))))))

(defun abcl-deep (n)
  (if (zerop n) 0 (1+ (abcl-deep (1- n)))))

(defvar *abcl-exit-special* :global)

(deftest abcl-exit-internals
  (with-abcl-host
    #+abcl
    (progn
      ;; The Java pieces the host reads, by name: a renamed field or method is
      ;; a load error, which this names.
      (dolist (field '("_values" "catchTags" "map" "stack" "stackPtr" "topStackSegment" "envStack"))
        (abcl-ok (ignore-errors (java:jcall "getDeclaredField" (java:jclass "org.armedbear.lisp.LispThread") field))
                 (format nil "LispThread.~A exists" field)))
      (abcl-ok (listp (java:jcall py::+field-get+ py::+catch-tags-field+
                                  (java:ensure-java-object (threads:current-thread))))
               "LispThread.catchTags reads as a list")
      (abcl-ok (plusp (py::lisp-thread-count)) "LispThread.map reads, this thread in it")
      (abcl-ok (ignore-errors (java:jmethod "com.sun.jna.Native" "detach" "boolean")) "JNA Native.detach(boolean)")
      (abcl-ok (java:jinstance-of-p py::*thread-initializer* "com.sun.jna.CallbackThreadInitializer")
               "JNA CallbackThreadInitializer(daemon, detach, name, group)")
      ;; A Java exception that is no Lisp exit stops at the boundary too, and
      ;; the thread's frame stack is set back (a backtrace after works).
      (multiple-value-bind (value kind datum)
          (py::%abcl-call-stopping-exits
           ;; The rethrow helper throws any Throwable raw.
           (lambda () (funcall py::*boundary-rethrow*
                               (java:jnew "java.lang.IllegalStateException" "pbc test")
                               java:+null+)))
        (declare (ignore value))
        (abcl-ok (and (eq kind :error) (typep datum 'py::java-error-in-callback))
                 (format nil "a Java exception stops at the boundary (~S ~A)" kind datum)))
      (let ((depth (length (sys:backtrace))))
        (py::%abcl-call-stopping-exits (lambda () (abcl-deep 100000000)))
        (abcl-ok (= depth (length (sys:backtrace)))
                 (format nil "the frame stack is whole after a stack overflow (~D frames before, ~D after)"
                         depth (length (sys:backtrace)))))
      (abcl-check-exit-kinds #'fake-boundary "fake boundary")
      (ok (eq (fake-boundary (lambda () :plain)) :no-exit) "a normal return passes the boundary")
      ;; Each kind of control transfer, seen as its Java class.
      (dolist (case (list (list "Throw" (lambda () (catch 'pbc-abcl-k (abcl-stopped-exit (lambda () (throw 'pbc-abcl-k 1))))))
                          (list "Return" (lambda () (block k (abcl-stopped-exit (lambda () (return-from k 1))))))
                          (list "Go" (lambda () (let ((s nil)) (tagbody (setf s (abcl-stopped-exit (lambda () (go k)))) k) s)))))
        (destructuring-bind (class run) case
          (let ((state (funcall run)))
            (abcl-ok (and state (search class (princ-to-string state)))
                     (format nil "a ~A is stopped and kept (~A)" class state)))))
      ;; Nested boundaries: the exit stops at the inner one, resumes, stops at
      ;; the outer one, resumes again.
      (let ((log (list '())))
        (abcl-ok (equal (multiple-value-list
                         (block outer
                           (fake-boundary
                            (lambda ()
                              (unwind-protect
                                   (fake-boundary
                                    (lambda ()
                                      (unwind-protect (return-from outer (values :deep 2 "three"))
                                        (push :inner (car log)))))
                                (push :middle (car log)))))))
                        '(:deep 2 "three"))
                 "nested boundaries, three values")
        (abcl-ok (equal (reverse (car log)) '(:inner :middle)) "nested: cleanups once each"))
      (let ((bad 0))
        (dotimes (i 300)
          (unless (eql i (block b (fake-boundary (lambda () (return-from b i)))))
            (incf bad)))
        (abcl-ok (zerop bad) (format nil "300 exits in a row (~D wrong)" bad)))
      ;; Special bindings made inside are undone at the boundary, those outside kept.
      (abcl-ok (equal (let ((*abcl-exit-special* :outer))
                        (list (catch 'pbc-abcl-sp
                                (fake-boundary (lambda ()
                                                 (let ((*abcl-exit-special* :inner))
                                                   (throw 'pbc-abcl-sp *abcl-exit-special*)))))
                              *abcl-exit-special*))
                      '(:inner :outer))
               "special bindings unwound and kept around the exit")
      (abcl-ok (equal (let ((*abcl-exit-special* :outer))
                        (py:host-call-stopping-exits
                         py:*host* (lambda () (let ((*abcl-exit-special* :inner))
                                                (abcl-deep 100000000))))
                        *abcl-exit-special*)
                      :outer)
               "special bindings unwound after a JVM error")
      ;; A JVM error (StackOverflowError) under the boundary: :ERROR and a condition.
      (multiple-value-bind (value outcome datum)
          (py:host-call-stopping-exits py:*host* (lambda () (abcl-deep 100000000)))
        (declare (ignore value))
        (abcl-ok (and (eq outcome :error) (typep datum 'storage-condition)
                      (search "StackOverflowError" (princ-to-string datum)))
                 (format nil "a StackOverflowError under the boundary: ~S ~A" outcome datum)))
      ;; A dead target: its CATCH has ended, the exit is refused.
      (let* ((saved (abcl-dead-throw-state))
             (live (and saved (py:host-exit-live-p py:*host* saved)))
             (refused (and saved
                           (eq :refused
                               (handler-case (py::resume-exit (py::%make-pending-exit saved))
                                 (py:lisp-exit-lost () :refused))))))
        (abcl-ok saved "exit captured")
        (ok (not live) "its CATCH has ended: not live")
        (ok refused "resuming it signals lisp-exit-lost")
        (ok (search "Throw" (princ-to-string saved)) "an exit prints"))
      ;; Another thread: not live there.
      (let* ((saved (catch 'pbc-abcl-other
                      (abcl-stopped-exit (lambda () (throw 'pbc-abcl-other 1)))))
             (live (bt2:join-thread (bt2:make-thread (lambda () (py:host-exit-live-p py:*host* saved))))))
        (ok (not live) "an exit is not live on another thread")))))

(deftest abcl-exits-through-python
  (with-abcl-host
    (with-python-test
      (py:py-exec "def pbc_abcl_apply(f):
    try:
        return f()
    finally:
        pass")
      (abcl-check-exit-kinds (lambda (thunk) (py:py-call "pbc_abcl_apply" thunk)) "through Python")
      (let ((bad 0))
        (dotimes (i 300)
          (unless (eql i (block b (py:py-call "pbc_abcl_apply" (lambda () (return-from b i)))))
            (incf bad)))
        (abcl-ok (zerop bad) (format nil "300 exits through Python in a row (~D wrong)" bad)))
      ;; A JVM error in a callback: LispError in Python, the condition in Lisp.
      (let ((c (handler-case (progn (py:py-call "pbc_abcl_apply" (lambda () (abcl-deep 100000000))) nil)
                 (storage-condition (c) c))))
        ;; ABCL turns most stack overflows in compiled code into its own
        ;; STORAGE-CONDITION before the boundary sees the Java error.
        (abcl-ok (typep c 'storage-condition)
                 (format nil "a StackOverflowError in a callback reaches the Lisp caller (~A)" c)))
      (ok (eql (py:py-call "pbc_abcl_apply" (lambda () 7)) 7) "and the next callback works")
      ;; From a Python thread: the target is on another thread, so the exit
      ;; cannot be resumed there.
      (with-capabilities (:foreign-thread-callbacks)
        (py:py-exec "import threading
def pbc_abcl_in_thread(f):
    out = []
    def run():
        try:
            out.append(f())
        except BaseException as e:
            out.append(type(e).__name__)
    t = threading.Thread(target=run); t.start(); t.join()
    return out[0]")
        (abcl-ok (member (catch 'pbc-abcl-far
                           (py:py-call "pbc_abcl_in_thread" (lambda () (throw 'pbc-abcl-far 1))))
                         '("LispError" "LispUnwind") :test #'equal)
                 "a throw to a tag on another thread ends in Python")
        (abcl-ok (member (block pbc-abcl-far-block
                           (py:py-call "pbc_abcl_in_thread" (lambda () (return-from pbc-abcl-far-block 1))))
                         '("LispError" "LispUnwind") :test #'equal)
                 "a return-from to a block on another thread ends in Python")))))
