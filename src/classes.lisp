(in-package #:python-backend-cffi)

;;; Python classes from Lisp: PY-MAKE-CLASS (types.new_class with Lisp
;;; callables as methods), DEFINE-PYTHON-CLASS (sugar, made when Python runs),
;;; PY-SUPER. The method wrappers are plain Python functions (lisp.interop
;;; make_class), so they bind: self arrives as the first argument.

(defun %method-entry (spec)
  "SPEC = (name callable &key kind setter) → the tuple make_class reads."
  (destructuring-bind (name callable &key (kind :method) setter) spec
    (check-type kind (member :method :static :class :property :abstract))
    (vector (string name) callable (functionp callable)
            (string-downcase (symbol-name kind))
            setter (functionp setter))))

(defun %class-designator (class)
  "A class PYTHON-OBJECT for CLASS: a DEFINE-PYTHON-CLASS name (a symbol),
a Python name (\"abc.ABC\") or a PYTHON-OBJECT."
  (cond ((and (symbolp class) class) (find-python-class class))
        ((stringp class) (with-python (wrap-pointer (%resolve-name class))))
        (t class)))

(defun py-make-class (name bases &key methods attributes doc metaclass (module "__main__"))
  "A new Python class NAME (a PYTHON-OBJECT), made by types.new_class, so
metaclasses of BASES (abc.ABC …) apply. BASES: class designators (Python
names such as \"abc.ABC\", PYTHON-OBJECTs, DEFINE-PYTHON-CLASS names); none
= object. METHODS: ((name callable &key kind setter) …); CALLABLE is a Lisp
function (wrapped: self first, then the arguments as for PY-FUNCTION) or any
Python object used as it is (a PY-ASYNC-FUNCTION result for an async def).
KIND: :METHOD (default), :STATIC, :CLASS (gets the class first), :PROPERTY
(CALLABLE = getter, SETTER = setter), :ABSTRACT (abc.abstractmethod).
__init__'s value is dropped; NIL from __eq__ and the other comparison /
__bool__ / __contains__ methods is False. ATTRIBUTES: a plist or alist of
class attributes (name → value). DOC: __doc__. MODULE: __module__."
  (let ((*convert* nil)
        (table (make-hash-table :test 'equal)))
    (if (and attributes (consp (first attributes)))
        (loop for (k . v) in attributes do (setf (gethash (string k) table) v))
        (loop for (k v) on attributes by #'cddr do (setf (gethash (string k) table) v)))
    (py-funcall (%interop "make_class") name
                (mapcar #'%class-designator bases)
                (mapcar #'%method-entry methods)
                table doc
                (and metaclass (%class-designator metaclass))
                module)))

(defun py-super (class self)
  "super(CLASS, SELF), a PYTHON-OBJECT: (py-method (py-super 'dog self)
\"__init__\" name). CLASS: a class designator (a DEFINE-PYTHON-CLASS symbol,
a Python name, a class object). Zero-argument super() can't work in Lisp
methods (no __class__ cell)."
  (let ((*convert* nil))
    (py-funcall "super" (%class-designator class) self)))

;;; DEFINE-PYTHON-CLASS

(defvar *python-classes* (make-hash-table :test 'eq) "symbol → (runtime . class).")

(defun find-python-class (name &optional (errorp t))
  "The class object DEFINE-PYTHON-CLASS NAME made in this interpreter."
  (let ((entry (gethash name *python-classes*)))
    (cond ((and entry (eq (car entry) (current-runtime))) (cdr entry))
          ((not errorp) nil)
          ((not (python-running-p)) (error 'python-not-running))
          (t (error 'python-class-undefined :name name)))))

(defun %python-identifier (symbol &key camel)
  "speak → \"speak\", get-name → \"get_name\"; CAMEL: my-dog → \"MyDog\"."
  (let ((parts (uiop:split-string (string-downcase (symbol-name symbol)) :separator "-")))
    (if camel
        (format nil "~{~:(~A~)~}" parts)
        (format nil "~{~A~^_~}" parts))))

(defun %method-name (name)
  (if (stringp name) name (%python-identifier name)))

(defun %class-option-form (item)
  "An item of DEFINE-PYTHON-CLASS's body → (:method form) or (option . value)."
  (let ((head (first item)))
    (case head
      ((:doc :module :metaclass :name) (cons head (second item)))
      (:attribute (list :attribute (%method-name (second item)) (third item)))
      (:value (list :method `(list ,(%method-name (second item)) ,(third item))))
      ((:static :class :abstract)
       (destructuring-bind (name lambda-list &body body) (rest item)
         (list :method `(list ,(%method-name name) (lambda ,lambda-list ,@body) :kind ,head))))
      (:property
       (destructuring-bind (name lambda-list &body body) (rest item)
         (list :method `(list ,(%method-name name) (lambda ,lambda-list ,@body) :kind :property))))
      (t
       (destructuring-bind (name lambda-list &body body) item
         (list :method `(list ,(%method-name name) (lambda ,lambda-list ,@body))))))))

(defmacro define-python-class (name (&rest bases) &body items)
  "Define the Python class NAME (a symbol; Python name my-dog → MyDog unless
(:name \"…\")) and the Lisp function NAME, its constructor. BASES: Python
names (\"abc.ABC\"), other DEFINE-PYTHON-CLASS names, or forms.
ITEMS:
  (method (self …) body…)            an instance method; method: a string or a
                                     symbol (get-name → get_name, __len__)
  (:static | :class | :abstract | :property  method (…) body…)
  (:value method form)               FORM's value as it is (a PY-ASYNC-FUNCTION)
  (:attribute name form)  (:doc \"…\")  (:module \"…\")  (:metaclass form)  (:name \"…\")
The class is made when Python runs: at load if it runs, else at
START-PYTHON. FIND-PYTHON-CLASS gives it; PY-SUPER takes NAME."
  (let* ((parsed (mapcar #'%class-option-form items))
         (option (lambda (key) (cdr (assoc key parsed))))
         (methods (loop for p in parsed when (eq (car p) :method) collect (second p)))
         (attributes (loop for p in parsed when (eq (car p) :attribute)
                           collect `(cons ,(second p) ,(third p))))
         (python-name (or (funcall option :name) (%python-identifier name :camel t))))
    `(progn
       (defun ,name (&rest arguments)
         ,(format nil "A new instance of the Python class ~A (DEFINE-PYTHON-CLASS)." python-name)
         (apply #'py-call (find-python-class ',name) arguments))
       (call-when-python-runs
        '(:python-class ,name)
        (lambda ()
          (setf (gethash ',name *python-classes*)
                (cons (current-runtime)
                      (py-make-class ,python-name
                                     (list ,@(mapcar (lambda (b) (if (symbolp b) `',b b)) bases))
                                     :methods (list ,@methods)
                                     :attributes (list ,@attributes)
                                     :doc ,(funcall option :doc)
                                     :metaclass ,(funcall option :metaclass)
                                     :module ,(or (funcall option :module) "__main__"))))))
       ',name)))
