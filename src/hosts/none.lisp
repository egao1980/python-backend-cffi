(in-package #:cl-user)

;;; Loaded instead of a host on a Lisp python-backend-cffi has none for yet.
(error "python-backend-cffi needs SBCL, CCL or ECL on x86-64 or arm64, or ABCL; this is ~A ~A. ~
(The core without a host: python-backend-cffi/core.)"
       (lisp-implementation-type) (machine-type))
