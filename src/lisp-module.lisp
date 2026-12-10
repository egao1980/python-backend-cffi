(in-package #:python-backend-cffi)

;;; The Python module `lisp`, made at start and put in sys.modules:
;;;   lisp.eval(text)           read (in CL-USER) and evaluate one form
;;;   lisp.function("pkg:name") the function, as a callable
;;;   lisp.symbol_value(name)   a symbol's value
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

(defun %read-symbol (name)
  (let* ((*package* (find-package "CL-USER"))
         (*read-eval* nil)
         (symbol (read-from-string name)))
    (check-type symbol symbol)
    symbol))

(defun %lisp-eval (text)
  (let ((*package* (find-package "CL-USER")))
    (eval (read-from-string text))))

(defun %lisp-function (name)
  (fdefinition (%read-symbol name)))

(defun %lisp-symbol-value (name)
  (symbol-value (%read-symbol name)))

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
                                               :doc "eval(text): read one form in CL-USER, evaluate it.")
          (py-attr module "function") (py-function #'%lisp-function :name "function"
                                                   :doc "function(name): the Lisp function named \"pkg:name\".")
          (py-attr module "symbol_value") (py-function #'%lisp-symbol-value :name "symbol_value"
                                                       :doc "symbol_value(name): the value of the symbol \"pkg:name\"."))
    (py-call "dict.__setitem__" (py-attr "sys" "modules") "lisp" module)
    module))

(defun %forget-lisp-module ()
  "After finalization: the pointers are gone."
  (setf *proxy-type* nil *function-proxy-type* nil
        *iterator-proxy-type* nil *buffer-proxy-type* nil
        *lisp-error-class* nil *lisp-unwind-class* nil))
