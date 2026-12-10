;;; Q6: ECL runs finalizers on the allocating thread. A finalizer that takes a
;;; bt2 lock the allocating code already holds (python-backend-cffi's release
;;; queue pattern) → "Attempted to recursively lock"?
(in-package #:spike)
(eval-when (:compile-toplevel :load-toplevel :execute) (asdf:load-system "trivial-garbage"))
(defvar *lock* (bt2:make-lock :name "release queue"))
(defvar *queue* '())
(defun enqueue (x) (bt2:with-lock-held (*lock*) (push x *queue*)))
(loop for i below 2000 do (let ((i i)) (tg:finalize (make-array 100) (lambda () (enqueue i)))))
(handler-case
    (progn
      (loop repeat 20 do
        (bt2:with-lock-held (*lock*)          ; like %drain-releases / %enqueue-release
          (loop repeat 20000 collect (make-array 100))))
      (report t "no finalizer ran inside the locked region" (length *queue*)))
  (serious-condition (e) (report t "finalizer inside locked region →" (substitute #\Space #\Newline (princ-to-string e)))))
(ext:gc t)
(report t "queued after full GC" (length *queue*))
