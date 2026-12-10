;;; Extra: which thread runs trivial-garbage finalizers on CCL (the core queues
;;; decrefs from finalizers and drains them on the next call into Python).
(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system "trivial-garbage") (asdf:load-system "bordeaux-threads"))
(defvar *ran* nil)
(defun make-garbage (n) (dotimes (i n) (trivial-garbage:finalize (list i) (lambda () (push ccl:*current-process* *ran*)))))
(make-garbage 100)
(ccl:gc) (ccl:gc)
(sleep 0.5)
(bt2:join-thread (bt2:make-thread (lambda () (make-garbage 100) (ccl:gc) (ccl:gc) (sleep 0.5)) :name "worker"))
(sleep 0.5)
(format t "~&Q8 ~:[FAIL~;ok~] finalizers ran: ~D; on processes ~S~%" *ran* (length *ran*)
        (remove-duplicates (mapcar #'ccl:process-name *ran*) :test #'equal))
(ccl:quit 0)
