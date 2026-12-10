(in-package #:python-backend-cffi/tests)

(defun define-context-helpers ()
  (py:py-exec "
import lisp
pbc_ctx_log = []
class PbcCtx:
    def __init__(self, name, suppress=False):
        self.name, self.suppress = name, suppress
    def __enter__(self):
        pbc_ctx_log.append(('enter', self.name))
        return self.name + '-value'
    def __exit__(self, t, v, tb):
        kind = None if t is None else t.__name__
        extra = None
        if isinstance(v, lisp.LispError):
            extra = type(v.condition).__name__
        pbc_ctx_log.append(('exit', self.name, kind, extra))
        return self.suppress
"))

(defun context-log ()
  (prog1 (map 'list (lambda (entry) (coerce entry 'list)) (py:py-eval "pbc_ctx_log"))
    (py:py-exec "pbc_ctx_log.clear()")))

(deftest context-managers
  (with-python-test
    (define-context-helpers)
    (py:py-exec "pbc_ctx_log.clear()")
    (ok (eql (py:with-python-context ((v (py:py-call "PbcCtx" "a")))
               (ok (equal v "a-value") "__enter__'s value is bound")
               42)
             42)
        "body value returned")
    (ok (equal (context-log) '(("enter" "a") ("exit" "a" nil nil))) "__exit__(None, None, None)")
    (py:with-python-context ((a (py:py-call "PbcCtx" "a")) (b (py:py-call "PbcCtx" "b")))
      (ok (equal (list a b) '("a-value" "b-value"))))
    (ok (equal (context-log) '(("enter" "a") ("enter" "b") ("exit" "b" nil nil) ("exit" "a" nil nil)))
        "several managers nest; exits in reverse")
    ;; Python error in the body
    (ok (signals (py:with-python-context ((v (py:py-call "PbcCtx" "p")))
                   (declare (ignore v))
                   (py:py-eval "1/0"))
                 'py:python-error))
    (ok (equal (context-log) '(("enter" "p") ("exit" "p" "ZeroDivisionError" nil)))
        "__exit__ gets the Python exception")
    (ok (null (py:with-python-context ((v (py:py-call "PbcCtx" "s" t)))
                (declare (ignore v))
                (py:py-eval "1/0")))
        "a true __exit__ suppresses: NIL")
    (ok (equal (second (context-log)) '("exit" "s" "ZeroDivisionError" nil)))
    ;; Lisp error in the body
    (ok (signals (py:with-python-context ((nil (py:py-call "PbcCtx" "l")))
                   (error 'type-error :datum 1 :expected-type 'string))
                 'type-error)
        "a Lisp error continues to the caller")
    (ok (equal (second (context-log)) '("exit" "l" "LispError" "Object"))
        "__exit__ gets a LispError carrying the condition")
    (ok (null (py:with-python-context ((nil (py:py-call "PbcCtx" "ls" t)))
                (error "suppressed")))
        "a true __exit__ suppresses a Lisp error too")
    (context-log)
    ;; Non-local exits
    (ok (eq (catch 'out
              (py:with-python-context ((nil (py:py-call "PbcCtx" "t" t)))
                (throw 'out :thrown))
              :not-thrown)
            :thrown)
        "THROW out of the body: the exit continues even when __exit__ is true")
    (ok (equal (second (context-log)) '("exit" "t" "LispUnwind" nil)) "__exit__ gets LispUnwind")
    (ok (eq (block b
              (py:with-python-context ((nil (py:py-call "PbcCtx" "r")))
                (return-from b :returned)))
            :returned))
    (ok (equal (second (context-log)) '("exit" "r" "LispUnwind" nil)))
    ;; An error leaving the body exits the context at once, before outer
    ;; handlers run (as in Python); a restart resuming the body does not enter again.
    (ok (eql (handler-bind ((error (lambda (c) (declare (ignore c)) (invoke-restart 'use-value 7))))
               (py:with-python-context ((nil (py:py-call "PbcCtx" "u")))
                 (restart-case (error "recover me")
                   (use-value (x) x))))
             7)
        "a restart inside the body recovers")
    (ok (equal (context-log) '(("enter" "u") ("exit" "u" "LispError" "Object")))
        "__exit__ ran once, when the error left the body")
    ;; Real stdlib managers
    (py:with-python-context ((f (py:py-call "tempfile.TemporaryFile" "w+")))
      (py:py-method f "write" "hello")
      (py:py-method f "seek" 0)
      (ok (equal (py:py-method f "read") "hello") "tempfile as a context manager"))
    (ok (null (py:with-python-context ((nil (py:py-call "contextlib.suppress" (py:py-eval "ZeroDivisionError" :raw t))))
                (py:py-eval "1/0")))
        "contextlib.suppress")
    (ok (signals (py:with-python-context ((nil (py:py-call "PbcCtx" "x")))
                   (py:py-exec "raise KeyError('k')"))
                 'py:python-error))
    (ok (signals (py:with-python-context ((nil (py:py-eval "1")))) 'py:python-error)
        "not a context manager: python-error")))
