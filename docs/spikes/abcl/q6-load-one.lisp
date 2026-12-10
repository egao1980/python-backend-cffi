;;; Q6: load one system named by the env var SPIKE_SYSTEM; print ok/FAIL.
(let ((name (uiop:getenv "SPIKE_SYSTEM")))
  (handler-case
      (progn
        (let ((*standard-output* (make-broadcast-stream))
              (*error-output* (make-broadcast-stream)))
          (handler-bind ((warning #'muffle-warning))
            (asdf:load-system name)))
        (format t "~&Q6 ok   ~A ~A~%" name
                (or (ignore-errors (asdf:component-version (asdf:find-system name))) "")))
    (serious-condition (c)
      (format t "~&Q6 FAIL ~A: ~A~%" name
              (substitute #\Space #\Newline (princ-to-string c))))))
(finish-output)
(ext:quit)
