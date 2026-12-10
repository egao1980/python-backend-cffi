;;; Q6: which dependencies load on ECL. One system at a time.
(setf *compile-verbose* nil *load-verbose* nil)
(defvar *results* '())
(dolist (s '("cffi" "float-features" "trivial-garbage" "bordeaux-threads" "closer-mop"
             "buffer-protocol" "asdf-python" "event-protocol" "event-protocol/promises"
             "cl-stack-executors" "blackbird"))
  (let ((start (get-internal-real-time)))
    (handler-case
        (let ((*error-output* (make-broadcast-stream)))
          (handler-bind ((warning #'muffle-warning))
            (asdf:load-system s))
          (push (format nil "ok   ~A ~@[~A~] (~,1Fs)" s
                        (ignore-errors (asdf:component-version (asdf:find-system s)))
                        (/ (- (get-internal-real-time) start) internal-time-units-per-second))
                *results*))
      (serious-condition (e)
        (push (format nil "FAIL ~A: ~A" s (substitute #\Space #\Newline (princ-to-string e))) *results*)))))
(format t "~&== Q6 results ==~%~{~A~%~}" (reverse *results*))
(ext:quit 0)
