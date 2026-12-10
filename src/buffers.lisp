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
;;;
;;; WITH-PYTHON-VIEW: a scoped memoryview, also of :LISP buffers. The vector is
;;; pinned by the host (HOST-CALL-WITH-PINNED-VECTOR) for the body. At exit the memoryview is
;;; released and the exporter revoked (new exports raise BufferError). Exports
;;; still alive then (a numpy array) can't be revoked: a pin thread keeps the
;;; vector pinned until Python drops the last one (warning PYTHON-VIEW-ESCAPED).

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

(defvar *buffer-info* (%make-shared-hash-table :test 'eq :weakness :key)
  "Stack buffer → its PYTHON-BUFFER-INFO (PY-BUFFER's results only).")

(defun py-buffer-shape (buffer)
  "Dimensions of a PY-BUFFER view (a list), else (length)."
  (let ((info (%weak-gethash buffer *buffer-info*)))
    (if info (python-buffer-info-shape info) (list (stack-buffer:buffer-length buffer)))))

(defun py-buffer-strides (buffer)
  "Byte strides of a PY-BUFFER view (a list), else C-order strides."
  (let ((info (%weak-gethash buffer *buffer-info*)))
    (if info
        (python-buffer-info-strides info)
        (%c-strides (py-buffer-shape buffer)
                    (stack-buffer:element-size (stack-buffer:buffer-element-type buffer))))))

(defun py-buffer-format (buffer)
  "The exporter's struct format of a PY-BUFFER view, else the element type's."
  (let ((info (%weak-gethash buffer *buffer-info*)))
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
    (setf (%weak-gethash buffer *buffer-info*)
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
    (setf (%weak-gethash copy *buffer-info*)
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
  (keep nil :read-only t)               ; the Lisp vector under BUFFER, or NIL
  (format (cffi:null-pointer) :read-only t)
  (shape (cffi:null-pointer) :read-only t)
  (strides (cffi:null-pointer) :read-only t)
  (ndim 1 :read-only t)
  (views 0)
  ;; Views and revocation; free-threaded builds export from several threads.
  (lock (bt2:make-lock :name "lisp.Buffer views") :read-only t)
  (revoked nil)
  ;; Set while a pin thread holds the vector: notified when VIEWS reaches 0.
  (idle nil))

(defun %ssize-array (list)
  (let ((array (cffi:foreign-alloc :ssize :count (max 1 (length list)))))
    (loop for x in list for i from 0 do (setf (cffi:mem-aref array :ssize i) x))
    array))

(defun %make-export (header shape &optional keep)
  (let ((itemsize (stack-buffer:element-size (stack-buffer:buffer-element-type header))))
    (%make-buffer-export
     :buffer header
     :keep keep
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
    (when (buffer-export-revoked export)
      (%python-raise :buffer-error "the Lisp buffer's with-python-view scope has ended"))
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
      (setf obj self))))

(defun %fill-buffer-view-counted (export self view flags)
  "%FILL-BUFFER-VIEW and one more view, unless revoked meanwhile. Under the GIL."
  (bt2:with-lock-held ((buffer-export-lock export))
    (%fill-buffer-view export self view flags)
    (incf (buffer-export-views export))))

(defun %note-buffer-view-released (export)
  (bt2:with-lock-held ((buffer-export-lock export))
    (when (and (zerop (decf (buffer-export-views export))) (buffer-export-idle export))
      (bt2:condition-notify (buffer-export-idle export)))))

(defun py-memoryview (buffer &key shape)
  "A Python memoryview (a PYTHON-OBJECT) over BUFFER's memory, no copy: format
and itemsize from the element type, SHAPE (a list, default PY-BUFFER-SHAPE or
the length) in C order. BUFFER must be :STATIC or :FOREIGN; :LISP signals
PYTHON-BUFFER-MOVABLE (restart COPY-BUFFER; WITH-PYTHON-VIEW shares
them for a scope), unless the host has :STABLE-LISP-BUFFERS. The memory stays alive while
Python holds the memoryview or anything made from it (numpy arrays …), even
after BUFFER is released on the Lisp side. A read-only BUFFER gives a
read-only memoryview."
  (let ((source buffer) (owned nil) (keep nil))
    (when (eq (stack-buffer:buffer-kind buffer) :lisp)
      (if (host-capable-p :stable-lisp-buffers)
          (setf keep (stack-buffer:buffer-vector buffer)
                source (host-call-with-pinned-vector
                        *host* keep (lambda (pointer) (%lisp-buffer-header buffer pointer)))
                owned t)
          (setf source (%movable-copy buffer)
                owned t)))
    (let* ((n (stack-buffer:buffer-length source))
           (shape (or shape (py-buffer-shape buffer))))
      (unless (and (every (lambda (d) (typep d '(integer 0))) shape) (= n (reduce #'* shape)))
        (when owned (stack-buffer:release source))
        (error 'python-buffer-shape-mismatch :shape shape :length n))
      (values (%export-memoryview (if owned source (stack-buffer:buffer-slice source 0))
                                  shape keep)))))

(defun %export-memoryview (header shape &optional keep)
  "memoryview(lisp.Buffer) over HEADER (owned by the export from here; KEEP, a
Lisp vector under HEADER, stays reachable with it). → the memoryview, the
BUFFER-EXPORT."
  (let ((export (%make-export header shape keep)))
    (values (with-python
              (%with-ref (exporter (%new-proxy export *buffer-proxy-type*))
                (wrap-pointer (%check-new (%py-memoryview-from-object exporter)))))
            export)))

;;; Scoped views: WITH-PYTHON-VIEW

(defvar *view-pins* 0 "Vectors kept pinned by pin threads past their scope.")
(defvar *view-pins-lock* (bt2:make-lock :name "python view pins"))

(defun python-view-pins ()
  "How many :LISP vectors pin threads keep pinned, after their WITH-PYTHON-VIEW
scope ended while Python still held exports."
  (bt2:with-lock-held (*view-pins-lock*) *view-pins*))

(defun %hold-pin (export vector)
  "Start a thread that keeps VECTOR pinned until EXPORT has no views. Returns
once the thread holds the pin. Call while VECTOR is still pinned here."
  (let* ((lock (buffer-export-lock export))
         (idle (bt2:make-condition-variable :name "lisp.Buffer idle"))
         (ready-lock (bt2:make-lock :name "pin thread start"))
         (ready-cv (bt2:make-condition-variable :name "pin thread started"))
         (ready nil))
    (bt2:with-lock-held (lock)
      (setf (buffer-export-idle export) idle))
    (bt2:with-lock-held (*view-pins-lock*) (incf *view-pins*))
    (%make-thread
     (lambda ()
       (unwind-protect
            ;; Pinned for this thread's extent: the host pins it for every GC.
            (host-call-with-pinned-vector
             *host* vector
             (lambda (pointer)
               (declare (ignore pointer))
               (bt2:with-lock-held (ready-lock)
                 (setf ready t)
                 (bt2:condition-notify ready-cv))
               (bt2:with-lock-held (lock)
                 (loop until (zerop (buffer-export-views export))
                       do (bt2:condition-wait idle lock))
                 (setf (buffer-export-idle export) nil))))
         (bt2:with-lock-held (*view-pins-lock*) (decf *view-pins*))))
     :name "python view pin")
    (bt2:with-lock-held (ready-lock)
      (loop until ready do (bt2:condition-wait ready-cv ready-lock)))))

(defun %release-memoryview (memoryview)
  "memoryview.release(); a BufferError (exports made from it) is ignored."
  (when (and (python-running-p) (slot-value memoryview 'pointer))
    (handler-case (py-method memoryview "release")
      (python-error (e)
        (unless (equal (python-error-type-name e) "BufferError")
          (error e))))))

(defun %end-view (memoryview export buffer vector)
  "Close a WITH-PYTHON-VIEW scope. VECTOR (a pinned :LISP vector, or NIL)."
  (unwind-protect
       (unwind-protect (%release-memoryview memoryview)
         (py-release memoryview))
    (let ((views (bt2:with-lock-held ((buffer-export-lock export))
                   (setf (buffer-export-revoked export) t)
                   (buffer-export-views export))))
      (when (and vector (plusp views) (python-running-p))
        (%hold-pin export vector)
        (warn 'python-view-escaped :buffer buffer :views views)))))

(defun %call-with-view (function buffer header vector shape &optional keep)
  (let ((n (stack-buffer:buffer-length header)))
    (unless (and (every (lambda (d) (typep d '(integer 0))) shape) (= n (reduce #'* shape)))
      (stack-buffer:release header)
      (error 'python-buffer-shape-mismatch :shape shape :length n)))
  (multiple-value-bind (memoryview export) (%export-memoryview header shape keep)
    (unwind-protect (funcall function memoryview)
      (%end-view memoryview export buffer vector))))

(defun %lisp-buffer-header (buffer pointer)
  "A :FOREIGN header over BUFFER's elements, its vector's data at POINTER."
  (stack-buffer:wrap-foreign
   (cffi:inc-pointer pointer (* (stack-buffer:buffer-offset buffer)
                                (stack-buffer:element-size (stack-buffer:buffer-element-type buffer))))
   (stack-buffer:buffer-length buffer)
   :element-type (stack-buffer:buffer-element-type buffer)
   :read-only (stack-buffer:buffer-read-only-p buffer)
   :description "Lisp vector"))

(defun %movable-copy (buffer)
  "No way to share the :LISP BUFFER on this host: PYTHON-BUFFER-MOVABLE, restart
COPY-BUFFER → a :STATIC copy."
  (restart-case (error 'python-buffer-movable :buffer buffer)
    (copy-buffer ()
      :report "Export a :static copy (writes are no longer shared)."
      (stack-buffer:buffer-copy buffer :kind :static))))

(defun call-with-python-view (function buffer &key shape)
  "Call FUNCTION with a memoryview over BUFFER (any kind, :LISP included) and
return its values; see WITH-PYTHON-VIEW."
  (let ((shape (or shape (py-buffer-shape buffer))))
    (cond ((not (eq (stack-buffer:buffer-kind buffer) :lisp))
           (%call-with-view function buffer (stack-buffer:buffer-slice buffer 0) nil shape))
          ((host-capable-p :stable-lisp-buffers)
           ;; Never moves: no pin; the export keeps the vector reachable.
           (let ((vector (stack-buffer:buffer-vector buffer)))
             (host-call-with-pinned-vector
              *host* vector
              (lambda (pointer)
                (%call-with-view function buffer (%lisp-buffer-header buffer pointer)
                                 nil shape vector)))))
          ((host-capable-p :pinned-views)
           (let ((vector (stack-buffer:buffer-vector buffer)))
             (host-call-with-pinned-vector
              *host* vector
              (lambda (pointer)
                (%call-with-view function buffer (%lisp-buffer-header buffer pointer)
                                 vector shape vector)))))
          (t
           (let ((copy (%movable-copy buffer)))
             (%call-with-view function buffer copy nil shape))))))

(defmacro with-python-view ((var buffer &key shape) &body body)
  "Run BODY with VAR a memoryview (PYTHON-OBJECT) over BUFFER's memory, no copy.
BUFFER may be :LISP: its vector stays pinned for BODY, so a GC can't move it.
At exit the memoryview is released (Python then raises ValueError on it) and
new exports from it raise BufferError. Exports still alive at exit (a numpy
array made in BODY) keep a :LISP vector pinned until Python drops them, with a
PYTHON-VIEW-ESCAPED warning: the memory never moves under Python."
  `(call-with-python-view (lambda (,var) ,@body) ,buffer :shape ,shape))
