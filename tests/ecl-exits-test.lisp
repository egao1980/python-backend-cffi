(in-package #:python-backend-cffi/tests)

;;; Guard for the ECL internals the ECL host's exit code reads
;;; (src/hosts/ecl.lisp, pbc_call_stopping_exits / pbc_resume_exit): the frame
;;; stack (env->frs_stack: org, top, nlj_fr), ECL_PROTECT_TAG frames, the values
;;; in env->values, ecl_unwind. Every exit kind × value count (the kinds of
;;; ccl-exits-test), nested boundaries, cleanups run once, 300 exits in a row,
;;; a frame stack that grows between the stop and the resume, bytecoded code,
;;; special bindings, a dead target; at a fake boundary (no Python) and through
;;; Python. Run it on each new ECL release: a failure means that layout or
;;; ecl_unwind's contract changed.

(defun ecl-host-p ()
  (equal (py:host-name py:*host*) "ECL"))

(defun ecl-note (what &optional (ok t))
  "WHAT; when OK is false, also the ECL version and where to look."
  (if ok
      what
      (format nil "~A. ~A ~A (~A): ECL's frame stack or ecl_unwind may have changed. ~
Compare the C in src/hosts/ecl.lisp (pbc_call_stopping_exits, pbc_resume_exit) with ~
this ECL's src/h/stacks.h (ecl_frs_push, ECL_UNWIND_PROTECT_BEGIN), src/h/external.h ~
(struct ecl_frames_stack) and src/c/stacks.d (ecl_unwind, _ecl_frs_push)."
              what (lisp-implementation-type) (lisp-implementation-version) (machine-type))))

(defmacro ecl-ok (form what)
  "OK with WHAT; a failure also names the ECL version and where to look."
  (let ((v (gensym)))
    `(let ((,v ,form))
       (ok ,v (ecl-note ,what ,v)))))

(defmacro with-ecl-host (&body body)
  `(if (ecl-host-p)
       (with-capabilities (:exact-exits) ,@body)
       (skip (format nil "not the ECL host (~A)" (py:host-name py:*host*)))))

(defun ecl-check-exit-kinds (boundary where)
  (dolist (n *ccl-value-counts*)
    (loop for (name . run) in (ccl-exit-kinds boundary n)
          do (let* ((log (list '()))
                    (got (handler-case (funcall run log)
                           (error (e) (list :error (princ-to-string e))))))
               (ecl-ok (equal got (values-of n))
                       (format nil "~A, ~A, ~D value~:P: ~:[got ~S~;ok~]"
                               where name n (equal got (values-of n)) got))
               (ecl-ok (equal (car log) '(:outer :inner))
                       (format nil "~A, ~A, ~D value~:P: cleanups once each, inner first (~S)"
                               where name n (reverse (car log))))))))

(defun frame-stack-size ()
  #+ecl (ext:get-limit 'ext:frame-stack) #-ecl 0)

(defun (setf frame-stack-size) (frames)
  #+ecl (ext:set-limit 'ext:frame-stack frames) #-ecl frames)

(defvar *ecl-exit-special* :global)

(deftest ecl-exit-internals
  (with-ecl-host
    (ecl-check-exit-kinds #'fake-boundary "fake boundary")
    (ok (eq (fake-boundary (lambda () :plain)) :no-exit) "a normal return passes the boundary")
    ;; Nested boundaries: the exit stops at the inner one, resumes, stops at the
    ;; outer one, resumes again.
    (let ((log (list '())))
      (ecl-ok (equal (multiple-value-list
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
      (ecl-ok (equal (reverse (car log)) '(:inner :middle)) "nested: cleanups once each"))
    (let ((bad 0))
      (dotimes (i 300)
        (unless (eql i (block b (fake-boundary (lambda () (return-from b i)))))
          (incf bad)))
      (ecl-ok (zerop bad) (format nil "300 exits in a row (~D wrong)" bad)))
    ;; The target is kept as an index: the frame stack may be reallocated
    ;; between the stop and the resume.
    (let ((before (frame-stack-size)))
      (ecl-ok (eq :still-exact
                  (catch 'pbc-ecl-grow
                    (multiple-value-bind (value stopped state)
                        (py:host-call-stopping-exits
                         py:*host* (lambda () (throw 'pbc-ecl-grow :still-exact)))
                      (declare (ignore value))
                      (when stopped
                        (setf (frame-stack-size) (* 4 before))
                        (py::resume-exit (py::%make-pending-exit state))))))
              (format nil "frame stack grown from ~D to ~D frames between stop and resume"
                      before (frame-stack-size))))
    ;; Bytecoded code exits through the same frame stack.
    (ecl-ok (equal (multiple-value-list
                    (catch 'pbc-ecl-bc
                      (fake-boundary (coerce '(lambda () (throw 'pbc-ecl-bc (values 4 5))) 'function))))
                   '(4 5))
            "a throw from bytecoded code")
    ;; Special bindings made inside are undone at the boundary, those outside kept.
    (ecl-ok (equal (let ((*ecl-exit-special* :outer))
                     (list (catch 'pbc-ecl-sp
                             (fake-boundary (lambda ()
                                              (let ((*ecl-exit-special* :inner))
                                                (throw 'pbc-ecl-sp *ecl-exit-special*)))))
                           *ecl-exit-special*))
                   '(:inner :outer))
            "special bindings unwound and kept around the exit")
    ;; A dead target: its frame is gone, the exit is refused.
    (let* ((saved (dead-exit-state))
           (live (and saved (py:host-exit-live-p py:*host* saved)))
           (refused (and saved
                         (eq :refused
                             (handler-case (py::resume-exit (py::%make-pending-exit saved))
                               (py:lisp-exit-lost () :refused))))))
      (ecl-ok saved "exit captured")
      (ok (not live) "its target is gone: not live")
      (ok refused "resuming it signals lisp-exit-lost")
      (ok (search "to frame" (princ-to-string saved)) "an exit prints"))))

(deftest ecl-exits-through-python
  (with-ecl-host
    (with-python-test
      (py:py-exec "def pbc_ecl_apply(f):
    try:
        return f()
    finally:
        pass")
      (ecl-check-exit-kinds (lambda (thunk) (py:py-call "pbc_ecl_apply" thunk)) "through Python")
      (let ((bad 0))
        (dotimes (i 300)
          (unless (eql i (block b (py:py-call "pbc_ecl_apply" (lambda () (return-from b i)))))
            (incf bad)))
        (ecl-ok (zerop bad) (format nil "300 exits through Python in a row (~D wrong)" bad)))
      ;; From a Python thread: the target is on another thread, so the exit
      ;; cannot be resumed there.
      (with-capabilities (:foreign-thread-callbacks)
        (py:py-exec "import threading
def pbc_ecl_in_thread(f):
    out = []
    def run():
        try:
            out.append(f())
        except BaseException as e:
            out.append(type(e).__name__)
    t = threading.Thread(target=run); t.start(); t.join()
    return out[0]")
        (ecl-ok (member (catch 'pbc-ecl-far
                          (py:py-call "pbc_ecl_in_thread" (lambda () (throw 'pbc-ecl-far 1))))
                        '("LispError" "LispUnwind") :test #'equal)
                "a throw to a tag on another thread ends in Python")))))
