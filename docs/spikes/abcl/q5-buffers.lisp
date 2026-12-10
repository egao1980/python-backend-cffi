;;; Q5: zero-copy on ABCL. Which buffer-protocol kinds can back a memoryview,
;;; and does the reverse (a Python buffer as a :foreign stack buffer) work?
(in-package #:spike)
(eval-when (:compile-toplevel :load-toplevel :execute)
  (let ((*standard-output* (make-broadcast-stream)))
    (handler-bind ((warning #'muffle-warning))
      (asdf:load-system "buffer-protocol"))))
(init-python)
(report "Q5" t "buffer-protocol loads (features: nio ~A)" (and (member :nio *features*) t))

(defconstant +pybuf-write+ #x200)
(defun memoryview-over (pointer bytes)
  "A writable memoryview over BYTES at POINTER (new ref), bound to mv in __main__."
  (let ((mv (cffi:foreign-funcall "PyMemoryView_FromMemory" :pointer pointer :ssize bytes :int +pybuf-write+ :pointer)))
    (assert (not (cffi:null-pointer-p mv)))
    (py-object-set-attr-string (py-import-add-module "__main__") "mv" mv)
    mv))

;; 1. :static u8 (static-vectors on ABCL: an nio-buffer array over JNA Memory).
(handler-case
    (let* ((b (stack-buffer:make-buffer 8 :element-type :u8 :kind :static))
           (v (stack-buffer:buffer-vector b)))
      (memoryview-over (stack-buffer:buffer-pointer b) 8)
      (setf (aref v 3) 42)
      (let ((seen (py-eval-int "mv[3]")))
        (py-run-simple-string "mv[5] = 7")
        (report "Q5" (and (= seen 42) (= (aref v 5) 7))
                ":static :u8 → memoryview, shared both ways (Python saw ~D, Lisp sees ~D)" seen (aref v 5))))
  (error (c) (report "Q5" nil ":static :u8: ~A" c)))

;; 2. :static :f64 (static-vectors on ABCL is limited to 8/16/32-bit integers).
(handler-case
    (let ((b (stack-buffer:make-buffer 4 :element-type :f64 :kind :static)))
      (report "Q5" t ":static :f64 made: ~A" b))
  (error (c) (report "Q5" nil ":static :f64 cannot be made on ABCL: ~A"
                     (substitute #\Space #\Newline (princ-to-string c)))))

;; 2b. Which element types :static supports on ABCL.
(let ((ok '()) (bad '()))
  (dolist (et '(:u8 :u16 :u32 :u64 :i8 :i16 :i32 :i64 :f32 :f64))
    (handler-case (progn (stack-buffer:release (stack-buffer:make-buffer 4 :element-type et :kind :static)) (push et ok))
      (error () (push et bad))))
  (report "Q5" t "(info) :static on ABCL works for ~S, fails for ~S" (reverse ok) (reverse bad)))

;; 3. :foreign :f64 (malloc through JNA): memoryview cast to 'd', shared both ways.
(let* ((b (stack-buffer:make-buffer 4 :element-type :f64 :kind :foreign)))
  (setf (stack-buffer:buffer-ref b 0) 1.5d0)
  (memoryview-over (stack-buffer:buffer-pointer b) 32)
  (py-run-simple-string "d = mv.cast('d'); d[1] = d[0] * 2")
  (report "Q5" (= (stack-buffer:buffer-ref b 1) 3d0) ":foreign :f64 → memoryview('d'), shared both ways (b[1] = ~A)"
          (stack-buffer:buffer-ref b 1)))

;; 4. :lisp u8: cffi-abcl's with-pointer-to-vector-data copies in and out
;; (Java arrays move and have no address), so a view over it is not shared.
(let* ((b (stack-buffer:make-buffer 8 :element-type :u8 :kind :lisp))
       (v (stack-buffer:buffer-vector b))
       (during nil))
  (stack-buffer:with-buffer-pointer (p b)
    (setf (aref v 0) 99)                       ; Lisp writes while "pinned"
    (setf during (cffi:mem-ref p :uint8)))     ; the foreign copy does not see it
  (report "Q5" (/= during 99) ":lisp buffer is NOT shareable on ABCL: write inside with-buffer-pointer not seen through the pointer (saw ~D) — copy semantics" during))

;; 5. Reverse: PyObject_GetBuffer over array('d') → :foreign stack buffer, shared.
(py-run-simple-string "import array; a = array.array('d', [0.0, 1.0, 2.0, 3.0])")
(let ((view (cffi:foreign-alloc :char :count 96))       ; Py_buffer (80 bytes on 64-bit)
      (a (py-object-get-attr-string (py-import-add-module "__main__") "a")))
  (assert (zerop (cffi:foreign-funcall "PyObject_GetBuffer" :pointer a :pointer view :int (logior #x1 #x4 #x1c) :int)))
  (let* ((buf (cffi:mem-ref view :pointer 0))
         (len (cffi:mem-ref view :ssize 16))
         (itemsize (cffi:mem-ref view :ssize 24))
         (fmt (cffi:mem-ref view :string 40))
         (b (stack-buffer:wrap-foreign buf (floor len itemsize) :element-type :f64
                                       :release (lambda () (cffi:foreign-funcall "PyBuffer_Release" :pointer view :void)))))
    (setf (stack-buffer:buffer-ref b 2) 20d0)
    (let ((py (py-eval-int "int(a[2])")))
      (py-run-simple-string "a[3] = 30.0")
      (report "Q5" (and (= py 20) (= (stack-buffer:buffer-ref b 3) 30d0))
              "py-buffer direction: array('d') (format ~S, ~D items) as a :foreign buffer, shared both ways" fmt (floor len itemsize)))
    (stack-buffer:release b)
    (report "Q5" (zerop (py-run-simple-string "a.append(4.0)")) "after release the exporter can resize again")))

;; 6. Element access cost on ABCL (boxing): 100k buffer-ref on :foreign f64.
(let* ((b (stack-buffer:make-buffer 1000 :element-type :f64 :kind :foreign))
       (t0 (get-internal-real-time)) (s 0d0))
  (dotimes (k 100) (dotimes (i 1000) (incf s (stack-buffer:buffer-ref b i))))
  (report "Q5" t "(info) :foreign f64 buffer-ref: ~,2F us/element"
          (/ (* 1e6 (/ (- (get-internal-real-time) t0) internal-time-units-per-second)) 100000)))
(ext:quit)
