;;; Q6d: compile in a non-main thread on ECL 26.5.5, with and without bt2.
(asdf:load-system "bordeaux-threads")
(defun show (label thunk)
  (handler-case (format t "~&ok   ~A → ~S~%" label (funcall thunk))
    (serious-condition (e)
      (format t "~&FAIL ~A: ~A~%" label e)
      (when (typep e 'bt2:abnormal-exit)
        (let ((c (bt2::thread-error-condition e)))  ; reader name guessed below if absent
          (format t "     inner: ~S~%     text: ~A~%" (type-of c) c))))))
(format t "~&main compile → ~S~%" (funcall (compile nil '(lambda () 1))))
(show "mp thread: compile nil"
      (lambda () (mp:process-join (mp:process-run-function "c" (lambda () (handler-case (funcall (compile nil '(lambda () 2))) (serious-condition (e) (list :err (type-of e) (princ-to-string e)))))))))
(show "bt2 thread: compile nil, caught inside"
      (lambda () (bt2:join-thread (bt2:make-thread (lambda () (handler-case (funcall (compile nil '(lambda () 3))) (serious-condition (e) (list :err (type-of e) (princ-to-string e)))))))))
(show "bt2 thread: compile nil, signal-level trace"
      (lambda () (bt2:join-thread (bt2:make-thread (lambda () (handler-bind ((condition (lambda (c) (format t "~&   signalled in thread: ~S ~A~%" (type-of c) c))))
                                                              (funcall (compile nil '(lambda () 4)))))))))
(ext:quit 0)
