(in-package #:python-backend-cffi)

;;; Python calls Lisp. A Lisp function becomes a builtin-function object
;;; (PyCFunction_NewEx) whose self is a lisp.Function proxy of the function;
;;; ONE callback, %LISP-FUNCTION-CALL, serves them all. Other Lisp objects
;;; become lisp.Object proxies (PyType_FromSpec, handle in the type data).
;;; Every slot runs behind the boundary of gil.lisp.

;;; Arguments

(defun %python-keyword (name)
  "\"max_size\" → :MAX-SIZE."
  (intern (string-upcase (substitute #\- #\_ name)) :keyword))

(defun %callback-arguments (args kwargs)
  "Python *args tuple and **kwargs dict (or NULL) → a Lisp argument list."
  (nconc (coerce (%tuple-to-lisp args) 'list)
         (unless (cffi:null-pointer-p kwargs)
           (let ((table (%dict-to-lisp kwargs))
                 (plist '()))
             (maphash (lambda (k v) (push (%python-keyword k) plist) (push v plist)) table)
             (nreverse plist)))))

(defun %call-lisp (function args kwargs)
  "FUNCTION applied to the converted arguments, without the GIL; new reference."
  (let* ((arguments (%callback-arguments args kwargs))
         (result (with-gil-released (apply function arguments))))
    (lisp-to-python result)))

;;; The callable dispatcher. self: the lisp.Function proxy.
(define-python-callback %lisp-function-call :pointer ((self :pointer) (args :pointer) (kwargs :pointer))
  (%call-lisp (%proxy-object self) args kwargs))

;;; PyMethodDefs live as long as the image (a PyCFunction keeps a pointer).
;;; One per (name . doc): bounded by the distinct names used.
(defvar *method-defs* (make-hash-table :test 'equal))
(defvar *method-defs-lock* (bt2:make-lock :name "python method defs"))

(defun %method-def (function-name function-doc)
  (bt2:with-lock-held (*method-defs-lock*)
    (let ((key (cons function-name function-doc)))
      (or (gethash key *method-defs*)
          (let ((def (cffi:foreign-alloc '(:struct py-method-def))))
            (cffi:with-foreign-slots ((name meth flags doc) def (:struct py-method-def))
              (setf name (cffi:foreign-string-alloc (car key) :encoding :utf-8)
                    meth (cffi:callback %lisp-function-call)
                    flags +meth-varargs-keywords+
                    doc (if (cdr key)
                            (cffi:foreign-string-alloc (cdr key) :encoding :utf-8)
                            (cffi:null-pointer))))
            (setf (gethash key *method-defs*) def))))))

(defun %default-function-name (function)
  (let ((name (sb-kernel:%fun-name function)))
    (if (and name (symbolp name))
        (substitute #\_ #\- (string-downcase (symbol-name name)))
        "lambda")))

(defun %new-callable (function &key name doc)
  "New reference to a Python callable that calls FUNCTION. Under the GIL."
  (let ((self (%new-proxy function *function-proxy-type*)))
    (unwind-protect
         (%check-new (%py-cfunction-new-ex
                      (%method-def (or name (%default-function-name function))
                                   (or doc (documentation function 'function)))
                      self (cffi:null-pointer)))
      (%py-decref self))))

(defmethod lisp-to-python ((value function))
  (%new-callable value))

(defun py-function (function &key name doc)
  "A Python callable (a PYTHON-OBJECT) calling FUNCTION with the converted
positional arguments, then keyword arguments as :NAME value (max_size →
:MAX-SIZE); its value goes back converted. NAME / DOC: __name__ / __doc__
(default: from FUNCTION). Passing a function as an argument does this too."
  (with-python (wrap-pointer (%new-callable function :name name :doc doc))))

(defun py-proxy (object)
  "OBJECT as a lisp.Object proxy (a PYTHON-OBJECT), even when it has a Python
counterpart: a list or hash table stays shared, not copied."
  (with-python (wrap-pointer (%new-proxy object))))

;;; Exceptions out of a callback

(defun %exception-cell (type)
  (cffi:mem-ref (ecase type
                  (:type-error (%py-exc-type-error-cell))
                  (:key-error (%py-exc-key-error-cell))
                  (:index-error (%py-exc-index-error-cell))
                  (:attribute-error (%py-exc-attribute-error-cell)))
                :pointer))

(defun %condition-text (condition)
  (handler-case (princ-to-string condition)
    (serious-condition ()
      (format nil "#<~S (unprintable)>" (type-of condition)))))

(defun %raise-lisp-exception (class message payload)
  (let ((exception (%call class (list message payload) '())))
    (%py-err-set-raised-exception exception)))

(defun %raise-outcome (outcome)
  (destructuring-bind (kind . datum) outcome
    (ecase kind
      (:error (%raise-lisp-exception *lisp-error-class* (%condition-text datum) datum))
      (:exit (%raise-lisp-exception *lisp-unwind-class* "Lisp non-local exit" datum))
      (:python
       (let ((exception (and (typep datum 'python-error) (python-error-exception datum))))
         (when exception
           (%py-err-set-raised-exception (lisp-to-python exception)))))
      (:raise
       (let ((cell (%exception-cell (%python-raise-type datum))))
         (if (eq (%python-raise-type datum) :key-error)
             (let ((key (lisp-to-python (%python-raise-value datum))))
               (%py-err-set-object cell key)
               (%py-decref key))
             (%py-err-set-string cell (%python-raise-message datum))))))))

(defun %set-callback-exception (outcome)
  "Set the Python exception for OUTCOME; fall back to SystemError. Under the GIL."
  (let ((done (catch '%python-failure
                (handler-case (progn (%raise-outcome outcome) :done)
                  (serious-condition () nil)))))
    (unless (and (eq done :done) (not (cffi:null-pointer-p (%py-err-occurred))))
      (%py-err-set-string (cffi:mem-ref (%py-exc-system-error-cell) :pointer)
                          "a Lisp callback failed and its error could not be reported"))))

;;; Proxy slots

(defun %string-to-python (string)
  (lisp-to-python string))

(defun %object-slot (object name)
  "The slot of OBJECT (standard or structure object) named NAME in snake_case, or NIL."
  (when (and (typep object '(or standard-object structure-object))
             (not (and (> (length name) 1) (string= "__" name :end2 2))))
    (let ((class (class-of object))
          (wanted (substitute #\- #\_ name)))
      (unless (sb-mop:class-finalized-p class)
        (sb-mop:finalize-inheritance class))
      (find-if (lambda (slot) (string-equal wanted (symbol-name slot)))
               (mapcar #'sb-mop:slot-definition-name (sb-mop:class-slots class))))))

(defun %no-attribute (object name)
  (%python-raise :attribute-error
                 (format nil "Lisp ~(~S~) has no slot ~A" (type-of object) name)))

(define-python-callback %proxy-getattro :pointer ((self :pointer) (name :pointer))
  (let* ((object (%proxy-object self))
         (string (%utf8-string name))
         (slot (%object-slot object string)))
    (cond ((null slot) (%py-object-generic-get-attr self name))
          ((slot-boundp object slot) (lisp-to-python (slot-value object slot)))
          (t (%python-raise :attribute-error (format nil "slot ~A is unbound" string))))))

(define-python-callback %proxy-setattro :int ((self :pointer) (name :pointer) (value :pointer))
  (let* ((object (%proxy-object self))
         (string (%utf8-string name))
         (slot (%object-slot object string)))
    (cond ((null slot) (%no-attribute object string))
          ((cffi:null-pointer-p value) (slot-makunbound object slot))
          (t (setf (slot-value object slot) (python-to-lisp value))))
    0))

(defun %not-a-container (object what)
  (%python-raise :type-error (format nil "Lisp ~(~S~) has no ~A" (type-of object) what)))

(define-python-callback %proxy-length :ssize ((self :pointer))
  (let ((object (%proxy-object self)))
    (typecase object
      (sequence (length object))
      (hash-table (hash-table-count object))
      (t (%not-a-container object "len()")))))

(defun %sequence-index (object key)
  (let ((index (python-to-lisp key))
        (n (length object)))
    (unless (integerp index)
      (%python-raise :type-error "Lisp sequence indices must be integers"))
    (let ((i (if (minusp index) (+ n index) index)))
      (unless (< -1 i n)
        (%python-raise :index-error "Lisp sequence index out of range"))
      i)))

(define-python-callback %proxy-getitem :pointer ((self :pointer) (key :pointer))
  (let ((object (%proxy-object self)))
    (typecase object
      (sequence (lisp-to-python (elt object (%sequence-index object key))))
      (hash-table
       (let ((k (python-to-lisp key)))
         (multiple-value-bind (value found) (gethash k object)
           (if found
               (lisp-to-python value)
               (%python-raise :key-error "key not found" k)))))
      (t (%not-a-container object "items")))))

(define-python-callback %proxy-setitem :int ((self :pointer) (key :pointer) (value :pointer))
  (let ((object (%proxy-object self)))
    (typecase object
      (sequence
       (when (cffi:null-pointer-p value)
         (%python-raise :type-error "items of a Lisp sequence cannot be deleted"))
       (setf (elt object (%sequence-index object key)) (python-to-lisp value)))
      (hash-table
       (let ((k (python-to-lisp key)))
         (if (cffi:null-pointer-p value)
             (unless (remhash k object)
               (%python-raise :key-error "key not found" k))
             (setf (gethash k object) (python-to-lisp value)))))
      (t (%not-a-container object "items")))
    0))

(define-python-callback %proxy-iter :pointer ((self :pointer))
  ;; A snapshot: elements of a sequence, keys of a hash table.
  (let* ((object (%proxy-object self))
         (items (typecase object
                  (sequence (coerce object 'list))
                  (hash-table (loop for k being the hash-keys of object collect k))
                  (t (%not-a-container object "iteration"))))
         (list (lisp-to-python items)))
    (unwind-protect (%py-object-get-iter list)
      (%py-decref list))))

(define-python-callback %proxy-bool :int ((self :pointer))
  (let ((object (%proxy-object self)))
    (typecase object
      (sequence (if (zerop (length object)) 0 1))
      (hash-table (if (zerop (hash-table-count object)) 0 1))
      (t 1))))

(defun %print-string (object printer)
  (let ((*package* (find-package "CL-USER")))
    (funcall printer object)))

(define-python-callback %proxy-repr :pointer ((self :pointer))
  (%string-to-python (%print-string (%proxy-object self) #'prin1-to-string)))

(define-python-callback %proxy-str :pointer ((self :pointer))
  (%string-to-python (%print-string (%proxy-object self) #'princ-to-string)))

(define-python-callback %proxy-hash :ssize ((self :pointer))
  ;; One handle per object while proxied: equal proxies hash alike.
  (%proxy-handle self))

(define-python-callback %proxy-richcompare :pointer ((self :pointer) (other :pointer) (op :int))
  (let ((result (if (and (member op '(2 3)) (%proxy-pointer-p other))
                    (if (eq (eq (%proxy-object self) (%proxy-object other)) (= op 2))
                        +py-constant-true+
                        +py-constant-false+)
                    +py-constant-not-implemented+)))
    (%borrowed-constant result)))

(define-python-callback %proxy-call :pointer ((self :pointer) (args :pointer) (kwargs :pointer))
  (%call-lisp (%proxy-object self) args kwargs))

(cffi:defcallback %proxy-dealloc :void ((self :pointer))
  ;; No Python calls but freeing; nothing here signals in practice.
  (let ((id (%proxy-handle self)))
    (when (plusp id)
      (%release-handle id)))
  (let ((type (%py-object-type self)))
    (cffi:foreign-funcall-pointer (%py-type-get-slot type +py-tp-free+) () :pointer self :void)
    (%py-decref type)                   ; ours
    (%py-decref type)))                 ; the instance's

;;; Types

(defun %type-spec (type-name size type-flags slot-list)
  "A PyType_Spec (kept for the image's life). SLOT-LIST: ((id . pointer) …)."
  (let ((spec (cffi:foreign-alloc '(:struct py-type-spec)))
        (array (cffi:foreign-alloc '(:struct py-type-slot) :count (1+ (length slot-list)))))
    (loop for (id . pointer) in (append slot-list (list (cons 0 (cffi:null-pointer))))
          for i from 0
          do (cffi:with-foreign-slots ((slot pfunc) (cffi:mem-aptr array '(:struct py-type-slot) i)
                                       (:struct py-type-slot))
               (setf slot id pfunc pointer)))
    (cffi:with-foreign-slots ((name basicsize itemsize flags slots) spec (:struct py-type-spec))
      (setf name (cffi:foreign-string-alloc type-name) basicsize size itemsize 0
            flags type-flags slots array))
    spec))

(defun %make-proxy-types ()
  "Create lisp.Object and lisp.Function. Under the GIL."
  (let* ((flags (logior +py-tpflags-default+ +py-tpflags-disallow-instantiation+
                        +py-tpflags-immutabletype+))
         (base (%check-new
                (%py-type-from-spec-with-bases
                 (%type-spec "lisp.Object" (- 8) (logior flags +py-tpflags-basetype+)
                             (list (cons +py-tp-dealloc+ (cffi:callback %proxy-dealloc))
                                   (cons +py-tp-doc+ (cffi:foreign-string-alloc
                                                      "A Lisp object held by Python (a handle)."))
                                   (cons +py-tp-repr+ (cffi:callback %proxy-repr))
                                   (cons +py-tp-str+ (cffi:callback %proxy-str))
                                   (cons +py-tp-hash+ (cffi:callback %proxy-hash))
                                   (cons +py-tp-richcompare+ (cffi:callback %proxy-richcompare))
                                   (cons +py-tp-getattro+ (cffi:callback %proxy-getattro))
                                   (cons +py-tp-setattro+ (cffi:callback %proxy-setattro))
                                   (cons +py-mp-length+ (cffi:callback %proxy-length))
                                   (cons +py-mp-subscript+ (cffi:callback %proxy-getitem))
                                   (cons +py-mp-ass-subscript+ (cffi:callback %proxy-setitem))
                                   (cons +py-tp-iter+ (cffi:callback %proxy-iter))
                                   (cons +py-nb-bool+ (cffi:callback %proxy-bool))))
                 (cffi:null-pointer))))
         (callable (%check-new
                    (%py-type-from-spec-with-bases
                     (%type-spec "lisp.Function" 0 flags
                                 (list (cons +py-tp-call+ (cffi:callback %proxy-call))))
                     base))))
    (setf *proxy-type* base
          *function-proxy-type* callable)))
