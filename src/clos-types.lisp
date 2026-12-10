(in-package #:python-backend-cffi)

;;; CLOS classes as Python types (opt in): PY-EXPORT-CLASS.
;;; - One Python type per exported class, a subtype of lisp.Object (instances
;;;   are proxies: handle, identity, repr as before).
;;; - Bases: the nearest exported classes in the class precedence list, else
;;;   lisp.Object. C3 refuses: PYTHON-TYPE-MRO-CONFLICT.
;;; - Slots: looked up at access time, through the slot's reader / writer when
;;;   it has one (callbacks.lisp calls %EXPORTED-GETATTR / %EXPORTED-SETATTR).
;;; - Methods: generic functions, looked up by name at each call.
;;; - T(**kw) → MAKE-INSTANCE with :KW initargs.
;;; - Python subclasses: the instance is the CLOS object in Lisp; while Python
;;;   holds it, it goes back to Python as the same Python object (a weakref).

(define-condition python-type-mro-conflict (python-backend-error)
  ((class :initarg :class :reader python-type-mro-conflict-class)
   (bases :initarg :bases :reader python-type-mro-conflict-bases)
   (cause :initarg :cause :initform nil :reader python-type-mro-conflict-cause))
  (:documentation "PY-EXPORT-CLASS: Python's MRO (C3) refuses the bases the
class precedence list gives.")
  (:report (lambda (c s)
             (format s "Python cannot order the bases ~{~S~^, ~} of the exported class ~S (MRO).~@[~%~A~]"
                     (python-type-mro-conflict-bases c) (python-type-mro-conflict-class c)
                     (let ((cause (python-type-mro-conflict-cause c)))
                       (and cause (python-error-message cause)))))))

(defstruct (type-export (:conc-name %export-) (:copier nil))
  (name nil :type symbol :read-only t)  ; the class name
  python-name module methods slots doc
  (type nil)                            ; PYTHON-OBJECT, made in RUNTIME
  (runtime nil))

(defvar *type-exports* (%make-shared-hash-table :test 'eq) "class name → TYPE-EXPORT.")
(defvar *type-exports-lock* (bt2:make-recursive-lock :name "python type exports"))
(defvar *python-wrappers* (%make-shared-hash-table :test 'eq :weakness :key)
  "CLOS object → weakref (PYTHON-OBJECT) to its Python-subclass instance.")

(defun %class-export (class)
  "CLASS's own export, or NIL."
  (let ((export (gethash (class-name class) *type-exports*)))
    (and export (eq (find-class (class-name class) nil) class) export)))

(defun %export-for-class (class)
  "The export of the most specific exported class in CLASS's precedence list."
  (when (plusp (hash-table-count *type-exports*))
    (unless (c2mop:class-finalized-p class)
      (c2mop:finalize-inheritance class))
    (some #'%class-export (c2mop:class-precedence-list class))))

(defun %object-export (object)
  (and (typep object 'standard-object)
       (not (typep object 'function))
       (%export-for-class (class-of object))))

(defun %built-type (export)
  "EXPORT's type in this interpreter, or NIL."
  (and (%export-type export) (eq (%export-runtime export) (current-runtime))
       (%export-type export)))

;;; Python helpers, once per interpreter

(defparameter *clos-types-source* "
import sys, types

def install(module, name, cls):
    m = sys.modules.get(module)
    if m is None:
        m = types.ModuleType(module)
        sys.modules[module] = m
        parent, _, child = module.rpartition('.')
        if parent in sys.modules:
            setattr(sys.modules[parent], child, m)
    setattr(m, name, cls)

def set_bases(cls, bases):
    bases = tuple(bases)
    if cls.__bases__ != bases:
        cls.__bases__ = bases
")

(defvar *clos-types-helpers* nil "(runtime . namespace dict).")

(defun %clos-helper (name)
  (let ((runtime (current-runtime))
        (*convert* nil))
    (unless runtime (error 'python-not-running))
    (bt2:with-recursive-lock-held (*type-exports-lock*)
      (unless (eq (car *clos-types-helpers*) runtime)
        (let ((namespace (py-eval "{}")))
          (py-exec *clos-types-source* :globals namespace)
          (setf *clos-types-helpers* (cons runtime namespace))))
      (py-call "dict.get" (cdr *clos-types-helpers*) name))))

;;; Slots

(defun %slot-python-name (slot-name)
  (substitute #\_ #\- (string-downcase (symbol-name slot-name))))

(defun %exported-slots (object export)
  "Slot names of OBJECT visible to Python under EXPORT, now."
  (let ((class (class-of object)))
    (unless (c2mop:class-finalized-p class)
      (c2mop:finalize-inheritance class))
    (let ((names (mapcar #'c2mop:slot-definition-name (c2mop:class-slots class)))
          (wanted (%export-slots export)))
      (if (eq wanted t) names (intersection names wanted)))))

(defun %exported-slot (object export name)
  (unless (and (> (length name) 1) (string= "__" name :end2 2))
    (let ((wanted (substitute #\- #\_ name)))
      (find-if (lambda (slot) (string-equal wanted (symbol-name slot)))
               (%exported-slots object export)))))

(defun %slot-accessor (class slot kind)
  "A reader (KIND :READERS) or writer name of SLOT in CLASS's direct slots, fbound."
  (dolist (c (c2mop:class-precedence-list class))
    (dolist (d (c2mop:class-direct-slots c))
      (when (eq (c2mop:slot-definition-name d) slot)
        (dolist (f (if (eq kind :readers)
                       (c2mop:slot-definition-readers d)
                       (c2mop:slot-definition-writers d)))
          (when (fboundp f) (return-from %slot-accessor (fdefinition f))))))))

(defun %read-exported-slot (object slot name)
  (let ((value (block read
                 (handler-bind ((unbound-slot
                                  (lambda (c)
                                    (when (and (eq (unbound-slot-instance c) object)
                                               (eq (cell-error-name c) slot))
                                      (return-from read '%unbound)))))
                   (let ((reader (%slot-accessor (class-of object) slot :readers)))
                     (with-gil-released
                       (if reader (funcall reader object) (slot-value object slot))))))))
    (if (eq value '%unbound)
        (%python-raise :attribute-error (format nil "slot ~A is unbound" name))
        value)))

(defun %exported-getattr (object export name self name-pointer)
  "tp_getattro of an exported type: a slot, else the generic lookup."
  (let ((slot (%exported-slot object export name)))
    (if slot
        (lisp-to-python (%read-exported-slot object slot name))
        (%py-object-generic-get-attr self name-pointer))))

(defun %exported-setattr (object export name self name-pointer value)
  "tp_setattro of an exported type. VALUE NULL: delete."
  (let ((slot (%exported-slot object export name)))
    (cond ((null slot)
           (%check-status (%py-object-generic-set-attr self name-pointer value)))
          ((cffi:null-pointer-p value) (slot-makunbound object slot))
          (t (let ((v (python-to-lisp value))
                   (writer (%slot-accessor (class-of object) slot :writers)))
               (with-gil-released
                 (if writer (funcall writer v object) (setf (slot-value object slot) v))))))
    0))

;;; Lisp → Python

(defun %live-wrapper (object)
  "New reference to OBJECT's live Python-subclass instance, or NIL. Under the GIL."
  (let ((ref (%weak-gethash object *python-wrappers*)))
    (when ref
      (let ((pointer (with-object-pointer (r ref) (%call r '() '()))))
        (if (cffi:pointer-eq pointer (%py-get-constant-borrowed +py-constant-none+))
            (progn (%py-decref pointer)
                   (%weak-remhash object *python-wrappers*)
                   nil)
            pointer)))))

(defmethod lisp-to-python ((value standard-object))
  (let* ((export (and (plusp (hash-table-count *type-exports*))
                      (%export-for-class (class-of value))))
         (type (and export (%built-type export))))
    (if type
        (or (and (plusp (hash-table-count *python-wrappers*)) (%live-wrapper value))
            (with-object-pointer (pointer type) (%new-proxy value pointer)))
        (call-next-method))))

;;; Building the types

(defun %lisp-object-type ()
  (with-python (%py-incref *proxy-type*) (wrap-pointer *proxy-type*)))

(defun %exported-ancestors (class)
  "Nearest exported classes above CLASS, in precedence order."
  (let ((exported (remove-if-not #'%class-export (rest (c2mop:class-precedence-list class)))))
    (remove-if (lambda (c)
                 (some (lambda (d) (and (not (eq c d)) (member c (c2mop:class-precedence-list d))))
                       exported))
               exported)))

(defun %python-bases (class)
  (or (mapcar (lambda (c) (%ensure-type (%class-export c))) (%exported-ancestors class))
      (list (%lisp-object-type))))

(defun %initargs (class arguments)
  (multiple-value-bind (positional keywords) (%split-arguments arguments)
    (when (plusp (length positional))
      (%python-raise :type-error
                     (format nil "~A() takes keyword arguments only (initargs)"
                             (%python-identifier (class-name class) :camel t))))
    keywords))

(defstruct (%new-reference (:constructor %new-reference (pointer)) (:copier nil))
  "A new reference a callback hands to Python as it is (no wrapper left behind)."
  pointer)

(defmethod lisp-to-python ((value %new-reference))
  (shiftf (%new-reference-pointer value) nil))

(defun %type-new (cls &rest arguments)
  "__new__(cls, **initargs): MAKE-INSTANCE, as a proxy of type CLS."
  (let* ((class (py-attr cls "__lisp_class__"))
         (export (%class-export class))
         (object (apply #'make-instance class (%initargs class arguments))))
    (with-python
      (with-object-pointer (pointer cls)
        (let ((instance (%new-proxy object pointer)))
          ;; A Python subclass: a weakref, for the way back.
          (unless (and export (%built-type export)
                       (cffi:pointer-eq pointer (python-object-pointer (%built-type export))))
            (let ((ref (%py-weakref-new-ref instance (cffi:null-pointer))))
              (if (cffi:null-pointer-p ref)
                  (progn (%py-err-clear) (%weak-remhash object *python-wrappers*))
                  (setf (%weak-gethash object *python-wrappers*) (wrap-pointer ref)))))
          (%new-reference instance))))))

(defun %type-init (self &rest arguments)
  (declare (ignore self arguments))
  nil)

(defun %type-dir (self)
  (let ((export (%object-export self)))
    (sort (remove-duplicates
           (append (and export (mapcar #'%slot-python-name (%exported-slots self export)))
                   (py-call "object.__dir__" self))
           :test #'equal)
          #'string<)))

(defun %method-spec (spec)
  "SPEC: a generic function name, or (python-name function-name &key kind)."
  (destructuring-bind (name function &key (kind :method))
      (if (consp spec) spec (list spec spec))
    (check-type kind (member :method :property))
    (list (if (stringp name) name (%python-identifier name))
          (lambda (self &rest arguments) (apply (fdefinition function) self arguments))
          :kind kind)))

(defun %build-type (export)
  (let* ((class (find-class (%export-name export)))
         (bases (progn (unless (c2mop:class-finalized-p class)
                         (c2mop:finalize-inheritance class))
                       (%python-bases class)))
         (type (handler-case
                   (progn
                    (setf *proxy-subtypes-p* t)
                    (py-make-class (%export-python-name export) bases
                                  :methods (list* (list "__new__" #'%type-new :kind :static)
                                                  (list "__init__" #'%type-init)
                                                  (list "__dir__" #'%type-dir)
                                                  (mapcar #'%method-spec (%export-methods export)))
                                  :attributes (list "__slots__" (vector) "__lisp_class__" class)
                                  :doc (or (%export-doc export) (documentation class 'type))
                                  :module (%export-module export)))
                 (python-error (e)
                   (if (and (equal (python-error-type-name e) "TypeError")
                            (search "MRO" (python-error-message e)))
                       (error 'python-type-mro-conflict
                              :class (%export-name export)
                              :bases (mapcar #'class-name (%exported-ancestors class))
                              :cause e)
                       (error e))))))
    (setf (%export-type export) type
          (%export-runtime export) (current-runtime))
    (py-funcall (%clos-helper "install") (%export-module export) (%export-python-name export) type)
    (%watch-class class)
    type))

(defun %ensure-type (export)
  (bt2:with-recursive-lock-held (*type-exports-lock*)
    (or (%built-type export) (%build-type export))))

(defun %refresh-bases ()
  "Bases of every built type again, from the class precedence lists now."
  (when (python-running-p)
    (bt2:with-recursive-lock-held (*type-exports-lock*)
      (loop for export being the hash-values of *type-exports*
            for type = (%built-type export)
            for class = (find-class (%export-name export) nil)
            when (and type class)
              do (handler-case
                     (progn
                       (unless (c2mop:class-finalized-p class)
                         (c2mop:finalize-inheritance class))
                       (%watch-class class)
                       (py-funcall (%clos-helper "set_bases") type (%python-bases class)))
                   (error (e)
                     (warn "Python bases of ~S not updated: ~A" (%export-name export) e)))))))

;;; Redefinition: a defclass on a class in an exported precedence list
;;; refreshes the bases, at the next call into Python (*TYPE-BASES-STALE*):
;;; ECL calls UPDATE-DEPENDENT before the class is reinitialized all the way
;;; (stale precedence list, slots not yet made). Slots and methods are read at
;;; each access anyway.

(defclass %type-export-watcher () ())
(defvar *type-export-watcher* (make-instance '%type-export-watcher))

(defmethod c2mop:update-dependent (class (watcher %type-export-watcher) &rest initargs)
  (declare (ignore class initargs))
  (setf *type-bases-stale* t))

(defun %refresh-stale-bases ()
  "Called by every call into Python while *TYPE-BASES-STALE*."
  (setf *type-bases-stale* nil)
  (%refresh-bases))

(defun %watch-class (class)
  (dolist (c (c2mop:class-precedence-list class))
    (unless (member c (list (find-class 'standard-object) (find-class t)))
      (unless (block found
                (c2mop:map-dependents c (lambda (d)
                                           (when (eq d *type-export-watcher*)
                                             (return-from found t))))
                nil)
        (c2mop:add-dependent c *type-export-watcher*)))))

;;; API

(defun py-export-class (class &key name (module "lisp.types") methods (slots t) doc)
  "Make the standard class CLASS (a symbol or class) a Python type NAME
(default point → Point, my-point → MyPoint) in MODULE (default lisp.types,
made when missing; also its __module__). Instances of CLASS and its
subclasses then cross as instances of that type, a subtype of lisp.Object.
- isinstance / issubclass: bases are the nearest exported classes in the
  class precedence list (else lisp.Object). C3 refuses:
  PYTHON-TYPE-MRO-CONFLICT.
- SLOTS: T (all) or slot names, as attributes (x-pos → x_pos), read and
  written through the slot's reader / writer when there is one, at access
  time; unbound → AttributeError; del → SLOT-MAKUNBOUND.
- METHODS: generic function names (area → area) or (python-name gf &key
  kind), KIND :METHOD (default) or :PROPERTY; self is the first argument.
- T(**kw): MAKE-INSTANCE with :KW initargs (max_size → :MAX-SIZE).
- repr / str: PRINT-OBJECT; == and hash: identity (EQ).
- Python subclasses: in Lisp the instance is the CLOS object; while Python
  holds it, it goes back as the same Python object.
DOC: __doc__ (default: the class documentation). Made when Python runs: now
if it runs, else at START-PYTHON. FIND-PYTHON-TYPE gives the type. → CLASS's name."
  (check-type slots (or (eql t) list))
  (let* ((class-name (if (symbolp class) class (class-name class)))
         (export (make-type-export :name class-name
                                   :python-name (or name (%python-identifier class-name :camel t))
                                   :module module
                                   :methods methods
                                   :slots slots
                                   :doc doc)))
    (setf (gethash class-name *type-exports*) export)
    (call-when-python-runs
     (list :python-type class-name)
     (lambda ()
       (when (eq (gethash class-name *type-exports*) export)
         (let ((class (find-class class-name)))
           (unless (typep class 'standard-class)
             (remhash class-name *type-exports*)
             (error 'type-error :datum class :expected-type 'standard-class)))
         (handler-bind ((error (lambda (e)
                                 (declare (ignore e))
                                 (when (eq (gethash class-name *type-exports*) export)
                                   (remhash class-name *type-exports*)))))
           (%ensure-type export))
         (%refresh-bases))))
    class-name))

(defun find-python-type (class &optional (errorp t))
  "The Python type PY-EXPORT-CLASS made for CLASS (a symbol or class) in this
interpreter, a PYTHON-OBJECT."
  (let* ((name (if (symbolp class) class (class-name class)))
         (export (gethash name *type-exports*))
         (type (and export (%built-type export))))
    (cond (type type)
          ((not errorp) nil)
          ((not (python-running-p)) (error 'python-not-running))
          (t (error 'python-class-undefined :name name)))))
