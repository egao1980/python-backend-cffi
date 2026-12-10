;;; Q6b: bt2:make-thread on ECL 26.5.5 ("Attempted to recursively lock"?).
(asdf:load-system "bordeaux-threads")
(defun try (label thunk)
  (handler-case (format t "~&ok   ~A → ~S~%" label (funcall thunk))
    (serious-condition (e) (format t "~&FAIL ~A: ~A~%" label e))))
(try "mp:process-run-function + join"
     (lambda () (mp:process-join (mp:process-run-function "raw" (lambda () 42)))))
(try "bt:make-thread (v1) + join"
     (lambda () (bt:join-thread (bt:make-thread (lambda () 43)))))
(try "bt2:make-thread + join"
     (lambda () (bt2:join-thread (bt2:make-thread (lambda () 44) :name "t"))))
(try "bt2 x20 threads"
     (lambda () (loop repeat 20 collect (bt2:join-thread (bt2:make-thread (lambda () 1))))))
(try "bt2:make-thread inside with-lock-held"
     (lambda () (let ((l (bt2:make-lock)))
                  (bt2:with-lock-held (l) (bt2:join-thread (bt2:make-thread (lambda () 45)))))))
(ext:quit 0)
