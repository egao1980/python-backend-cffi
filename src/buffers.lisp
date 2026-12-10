(in-package #:python-backend-cffi)

;;; Zero-copy buffers through buffer-protocol (package STACK-BUFFER).
;;;
;;; Python → Lisp: PY-BUFFER takes a Py_buffer (PyObject_GetBuffer) and wraps
;;; its memory with STACK-BUFFER:WRAP-FOREIGN. Releasing the stack buffer runs
;;; PyBuffer_Release (which drops the exporter reference) under the GIL; from the
;;; finalizer thread it is queued like a decref.
;;;
;;; Lisp → Python: PY-MEMORYVIEW makes a lisp.Buffer exporter (bf_getbuffer)
;;; holding a slice of the stack buffer (one owner reference), and returns
;;; memoryview(exporter). Every memoryview or consumer keeps the exporter
;;; alive; its tp_dealloc releases the slice. :LISP buffers can move: refused.

;;; Element types ↔ struct format characters

(defparameter *element-formats*
  '((:u8 . "B") (:i8 . "b") (:u16 . "H") (:i16 . "h") (:u32 . "I") (:i32 . "i")
    (:u64 . "Q") (:i64 . "q") (:f32 . "f") (:f64 . "d"))
  "Element type → native struct format, as memoryview and numpy read it.")

