;;; Q8 (extra): cost of a foreign call on ABCL, by calling style.
;;; Calls PyLong_FromLongLong + PyLong_AsLongLong (+ Py_DecRef) per round.
;; common.lisp is compiled and loaded first by run.sh
(in-package #:spike)
(init-python)

(defmacro timed ((label n) &body body)
  `(let ((t0 (get-internal-real-time)))
     (dotimes (i ,n) ,@body)
     (let ((dt (/ (- (get-internal-real-time) t0) internal-time-units-per-second)))
       (report "Q8" t "~A: ~,2F us/call" ,label (/ (* 1e6 dt) (* 3 ,n))))))

(defvar *n* 20000)

;; 1. defcfun (what common.lisp uses): name lookup on every call.
(timed ("defcfun (cffi %foreign-funcall, lookup by name each call)" *n*)
  (let ((o (py-long-from-long-long i))) (py-long-as-long-long o) (py-decref o)))

;; 2. foreign-funcall-pointer with cached addresses (what python-backend-cffi's DEFPYFUN does).
(defvar *from* (cffi:foreign-symbol-pointer "PyLong_FromLongLong"))
(defvar *as* (cffi:foreign-symbol-pointer "PyLong_AsLongLong"))
(defvar *dec* (cffi:foreign-symbol-pointer "Py_DecRef"))
(timed ("foreign-funcall-pointer, cached address (DEFPYFUN today)" *n*)
  (let ((o (cffi:foreign-funcall-pointer *from* () :long-long i :pointer)))
    (cffi:foreign-funcall-pointer *as* () :pointer o :long-long)
    (cffi:foreign-funcall-pointer *dec* () :pointer o :void)))

;; 3. Cached com.sun.jna.Function objects, cached java.lang.reflect.Method, typed invokes.
(defvar *lib* (java:jstatic "getInstance" "com.sun.jna.NativeLibrary" *libpython*))
(defun jfun (name) (java:jcall "getFunction" *lib* name))
(defvar *f-from* (jfun "PyLong_FromLongLong"))
(defvar *f-as* (jfun "PyLong_AsLongLong"))
(defvar *f-dec* (jfun "Py_DecRef"))
(defvar *m-invoke-pointer* (java:jmethod "com.sun.jna.Function" "invokePointer" "[Ljava.lang.Object;"))
(defvar *m-invoke-long* (java:jmethod "com.sun.jna.Function" "invokeLong" "[Ljava.lang.Object;"))
(defvar *m-invoke-void* (java:jmethod "com.sun.jna.Function" "invokeVoid" "[Ljava.lang.Object;"))
(defun jargs (&rest xs)
  (let ((a (java:jnew-array "java.lang.Object" (length xs))))
    (loop for x in xs for i from 0 do (setf (java:jarray-ref a i) x))
    a))
(defvar *long-ctor* (java:jconstructor "java.lang.Long" "long"))
(timed ("cached jna Function + cached Method, invokePointer/Long/Void" *n*)
  (let ((o (java:jcall-raw *m-invoke-pointer* *f-from* (jargs (java:jnew *long-ctor* i)))))
    (java:jcall-raw *m-invoke-long* *f-as* (jargs o))
    (java:jcall-raw *m-invoke-void* *f-dec* (jargs o))))
;; Sanity: the value round-trips.
(let ((o (java:jcall-raw *m-invoke-pointer* *f-from* (jargs (java:jnew *long-ctor* 77)))))
  (report "Q8" (= 77 (java:jobject-lisp-value (java:jcall-raw *m-invoke-long* *f-as* (jargs o)))) "cached-Function round trip"))

;; 4. Same, but ABCL's #" / jss-free jcall by name (method resolved each time).
(timed ("jcall by method name each call" (floor *n* 4))
  (let ((o (java:jcall "invokePointer" *f-from* (jargs (java:jnew *long-ctor* i)))))
    (java:jcall "invokeLong" *f-as* (jargs o))
    (java:jcall "invokeVoid" *f-dec* (jargs o))))
(ext:quit)
