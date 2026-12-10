(in-package #:python-backend-cffi)

;;; P2: the handle table. Lisp objects behind Python capsules and proxies get
;;; integer handles here; tp_dealloc releases them. Guarded by a lock from the
;;; start: free-threaded builds call in from several threads at once.
;;; Empty in P1.