(defun %native-format-body (format)
  "FORMAT without a byte-order prefix meaning this host's order, or NIL."
  (let ((prefix (and (plusp (length format)) (char format 0))))
    (case prefix
      ((#\@ #\=) (subseq format 1))
      (#\< (and (member :little-endian *features*) (subseq format 1)))
      ((#\> #\!) (and (member :big-endian *features*) (subseq format 1)))
      (t format))))

(defun %format-element-type (format itemsize)
  "Element type for a buffer FORMAT and ITEMSIZE, or NIL."
  (let ((body (%native-format-body format)))
    (when (and body (= 1 (length body)))
      (let ((c (char body 0)))
        (flet ((by-size (types)
                 (cdr (assoc itemsize (mapcar #'cons '(1 2 4 8) types)))))
          (cond ((find c "bhilqn") (by-size '(:i8 :i16 :i32 :i64)))
                ((find c "BHILQNc?") (by-size '(:u8 :u16 :u32 :u64)))
                ((and (char= c #\f) (= itemsize 4)) :f32)
                ((and (char= c #\d) (= itemsize 8)) :f64)))))))

(defun %c-strides (shape itemsize)
  (let ((stride itemsize) (strides '()))
    (dolist (n (reverse shape) strides)
      (push stride strides)
      (setf stride (* stride n)))))

;;; Shape, strides, format of buffers made by PY-BUFFER

(defstruct (python-buffer-info (:constructor %make-python-buffer-info (format shape strides)) (:copier nil))
  (format "B" :read-only t)
  (shape '() :read-only t)
  (strides '() :read-only t))

(defvar *buffer-info* (make-hash-table :test 'eq :weakness :key :synchronized t)
  "Stack buffer → its PYTHON-BUFFER-INFO (PY-BUFFER's results only).")

(defun py-buffer-shape (buffer)
  "Dimensions of a PY-BUFFER view (a list), else (length)."
  (let ((info (gethash buffer *buffer-info*)))
    (if info (python-buffer-info-shape info) (list (stack-buffer:buffer-length buffer)))))

(defun py-buffer-strides (buffer)
  "Byte strides of a PY-BUFFER view (a list), else C-order strides."
  (let ((info (gethash buffer *buffer-info*)))
    (if info
        (python-buffer-info-strides info)
        (%c-strides (py-buffer-shape buffer)
                    (stack-buffer:element-size (stack-buffer:buffer-element-type buffer))))))

(defun py-buffer-format (buffer)
  "The exporter's struct format of a PY-BUFFER view, else the element type's."
  (let ((info (gethash buffer *buffer-info*)))
    (if info
        (python-buffer-info-format info)
        (cdr (assoc (stack-buffer:buffer-element-type buffer) *element-formats*)))))

;;; Python → Lisp

(defun %ssize-list (pointer n)
  (loop for i below n collect (cffi:mem-aref pointer :ssize i)))

(defun %view-description (view)
  "Plist of VIEW's fields. Under the GIL."
  (cffi:with-foreign-slots ((buf len itemsize readonly ndim format shape strides) view (:struct py-buffer))
    (let* ((format (if (cffi:null-pointer-p format) "B" (cffi:foreign-string-to-lisp format)))
           (shape (cond ((not (cffi:null-pointer-p shape)) (%ssize-list shape ndim))
                        ((zerop ndim) '())
                        (t (list (floor len (max itemsize 1)))))))
      (list :pointer buf :bytes len :itemsize itemsize :read-only (/= readonly 0)
            :format format :shape shape
            :strides (if (cffi:null-pointer-p strides) (%c-strides shape itemsize) (%ssize-list strides ndim))
            :contiguous (= 1 (%py-buffer-is-contiguous view (char-code #\C)))))))

(defun %buffer-releaser (view runtime)
  "STACK-BUFFER release function for VIEW: PyBuffer_Release under the GIL;
queued when called on the finalizer thread; nothing once RUNTIME is gone."
  (lambda ()
    (flet ((job ()
             (%py-buffer-release view)
             (cffi:foreign-free view)))
      (cond ((not (eq (current-runtime) runtime)) nil)
            ((%finalizer-thread-p) (%enqueue-release #'job))
            (t (with-python (job)))))))

(defun %release-view-now (view)
  (when (python-running-p)
    (with-python (%py-buffer-release view)))
  (cffi:foreign-free view))

(defun %wrap-view (view description element-type)
  (let* ((itemsize (stack-buffer:element-size element-type))
         (buffer (stack-buffer:wrap-foreign (getf description :pointer)
                                            (floor (getf description :bytes) itemsize)
                                            :element-type element-type
                                            :read-only (getf description :read-only)
                                            :release (%buffer-releaser view (current-runtime))
                                            :description "Python buffer")))
    (setf (gethash buffer *buffer-info*)
          (%make-python-buffer-info (getf description :format)
                                    (if (= itemsize (getf description :itemsize))
                                        (getf description :shape)
                                        (list (stack-buffer:buffer-length buffer)))
                                    (if (= itemsize (getf description :itemsize))
                                        (getf description :strides)
                                        (list itemsize))))
    buffer))

(defun %copy-view (view description element-type)
  "A Lisp-owned :FOREIGN copy of VIEW in C order; VIEW is released."
  (let* ((bytes (getf description :bytes))
         (copy (stack-buffer:make-buffer (floor bytes (stack-buffer:element-size element-type))
                                         :element-type element-type :kind :foreign :initialize nil)))
    (unwind-protect
         (with-python
           (%check-status (%py-buffer-to-contiguous (stack-buffer:buffer-pointer copy) view bytes
                                                    (char-code #\C))))
      (%release-view-now view))
    (setf (gethash copy *buffer-info*)
          (%make-python-buffer-info (getf description :format) (getf description :shape)
                                    (%c-strides (getf description :shape)
                                                (stack-buffer:element-size element-type))))
    copy))

(defun py-buffer (object &key writable)
  "A STACK-BUFFER view over the memory of OBJECT (designator), through the
Python buffer protocol; no copy. Element type from the format (:u8 … :f64);
shape, strides and format: PY-BUFFER-SHAPE, PY-BUFFER-STRIDES,
PY-BUFFER-FORMAT. A read-only exporter (bytes) gives a read-only buffer;
WRITABLE demands a writable one (else a Python BufferError). The exporter
stays locked (a bytearray can't resize) until the buffer is released
(STACK-BUFFER:RELEASE, WITH-BUFFER). Not C-contiguous:
PYTHON-BUFFER-NOT-CONTIGUOUS (restart COPY-BUFFER); other formats:
PYTHON-BUFFER-FORMAT-UNSUPPORTED (restart USE-OCTETS)."
  (let* ((view (cffi:foreign-alloc '(:struct py-buffer)))
         (description
           (let ((taken nil))
             (unwind-protect
                  (with-python
                    (%with-ref (target (%object-ref object))
                      (%check-status (%py-object-get-buffer
                                      target view
                                      (logior +pybuf-records-ro+ (if writable +pybuf-writable+ 0)))))
                    (setf taken t)
                    (%view-description view))
               (unless taken (cffi:foreign-free view)))))
         (done nil))
    (unwind-protect
         (let ((element-type (%format-element-type (getf description :format)
                                                   (getf description :itemsize))))
           (unless element-type
             (restart-case (error 'python-buffer-format-unsupported
                                  :format (getf description :format)
                                  :itemsize (getf description :itemsize))
               (use-octets ()
                 :report "View the same memory as :u8."
                 (setf element-type :u8))))
           (multiple-value-prog1
               (if (getf description :contiguous)
                   (%wrap-view view description element-type)
                   (restart-case (error 'python-buffer-not-contiguous
                                        :shape (getf description :shape)
                                        :strides (getf description :strides))
                     (copy-buffer ()
                       :report "Copy it into a C-ordered Lisp-owned buffer."
                       (%copy-view view description element-type))))
             (setf done t)))
      (unless done
        (%release-view-now view)))))

;;; Lisp → Python

(defstruct (buffer-export (:constructor %make-buffer-export) (:copier nil))
  "What a lisp.Buffer exporter holds: its own slice of the stack buffer and the
foreign format / shape / strides arrays handed to consumers."
  (buffer nil :read-only t)
  (format (cffi:null-pointer) :read-only t)
  (shape (cffi:null-pointer) :read-only t)
  (strides (cffi:null-pointer) :read-only t)
  (ndim 1 :read-only t)
  (views 0))

(defun %ssize-array (list)
  (let ((array (cffi:foreign-alloc :ssize :count (max 1 (length list)))))
    (loop for x in list for i from 0 do (setf (cffi:mem-aref array :ssize i) x))
    array))

(defun %make-export (header shape)
  (let ((itemsize (stack-buffer:element-size (stack-buffer:buffer-element-type header))))
    (%make-buffer-export
     :buffer header
     :format (cffi:foreign-string-alloc
              (cdr (assoc (stack-buffer:buffer-element-type header) *element-formats*)))
     :shape (%ssize-array shape)
     :strides (%ssize-array (%c-strides shape itemsize))
     :ndim (length shape))))

(defmethod %handle-released ((export buffer-export))
  ;; The exporter is gone, so are all its views: free what consumers saw.
  (stack-buffer:release (buffer-export-buffer export))
  (cffi:foreign-free (buffer-export-format export))
  (cffi:foreign-free (buffer-export-shape export))
  (cffi:foreign-free (buffer-export-strides export)))

(defun %fill-buffer-view (export self view flags)
  "bf_getbuffer for a lisp.Buffer: fill VIEW. Under the GIL."
  (let* ((buffer (buffer-export-buffer export))
         (read-only (stack-buffer:buffer-read-only-p buffer))
         (ndim (buffer-export-ndim export)))
    (when (stack-buffer:buffer-released-p buffer)
      (%python-raise :buffer-error "the Lisp buffer was released"))
    (when (and read-only (logtest flags +pybuf-writable+))
      (%python-raise :buffer-error "the Lisp buffer is read-only"))
    (when (and (> ndim 1) (logtest flags #x0040) (not (logtest flags #x0080)))
      (%python-raise :buffer-error "the Lisp buffer is C-ordered, not Fortran-ordered"))
    (cffi:with-foreign-slots ((buf obj len itemsize readonly ndim format shape strides suboffsets internal)
                              view (:struct py-buffer))
      (let ((nd (logtest flags +pybuf-nd+)))
        (setf buf (stack-buffer:buffer-pointer buffer)
              len (stack-buffer:buffer-byte-length buffer)
              itemsize (stack-buffer:element-size (stack-buffer:buffer-element-type buffer))
              readonly (if read-only 1 0)
              ndim (if nd (buffer-export-ndim export) 1)
              format (if (logtest flags +pybuf-format+) (buffer-export-format export) (cffi:null-pointer))
              shape (if nd (buffer-export-shape export) (cffi:null-pointer))
              strides (if (= +pybuf-strides+ (logand flags +pybuf-strides+))
                          (buffer-export-strides export)
                          (cffi:null-pointer))
              suboffsets (cffi:null-pointer)
              internal (cffi:null-pointer)))
      (%py-incref self)
      (setf obj self))
    (incf (buffer-export-views export))))

(defun %note-buffer-view-released (export)
  (decf (buffer-export-views export)))

(defun py-memoryview (buffer &key shape)
  "A Python memoryview (a PYTHON-OBJECT) over BUFFER's memory, no copy: format
and itemsize from the element type, SHAPE (a list, default PY-BUFFER-SHAPE or
the length) in C order. BUFFER must be :STATIC or :FOREIGN; :LISP signals
PYTHON-BUFFER-MOVABLE (restart COPY-BUFFER). The memory stays alive while
Python holds the memoryview or anything made from it (numpy arrays …), even
after BUFFER is released on the Lisp side. A read-only BUFFER gives a
read-only memoryview."
  (let ((source buffer) (owned nil))
    (when (eq (stack-buffer:buffer-kind buffer) :lisp)
      (restart-case (error 'python-buffer-movable :buffer buffer)
        (copy-buffer ()
          :report "Export a :static copy (writes are no longer shared)."
          (setf source (stack-buffer:buffer-copy buffer :kind :static)
                owned t))))
    (let* ((n (stack-buffer:buffer-length source))
           (shape (or shape (py-buffer-shape buffer))))
      (unless (and (every (lambda (d) (typep d '(integer 0))) shape) (= n (reduce #'* shape)))
        (when owned (stack-buffer:release source))
        (error 'python-buffer-shape-mismatch :shape shape :length n))
      (let ((export (%make-export (if owned source (stack-buffer:buffer-slice source 0)) shape)))
        (with-python
          (%with-ref (exporter (%new-proxy export *buffer-proxy-type*))
            (wrap-pointer (%check-new (%py-memoryview-from-object exporter)))))))))
