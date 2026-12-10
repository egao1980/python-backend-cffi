;;; x86-64 CCL: the same stop/resume through CCL's own %THROWING-THROUGH-CLEANUP-P
;;; (no Python: the Rosetta CCL has no x86-64 libpython here).
(defpackage :spike (:use :cl)) (in-package :spike)
(defstruct pending-exit tag values thread)
(defmacro with-exits-stopped ((pending) protected &body on-exit)
  (let ((done (gensym)) (tag (gensym)) (drop (gensym)))
    `(let ((,done nil) (,tag (list :boundary)))
       (block ,drop
         (let ((,pending (catch ,tag
                           (unwind-protect
                                (return-from ,drop (multiple-value-prog1 ,protected (setf ,done t)))
                             (unless ,done
                               (throw ,tag (let ((info (ccl::%throwing-through-cleanup-p)))
                                             (and info (make-pending-exit :tag (car info) :values (cdr info))))))))))
           ,@on-exit)))))
(defun resume (p) (throw (pending-exit-tag p) (values-list (pending-exit-values p))))
(defun call (f) (funcall f))
(defvar *log*)
(defmacro check (name expected form)
  `(let* ((*log* '()) (v (multiple-value-list ,form)))
     (format t "~&X86.~A ~:[FAIL~;ok~] ~S cleanups ~S~%" ,name (equal v ,expected) v (reverse *log*))))
(defun boundary (f) (let ((p (with-exits-stopped (p) (funcall f) p))) (push :stopped *log*) (resume p)))
(check "throw" '(:a :b :c) (catch 'tg (unwind-protect (boundary (lambda () (unwind-protect (throw 'tg (values :a :b :c)) (push :inner *log*)))) (push :outer *log*))))
(check "return-from" '(:x :y) (block b (unwind-protect (boundary (lambda () (unwind-protect (return-from b (values :x :y)) (push :inner *log*)))) (push :outer *log*))))
(check "go" '(:went) (let ((r nil)) (tagbody (unwind-protect (boundary (lambda () (unwind-protect (go out) (push :inner *log*)))) (push :outer *log*)) out (setf r :went)) r))
(check "invoke-restart" '((7 8)) (restart-case (unwind-protect (boundary (lambda () (unwind-protect (invoke-restart 'r 7 8) (push :inner *log*)))) (push :outer *log*)) (r (a b) (list a b))))
