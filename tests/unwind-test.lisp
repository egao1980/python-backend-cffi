(in-package #:python-backend-cffi/tests)

;;; #8: the host's exit internals (HOST-CALL-STOPPING-EXITS, SBCL:
;;; src/hosts/sbcl.lisp), checked without Python. A fake callback boundary
;;; stops a throw / return-from / go and the test resumes it, as the real
;;; boundary does. A failure here means the running Lisp changed the internals
;;; the host reads (SBCL: its UNWIND routine or %UNWIND): recheck the host file.

(defun sbcl-note (what)
  (format nil "~A (~A ~A, ~A; host ~A)" what (lisp-implementation-type)
          (lisp-implementation-version) (machine-type) (py:host-name py:*host*)))

(defun stop-at-fake-boundary (thunk)
  "THUNK run behind a fake callback boundary. → (pending-exit) when a
non-local exit was stopped, :NO-EXIT when THUNK returned."
  (multiple-value-bind (value stopped state)
      (py:host-call-stopping-exits py:*host* (lambda () (funcall thunk) :no-exit))
    (if (eq stopped :exit)
        (list (py::%make-pending-exit state))
        value)))

(declaim (notinline call-through-fake-boundary))
(defun call-through-fake-boundary (thunk)
  "THUNK behind a fake boundary; its exit resumed outside it. A lost capture fails."
  (flet ((lost (why)
           (fail (format nil "~A. src/unwind.lisp reads SBCL internals: recheck it ~
against this SBCL's assembly/*/assem-rtns.lisp (UNWIND), %continue-unwind and %unwind."
                         (sbcl-note why)))
           :lost))
    (let ((stopped (stop-at-fake-boundary thunk)))
      (cond ((eq stopped :no-exit) :no-exit)
            ((null (py::pending-exit-state (first stopped)))
             (lost "Non-local exit lost: the unwind state is not where SBCL used to push it"))
            (t (handler-case (py::resume-exit (first stopped))
                 (py:lisp-exit-lost ()
                   (lost "Non-local exit not resumable: the unwind block looks dead"))))))))

(defmacro through-fake-boundary (&body body)
  `(call-through-fake-boundary (lambda () ,@body)))

(deftest sbcl-unwind-internals
 (with-capabilities (:exact-exits)
  (ok (eql (catch 'pbc-unwind (through-fake-boundary (throw 'pbc-unwind 42)) :not-here) 42)
      (sbcl-note "throw with one value"))
  (ok (equal (multiple-value-list
              (catch 'pbc-unwind (through-fake-boundary (throw 'pbc-unwind (values 1 :two "three")))))
             '(1 :two "three"))
      (sbcl-note "throw with three values"))
  (ok (equal (multiple-value-list
              (block outer
                (through-fake-boundary (return-from outer (values :a :b)))
                :not-here))
             '(:a :b))
      (sbcl-note "return-from with two values"))
  (ok (eql (block outer (+ 1 (through-fake-boundary (return-from outer 10)))) 10)
      (sbcl-note "return-from with one value"))
  (let ((many (loop for i below 40 collect i)))
    (ok (equal (multiple-value-list
                (block outer (through-fake-boundary (return-from outer (values-list many)))))
               many)
        (sbcl-note "return-from with 40 values")))
  (ok (eq (block b (tagbody (through-fake-boundary (go done)) done (return-from b :went))) :went)
      (sbcl-note "go"))
  (ok (equal (restart-case (through-fake-boundary (invoke-restart 'pbc-unwind-restart 1 2))
               (pbc-unwind-restart (a b) (list :restarted a b)))
             '(:restarted 1 2))
      (sbcl-note "invoke-restart"))
  (let ((log '()))
    (ok (eql (catch 'pbc-unwind
               (unwind-protect
                    (through-fake-boundary
                      (unwind-protect (throw 'pbc-unwind 7) (push :inner log)))
                 (push :outer log)))
             7)
        (sbcl-note "throw past cleanups on both sides"))
    (ok (equal log '(:outer :inner)) (sbcl-note "cleanups ran once each, inner first")))
  (ok (eq (through-fake-boundary :plain) :no-exit) "a normal return passes the boundary")
  (dotimes (i 300)
    (assert (eql i (block b (through-fake-boundary (return-from b i))))))
  (ok t "300 exits in a row")
  (let ((saved nil))
    (ok (eq (block outer
              (let ((s (stop-at-fake-boundary (lambda () (return-from outer :once)))))
                (setf saved (and (consp s) (py::pending-exit-state (first s)) (first s)))
                (if saved (py::resume-exit saved) :lost)))
            :once)
        (sbcl-note "exit captured and resumed"))
    (when saved
      (ok (signals (py::resume-exit saved) 'py:lisp-exit-lost)
          "an exit resumed already is refused")))))
