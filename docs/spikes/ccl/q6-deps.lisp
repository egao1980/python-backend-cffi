;;; Q6: which dependencies load on CCL. Run: cl-repo ros -L ccl-bin/1.14 -l q6-deps.lisp -q
(in-package :cl-user)
(format t "~&lisp ~A ~A~%" (lisp-implementation-type) (lisp-implementation-version))
(dolist (s '("cffi" "bordeaux-threads" "float-features" "trivial-garbage" "closer-mop"
             "static-vectors" "buffer-protocol" "asdf-python" "event-protocol"
             "event-protocol/promises" "cl-stack-executors"))
  (handler-case
      (let ((*error-output* (make-broadcast-stream)) (*standard-output* (make-broadcast-stream)))
        (handler-bind ((warning #'muffle-warning))
          (asdf:load-system s))
        (setf *standard-output* *terminal-io*))
    (error (e) (format t "~&Q6 FAIL ~A: ~A~%" s e))
    (:no-error (&rest r) (declare (ignore r))
      (format t "~&Q6 ok ~A ~A~%" s (asdf:component-version (asdf:find-system s))))))
(format t "~&cffi version ~A~%" (asdf:component-version (asdf:find-system "cffi")))
