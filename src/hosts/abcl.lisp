(in-package #:python-backend-cffi)

;;; The ABCL host (ABCL 1.9, JDK 21+, CFFI over JNA 5): the host protocol of
;;; src/host.lisp on the JVM. Capabilities: exact exits, foreign-thread
;;; callbacks. No pinned views (Java arrays move and have no address, so a
;;; :LISP buffer takes the COPY-BUFFER path). No Java source and no build
;;; step: the two helper classes below are written with ABCL's own class-file
;;; writer while this file loads. Loaded by the umbrella system on ABCL,
;;; after the core. Spike: docs/spikes/abcl/ (q2-callbacks, q3-exits,
;;; q4-stack, boundary-bytecode). Guard test for the ABCL and JNA internals
;;; used here: tests/abcl-exits-test.lisp.

;;; CFFI's :SIZE / :SSIZE follow trivial-features' word size. trivial-features
;;; 1.0 took ABCL's 32-bit fixnums for the platform's and pushed :32-BIT on a
;;; 64-bit JVM: Py_ssize_t struct slots and size_t arguments then go wrong
;;; (a crash). 1.0.1 asks the JVM.
(let ((model (java:jstatic "getProperty" "java.lang.System" "sun.arch.data.model")))
  (when (and (equal model "64") (/= 8 (cffi:foreign-type-size :size)))
    (error 'host-build-failed
           :host "ABCL"
           :reason (format nil "CFFI's :size is 4 bytes on this 64-bit JVM: trivial-features before 1.0.1 ~
pushes :32-BIT on ABCL. Use trivial-features 1.0.1 or later (update cl-repo.lock)."))))

(defclass abcl-host (python-host) ()
  (:documentation "ABCL on a JVM, foreign calls through JNA."))

(defmethod host-name ((host abcl-host)) "ABCL")

(defmethod host-capability-list ((host abcl-host))
  '(:exact-exits :foreign-thread-callbacks))

;;; Java classes, methods and fields used here, looked up once.

(defun %jmethod (class name &rest parameter-types)
  (apply #'java:jmethod class name parameter-types))

(defvar +thread-current+ (%jmethod "java.lang.Thread" "currentThread"))
(defvar +thread-group+ (%jmethod "java.lang.Thread" "getThreadGroup"))
(defvar +thread-name+ (%jmethod "java.lang.Thread" "getName"))
(defvar +thread-alive-p+ (%jmethod "java.lang.Thread" "isAlive"))
(defvar +thread-local-get+ (%jmethod "java.lang.ThreadLocal" "get"))
(defvar +thread-local-set+ (%jmethod "java.lang.ThreadLocal" "set" "java.lang.Object"))
(defvar +field-get+ (%jmethod "java.lang.reflect.Field" "get" "java.lang.Object"))
(defvar +map-key-set+ (%jmethod "java.util.Map" "keySet"))
(defvar +map-remove+ (%jmethod "java.util.Map" "remove" "java.lang.Object"))
(defvar +collection-to-array+ (%jmethod "java.util.Collection" "toArray"))
(defvar +native-detach+ (%jmethod "com.sun.jna.Native" "detach" "boolean"))
(defvar +native-set-initializer+
  (%jmethod "com.sun.jna.Native" "setCallbackThreadInitializer"
            "com.sun.jna.Callback" "com.sun.jna.CallbackThreadInitializer"))
(defvar +control-transfer-class+ (java:jclass "org.armedbear.lisp.ControlTransfer"))
(defvar +throw-class+ (java:jclass "org.armedbear.lisp.Throw"))

(defun %private-field (class name)
  "The declared field NAME of CLASS, made accessible."
  (let ((field (java:jcall (%jmethod "java.lang.Class" "getDeclaredField" "java.lang.String")
                           (java:jclass class) name)))
    (java:jcall (%jmethod "java.lang.reflect.Field" "setAccessible" "boolean") field t)
    field))

;; LispThread.catchTags: the tags of the live CATCH forms of a thread (a list).
(defvar +catch-tags-field+ (%private-field "org.armedbear.lisp.LispThread" "catchTags"))
;; LispThread.map: Java thread → LispThread, one entry per thread that ever ran Lisp.
(defvar +lisp-thread-map-field+ (%private-field "org.armedbear.lisp.LispThread" "map"))
(defvar +throw-tag-field+ (java:jcall (%jmethod "java.lang.Class" "getField" "java.lang.String")
                                      +throw-class+ "tag"))

(defun %current-java-thread ()
  (java:jstatic +thread-current+ "java.lang.Thread"))

;;; The callback boundary helpers: two subclasses of org.armedbear.lisp.Function,
;;; written as class files by ABCL's compiler back end (package JVM, as
;;; cffi-abcl writes its callback interfaces) and loaded from a byte array.
;;;
;;;   (funcall *boundary-call* fn box) → FN's value. When a Lisp exit (a Java
;;;     ControlTransfer: Throw, Return, Go) leaves FN: BOX's car is the
;;;     transfer, its cdr a copy of the thread's values (Return leaves its
;;;     values there; Throw carries its own). When the JVM fails under FN
;;;     (a VirtualMachineError: StackOverflowError, OutOfMemoryError), or any
;;;     other Java throwable leaves FN: BOX's car is that throwable. Either way the special bindings made inside FN are
;;;     undone, as ABCL's own catch sites do, and BOX is returned. After a
;;;     VirtualMachineError the thread's frame stack (backtrace frames),
;;;     environment stack and catch tags are set back to what they were on
;;;     entry: a StackOverflowError can land in one of ABCL's finally blocks
;;;     and skip its pop, and the next pop then fails (ClassCastException:
;;;     ... cannot be cast to LispThread$StackMarker).
;;;   (funcall *boundary-rethrow* transfer values) sets the thread's values
;;;     and throws TRANSFER (both as the call stored them in BOX).

(defun %jvm-class (name) (jvm::make-jvm-class-name name))

(defparameter +field-array+ (jvm::class-array (%jvm-class "java.lang.reflect.Field")))

(defun %emit-function-class (dotted-name arity emit-execute &key static-fields)
  "Bytes of a final subclass of org.armedbear.lisp.Function whose
execute(LispObject × ARITY) body EMIT-EXECUTE emits. STATIC-FIELDS: names of
public static Field[] fields."
  (let* ((function-class (%jvm-class "org.armedbear.lisp.Function"))
         (class-file (jvm::make-class-file (%jvm-class dotted-name) function-class '(:public :final))))
    (dolist (name static-fields)
      (jvm::class-add-field class-file (jvm::make-field name +field-array+ :flags '(:public :static))))
    (let ((ctor (jvm::make-jvm-method :constructor :void nil :flags '(:public))))
      (jvm::class-add-method class-file ctor)
      (jvm::with-code-to-method (class-file ctor)
        (setf jvm::*registers-allocated* 1)
        (jvm::aload 0)
        (jvm::emit-invokespecial-init function-class nil)
        (jvm::emit 'return)))
    (let ((execute (jvm::make-jvm-method "execute" jvm::+lisp-object+
                                         (make-list arity :initial-element jvm::+lisp-object+)
                                         :flags '(:public :final))))
      (jvm::class-add-method class-file execute)
      (jvm::with-code-to-method (class-file execute)
        (setf jvm::*registers-allocated* 11)
        (funcall emit-execute)))
    (jvm::finalize-class-file class-file)
    (let ((s (sys::%make-byte-array-output-stream)))
      (jvm::write-class-file class-file s)
      (sys::%get-output-stream-bytes s))))

(defun %emit-new-java-object (emit-instance)
  "Push new JavaObject(<what EMIT-INSTANCE pushes>)."
  (let ((java-object (%jvm-class "org.armedbear.lisp.JavaObject")))
    (jvm::emit-new java-object)
    (jvm::emit 'dup)
    (funcall emit-instance)
    (jvm::emit-invokespecial-init java-object (list jvm::+java-object+))))

;; LispThread's private stack state, saved by Call on entry and set back after
;; a VirtualMachineError: Call.F = {stack, stackPtr, topStackSegment, catchTags}.
(defparameter +thread-state-fields+ '("stack" "stackPtr" "topStackSegment" "catchTags"))

(defvar *boundary-call-class-name* nil)

(defun %emit-field-op (index method arg-types return-type emit-args)
  (let ((field (%jvm-class "java.lang.reflect.Field")))
    (jvm::emit-getstatic (%jvm-class *boundary-call-class-name*) "F" +field-array+)
    (jvm::emit-push-constant-int index)
    (jvm::emit 'aaload)
    (funcall emit-args)
    (jvm::emit-invokevirtual field method arg-types return-type)))

(defun %emit-call ()
  ;; locals: 0 this, 1 fn, 2 box, 3 thread, 4 mark, 5 throwable,
  ;; 6 stack, 7 stackPtr (int), 8 topStackSegment, 9 envStack size (int), 10 catchTags
  (let ((start (gensym "START")) (end (gensym "END"))
        (on-transfer (gensym "TRANSFER")) (on-vm-error (gensym "VMERROR"))
        (no-values (gensym "NOVALUES")) (reset (gensym "RESET"))
        (thread jvm::+lisp-thread+)
        (object jvm::+lisp-object+)
        (jobject jvm::+java-object+)
        (vector (%jvm-class "java.util.Vector"))
        (stack-class (%jvm-class "java.util.Stack"))
        (values-array jvm::+lisp-object-array+))
    (jvm::emit-invokestatic thread "currentThread" nil thread)
    (jvm::astore 3)
    (jvm::aload 3)
    (jvm::emit-invokevirtual thread "markSpecialBindings" nil jvm::+lisp-special-bindings-mark+)
    (jvm::astore 4)
    ;; Save the frame stack, environment stack and catch tags.
    (%emit-field-op 0 "get" (list jobject) jobject (lambda () (jvm::aload 3)))
    (jvm::astore 6)
    (%emit-field-op 1 "getInt" (list jobject) :int (lambda () (jvm::aload 3)))
    (jvm::istore 7)
    (%emit-field-op 2 "get" (list jobject) jobject (lambda () (jvm::aload 3)))
    (jvm::astore 8)
    (%emit-field-op 3 "get" (list jobject) jobject (lambda () (jvm::aload 3)))
    (jvm::astore 10)
    (jvm::aload 3)
    (jvm::emit-getfield thread "envStack" stack-class)
    (jvm::emit-invokevirtual vector "size" nil :int)
    (jvm::istore 9)
    (jvm::label start)
    (jvm::aload 1)
    (jvm::emit-invokevirtual object "execute" nil object)
    (jvm::label end)
    (jvm::emit 'areturn)
    ;; ControlTransfer: box.car = transfer, box.cdr = copy of thread._values
    (jvm::label on-transfer)
    (jvm::astore 5)
    (jvm::aload 2)
    (%emit-new-java-object (lambda () (jvm::aload 5)))
    (jvm::emit-invokevirtual object "setCar" (list object) nil)
    (jvm::aload 2)
    (%emit-new-java-object
     (lambda ()
       (jvm::aload 3)
       (jvm::emit-getfield thread "_values" values-array)
       (jvm::emit 'dup)
       (jvm::emit 'ifnull no-values)
       (jvm::emit-invokevirtual values-array "clone" nil jvm::+java-object+)
       (jvm::emit-checkcast values-array)
       (jvm::label no-values)))
    (jvm::emit-invokevirtual object "setCdr" (list object) nil)
    (jvm::emit 'goto reset)
    ;; VirtualMachineError: box.car = the error
    (jvm::label on-vm-error)
    (jvm::astore 5)
    ;; Set the saved stack state back; clear the frames above it.
    (%emit-field-op 0 "set" (list jobject jobject) nil (lambda () (jvm::aload 3) (jvm::aload 6)))
    (%emit-field-op 1 "setInt" (list jobject :int) nil (lambda () (jvm::aload 3) (jvm::iload 7)))
    (%emit-field-op 2 "set" (list jobject jobject) nil (lambda () (jvm::aload 3) (jvm::aload 8)))
    (%emit-field-op 3 "set" (list jobject jobject) nil (lambda () (jvm::aload 3) (jvm::aload 10)))
    (jvm::aload 6)
    (jvm::emit-checkcast (jvm::class-array jobject))
    (jvm::iload 7)
    (jvm::aload 6)
    (jvm::emit-checkcast (jvm::class-array jobject))
    (jvm::emit 'arraylength)
    (jvm::emit 'aconst_null)
    (jvm::emit-invokestatic (%jvm-class "java.util.Arrays") "fill"
                            (list (jvm::class-array jobject) :int :int jobject) nil)
    (jvm::aload 3)
    (jvm::emit-getfield thread "envStack" stack-class)
    (jvm::iload 9)
    (jvm::emit-invokevirtual vector "setSize" (list :int) nil)
    (jvm::aload 2)
    (%emit-new-java-object (lambda () (jvm::aload 5)))
    (jvm::emit-invokevirtual object "setCar" (list object) nil)
    ;; thread.resetSpecialBindings(mark); thread._values = null; return box
    (jvm::label reset)
    (jvm::aload 3)
    (jvm::aload 4)
    (jvm::emit-invokevirtual thread "resetSpecialBindings" (list jvm::+lisp-special-bindings-mark+) nil)
    (jvm::aload 3)
    (jvm::emit 'aconst_null)
    (jvm::emit-putfield thread "_values" values-array)
    (jvm::aload 2)
    (jvm::emit 'areturn)
    (jvm::add-exception-handler start end on-transfer (%jvm-class "org.armedbear.lisp.ControlTransfer"))
    (jvm::add-exception-handler start end on-vm-error (%jvm-class "java.lang.VirtualMachineError"))
    ;; Any other Java throwable (ABCL's own bugs): same path, never into JNA.
    (jvm::add-exception-handler start end on-vm-error (%jvm-class "java.lang.Throwable"))))

(defun %emit-rethrow ()
  ;; locals: 0 this, 1 transfer (JavaObject), 2 values (JavaObject, maybe of null)
  (let ((thread jvm::+lisp-thread+) (object jvm::+lisp-object+))
    (jvm::emit-invokestatic thread "currentThread" nil thread)
    (jvm::aload 2)
    (jvm::emit-invokevirtual object "javaInstance" nil jvm::+java-object+)
    (jvm::emit-checkcast jvm::+lisp-object-array+)
    (jvm::emit-putfield thread "_values" jvm::+lisp-object-array+)
    (jvm::aload 1)
    (jvm::emit-invokevirtual object "javaInstance" nil jvm::+java-object+)
    (jvm::emit-checkcast (%jvm-class "java.lang.Throwable"))
    (jvm::emit 'athrow)))

(defun %load-function-class (dotted-name bytes)
  "An instance of the class DOTTED-NAME defined by BYTES."
  (let* ((class (java:jcall "loadClassFromByteArray" java::*classloader* dotted-name bytes))
         (ctor (java:jcall "getConstructor" class (java:jnew-array "java.lang.Class" 0))))
    (java:jcall "newInstance" ctor (java:jnew-array "java.lang.Object" 0))))

(defun %boundary-class-name (base)
  ;; A fresh class name per load: a class loader defines a name once.
  (format nil "pbabcl.gen.~A~36R" base (random (expt 36 8) (make-random-state t))))

(defun %make-boundary-function (base arity emit)
  (let ((name (%boundary-class-name base)))
    (%load-function-class name (%emit-function-class name arity emit))))

(defun %make-boundary-call ()
  (let* ((name (%boundary-class-name "Call"))
         (*boundary-call-class-name* name)
         (function (%load-function-class
                    name (%emit-function-class name 2 #'%emit-call :static-fields '("F"))))
         (fields (java:jnew-array "java.lang.reflect.Field" (length +thread-state-fields+))))
    (loop for field-name in +thread-state-fields+
          for i from 0
          do (java:jarray-set fields (%private-field "org.armedbear.lisp.LispThread" field-name) i))
    (java:jcall "set" (java:jcall "getField" (java:jcall "getClass" function) "F") java:+null+ fields)
    function))

(defvar *boundary-call* (%make-boundary-call))
(defvar *boundary-rethrow* (%make-boundary-function "Rethrow" 2 #'%emit-rethrow))

;;; Non-local exits through Python frames.
;;;
;;; Every Lisp exit that leaves a function (THROW, non-local RETURN-FROM and
;;; GO, INVOKE-RESTART, HANDLER-CASE) is a Java ControlTransfer thrown up the
;;; Java stack; UNWIND-PROTECT cleanups are finally blocks. The boundary
;;; catches it (after the cleanups between), keeps the object and the values,
;;; and returns. The outer call into Python throws the same object again.
;;; Live: same thread, not resumed yet (the core) and, for a THROW, its tag
;;; still on the thread's catch list. A RETURN-FROM or GO target is live when
;;; the exit is resumed by the call into Python it left: the core resumes
;;; right after that call, inside the target's extent.

(defstruct (abcl-exit (:constructor %make-abcl-exit (transfer values thread)) (:copier nil))
  "A Java ControlTransfer stopped at a callback boundary."
  (transfer nil :read-only t)           ; JavaObject of the ControlTransfer
  (values nil :read-only t)             ; JavaObject of the LispObject[] (or null)
  (thread nil :read-only t))            ; the LispThread

(defmethod print-object ((exit abcl-exit) stream)
  (print-unreadable-object (exit stream :type t :identity t)
    (format stream "~A" (java:jcall "getSimpleName" (java:jcall "getClass" (abcl-exit-transfer exit))))))

(define-condition jvm-error-in-callback (storage-condition)
  ((throwable :initarg :throwable :reader jvm-error-in-callback-throwable
              :documentation "The Java VirtualMachineError (a JavaObject)."))
  (:report (lambda (c s)
             (format s "The JVM failed in a callback from Python: ~A"
                     (java:jcall "toString" (jvm-error-in-callback-throwable c)))))
  (:documentation "A Java VirtualMachineError (StackOverflowError, OutOfMemoryError)
left a callback body, or ABCL failed on the frame stack such an error damaged:
Python gets lisp.LispError, the Lisp caller this condition. The thread's
frame stack, environment stack and catch tags are set back on the way out."))

(define-condition java-error-in-callback (error)
  ((throwable :initarg :throwable :reader java-error-in-callback-throwable
              :documentation "The Java throwable (a JavaObject)."))
  (:report (lambda (c s)
             (format s "A Java exception left a callback from Python: ~A"
                     (java:jcall "toString" (java-error-in-callback-throwable c)))))
  (:documentation "A Java throwable that is neither a Lisp exit nor a
VirtualMachineError left a callback body (a fault in ABCL or Java code)."))

(defvar +vm-error-class+ (java:jclass "java.lang.VirtualMachineError"))
(defvar +class-cast-class+ (java:jclass "java.lang.ClassCastException"))

(defun %damaged-frame-stack-p (throwable)
  "True for ABCL failing on its own frame stack: a StackOverflowError that
hit one of its finally blocks skipped a pop, and the next push or backtrace
finds a function where a LispThread$StackMarker belongs."
  (and (java:jinstance-of-p throwable +class-cast-class+)
       (let ((trace (java:jcall-raw "getStackTrace" throwable)))
         (and (plusp (java:jarray-length trace))
              (equal (java:jcall "getClassName" (java:jarray-ref-raw trace 0))
                     "org.armedbear.lisp.LispThread")))))

(defun %abcl-call-stopping-exits (function)
  (let* ((box (cons nil nil))
         (value (funcall *boundary-call* function box))
         (caught (car box)))
    (cond ((null caught) (values value nil nil))
          ((java:jinstance-of-p caught +control-transfer-class+)
           (values nil :exit (%make-abcl-exit caught (cdr box) (threads:current-thread))))
          ((or (java:jinstance-of-p caught +vm-error-class+) (%damaged-frame-stack-p caught))
           (values nil :error (make-condition 'jvm-error-in-callback :throwable caught)))
          (t (values nil :error (make-condition 'java-error-in-callback :throwable caught))))))

(defmethod host-call-stopping-exits ((host abcl-host) function)
  (%abcl-call-stopping-exits function))

(defun %catch-tag-live-p (tag)
  "True when TAG is the tag of a live CATCH on this thread."
  (let ((tags (java:jcall +field-get+ +catch-tags-field+
                          (java:ensure-java-object (threads:current-thread)))))
    (and (listp tags) (member tag tags :test #'eq) t)))

(defun %abcl-exit-live-p (exit)
  (and (eq (abcl-exit-thread exit) (threads:current-thread))
       (let ((transfer (abcl-exit-transfer exit)))
         (or (not (java:jinstance-of-p transfer +throw-class+))
             (%catch-tag-live-p (java:jcall +field-get+ +throw-tag-field+ transfer))))))

(defmethod host-exit-live-p ((host abcl-host) (exit abcl-exit))
  (%abcl-exit-live-p exit))

(defmethod host-resume-exit ((host abcl-host) (exit abcl-exit))
  (funcall *boundary-rethrow* (abcl-exit-transfer exit) (abcl-exit-values exit)))

;;; Float traps. C code runs with the JVM's FPU state: Java never traps, so
;;; Python computes inf and nan freely. ABCL checks overflow and underflow in
;;; software, with one global switch for all threads
;;; (EXT:SET-FLOATING-POINT-MODES): masking it around each call would change
;;; it under every other thread. Nothing to do either way; Lisp code in a
;;; callback keeps ABCL's checks (division by zero never traps in ABCL).

(defmethod host-call-with-foreign-float-traps ((host abcl-host) function)
  (funcall function))

(defmethod host-call-with-lisp-float-traps ((host abcl-host) function)
  (funcall function))

;;; Python threads calling Lisp. JNA attaches a native thread to the JVM for
;;; a callback and, by default, detaches it after: a new Java thread and a
;;; new LispThread for every call. Every callback Python gets has the
;;; initializer below instead: the thread stays attached (in our thread
;;; group) until Python ends it. The core arms a threading.local sentinel on
;;; its first callback; its __del__ calls back, and HOST-DETACH-CALLBACK-THREAD
;;; asks JNA to detach when that callback returns. ABCL keeps a LispThread per
;;; Java thread in LispThread.map and removes only those of threads it made:
;;; ended Python threads are swept out on the next attach. Callbacks outside
;;; the boundary (tp_dealloc) keep JNA's default: they can run on a thread
;;; after its sentinel detached it, and must not attach it again for good.

(defvar *python-thread-group*
  (java:jnew "java.lang.ThreadGroup" "python-backend-cffi: Python threads")
  "The thread group of Python threads attached for callbacks.")

(defvar *thread-initializer*
  (java:jnew "com.sun.jna.CallbackThreadInitializer" t nil "Python thread" *python-thread-group*)
  "Daemon, stay attached, our thread group.")

(defvar *thread-seen* (java:jnew "java.lang.ThreadLocal")
  "Per Java thread: non-null once its first callback was seen.")

(defun %python-thread-p (java-thread)
  (let ((group (java:jcall +thread-group+ java-thread)))
    (and group (java:jequal group *python-thread-group*))))

(defun sweep-ended-lisp-threads ()
  "Drop the LispThreads of ended Java threads from ABCL's thread table.
→ how many."
  (let* ((map (java:jcall +field-get+ +lisp-thread-map-field+ java:+null+))
         ;; jcall-raw: jcall turns an Object[] into a Lisp vector.
         (keys (java:jcall-raw +collection-to-array+ (java:jcall +map-key-set+ map)))
         (n 0))
    (dotimes (i (java:jarray-length keys) n)
      (let ((thread (java:jarray-ref-raw keys i)))
        (unless (java:jcall +thread-alive-p+ thread)
          (java:jcall +map-remove+ map thread)
          (incf n))))))

(defun lisp-thread-count ()
  "Entries in ABCL's thread table (LispThread.map)."
  (java:jcall "size" (java:jcall +field-get+ +lisp-thread-map-field+ java:+null+)))

(defmethod host-attach-callback-thread ((host abcl-host))
  (unless (java:jcall +thread-local-get+ *thread-seen*)
    (java:jcall +thread-local-set+ *thread-seen* java:+true+)
    (when (%python-thread-p (%current-java-thread))
      (sweep-ended-lisp-threads)
      t)))

(defmethod host-detach-callback-thread ((host abcl-host))
  (java:jstatic +native-detach+ "com.sun.jna.Native" t)
  nil)

(defvar *callback-pointers* (make-hash-table :test 'eq)
  "Callback name → (JNA callback object . pointer) for those Python got.")

(defvar *callback-pointers-lock* (bt2:make-lock :name "python-backend-cffi callback pointers"))

(defmethod host-callback-pointer ((host abcl-host) name)
  (let ((callback (gethash name cffi-sys::*callbacks*)))
    (unless callback
      (error "Undefined callback: ~S" name))
    (bt2:with-lock-held (*callback-pointers-lock*)
      (let ((entry (gethash name *callback-pointers*)))
        (if (and entry (eq (car entry) callback))
            (cdr entry)
            (progn
              ;; Others keep JNA's default (attach, detach after): tp_dealloc
              ;; runs on a Python thread after its sentinel detached it too.
              (when (member name *boundary-callbacks*)
                (java:jstatic +native-set-initializer+ "com.sun.jna.Native" callback *thread-initializer*))
              (let ((pointer (cffi:get-callback name)))
                (setf (gethash name *callback-pointers*) (cons callback pointer))
                pointer)))))))

;;; Stack bounds. Java and C frames share the thread's pthread stack. The
;;; JVM keeps guard zones at its low end (red, yellow, reserved) and wants
;;; the shadow zone free when C calls into Java: CPython 3.14+ gets the
;;; pthread stack minus all four, so deep C recursion ends as RecursionError
;;; before it reaches them. HotSpot sets these zones on attached threads
;;; too. Other JVMs: 384 KiB (what HotSpot takes on macOS arm64).

(defun %hotspot-option (name)
  "The HotSpot VM option NAME as an integer, or NIL (another JVM, or not set)."
  (handler-case
      (let* ((bean (java:jstatic "getPlatformMXBean" "java.lang.management.ManagementFactory"
                                 (java:jclass "com.sun.management.HotSpotDiagnosticMXBean")))
             (option (java:jcall (%jmethod "com.sun.management.HotSpotDiagnosticMXBean"
                                           "getVMOption" "java.lang.String")
                                 bean name))
             (value (java:jcall (%jmethod "com.sun.management.VMOption" "getValue") option)))
        (and (stringp value) (parse-integer value :junk-allowed t)))
    (error () nil)))

(defun %page-size ()
  #-windows (cffi:foreign-funcall "getpagesize" :int)
  #+windows 4096)

(defun %jvm-stack-reserve ()
  "Bytes at the low end of a thread's stack the JVM keeps for itself."
  (let ((pages (loop for name in '("StackRedPages" "StackYellowPages"
                                   "StackReservedPages" "StackShadowPages")
                     for n = (%hotspot-option name)
                     unless n return nil
                     sum n)))
    (if pages
        (* pages (%page-size))
        (* 384 1024))))

(defvar *jvm-stack-reserve* (%jvm-stack-reserve)
  "Bytes taken off the low end of the pthread stack in HOST-THREAD-STACK-BOUNDS.")

(defun pthread-stack ()
  "→ low, high addresses of the calling thread's pthread stack, or NIL."
  #+darwin
  (let* ((self (cffi:foreign-funcall "pthread_self" :pointer))
         (high (cffi:pointer-address (cffi:foreign-funcall "pthread_get_stackaddr_np" :pointer self :pointer)))
         (size (cffi:foreign-funcall "pthread_get_stacksize_np" :pointer self :size)))
    (values (- high size) high))
  #+(and unix (not darwin))
  (cffi:with-foreign-objects ((attr :char 256) (addr :pointer) (size :size))
    (when (zerop (cffi:foreign-funcall "pthread_getattr_np"
                                       :pointer (cffi:foreign-funcall "pthread_self" :pointer)
                                       :pointer attr :int))
      (unwind-protect
           (when (zerop (cffi:foreign-funcall "pthread_attr_getstack"
                                              :pointer attr :pointer addr :pointer size :int))
             (let ((low (cffi:pointer-address (cffi:mem-ref addr :pointer))))
               (values low (+ low (cffi:mem-ref size :size)))))
        (cffi:foreign-funcall "pthread_attr_destroy" :pointer attr :int))))
  #-unix nil)

(defmethod host-thread-stack-bounds ((host abcl-host))
  (multiple-value-bind (low high) (pthread-stack)
    (when low
      (let ((start (+ low *jvm-stack-reserve*)))
        (when (< start high)
          (values start (- high start)))))))

;;; Python 3.13 has no stack bounds API: it counts C recursion depth (10,000
;;; deep), which overflows a JVM thread's default stack (1-2 MiB) and kills
;;; the JVM. It needs bigger Java thread stacks: -Xss8m.

(defparameter *python-3.13-thread-stack-kib* 8192
  "Java thread stack (KiB, -Xss) Python 3.13 needs on ABCL.")

(defun java-thread-stack-kib ()
  "The JVM's thread stack size for new threads in KiB (-Xss), or NIL."
  (%hotspot-option "ThreadStackSize"))

(defmethod host-check-python ((host abcl-host) version-list free-threaded)
  (declare (ignore free-threaded))
  (when (equal (subseq version-list 0 2) '(3 13))
    (let ((kib (java-thread-stack-kib)))
      (when (and kib (< kib *python-3.13-thread-stack-kib*))
        (restart-case
            (error 'host-cannot-run-python
                   :host host :version version-list
                   :reason (format nil "Python 3.13 counts C recursion by depth and deep recursion ~
overflows the JVM's ~D KiB thread stacks, which kills the JVM. Start Java with -Xss~Dk ~
or more (e.g. JAVA_TOOL_OPTIONS=-Xss8m), or use Python 3.14+ (stack bounds)."
                                   kib *python-3.13-thread-stack-kib*))
          (continue ()
            :report "Start Python 3.13 anyway (deep recursion may crash the JVM)."
            nil))))))

;;; Finalizers (trivial-garbage → EXT:FINALIZE) run on ABCL's one finalizer
;;; thread, "ABCL finalizer", a Java daemon thread polling a reference queue.
;;; Releases from there are queued (it never takes the GIL); the next call
;;; into Python drains them. A Lisp error escaping a finalizer would end that
;;; thread, and with it every later finalizer: the core's finalizers only push.

(defvar *finalizer-java-thread* nil "ABCL's finalizer thread, once seen.")

(defmethod host-finalizer-thread-p ((host abcl-host))
  (let ((current (%current-java-thread))
        (known *finalizer-java-thread*))
    (if known
        (java:jequal current known)
        (when (equal (java:jcall +thread-name+ current) "ABCL finalizer")
          (setf *finalizer-java-thread* current)
          t))))

;;; Compiling: module wrappers and the module cache. ABCL's compiler keeps
;;; names and lambda lists (EXT:ARGLIST) in compiled functions and fasls.

;;; Slots. MOP:CLASS-SLOTS of a structure class gives ABCL's defstruct slot
;;; descriptions (vectors), not slot definitions.

(defmethod host-class-slot-names ((host abcl-host) class)
  (mapcar (lambda (slot)
            (if (typep slot 'mop:slot-definition)
                (mop:slot-definition-name slot)
                (sys::dsd-name slot)))
          (mop:class-slots class)))

;;; Module wrappers. COMPILE of a lambda keeps no lambda list (EXT:ARGLIST
;;; gives NIL): set it.

(defmethod host-define-function ((host abcl-host) symbol function doc lambda-list)
  (setf (fdefinition symbol) function)
  (when lambda-list
    (sys::%set-arglist function lambda-list))
  (setf (documentation symbol 'function) doc)
  symbol)

(defmethod host-compile ((host abcl-host) form)
  (handler-bind ((style-warning #'muffle-warning))
    (let ((*compile-verbose* nil) (*compile-print* nil))
      (compile nil form))))

(defmethod host-fasl-type ((host abcl-host)) "abcl")

(defmethod host-compile-file ((host abcl-host) source output)
  (handler-bind ((style-warning #'muffle-warning))
    (let ((*compile-verbose* nil) (*compile-print* nil))
      (values (compile-file source :output-file output :external-format :utf-8)))))

(setf *host* (make-instance 'abcl-host))
