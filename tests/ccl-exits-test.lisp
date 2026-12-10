(in-package #:python-backend-cffi/tests)

;;; Guard for the CCL internals the CCL host's exit code reads
;;; (src/hosts/ccl.lisp, %CAPTURE-EXIT): the temp stack frame the kernel's
;;; nthrow code leaves at an unwind-protect cleanup, and the catch frame chain.
;;; Every exit kind × value count, nested boundaries, cleanups run once, 300
;;; exits in a row; at a fake boundary (no Python) and through Python. Run it
;;; on each new CCL release: a failure means that layout changed.

(defun ccl-host-p ()
  (equal (py:host-name py:*host*) "CCL"))

(defun ccl-note (what &optional (ok t))
  "WHAT; when OK is false, also the CCL version and where to look."
  (if ok
      what
      (format nil "~A. ~A ~A (~A): the CCL kernel's throw layout may have changed. ~
Compare src/hosts/ccl.lisp (%CAPTURE-EXIT and the layout comment above it) with ~
this CCL's level-0/l0-def.lisp (%THROWING-THROUGH-CLEANUP-P) and .SPnthrowvalues."
              what (lisp-implementation-type) (lisp-implementation-version) (machine-type))))

(defmacro ccl-ok (form what)
  "OK with WHAT; a failure also names the CCL version and where to look."
  (let ((v (gensym)))
    `(let ((,v ,form))
       (ok ,v (ccl-note ,what ,v)))))

(defparameter *ccl-value-counts* '(0 1 2 3 40))

(defun values-of (n)
  (loop for i below n collect (if (evenp i) i (format nil "v~D" i))))

(defmacro with-ccl-host (&body body)
  `(if (ccl-host-p)
       (with-capabilities (:exact-exits) ,@body)
       (skip (format nil "not the CCL host (~A)" (py:host-name py:*host*)))))

(defun ccl-exit-kinds (boundary n)
  "(name . thunk) per exit kind; each thunk sends N values through BOUNDARY (a
function of one thunk) and returns what arrived, as a list, plus the cleanup log."
  (let ((vals (values-of n)))
    (list
     (cons "throw"
           (lambda (log)
             (multiple-value-list
              (catch 'pbc-ccl
                (unwind-protect
                     (funcall boundary
                              (lambda ()
                                (unwind-protect (throw 'pbc-ccl (values-list vals))
                                  (push :inner (car log)))))
                  (push :outer (car log)))))))
     (cons "return-from"
           (lambda (log)
             (multiple-value-list
              (block outer
                (unwind-protect
                     (funcall boundary
                              (lambda ()
                                (unwind-protect (return-from outer (values-list vals))
                                  (push :inner (car log)))))
                  (push :outer (car log)))
                :not-here))))
     (cons "go"
           (lambda (log)
             (let ((r :not-here))
               (tagbody
                  (unwind-protect
                       (funcall boundary
                                (lambda ()
                                  (unwind-protect (go out) (push :inner (car log)))))
                    (push :outer (car log)))
                  (go end)
                out
                  (setf r vals)
                end)
               r)))
     (cons "invoke-restart"
           (lambda (log)
             (restart-case
                 (unwind-protect
                      (funcall boundary
                               (lambda ()
                                 (unwind-protect (apply #'invoke-restart 'pbc-ccl-restart vals)
                                   (push :inner (car log)))))
                   (push :outer (car log)))
               (pbc-ccl-restart (&rest args) args))))
     (cons "handler-case"
           (lambda (log)
             (handler-case
                 (unwind-protect
                      (funcall boundary
                               (lambda ()
                                 (unwind-protect (error 'simple-error :format-control "x"
                                                                      :format-arguments vals)
                                   (push :inner (car log)))))
                   (push :outer (car log)))
               (simple-error (e) (simple-condition-format-arguments e))))))))

(defun fake-boundary (thunk)
  "THUNK behind HOST-CALL-STOPPING-EXITS; a stopped exit resumed after it."
  (multiple-value-bind (value stopped state)
      (py:host-call-stopping-exits py:*host* (lambda () (funcall thunk) :no-exit))
    (declare (ignore value))
    (cond ((null stopped) :no-exit)
          ((null state) (error "exit lost at the boundary"))
          (t (py::resume-exit (py::%make-pending-exit state))))))

(defun python-boundary (thunk)
  "THUNK called from Python (a real callback); its exit resumed by the outer call."
  (py:py-call "pbc_ccl_apply" thunk))

(defun check-exit-kinds (boundary where)
  (dolist (n *ccl-value-counts*)
    (loop for (name . run) in (ccl-exit-kinds boundary n)
          do (let* ((log (list '()))
                    (got (handler-case (funcall run log)
                           (error (e) (list :error (princ-to-string e))))))
               (ccl-ok (equal got (values-of n)) (format nil "~A, ~A, ~D value~:P: ~:[got ~S~;ok~]"
                                     where name n (equal got (values-of n)) got))
               (ccl-ok (equal (car log) '(:outer :inner)) (format nil "~A, ~A, ~D value~:P: cleanups once each, inner first (~S)"
                                     where name n (reverse (car log))))))))

(defun dead-exit-state ()
  "The state of an exit stopped at a fake boundary whose target is gone by now."
  (labels ((deep (n)
             (if (zerop n)
                 (block gone
                   (nth-value 2 (py:host-call-stopping-exits
                                 py:*host* (lambda () (return-from gone :x)))))
                 (catch (list n) (deep (1- n))))))
    (deep 50)))

(deftest ccl-exit-internals
  (with-ccl-host
    (check-exit-kinds #'fake-boundary "fake boundary")
    (ok (eq (fake-boundary (lambda () :plain)) :no-exit) "a normal return passes the boundary")
    ;; Nested boundaries: the exit stops at the inner one, resumes, stops at the
    ;; outer one, resumes again.
    (let ((log (list '())))
      (ccl-ok (equal (multiple-value-list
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
      (ccl-ok (equal (reverse (car log)) '(:inner :middle)) "nested: cleanups once each"))
    (let ((bad 0))
      (dotimes (i 300)
        (unless (eql i (block b (fake-boundary (lambda () (return-from b i)))))
          (incf bad)))
      (ccl-ok (zerop bad) (format nil "300 exits in a row (~D wrong)" bad)))
    ;; A dead target: the catch frame is gone, the exit is refused. Captured
    ;; under 50 catch frames of its own, so the catch frames this test makes
    ;; later cannot land where the target was (a stack-allocated tag at the same
    ;; address would look live).
    (let* ((saved (dead-exit-state))
           (live (and saved (py:host-exit-live-p py:*host* saved)))
           (refused (and saved
                         (eq :refused
                             (handler-case (py::resume-exit (py::%make-pending-exit saved))
                               (py:lisp-exit-lost () :refused))))))
      (ccl-ok saved "exit captured")
      (ok (not live) "its target is gone: not live")
      (ok refused "resuming it signals lisp-exit-lost")
      (ok (search "catch frame" (princ-to-string saved)) "printing an exit never touches its tag"))))

(deftest ccl-exits-through-python
  (with-ccl-host
    (with-python-test
      (py:py-exec "def pbc_ccl_apply(f):
    try:
        return f()
    finally:
        pass")
      (check-exit-kinds #'python-boundary "through Python")
      (let ((bad 0))
        (dotimes (i 300)
          (unless (eql i (block b (python-boundary (lambda () (return-from b i)))))
            (incf bad)))
        (ccl-ok (zerop bad) (format nil "300 exits through Python in a row (~D wrong)" bad)))
      ;; From a Python thread: the target is on another thread, so the exit
      ;; cannot be resumed there (CCL: a control-error before any unwinding).
      (with-capabilities (:foreign-thread-callbacks)
      (py:py-exec "import threading
def pbc_ccl_in_thread(f):
    out = []
    def run():
        try:
            out.append(f())
        except BaseException as e:
            out.append(type(e).__name__)
    t = threading.Thread(target=run); t.start(); t.join()
    return out[0]")
      (ccl-ok (member (catch 'pbc-ccl-far (py:py-call "pbc_ccl_in_thread" (lambda () (throw 'pbc-ccl-far 1))))
                  '("LispError" "LispUnwind") :test #'equal)
          "a throw to a tag on another thread ends in Python")))))
