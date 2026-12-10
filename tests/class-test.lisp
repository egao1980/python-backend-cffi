(in-package #:python-backend-cffi/tests)

;;; Loaded before Python starts: both classes are made at START-PYTHON, in order.
(py:define-python-class pbc-bag ("collections.abc.Sized")
  (:doc "A bag of items, from Lisp.")
  (:attribute "kind" "bag")
  (__init__ (self &rest items)
    (setf (py:py-attr self "items") items))
  (__len__ (self) (py:py-length (py:py-attr self "items" :raw t)))
  (__iter__ (self) (py:py-call "iter" (py:py-attr self "items" :raw t)))
  (__contains__ (self x) (py:py-contains (py:py-attr self "items" :raw t) x))
  (__eq__ (self other)
    (and (py:py-isinstance other (py:find-python-class 'pbc-bag))
         (py:py-equal (py:py-attr self "items" :raw t) (py:py-attr other "items" :raw t))))
  (__call__ (self n) (* n (py:py-length self)))
  (__enter__ (self) (setf (py:py-attr self "entered") t) self)
  (__exit__ (self type value traceback)
    (declare (ignore type value traceback))
    (setf (py:py-attr self "exited") t)
    nil)
  (add (self x) (py:py-method (py:py-attr self "items" :raw t) "append" x) self)
  (:static make-default () (pbc-bag 1 2))
  (:class class-label (class) (py:py-attr class "__name__"))
  (:property size (self) (py:py-length self)))

(py:define-python-class pbc-counted-bag (pbc-bag)
  (__init__ (self &rest items)
    (py:py-apply (py:py-attr (py:py-super 'pbc-counted-bag self) "__init__" :raw t) items)
    (setf (py:py-attr self "count") (length items)))
  (add (self x)
    (setf (py:py-attr self "count") (1+ (py:py-attr self "count")))
    (py:py-method (py:py-super 'pbc-counted-bag self) "add" x)))

(deftest python-class-from-lisp
  (with-python-test
    (let ((b (pbc-bag 1 2 3))
          (class (py:find-python-class 'pbc-bag)))
      (ok (typep b 'py:python-object))
      (ok (equal (py:py-attr class "__name__") "PbcBag"))
      (ok (equal (py:py-attr class "__doc__") "A bag of items, from Lisp."))
      (ok (equal (py:py-attr b "kind") "bag") "class attribute")
      (ok (py:py-isinstance b class) "isinstance")
      (ok (py:py-isinstance b "collections.abc.Sized") "isinstance of the base")
      (ok (eql (py:py-length b) 3) "__len__")
      (ok (py:py-contains b 2) "__contains__")
      (ok (not (py:py-contains b 7)))
      (ok (equal (py:py-call "list" b) '(1 2 3)) "__iter__")
      (ok (py:py-equal b (pbc-bag 1 2 3)) "__eq__")
      (ok (eq (py:py-call (py:py-eval "lambda a, b: (a == b) is False" :raw t) b (pbc-bag 1)) t)
          "NIL from __eq__ is False")
      (ok (eql (py:py-funcall b 2) 6) "__call__")
      (py:with-python-context ((x b))
        (ok (eql (py:py-call "id" x) (py:py-call "id" b)) "__enter__ returns self"))
      (ok (and (py:py-attr b "entered") (py:py-attr b "exited")) "__enter__ / __exit__")
      (py:py-exec "def pbc_use_bag(b):
    b.add(9)
    return len(b), 9 in b, sorted(b)")
      (ok (equalp (py:py-call "pbc_use_bag" b) #(4 t (1 2 3 9))) "Python calls the methods")
      (ok (eql (py:py-call "id" (py:py-call (py:py-eval "lambda x: x" :raw t) b)) (py:py-call "id" b))
          "instances round-trip")
      (ok (eql (py:py-length (py:py-method class "make_default")) 2) ":static")
      (ok (equal (py:py-method b "class_label") "PbcBag") ":class")
      (ok (eql (py:py-attr b "size") 4) ":property"))))

(deftest python-subclass-and-super
  (with-python-test
    (let ((c (pbc-counted-bag 1 2)))
      (py:py-method c "add" 3)
      (ok (eql (py:py-attr c "count") 3) "own method ran")
      (ok (eql (py:py-length c) 3) "super().add and super().__init__ ran")
      (ok (py:py-isinstance c (py:find-python-class 'pbc-bag)))
      (ok (equal (py:py-call "list" c) '(1 2 3))))
    (ok (signals (py:find-python-class 'pbc-never-defined) 'py:python-class-undefined))))

(deftest python-class-functional
  (with-python-test
    (let* ((class (py:py-make-class "PbcPoint" '()
                                    :methods (list (list "__init__" (lambda (self x y)
                                                                      (setf (py:py-attr self "x") x
                                                                            (py:py-attr self "y") y)))
                                                   (list "norm2" (lambda (self)
                                                                   (+ (expt (py:py-attr self "x") 2)
                                                                      (expt (py:py-attr self "y") 2))))
                                                   (list "__repr__" (lambda (self)
                                                                      (format nil "PbcPoint(~A, ~A)"
                                                                              (py:py-attr self "x") (py:py-attr self "y")))))
                                    :attributes '(("dims" . 2))))
           (p (py:py-funcall class 3 4)))
      (ok (eql (py:py-method p "norm2") 25))
      (ok (equal (py:py-repr p) "PbcPoint(3, 4)"))
      (ok (eql (py:py-attr class "dims") 2))
      (ok (equal (py:py-attr class "__module__") "__main__")))))

(deftest abstract-base-class
  (with-python-test
    (py:py-exec "import abc
class PbcShape(abc.ABC):
    @abc.abstractmethod
    def area(self): ...
    def describe(self):
        return '%s %s' % (type(self).__name__, self.area())
def pbc_total_area(shapes):
    return sum(s.area() for s in shapes)")
    (let* ((square (py:py-make-class
                    "PbcSquare" '("PbcShape")
                    :methods (list (list "__init__" (lambda (self side) (setf (py:py-attr self "side") side)))
                                   (list "area" (lambda (self) (expt (py:py-attr self "side") 2))))))
           (partial (py:py-make-class "PbcPartial" '("PbcShape")))
           (a (py:py-funcall square 2))
           (b (py:py-funcall square 3)))
      (ok (eql (py:py-call "pbc_total_area" (list a b)) 13) "Python code calls the Lisp methods")
      (ok (equal (py:py-method a "describe") "PbcSquare 4") "inherited method calls the Lisp one")
      (ok (py:py-isinstance a "PbcShape"))
      (ok (signals (py:py-funcall partial) 'py:python-error) "abstract method left out: TypeError")
      (let ((base (py:py-make-class "PbcLispAbstract" '("abc.ABC")
                                    :methods (list (list "run" (lambda (self) self) :kind :abstract)))))
        (ok (signals (py:py-funcall base) 'py:python-error) ":abstract from Lisp")))))
