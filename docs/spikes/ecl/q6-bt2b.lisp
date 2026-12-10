;;; Q6c: candidate contexts for "Attempted to recursively lock".
(asdf:load-system "bordeaux-threads")
(asdf:load-system "cl-stack-executors")
(defun try (label thunk)
  (handler-case (format t "~&ok   ~A → ~S~%" label (funcall thunk))
    (serious-condition (e) (format t "~&FAIL ~A: ~A~%" label e))))
(try "thread made + joined while LOAD of a fasl/source runs"
     (lambda () (load "bt2case/load-time.lisp") (list *lt* *lt2*)))
(try "compile-file + load of a file that makes a thread at load time"
     (lambda () (load (compile-file "bt2case/load-time.lisp" :output-file (merge-pathnames "lt.fas" (uiop:temporary-directory)))) (list *lt* *lt2*)))
(try "thread that runs COMPILE while main also compiles"
     (lambda () (let ((th (bt2:make-thread (lambda () (loop repeat 20 do (compile nil '(lambda (x) (1+ x)))) :ok))))
                  (loop repeat 20 do (compile nil '(lambda (x) (1- x))))
                  (bt2:join-thread th))))
(try "thread that runs asdf:load-system"
     (lambda () (bt2:join-thread (bt2:make-thread (lambda () (asdf:load-system "closer-mop") :ok)))))
(try "cl-stack-executors exports" (lambda () (let (r) (do-external-symbols (s :cl-stack-executors) (push s r)) (length r))))
(ext:quit 0)
