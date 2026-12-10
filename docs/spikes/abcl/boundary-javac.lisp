;;; The Java boundary helper (java/pbabcl/Boundary.java), compiled at load with
;;; javax.tools (needs a JDK, not a JRE) and added to ABCL's class loader.
;;; Defines SPIKE::*CALL* and SPIKE::*RETHROW* (Lisp function objects).
(in-package #:spike)

(defun compile-java-helper ()
  (let* ((here (namestring (uiop:getcwd)))
         (src (concatenate 'string here "java/pbabcl/Boundary.java"))
         (out (concatenate 'string here "java/classes/"))
         (compiler (java:jstatic "getSystemJavaCompiler" "javax.tools.ToolProvider"))
         (cp (java:jstatic "getProperty" "java.lang.System" "java.class.path"))
         (args (list "-nowarn" "-cp" cp "-d" out src))
         (jargs (java:jnew-array "java.lang.String" (length args))))
    (ensure-directories-exist out)
    (when (java:java-object-p compiler)
      (unless compiler (error "no javax.tools compiler: a JRE, not a JDK")))
    (loop for a in args for i from 0 do (setf (java:jarray-ref jargs i) a))
    (let ((t0 (get-internal-real-time))
          (rc (java:jcall "run" compiler java:+null+ java:+null+ java:+null+ jargs)))
      (unless (eql rc 0) (error "javac failed: ~A" rc))
      (java:add-to-classpath out)
      (/ (- (get-internal-real-time) t0) internal-time-units-per-second 1.0))))

(defvar *javac-seconds* (compile-java-helper))
(defvar *call* (java:jnew "pbabcl.Boundary$Call"))
(defvar *rethrow* (java:jnew "pbabcl.Boundary$Rethrow"))

;;; Common interface (also in boundary-bytecode.lisp).
(defun boundary-call (fn)
  "→ FN's value, or (values nil pending) when an exit left FN."
  (let ((r (funcall *call* fn)))
    (if (and (java:java-object-p r) (java:jinstance-of-p r "pbabcl.Boundary$Pending"))
        (values nil r)
        r)))
(defun pending-kind (p) (java:jcall "kind" p))
(defun resume (p)
  "Rethrow P. Returns NIL when refused (other thread, or already resumed)."
  (funcall *rethrow* p))
