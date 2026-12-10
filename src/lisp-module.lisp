(in-package #:python-backend-cffi)

;;; The Python module `lisp`, made at start and put in sys.modules:
;;;   lisp.eval(text, package=None)        read and evaluate one form
;;;   lisp.function(name, package=None)    the function ("pkg:name", "(setf name)")
;;;   lisp.symbol_value(name, package=None) a symbol's value
;;; Names are read in package=, else *LISP-MODULE-PACKAGE* (CL-USER).
;;;   lisp.LispError            a Lisp error in a callback (.condition)
;;;   lisp.LispUnwind           a Lisp non-local exit passing through (BaseException)
;;;   lisp.Object, lisp.Function, lisp.Iterator, lisp.Buffer  proxy types

(defparameter *lisp-module-source* "
class LispError(Exception):
    '''A Lisp error signalled in a callback. .condition: the condition (lisp.Object).
    When it reaches the Lisp caller, that condition is signalled again.'''
    def __init__(self, message, condition=None):
        super().__init__(message)
        self.condition = condition

class LispUnwind(BaseException):
    '''A Lisp non-local exit (throw, return-from, restart) passing through Python
    frames. finally blocks run; catching it drops the exit.'''
    def __init__(self, message='Lisp non-local exit', exit=None):
        super().__init__(message)
        self.exit = exit

LispError.__module__ = LispUnwind.__module__ = 'lisp'
")

(defvar *lisp-module-package* "CL-USER"
  "Package designator `lisp.eval`, `lisp.function` and `lisp.symbol_value` read
names in, unless the call passes package=.")

(defun %reading-package (package)
  (let ((designator (or package *lisp-module-package*)))
    (or (find-package designator)
        (%python-raise :value-error (format nil "No Lisp package named ~A." designator)))))

(defun %read-name (name package)
  "A function name read from NAME: a symbol or (setf symbol)."
  (let* ((*package* (%reading-package package))
         (*read-eval* nil)
         (name (read-from-string name)))
    (unless (or (symbolp name)
                (and (consp name) (eq (first name) 'setf) (symbolp (second name)) (null (cddr name))))
      (%python-raise :type-error (format nil "Not a function name: ~S" name)))
    name))

(defun %lisp-eval (text &key package)
  (let ((*package* (%reading-package package)))
    (eval (read-from-string text))))

(defun %lisp-function (name &key package)
  (fdefinition (%read-name name package)))

(defun %lisp-symbol-value (name &key package)
  (let ((symbol (%read-name name package)))
    (unless (symbolp symbol)
      (%python-raise :type-error (format nil "Not a symbol: ~S" symbol)))
    (symbol-value symbol)))

(defun %install-lisp-module ()
  "Make the proxy types, the exception classes and the `lisp` module."
  (with-python (%make-proxy-types))
  (let* ((*convert* nil)
         (namespace (py-eval "{}"))
         (module (py-call "types.ModuleType" "lisp" "Common Lisp, from the embedding image.")))
    (py-exec *lisp-module-source* :globals namespace)
    (flet ((class-pointer (name)
             (let ((class (py-call "dict.get" namespace name)))
               (setf (py-attr module name) class)
               (with-python
                 (with-object-pointer (pointer class)
                   (%py-incref pointer)
                   pointer)))))
      (setf *lisp-error-class* (class-pointer "LispError")
            *lisp-unwind-class* (class-pointer "LispUnwind")))
    (setf (py-attr module "Object") (with-python (wrap-pointer (progn (%py-incref *proxy-type*) *proxy-type*)))
          (py-attr module "Function") (with-python (wrap-pointer (progn (%py-incref *function-proxy-type*)
                                                                        *function-proxy-type*)))
          (py-attr module "Iterator") (with-python (wrap-pointer (progn (%py-incref *iterator-proxy-type*)
                                                                        *iterator-proxy-type*)))
          (py-attr module "Buffer") (with-python (wrap-pointer (progn (%py-incref *buffer-proxy-type*)
                                                                      *buffer-proxy-type*)))
          (py-attr module "eval") (py-function #'%lisp-eval :name "eval"
                                               :doc "eval(text, package=None): read one form (in package, default *lisp-module-package*), evaluate it.")
          (py-attr module "function") (py-function #'%lisp-function :name "function"
                                                   :doc "function(name, package=None): the Lisp function named \"pkg:name\" or \"(setf name)\".")
          (py-attr module "symbol_value") (py-function #'%lisp-symbol-value :name "symbol_value"
                                                       :doc "symbol_value(name, package=None): the value of the symbol \"pkg:name\"."))
    (py-call "dict.__setitem__" (py-attr "sys" "modules") "lisp" module)
    module))

(defun %forget-lisp-module ()
  "After finalization: the pointers are gone."
  (setf *proxy-type* nil *function-proxy-type* nil
        *iterator-proxy-type* nil *buffer-proxy-type* nil
        *lisp-error-class* nil *lisp-unwind-class* nil))
