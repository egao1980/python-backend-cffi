(in-package #:python-backend-cffi)

;;; Lisp <-> Python values. Exact builtin types convert; anything else
;;; (subclasses included) stays a PYTHON-OBJECT.
;;;
;;;   None <-> NIL (also :NONE)      bool <-> T / NIL (:TRUE, :FALSE)
;;;   int <-> integer (bignums)      float <-> double-float (others coerced)
;;;   complex <-> complex            str <-> string (character -> str)
;;;   bytes <-> (vector (unsigned-byte 8))
;;;   list <-> list                  tuple <-> vector
;;;   dict <-> EQUAL hash table      ratio -> fractions.Fraction
;;;   function -> callable (callbacks.lisp), back to the same function
;;;   anything else <-> lisp.Object proxy, back to the EQ object

(defvar *convert* t
  "NIL: calls return PYTHON-OBJECT wrappers, not Lisp values.")

(defgeneric lisp-to-python (value)
  (:documentation "A new reference to VALUE as a Python object. Under the GIL.
Values without a Python counterpart become lisp.Object proxies; functions
become callables."))

(defun %borrowed-constant (id)
  (let ((pointer (%py-get-constant-borrowed id)))
    (%py-incref pointer)
    pointer))

(defmethod lisp-to-python ((value t))
  (%new-proxy value))

(defmethod lisp-to-python ((value null))
  (%borrowed-constant +py-constant-none+))

(defmethod lisp-to-python ((value symbol))
  (case value
    ((t :true) (%borrowed-constant +py-constant-true+))
    (:false (%borrowed-constant +py-constant-false+))
    (:none (%borrowed-constant +py-constant-none+))
    (t (call-next-method))))

(defmethod lisp-to-python ((value python-object))
  (with-object-pointer (pointer value)
    (%py-incref pointer)
    pointer))

(defmethod lisp-to-python ((value integer))
  (if (typep value '(signed-byte 64))
      (%check-new (%py-long-from-long-long value))
      ;; Two's complement, little endian, one spare byte for the sign.
      (let ((n (1+ (ceiling (integer-length value) 8))))
        (cffi:with-foreign-object (buffer :uint8 n)
          (dotimes (i n)
            (setf (cffi:mem-aref buffer :uint8 i) (ldb (byte 8 (* 8 i)) value)))
          (%check-new (%py-long-from-native-bytes buffer n +native-bytes-little-endian+))))))

(defmethod lisp-to-python ((value float))
  (%check-new (%py-float-from-double (coerce value 'double-float))))

(defmethod lisp-to-python ((value ratio))
  (%call-designator "fractions.Fraction" (list (numerator value) (denominator value)) '()))

(defmethod lisp-to-python ((value complex))
  (%check-new (%py-complex-from-doubles (coerce (realpart value) 'double-float)
                                        (coerce (imagpart value) 'double-float))))

(defmethod lisp-to-python ((value string))
  (cffi:with-foreign-string ((data size) value :encoding :utf-8 :null-terminated-p nil)
    (%check-new (%py-unicode-from-string-and-size data size))))

(defmethod lisp-to-python ((value character))
  (lisp-to-python (string value)))

(defun %fill-sequence (container setter items)
  "Set each of ITEMS into the new CONTAINER (SETTER steals); CONTAINER is
dropped when a conversion fails."
  (let ((done nil)
        (i 0))
    (unwind-protect
         (progn
           (map nil (lambda (item)
                      (%check-status (funcall setter container i (lisp-to-python item)))
                      (incf i))
                items)
           (setf done t)
           container)
      (unless done
        (%py-decref container)))))

(defmethod lisp-to-python ((value vector))
  (if (equal (array-element-type value) (upgraded-array-element-type '(unsigned-byte 8)))
      (let ((n (length value)))
        (cffi:with-foreign-object (buffer :uint8 (max n 1))
          (dotimes (i n)
            (setf (cffi:mem-aref buffer :uint8 i) (aref value i)))
          (%check-new (%py-bytes-from-string-and-size buffer n))))
      (%fill-sequence (%check-new (%py-tuple-new (length value))) #'%py-tuple-set-item value)))

(defmethod lisp-to-python ((value cons))
  (%fill-sequence (%check-new (%py-list-new (length value))) #'%py-list-set-item value))

(defmethod lisp-to-python ((value hash-table))
  (let ((dict (%check-new (%py-dict-new)))
        (done nil))
    (unwind-protect
         (progn
           (maphash (lambda (k v)
                      (let ((key (lisp-to-python k)))
                        (unwind-protect
                             (let ((item (lisp-to-python v)))
                               (unwind-protect (%check-status (%py-dict-set-item dict key item))
                                 (%py-decref item)))
                          (%py-decref key))))
                    value)
           (setf done t)
           dict)
      (unless done
        (%py-decref dict)))))

;;; Python -> Lisp

(defun %bignum-to-lisp (pointer)
  (let ((n (%check-status (%py-long-as-native-bytes pointer (cffi:null-pointer) 0
                                                    +native-bytes-little-endian+))))
    (cffi:with-foreign-object (buffer :uint8 n)
      (%check-status (%py-long-as-native-bytes pointer buffer n +native-bytes-little-endian+))
      (let ((u 0))
        (dotimes (i n)
          (setf u (logior u (ash (cffi:mem-aref buffer :uint8 i) (* 8 i)))))
        (if (logbitp (1- (* 8 n)) u)
            (- u (ash 1 (* 8 n)))
            u)))))

(defun %long-to-lisp (pointer)
  (cffi:with-foreign-object (overflow :int)
    (let ((value (%py-long-as-long-long-and-overflow pointer overflow)))
      (cond ((not (zerop (cffi:mem-ref overflow :int))) (%bignum-to-lisp pointer))
            ((= value -1) (%check-error-indicator) value)
            (t value)))))

(defun %bytes-to-lisp (pointer)
  (cffi:with-foreign-objects ((data :pointer) (size :ssize))
    (%check-status (%py-bytes-as-string-and-size pointer data size))
    (let* ((n (cffi:mem-ref size :ssize))
           (source (cffi:mem-ref data :pointer))
           (vector (make-array n :element-type '(unsigned-byte 8))))
      (dotimes (i n vector)
        (setf (aref vector i) (cffi:mem-aref source :uint8 i))))))

(defun %list-to-lisp (pointer)
  (loop for i below (%check-status (%py-list-size pointer))
        collect (%consume (%check-new (%py-list-get-item-ref pointer i)) t)))

(defun %tuple-to-lisp (pointer)
  (let* ((n (%check-status (%py-tuple-size pointer)))
         (vector (make-array n)))
    (dotimes (i n vector)
      (setf (aref vector i) (python-to-lisp (%check-new (%py-tuple-get-item pointer i)))))))

(defun %dict-to-lisp (pointer)
  (let ((items (%check-new (%py-dict-items pointer)))
        (table (make-hash-table :test 'equal)))
    (unwind-protect
         (dotimes (i (%check-status (%py-list-size items)) table)
           (let ((pair (%check-new (%py-list-get-item-ref items i))))
             (unwind-protect
                  (setf (gethash (python-to-lisp (%py-tuple-get-item pair 0)) table)
                        (python-to-lisp (%py-tuple-get-item pair 1)))
               (%py-decref pair))))
      (%py-decref items))))

;;; NumPy scalars: checked only when numpy is already in sys.modules (never
;;; imported here, so the backend has no numpy dependency). The generic class
;;; is held once found; a scalar converts through its .item() Python result.

(defvar *numpy-generic-type* nil
  "Strong reference to numpy.generic once numpy is already imported, else NIL.
Cleared by STOP-PYTHON.")

(defun %numpy-generic-type ()
  "numpy.generic when numpy is already in sys.modules, else NIL. Never imports it."
  (or *numpy-generic-type*
      (let ((modules (%py-import-get-module-dict)))
        (unless (cffi:null-pointer-p modules)
          (cffi:with-foreign-object (result :pointer)
            (when (plusp (%check-status
                          (%py-dict-get-item-string-ref modules "numpy" result)))
              (let ((numpy (cffi:mem-ref result :pointer)))
                (unwind-protect
                     (let ((generic (%py-object-get-attr-string numpy "generic")))
                       (if (cffi:null-pointer-p generic)
                           (progn (%py-err-clear) nil)
                           (setf *numpy-generic-type* generic)))
                  (%py-decref numpy)))))))))

(defun %numpy-scalar-p (type pointer)
  (let ((generic (%numpy-generic-type)))
    (and generic
         (or (cffi:pointer-eq type generic)
             (let ((answer (%py-object-is-instance pointer generic)))
               (when (minusp answer)
                 (%raise-python-error))
               (= answer 1))))))

(defun %numpy-item-ref (pointer)
  "New reference to POINTER.item(); POINTER is a numpy.generic scalar."
  (let ((method (%py-object-get-attr-string pointer "item")))
    (if (cffi:null-pointer-p method)
        (%raise-python-error)
        (unwind-protect
             (let ((args (%check-new (%py-tuple-new 0))))
               (unwind-protect
                    (%check-new (%py-object-call method args (cffi:null-pointer)))
                 (%py-decref args)))
          (%py-decref method)))))

(defun python-to-lisp (pointer &optional (unbox-numpy t))
  "The borrowed reference POINTER as a Lisp value (see the table above), or a
new PYTHON-OBJECT. Under the GIL."
  (let ((type (%py-object-type pointer)))
    (%py-decref type)                   ; the object keeps its type alive
    (cond ((cffi:pointer-eq pointer (%py-get-constant-borrowed +py-constant-none+)) nil)
          ((cffi:pointer-eq type (%py-bool-type))
           (cffi:pointer-eq pointer (%py-get-constant-borrowed +py-constant-true+)))
          ((cffi:pointer-eq type (%py-long-type)) (%long-to-lisp pointer))
          ((cffi:pointer-eq type (%py-float-type))
           (let ((value (%py-float-as-double pointer)))
             (when (= value -1d0) (%check-error-indicator))
             value))
          ((cffi:pointer-eq type (%py-unicode-type)) (%utf8-string pointer))
          ((cffi:pointer-eq type (%py-complex-type))
           (complex (%py-complex-real-as-double pointer) (%py-complex-imag-as-double pointer)))
          ((cffi:pointer-eq type (%py-bytes-type)) (%bytes-to-lisp pointer))
          ((cffi:pointer-eq type (%py-list-type)) (%list-to-lisp pointer))
          ((cffi:pointer-eq type (%py-tuple-type)) (%tuple-to-lisp pointer))
          ((cffi:pointer-eq type (%py-dict-type)) (%dict-to-lisp pointer))
          ((%proxy-type-p type) (%proxy-object pointer))
          ((and (cffi:pointer-eq type (%py-cfunction-type))
                (let ((self (%py-cfunction-get-self pointer)))
                  (and (not (cffi:null-pointer-p self)) (%proxy-pointer-p self))))
           (%proxy-object (%py-cfunction-get-self pointer)))
          ;; .item() can itself return a NumPy scalar (longdouble, clongdouble).
          ;; Unbox once, then use the usual owned wrapper for non-builtins.
          ((and unbox-numpy (%numpy-scalar-p type pointer))
           (let ((result (%numpy-item-ref pointer)))
             (unwind-protect (python-to-lisp result nil)
               (%py-decref result))))
          (t (%py-incref pointer)
             (wrap-pointer pointer)))))

(defun %consume (pointer convert)
  "The new reference POINTER as a result: a Lisp value when CONVERT (reference
dropped), else a PYTHON-OBJECT (reference kept)."
  (if convert
      (unwind-protect (python-to-lisp pointer)
        (%py-decref pointer))
      (wrap-pointer pointer)))
