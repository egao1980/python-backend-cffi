(in-package #:python-backend-cffi)

;;; 3.15: same init route as 3.14 (PEP 741). Add 3.15-only methods here.

(define-python-runtime python-3.15 (3 15) (stack-limit-runtime init-config-runtime python-runtime)
  "CPython 3.15 (GIL build).")

(define-python-runtime python-3.15t (3 15 :free-threaded t) (free-threaded python-3.15)
  "CPython 3.15t (free-threaded build).")
