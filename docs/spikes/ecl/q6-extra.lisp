;;; Q6 extras: the dependencies at work on ECL (not just loading).
(in-package #:spike)
(eval-when (:compile-toplevel :load-toplevel :execute)
  (handler-bind ((warning (function muffle-warning)))
    (mapc #'asdf:load-system '("asdf-python" "trivial-garbage" "closer-mop" "cl-stack-executors"))))
;; asdf-python: venv info through uiop on ECL.
(handler-case
    (let ((info (asdf-python:venv-python-info (pathname (format nil "~Avenv-~A/" *dir* *py*)))))
      (report (getf info :version) "asdf-python venv-python-info" (getf info :version) (getf info :libpython)))
  (serious-condition (e) (report nil "asdf-python venv-python-info" e)))
;; trivial-garbage finalizers: which thread runs them?
(defvar *fin* nil)
(let ((lock (bt2:make-lock)))
  (loop repeat 50 do (tg:finalize (make-array 10) (lambda () (bt2:with-lock-held (lock) (push (mp:process-name mp:*current-process*) *fin*))))))
(loop repeat 5 do (loop repeat 50000 collect (make-array 10)) (ext:gc t) (sleep 0.05))
(report *fin* "trivial-garbage finalizers ran" (length *fin*) "on threads" (remove-duplicates *fin* :test #'equal))
;; weak hash table
(let ((h (tg:make-weak-hash-table :weakness :value)))
  (setf (gethash 1 h) (list 1))
  (loop repeat 3 do (ext:gc t))
  (report t "tg weak-value hash table after GC" (hash-table-count h)))
;; closer-mop
(defclass pt () ((x :initarg :x)))
(c2mop:finalize-inheritance (find-class 'pt))
(report (equal '(x) (mapcar #'c2mop:slot-definition-name (c2mop:class-slots (find-class 'pt)))) "closer-mop class-slots")
;; function names (for %default-function-name)
(defun named-fn () 1)
(report t "function name of #'named-fn" (si:compiled-function-name #'named-fn)
        (nth-value 2 (function-lambda-expression #'named-fn)))
;; cl-stack-executors: a pool runs work on bt2 threads.
(handler-case
    (let ((syms '()))
      (do-external-symbols (s :cl-stack-executors) (push s syms))
      (report t "cl-stack-executors external symbols (sample)" (subseq (sort (mapcar #'symbol-name syms) #'string<) 0 12)))
  (serious-condition (e) (report nil "cl-stack-executors" e)))
