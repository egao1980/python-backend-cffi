;;; Q6e: bt2 threads record ANY signalled condition as an abnormal exit.
(asdf:load-system "bordeaux-threads")
(defun show (label thunk)
  (handler-case (format t "~&ok   ~A → ~S~%" label (funcall thunk))
    (serious-condition (e) (format t "~&FAIL ~A: ~S ~A~%" label (type-of e)
                                   (substitute #\Space #\Newline (subseq (princ-to-string e) 0 (min 120 (length (princ-to-string e)))))))))
(show "bt2 thread: (signal 'simple-condition) then return 7"
      (lambda () (bt2:join-thread (bt2:make-thread (lambda () (signal 'simple-condition :format-control "x") 7)))))
(show "bt2 thread: warn muffled, then return 8"
      (lambda () (bt2:join-thread (bt2:make-thread (lambda () (handler-bind ((warning #'muffle-warning)) (warn "w")) 8)))))
(show "bt2 thread: compile nil (ECL signals a compiler note), return 9"
      (lambda () (bt2:join-thread (bt2:make-thread (lambda () (funcall (compile nil '(lambda () 9))))))))
(show "bt2 thread: compile with c::*suppress-compiler-messages* bound"
      (lambda () (bt2:join-thread (bt2:make-thread (lambda () (let ((c::*suppress-compiler-messages* t)) (funcall (compile nil '(lambda () 10)))))))))
(show "SBCL-agnostic check: same with (signal) caught by an inner handler-case"
      (lambda () (bt2:join-thread (bt2:make-thread (lambda () (handler-case (signal 'simple-condition :format-control "y") (condition () 11)))))))
;; Recursive lock: a condition signalled while the wrapper holds %lock.
(show "bt2 thread: condition signalled while the thread's own %lock is held (initial-bindings eval)"
      (lambda () (bt2:join-thread (bt2:make-thread (lambda () 12)
                                                   :initial-bindings '((*print-base* . (progn (signal 'simple-condition :format-control "z") 10)))))))
(ext:quit 0)
