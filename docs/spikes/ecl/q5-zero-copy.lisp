;;; Q5: zero-copy on ECL. Boehm GC never moves objects: a specialized vector's
;;; data pointer (vector.self) is stable while the vector is reachable. Checks
;;; the pointer across GCs, a memoryview over a Lisp vector (both directions of
;;; writes), buffer-protocol's kinds, and the reverse (Lisp over numpy memory).
(in-package #:spike)
(eval-when (:compile-toplevel :load-toplevel :execute) (handler-bind ((warning (function muffle-warning))) (asdf:load-system "buffer-protocol")))

(cffi:defcfun ("PyMemoryView_FromMemory" %memoryview-from-memory) :pointer (mem :pointer) (size :long) (flags :int))
(cffi:defcfun ("PyObject_GetBuffer" %get-buffer) :int (o :pointer) (view :pointer) (flags :int))
(cffi:defcfun ("PyBuffer_Release" %buffer-release) :void (view :pointer))

(defun data-address (vector)
  "vector.self, through c-inline."
  (ffi:c-inline (vector) (:object) :unsigned-long "(unsigned long)(#0)->vector.self.b8" :one-liner t))

(defparameter *v* (make-array 1024 :element-type '(unsigned-byte 8) :initial-element 7))
(defparameter *d* (make-array 16 :element-type 'double-float :initial-element 1.5d0))
(let ((a0 (data-address *v*))
      (a1 (cffi:pointer-address (si:make-foreign-data-from-array *v*)))
      (a2 (cffi:pointer-address (cffi:with-pointer-to-vector-data (p *v*) p))))
  (report (= a0 a1 a2) "vector.self = si:make-foreign-data-from-array = cffi:with-pointer-to-vector-data" (format nil "#x~X" a0))
  ;; Churn + full GCs: does the data move?
  (loop repeat 20 do (loop repeat 20000 collect (make-array 100 :element-type '(unsigned-byte 8))) (ext:gc t))
  (report (and (= a0 (data-address *v*)) (every (lambda (x) (= x 7)) *v*))
          "data pointer stable and intact after 20 full GCs with churn"))

(start)
;; Lisp vector → Python memoryview (PyMemoryView_FromMemory: raw, no exporter).
(with-gil
  (let ((mv (%memoryview-from-memory (si:make-foreign-data-from-array *v*) (length *v*) #x200))) ; PyBUF_WRITE
    (%set-attr-string (%import-add-module "__main__") "mv" mv)
    (%decref mv)))
(loop repeat 5 do (loop repeat 20000 collect (make-array 100)) (ext:gc t))
(with-gil (%run-simple-string "mv[0] = 42; mv[1023] = 99; s = '%d %d %d' % (mv[0], mv[5], len(mv))"))
(report (and (= 42 (aref *v* 0)) (= 99 (aref *v* 1023))) "Python writes through a memoryview land in the Lisp vector" (with-gil (main-attr-string "s")))
(setf (aref *v* 5) 123)
(with-gil (%run-simple-string "s = str(mv[5])"))
(report (string= "123" (with-gil (main-attr-string "s"))) "Lisp writes are seen by Python")

;; double-float vector as a numpy array, zero copy.
(with-gil
  (let ((mv (%memoryview-from-memory (si:make-foreign-data-from-array *d*) (* 8 (length *d*)) #x200)))
    (%set-attr-string (%import-add-module "__main__") "dmv" mv)
    (%decref mv)))
(report (zerop (with-gil (%run-simple-string "
import numpy as np
a = np.frombuffer(dmv, dtype=np.float64)
a[3] = 2.25
s = '%s %s' % (a.sum(), np.shares_memory(a, a))")))
        "numpy over a Lisp double-float vector" (with-gil (main-attr-string "s")) (aref *d* 3))
(report (= 2.25d0 (aref *d* 3)) "numpy's write is in the Lisp vector")

;; buffer-protocol kinds on ECL.
(dolist (kind '(:lisp :static :foreign))
  (handler-case
      (let ((b (stack-buffer:make-buffer 8 :element-type :f64 :kind kind :initial-element 0d0)))
        (setf (stack-buffer:buffer-ref b 2) 3.5d0)
        (let ((ptr (stack-buffer:with-buffer-pointer (p b) (cffi:pointer-address p))))
          (report (= 3.5d0 (stack-buffer:buffer-ref b 2)) (format nil "buffer-protocol ~S buffer" kind)
                  (format nil "pointer #x~X" ptr)
                  (if (member kind '(:lisp :static))
                      (format nil "vector.self #x~X" (data-address (stack-buffer:buffer-vector b))) ""))))
    (serious-condition (e) (report nil (format nil "buffer-protocol ~S buffer" kind) e))))

;; Reverse: Lisp reads numpy memory through a Py_buffer, zero copy.
(with-gil (%run-simple-string "nd = np.arange(10, dtype=np.float64)"))
(cffi:with-foreign-object (view :uint8 128)
  (with-gil
    (let ((nd (%get-attr-string (%import-add-module "__main__") "nd")))
      (assert (zerop (%get-buffer nd view #x11d))) ; PyBUF_RECORDS_RO | WRITABLE? use FULL_RO = 0x11c|1
      (%decref nd)))
  (let* ((buf (cffi:mem-ref view :pointer 0))
         (len (cffi:mem-ref view :long 16))
         (sb (stack-buffer:wrap-foreign buf (floor len 8) :element-type :f64)))
    (with-gil (%run-simple-string "nd[4] = 40.5"))
    (report (and (= 40.5d0 (stack-buffer:buffer-ref sb 4)) (= 9d0 (stack-buffer:buffer-ref sb 9)))
            "stack-buffer:wrap-foreign over numpy memory sees numpy's writes" (stack-buffer:buffer-ref sb 4))
    (setf (stack-buffer:buffer-ref sb 0) -1d0)
    (with-gil (%run-simple-string "s = str(nd[0])"))
    (report (string= "-1.0" (with-gil (main-attr-string "s"))) "Lisp writes into numpy memory")
    (with-gil (%buffer-release view))))
