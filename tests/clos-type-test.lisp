(in-package #:python-backend-cffi/tests)

;;; CLOS classes as Python types (#17). The exports below run at load,
;;; before Python starts: they are made at START-PYTHON.

(defclass pct-shape ()
  ((label :initarg :label :accessor pct-label :initform "shape"))
  (:documentation "A shape, from Lisp."))

(defclass pct-point (pct-shape)
  ((x-pos :initarg :x :accessor pct-x)
   (y-pos :initarg :y :reader pct-y)
   (note :initarg :note)))

(defclass pct-point-3d (pct-point)              ; not exported: crosses as PctPoint
  ((z-pos :initarg :z :initform 0)))

(defclass pct-box ()
  ((visible :initarg :visible :initform 1)
   (hidden :initarg :hidden :initform 2)))

(defvar *pct-x-reads* 0)
(defmethod pct-x :before ((p pct-point)) (incf *pct-x-reads*))
(defmethod (setf pct-x) :before (value (p pct-point)) (check-type value real))

(defmethod print-object ((p pct-point) stream)
  (print-unreadable-object (p stream :type t)
    (format stream "~A ~A" (slot-value p 'x-pos) (slot-value p 'y-pos))))

(defgeneric pct-area (shape)
  (:method ((s pct-shape)) 0))
(defgeneric pct-norm (point)
  (:method ((p pct-point)) (sqrt (+ (expt (pct-x p) 2) (expt (pct-y p) 2)))))
(defgeneric pct-scaled (point factor)
  (:method ((p pct-point) factor)
    (make-instance 'pct-point :x (* factor (pct-x p)) :y (* factor (pct-y p)))))
(defun pct-less (a b) (< (pct-norm a) (pct-norm b)))

(py:py-export-class 'pct-point
                    :methods '(pct-norm pct-scaled ("__lt__" pct-less) (magnitude pct-norm :kind :property)))
(py:py-export-class 'pct-shape :methods '(pct-area))   ; after its subclass: bases follow
(py:py-export-class 'pct-box :name "Box" :module "pct_shapes" :slots '(visible))

(defun pct-point (x y) (make-instance 'pct-point :x x :y y))

(deftest clos-type-made-at-start
  (with-python-test
    (let ((point (py:find-python-type 'pct-point))
          (shape (py:find-python-type 'pct-shape)))
      (ok (typep point 'py:python-object))
      (ok (equal (py:py-attr point "__name__") "PctPoint") "point → PctPoint")
      (ok (equal (py:py-attr point "__module__") "lisp.types"))
      (ok (equal (py:py-attr shape "__doc__") "A shape, from Lisp.") "doc from the class")
      (ok (py:py-call "issubclass" point shape) "issubclass follows the CLOS precedence")
      (ok (py:py-call "issubclass" point (py:py-eval "__import__('lisp').Object" :raw t))
          "a subtype of lisp.Object")
      (ok (py:py-eval "__import__('lisp.types').types.PctPoint is __import__('lisp').types.PctPoint")
          "lisp.types module")
      (py:py-exec "from lisp.types import PctPoint as _pct_import_check")
      (ok (equal (py:py-eval "__import__('pct_shapes').Box.__name__") "Box") ":name and :module")
      (ok (eq (py:find-python-type 'pct-never-exported nil) nil))
      (ok (signals (py:find-python-type 'pct-never-exported) 'py:python-class-undefined)))))

(deftest clos-instance-crosses-as-its-type
  (with-python-test
    (let ((p (pct-point 3 4))
          (q (make-instance 'pct-point-3d :x 1 :y 2 :z 5)))
      (ok (equal (py:py-attr (py:py-call "type" p) "__name__") "PctPoint"))
      (ok (py:py-isinstance p (py:find-python-type 'pct-shape)) "isinstance of the base")
      (ok (py:py-isinstance p "lisp.Object"))
      (ok (equal (py:py-attr (py:py-call "type" q) "__name__") "PctPoint")
          "unexported subclass: nearest exported type")
      (ok (eql (py:py-attr q "z_pos") 5) "its own slots still show")
      (ok (let ((repr (py:py-repr p)))
            (and (eql 0 (search "#<" repr)) (search "PCT-POINT 3 4>" repr :test #'char-equal)))
          "repr from print-object")
      (ok (eq (py:py-call (py:py-eval "lambda a: a" :raw t) p) p) "back as the eq object")
      (ok (py:py-call (py:py-eval "lambda a, b: a == b and hash(a) == hash(b)" :raw t) p p)
          "== and hash by identity")
      (ok (not (py:py-call (py:py-eval "lambda a, b: a == b" :raw t) p (pct-point 3 4)))
          "another object is not ==")
      (ok (equal (py:py-attr (py:py-call "type" (py:py-proxy p)) "__name__") "Object")
          "py-proxy still gives a plain lisp.Object"))))

(deftest clos-type-slots-as-attributes
  (with-python-test
    (let ((p (pct-point 3 4))
          (reads *pct-x-reads*))
      (ok (eql (py:py-attr p "x_pos") 3) "x-pos → x_pos")
      (ok (> *pct-x-reads* reads) "read through the accessor")
      (ok (eql (py:py-attr p "y_pos") 4))
      (ok (equal (py:py-attr p "label") "shape") "inherited slot")
      (ok (not (py:py-call "hasattr" p "note")) "unbound slot: AttributeError")
      (setf (py:py-attr p "x_pos") 10)
      (ok (eql (slot-value p 'x-pos) 10) "write through the accessor")
      (ok (signals (setf (py:py-attr p "x_pos") "ten") 'type-error) "the writer's :before runs")
      (setf (py:py-attr p "note") "hi")
      (ok (equal (slot-value p 'note) "hi") "slot without accessors: slot-value")
      (py:py-exec "def pct_del_note(p):
    del p.note")
      (py:py-call "pct_del_note" p)
      (ok (not (slot-boundp p 'note)) "del → slot-makunbound")
      (ok (signals (setf (py:py-attr p "colour") 1) 'py:python-error) "no such slot: AttributeError")
      (ok (member "x_pos" (py:py-call "dir" p) :test #'equal) "dir() lists the slots")
      (let ((box (make-instance 'pct-box)))
        (ok (eql (py:py-attr box "visible") 1) ":slots lists the visible ones")
        (ok (not (py:py-call "hasattr" box "hidden")) "the others stay hidden")))))

(deftest clos-type-methods-and-constructor
  (with-python-test
    (let ((p (pct-point 3 4)))
      (ok (= (py:py-method p "pct_norm") 5) "generic function as a method")
      (ok (= (py:py-attr p "magnitude") 5) ":property")
      (let ((big (py:py-method p "pct_scaled" 2)))
        (ok (typep big 'pct-point) "a method's CLOS result comes back as the CLOS object")
        (ok (eql (pct-x big) 6)))
      (ok (eql (py:py-method p "pct_area") 0) "inherited method from PctShape")
      (let ((made (py:py-call (py:find-python-type 'pct-point) :x 1 :y 2)))
        (ok (typep made 'pct-point) "T(**kw) → make-instance")
        (ok (equal (list (pct-x made) (pct-y made) (pct-label made)) '(1 2 "shape"))))
      (ok (signals (py:py-call (py:find-python-type 'pct-point) 1 2) 'py:python-error)
          "positional arguments: TypeError")
      (ok (signals (py:py-call (py:find-python-type 'pct-point) :colour 1) 'error)
          "an unknown initarg: the Lisp error")
      ;; Redefining the generic function: the method follows.
      (defmethod pct-area ((s pct-point)) 42)
      (ok (eql (py:py-method p "pct_area") 42) "methods are looked up at call time"))))

(deftest clos-type-used-from-python
  (with-python-test
    (py:py-exec "from lisp.types import PctPoint, PctShape
def pct_as_dict(o, fields):
    return {f: getattr(o, f) for f in fields}
def pct_by_norm(points):
    return sorted(points, key=PctPoint.pct_norm)
def pct_sorted(points):
    return sorted(points)
def pct_make(n):
    return [PctPoint(x=i, y=-i, label='p%d' % i) for i in range(n)]
def pct_count_shapes(xs):
    return sum(1 for x in xs if isinstance(x, PctShape))")
    (let* ((a (pct-point 3 4)) (b (pct-point 1 1)) (c (pct-point 0 2))
           (table (py:py-call "pct_as_dict" a '("x_pos" "y_pos" "label"))))
      (ok (equal (list (gethash "x_pos" table) (gethash "y_pos" table) (gethash "label" table))
                 '(3 4 "shape"))
          "a dataclass-like function reads the attributes")
      (ok (equal (py:py-call "pct_by_norm" (list a b c)) (list b c a)) "sorted by a method")
      (ok (equal (py:py-call "pct_sorted" (list a b c)) (list b c a)) "__lt__ from a Lisp function")
      (let ((made (py:py-call "pct_make" 3)))
        (ok (every (lambda (p) (typep p 'pct-point)) made))
        (ok (equal (mapcar #'pct-label made) '("p0" "p1" "p2"))))
      (ok (eql (py:py-call "pct_count_shapes" (list a 1 "x" b)) 2)))))

;;; A Python subclass of an exported type. "Sensibly": in Lisp the instance is
;;; the CLOS object (TYPEP, accessors, generic functions see the Lisp side);
;;; while Python holds it, it goes back to Python as the same Python object
;;; (its own attributes and overrides); once Python drops it, the CLOS object
;;; goes back as the exported type.
(deftest clos-type-python-subclass
  (with-python-test
    (py:py-exec "import gc
from lisp.types import PctPoint, PctShape
class PctPoint3(PctPoint):
    def __new__(cls, z=0, **initargs):
        self = super().__new__(cls, **initargs)
        self.z = z
        return self
    def pct_norm(self):
        return super().pct_norm() + self.z
pct_keep = []
def pct_make3(**kw):
    p = PctPoint3(**kw)
    pct_keep.append(p)
    return p")
    (let ((q (py:py-call "pct_make3" :x 3 :y 4 :z 1)))
      (ok (typep q 'pct-point) "in Lisp: the CLOS instance")
      (ok (= (pct-norm q) 5) "Lisp generic functions see the Lisp object")
      (ok (eql (pct-x q) 3))
      (ok (py:py-call (py:py-eval "lambda a: a is pct_keep[0]" :raw t) q) "back as the same Python object")
      (ok (eq (py:py-eval "pct_keep[0]") q) "and from Python again as the eq CLOS object")
      (ok (eql (py:py-attr q "z") 1) "its Python attribute survives")
      (ok (= (py:py-method q "pct_norm") 6) "its Python override runs from Python calls")
      (ok (py:py-isinstance q (py:find-python-type 'pct-shape)))
      (ok (py:py-eval "isinstance(PctPoint3(x=0, y=0), PctShape)"))
      (py:py-exec "pct_keep.clear(); gc.collect()")
      (ok (equal (py:py-attr (py:py-call "type" q) "__name__") "PctPoint")
          "dropped by Python: back as the exported type"))))

;;; Multiple inheritance. a b; c (b a); d (a); e (d b); f (e c): CLOS orders
;;; f, C3 cannot (d's MRO puts a before b, c's local order b before a).
(defclass pct-ma () ())
(defclass pct-mb () ())
(defclass pct-mc (pct-mb pct-ma) ())
(defclass pct-md (pct-ma) ())
(defclass pct-me (pct-md pct-mb) ())
(defclass pct-mf (pct-me pct-mc) ())

(deftest clos-type-multiple-inheritance
  (with-python-test
    (dolist (c '(pct-ma pct-mb pct-mc pct-md pct-me))
      (py:py-export-class c))                   ; Python runs: made now
    (let ((e (py:find-python-type 'pct-me)))
      (ok (equal (map 'list (lambda (b) (py:py-attr b "__name__")) (py:py-attr e "__bases__"))
                 '("PctMd" "PctMb"))
          "bases: the nearest exported classes, in precedence order")
      (ok (py:py-call "issubclass" e (py:find-python-type 'pct-ma)))
      (ok (py:py-isinstance (make-instance 'pct-me) (py:find-python-type 'pct-mb))))
    (c2mop:finalize-inheritance (find-class 'pct-mf))
    (ok (c2mop:class-finalized-p (find-class 'pct-mf)) "CLOS accepts pct-mf")
    (let ((condition (handler-case (progn (py:py-export-class 'pct-mf) nil)
                       (py:python-type-mro-conflict (c) c))))
      (ok condition "C3 refuses: PYTHON-TYPE-MRO-CONFLICT")
      (ok (and condition (eq (py:python-type-mro-conflict-class condition) 'pct-mf)))
      (ok (and condition (equal (py:python-type-mro-conflict-bases condition) '(pct-me pct-mc)))))
    (ok (null (py:find-python-type 'pct-mf nil)) "no type left behind")
    (ok (equal (py:py-attr (py:py-call "type" (make-instance 'pct-mf)) "__name__") "PctMe")
        "its instances cross as the nearest exported type")))

(deftest clos-type-redefinition
  (with-python-test
    (eval '(defclass pct-rx () ()))
    (eval '(defclass pct-ry () ()))
    (eval '(defclass pct-rz (pct-rx) ((a :initarg :a))))
    (dolist (c '(pct-rx pct-ry pct-rz)) (py:py-export-class c))
    (let ((z (py:find-python-type 'pct-rz))
          (instance (make-instance 'pct-rz :a 1)))
      (ok (py:py-call "issubclass" z (py:find-python-type 'pct-rx)))
      (ok (not (py:py-call "hasattr" instance "b")))
      (eval '(defclass pct-rz (pct-ry) ((a :initarg :a) (b :initarg :b :initform 7))))
      (ok (py:py-call "issubclass" z (py:find-python-type 'pct-ry)) "defclass again: new bases")
      (ok (not (py:py-call "issubclass" z (py:find-python-type 'pct-rx))) "old base gone")
      (ok (eql (py:py-attr instance "b") 7) "new slot on an old instance")
      (ok (eql (py:py-attr instance "a") 1)))))

(deftest clos-type-threads
  (with-python-test
   (with-capabilities (:foreign-thread-callbacks)
    (py:py-exec "from concurrent.futures import ThreadPoolExecutor
from lisp.types import PctPoint
def pct_threads(n):
    def work(i):
        p = PctPoint(x=i, y=0)
        p.x_pos = p.x_pos + 1
        return p.pct_norm()
    with ThreadPoolExecutor(8) as pool:
        return sum(pool.map(work, range(n)))")
    (ok (= (py:py-call "pct_threads" 200) (loop for i from 1 to 200 sum i))
        "made, written and called from Python threads"))))

;;; README example (section "CLOS classes as Python types"), as written.
(defclass account ()
  ((owner :initarg :owner :accessor account-owner)
   (balance :initarg :balance :initform 0 :accessor account-balance)))
(defgeneric deposit (account amount)
  (:method ((a account) amount) (incf (account-balance a) amount)))

(py:py-export-class 'account :methods '(deposit))  ; before or after start-python

(deftest clos-type-readme
  (with-python-test
    (py:py-exec "import lisp
from lisp.types import Account
a = Account(owner=\"ann\")    # make-instance 'account :owner \"ann\"
a.deposit(10)               # (deposit a 10)
a.balance += 5              # through the accessors
isinstance(a, lisp.Object)  # True")
    (let ((a (py:py-eval "a")))
      (ok (typep a 'account))
      (ok (equal (account-owner a) "ann"))
      (ok (eql (account-balance a) 15))
      (ok (py:py-eval "isinstance(a, lisp.Object)")))))
