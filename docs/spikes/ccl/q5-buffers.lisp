;;; Q5: zero-copy both ways on CCL. buffer-protocol :static / :foreign buffers
;;; behind a memoryview (numpy shares it), surviving full GCs; py-buffer the other
;;; way (a :foreign stack buffer over numpy memory); what pins a plain Lisp vector.
(load (merge-pathnames "common.lisp" *load-truename*))
(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system "buffer-protocol"))
(in-package :spike)
(format t "~&python ~A~:[~;t~]~%" *version* *free-threaded*)
(start)
(defpy ("PyMemoryView_FromMemory" memoryview-from-memory) :pointer (mem :pointer) (size :ssize) (flags :int))
(defpy ("PyObject_GetBuffer" get-buffer) :int (o :pointer) (view :pointer) (flags :int))
(defpy ("PyBuffer_Release" buffer-release) :void (view :pointer))

(defun share-with-numpy (buffer name)
  "numpy array NAME (2x3 float64) over BUFFER's memory."
  (with-gil
    (let ((mv (memoryview-from-memory (stack-buffer:buffer-pointer buffer) (* 8 6) #x200)))
      (dict-set-item-string *main-dict* (format nil "~A_mv" name) mv) (decref mv)
      (py-exec (format nil "import numpy as np; ~A = np.frombuffer(~:*~A_mv, dtype=np.float64).reshape(2, 3)" name)))))

(dolist (kind '(:static :foreign))
  (let ((b (stack-buffer:make-buffer 6 :element-type :f64 :kind kind :initial-element 0d0))
        (name (string-downcase kind)))
    (share-with-numpy b name)
    (dotimes (i 6) (setf (stack-buffer:buffer-ref b i) (float i 1d0)))
    (ccl:gc) (ccl:gc)                    ; full GCs: the memory must not move
    (with-gil (py-exec (format nil "~A[1, 2] = 50.0" name)))
    (let ((py (with-gil (py-eval-str (format nil "float(~A.sum())" name))))
          (lisp (stack-buffer:buffer-ref b 5)))
      (result (format nil "Q5.memoryview-~A" name) (and (string= py "60.0") (= lisp 50d0))
              "numpy over a ~S buffer: numpy sum ~A after Lisp writes + 2 GCs; Lisp sees numpy's write: ~A" kind py lisp))))

;; Python → Lisp: a :foreign stack buffer over numpy's memory (PyObject_GetBuffer)
(let ((view (cffi:foreign-alloc :char :count 80)))
  (with-gil
    (py-exec "a = np.zeros((2, 3))")
    (let ((a (py-eval-raw "a")))
      (assert (zerop (get-buffer a view (logior #x1 #x1c)))) ; PyBUF_WRITABLE | PyBUF_STRIDES
      (decref a)))
  (let* ((len (cffi:mem-ref view :ssize 16))
         (b (stack-buffer:wrap-foreign (cffi:mem-ref view :pointer 0) (floor len 8) :element-type :f64)))
    (setf (stack-buffer:buffer-ref b 4) 1d0)
    (ccl:gc)
    (let ((py (with-gil (py-eval-str "a.tolist()"))))
      (with-gil (buffer-release view))
      (result "Q5.py-buffer" (string= py "[[0.0, 0.0, 0.0], [0.0, 1.0, 0.0]]")
              "Lisp writes numpy memory through a :foreign stack buffer → ~A" py))))

;; A plain (moving-heap) Lisp vector: CCL's only pin is WITH-POINTER-TO-IVECTOR,
;; which is WITHOUT-GCING for its extent (all threads). Fine for a short call
;; with no callback into Lisp; not for a view Python keeps.
(let ((v (make-array 6 :element-type 'double-float :initial-contents '(1d0 2d0 3d0 4d0 5d0 6d0))))
  (let ((py (ccl:with-pointer-to-ivector (p v)
              (with-gil
                (let ((mv (memoryview-from-memory p 48 #x200)))
                  (dict-set-item-string *main-dict* "tmp_mv" mv) (decref mv)
                  (prog1 (py-eval-str "float(np.frombuffer(tmp_mv).sum())")
                    (py-exec "tmp_mv.release(); del tmp_mv")))))))
    (result "Q5.with-pointer-to-ivector" (string= py "21.0")
            "short view over a heap vector under WITHOUT-GCING → ~A (no Lisp callbacks or long-lived views allowed)" py)))
;; static-vectors on CCL = ccl:make-heap-ivector (malloc'd ivector header + data)
(result "Q5.static-vectors-impl" t "static-vectors backend on CCL: ~A"
        (if (fboundp 'ccl:make-heap-ivector) "ccl:make-heap-ivector" "?"))
(ccl:quit 0)
