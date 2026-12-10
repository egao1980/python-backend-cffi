(in-package #:python-backend-cffi)

;;; The ECL host (ECL 26.5, x86-64 and arm64): the host protocol of
;;; src/host.lisp on ECL, with a small C shim (the FFI:CLINES below, built by
;;; ECL's C compiler while this file compiles: nothing to install or load by
;;; hand). Capabilities: exact exits, stable Lisp buffers (Boehm never moves
;;; an object), foreign-thread callbacks. Loaded by the umbrella system on ECL,
;;; after the core. Spike: docs/spikes/ecl/ (q2-callbacks, q3-exits,
;;; q5-zero-copy). Guard test for the ECL internals read here:
;;; tests/ecl-exits-test.lisp.

;;; Every compiled ECL file goes through the C compiler; this one also has C
;;; of its own. Checked first, so a missing compiler is one clear error.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %ecl-c-compiler-problem ()
    "NIL when ECL's C compiler runs, else why not (a string)."
    (let ((cc (and (find-package "C") (find-symbol "*CC*" "C"))))
      (cond ((not (and cc (boundp cc)))
             "ECL's native compiler (CMP) is not loaded, so this file cannot be compiled to C")
            (t
             (let ((command (symbol-value cc)))
               (multiple-value-bind (out err code)
                   (handler-case (uiop:run-program (format nil "~A --version" command)
                                                   :output nil :error-output nil
                                                   :ignore-error-status t)
                     (error (e) (values nil nil (princ-to-string e))))
                 (declare (ignore out err))
                 (unless (eql code 0)
                   (format nil "ECL compiles through its C compiler (~A), which does not run here (~A). ~
Install a C compiler (Xcode command line tools, build-essential) or point C::*CC* at one."
                           command code)))))))))

(eval-when (:compile-toplevel)
  (let ((problem (%ecl-c-compiler-problem)))
    (when problem
      (error 'host-build-failed :host "ECL" :reason problem))))

(defclass ecl-host (python-host) ()
  (:documentation "ECL on x86-64 and arm64."))

(defmethod host-name ((host ecl-host)) "ECL")

(defmethod host-capability-list ((host ecl-host))
  '(:exact-exits :stable-lisp-buffers :foreign-thread-callbacks))

(ffi:clines "
#include <ecl/ecl.h>
#include <pthread.h>
#include <stdint.h>

/* ---- Non-local exits at the callback boundary ----------------------------
   ecl_unwind(env, fr) walks the frame stack from the top, stops at the first
   ECL_PROTECT_TAG frame (an unwind-protect) and longjmps there, with
   env->frs_stack.nlj_fr the final target and the values in env->values.
   The boundary pushes such a frame of its own: an unwind that lands there is
   recorded (target as an index, since the frame stack may be reallocated; its
   tag; the values) and the call returns normally. Resuming is ecl_unwind to
   the same frame with the values put back. */

/* (NIL . value), or (T index tag . values) for a stopped exit. */
static cl_object pbc_call_stopping_exits(cl_object thunk)
{
  const cl_env_ptr env = ecl_process_env();
  volatile cl_object out = ECL_NIL;
  {
    ecl_frs_push(env, ECL_PROTECT_TAG);
    if (__ecl_frs_push_result == 0) {
      cl_object v = cl_funcall(1, thunk);
      out = ecl_cons(ECL_NIL, v);
    } else {
      /* ecl_unwind has reset the binding, run and history stacks already. */
      ecl_frame_ptr target = env->frs_stack.nlj_fr;
      cl_index n = env->nvalues, i;
      cl_object vals = ECL_NIL;
      for (i = n; i-- > 0; ) vals = ecl_cons(env->values[i], vals);
      out = ecl_cons(ECL_T, ecl_cons(ecl_make_fixnum(target - env->frs_stack.org),
                                     ecl_cons(target->frs_val, vals)));
    }
    ecl_frs_pop(env);
  }
  env->nvalues = 1;
  return out;
}

static int pbc_exit_live(cl_fixnum index, cl_object tag)
{
  const cl_env_ptr env = ecl_process_env();
  ecl_frame_ptr fr = env->frs_stack.org + index;
  return index >= 0 && fr <= env->frs_stack.top && fr->frs_val == tag
      && tag != ECL_PROTECT_TAG && tag != ECL_DUMMY_TAG;
}

/* Returns only when the target is gone. */
static void pbc_resume_exit(cl_fixnum index, cl_object tag, cl_object vals)
{
  const cl_env_ptr env = ecl_process_env();
  cl_index n = 0;
  if (!pbc_exit_live(index, tag)) return;
  for (; vals != ECL_NIL && n < ECL_MULTIPLE_VALUES_LIMIT; vals = ECL_CONS_CDR(vals))
    env->values[n++] = ECL_CONS_CAR(vals);
  env->nvalues = n;
  ecl_unwind(env, env->frs_stack.org + index);
}

/* ---- Callback entry from threads ECL does not know ----------------------
   ECL's compiled callbacks start with ecl_process_env(), which aborts on a
   thread ECL never saw. Python gets a trampoline instead: it imports the
   thread once (ecl_import_current_thread) and releases it when the thread
   ends (a pthread key destructor; macOS has cleared ECL's own TSD slot by
   then, so the env saved in the key goes back first). Every core callback
   takes at most 4 integer-class arguments and returns an integer, a pointer
   or nothing: one shape fits all of them on the 64-bit ABIs ECL runs on. */

typedef intptr_t (*pbc_entry)(intptr_t, intptr_t, intptr_t, intptr_t);
#define PBC_SLOTS 64
static pbc_entry pbc_inner[PBC_SLOTS];
static intptr_t pbc_failed[PBC_SLOTS];
static pthread_key_t pbc_key;
static pthread_once_t pbc_key_once = PTHREAD_ONCE_INIT;
static volatile long pbc_imports = 0, pbc_releases = 0;

static void pbc_thread_exit(void *saved)
{
  if (ecl_process_env_unsafe() == NULL) ecl_set_process_env((cl_env_ptr)saved);
  if (ecl_process_env_unsafe() != NULL) {
    ecl_release_current_thread();
    __atomic_add_fetch(&pbc_releases, 1, __ATOMIC_RELAXED);
  }
}

static void pbc_make_key(void) { pthread_key_create(&pbc_key, pbc_thread_exit); }

/* ECL 26.5.5's ecl_import_current_thread never calls ecl_cs_init: an imported
   thread has no C stack guard (c_stack.limit 0), and deep recursion runs off
   the stack. Set the guard here, from the stack base Boehm reports and the
   smaller of RLIMIT_STACK and the thread's real stack size. */
extern void ecl_cs_init(cl_env_ptr env);

static size_t pbc_own_stack_size(void)
{
#if defined(__APPLE__)
  return pthread_get_stacksize_np(pthread_self());
#elif defined(__linux__)
  pthread_attr_t attr;
  size_t size = 0;
  if (pthread_getattr_np(pthread_self(), &attr) == 0) {
    pthread_attr_getstacksize(&attr, &size);
    pthread_attr_destroy(&attr);
  }
  return size;
#else
  return 0;
#endif
}

static void pbc_cs_init(void)
{
  const cl_env_ptr env = ecl_process_env();
  size_t real = pbc_own_stack_size();
  cl_index margin = ecl_get_option(ECL_OPT_C_STACK_SAFETY_AREA);
  ecl_cs_init(env);
  if (real > 4 * margin && real < env->c_stack.size) {
    env->c_stack.size = real;
    env->c_stack.limit_size = real - 2 * margin;
    env->c_stack.max = env->c_stack.org - real;
    env->c_stack.limit = env->c_stack.org - real + 2 * margin;
  }
}

static int pbc_attach(void)
{
  if (ecl_process_env_unsafe() != NULL) return 1;
  if (!ecl_import_current_thread(ECL_NIL, ECL_NIL)) return 0;
  pbc_cs_init();
  __atomic_add_fetch(&pbc_imports, 1, __ATOMIC_RELAXED);
  pthread_once(&pbc_key_once, pbc_make_key);
  pthread_setspecific(pbc_key, (void *)ecl_process_env());
  return 1;
}

#define PBC_T(i, j) static intptr_t pbc_t##i##j(intptr_t a, intptr_t b, intptr_t c, intptr_t d) \\
  { return pbc_attach() ? pbc_inner[8 * i + j](a, b, c, d) : pbc_failed[8 * i + j]; }
#define PBC_T8(i) PBC_T(i, 0) PBC_T(i, 1) PBC_T(i, 2) PBC_T(i, 3) PBC_T(i, 4) PBC_T(i, 5) PBC_T(i, 6) PBC_T(i, 7)
PBC_T8(0) PBC_T8(1) PBC_T8(2) PBC_T8(3) PBC_T8(4) PBC_T8(5) PBC_T8(6) PBC_T8(7)
#define PBC_R8(k) pbc_t##k##0, pbc_t##k##1, pbc_t##k##2, pbc_t##k##3, pbc_t##k##4, pbc_t##k##5, pbc_t##k##6, pbc_t##k##7
static pbc_entry pbc_tramps[PBC_SLOTS] = {
  PBC_R8(0), PBC_R8(1), PBC_R8(2), PBC_R8(3), PBC_R8(4), PBC_R8(5), PBC_R8(6), PBC_R8(7) };

/* ---- Threads the host makes ----------------------------------------------
   ECL threads get the platform's default pthread stack (512 KiB on macOS)
   while ECL's stack guard assumes RLIMIT_STACK (8 MiB): deep recursion runs
   off the end. The host starts its threads itself with a stack of the size
   given, then imports them. ARG = (name function): the caller keeps it
   reachable until FUNCTION has started. */

static void *pbc_thread_main(void *p)
{
  cl_object arg = (cl_object)p;
  if (!ecl_import_current_thread(ECL_CONS_CAR(arg), ECL_NIL)) return NULL;
  pbc_cs_init();
  {
    const cl_env_ptr env = ecl_process_env();
    ECL_CATCH_ALL_BEGIN(env) {
      cl_funcall(1, ECL_CONS_CAR(ECL_CONS_CDR(arg)));
    } ECL_CATCH_ALL_END;
  }
  ecl_release_current_thread();
  return NULL;
}

static int pbc_start_thread(cl_object arg, cl_fixnum stack)
{
  pthread_t thread;
  pthread_attr_t attr;
  int r;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  if (stack > 0) pthread_attr_setstacksize(&attr, (size_t)stack);
  r = pthread_create(&thread, &attr, pbc_thread_main, (void *)arg);
  pthread_attr_destroy(&attr);
  return r;
}

/* ---- Finalizers ------------------------------------------------------------
   ECL runs finalizers on whichever thread allocates when the GC finds them:
   maybe inside a call into Python, holding its locks. The host switches Boehm
   to finalizers on demand: the notifier wakes one host thread, which runs
   them (as SBCL's finalizer thread does). */

static pthread_mutex_t pbc_fin_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pbc_fin_cond = PTHREAD_COND_INITIALIZER;
static int pbc_fin_pending = 1;
static volatile int pbc_fin_busy = 0;

static void pbc_fin_notify(void)
{
  pthread_mutex_lock(&pbc_fin_lock);
  pbc_fin_pending = 1;
  pthread_cond_signal(&pbc_fin_cond);
  pthread_mutex_unlock(&pbc_fin_lock);
}

static void pbc_fin_wait(void)
{
  pthread_mutex_lock(&pbc_fin_lock);
  while (!pbc_fin_pending) pthread_cond_wait(&pbc_fin_cond, &pbc_fin_lock);
  pbc_fin_pending = 0;
  pbc_fin_busy = 1;
  pthread_mutex_unlock(&pbc_fin_lock);
}

static void pbc_fin_on_demand(void)
{
  GC_set_finalize_on_demand(1);
  GC_set_finalizer_notifier(pbc_fin_notify);
  pbc_fin_notify();
}
")

;;; Exits

(defstruct (ecl-exit (:constructor %make-ecl-exit (index tag values thread)) (:copier nil))
  "An ECL unwind stopped at a callback boundary: target frame (index into the
frame stack), its tag, the values, the thread."
  (index 0 :read-only t)
  (tag nil :read-only t)
  (values '() :read-only t)
  (thread nil :read-only t))

(defmethod print-object ((exit ecl-exit) stream)
  (print-unreadable-object (exit stream :type t :identity t)
    (format stream "~D value~:P to frame ~D"
            (length (ecl-exit-values exit)) (ecl-exit-index exit))))

(defun %ecl-call-stopping-exits (function)
  (ffi:c-inline (function) (:object) :object "pbc_call_stopping_exits(#0)" :one-liner t))

(defmethod host-call-stopping-exits ((host ecl-host) function)
  (let ((r (%ecl-call-stopping-exits function)))
    (if (null (car r))
        (values (cdr r) nil nil)
        (destructuring-bind (index tag &rest values) (cdr r)
          (values nil :exit (%make-ecl-exit index tag values mp:*current-process*))))))

(defun %ecl-exit-target-live-p (index tag)
  (ffi:c-inline (index tag) (:fixnum :object) :bool "pbc_exit_live(#0, #1)" :one-liner t))

(defmethod host-exit-live-p ((host ecl-host) (exit ecl-exit))
  (and (eq (ecl-exit-thread exit) mp:*current-process*)
       (%ecl-exit-target-live-p (ecl-exit-index exit) (ecl-exit-tag exit))))

(defmethod host-resume-exit ((host ecl-host) (exit ecl-exit))
  (let ((index (ecl-exit-index exit)) (tag (ecl-exit-tag exit)) (values (ecl-exit-values exit)))
    (ffi:c-inline (index tag values) (:fixnum :object :object) :void
                  "pbc_resume_exit(#0, #1, #2);" :one-liner nil)
    ;; Only when the target went away between the check and here.
    (error 'lisp-exit-lost :exit exit)))

;;; Callbacks: Python gets a trampoline per callback (see the C above).

(defvar *trampoline-slots* (make-hash-table :test 'eq)
  "Callback name → trampoline slot.")
(defvar *trampoline-lock* (mp:make-lock :name "python-backend-cffi trampolines"))

(defparameter *integer-class-types*
  '(:pointer :int :uint :long :ulong :long-long :ulong-long :short :ushort :char :uchar
    :int8 :uint8 :int16 :uint16 :int32 :uint32 :int64 :uint64 :ssize :size :intptr :uintptr
    :bool))

(defun %trampoline-shape-p (return-type arg-types)
  (and (<= (length arg-types) 4)
       (every (lambda (type) (member type *integer-class-types*)) arg-types)
       (or (eq return-type :void) (member return-type *integer-class-types*))))

(defun %set-trampoline (slot inner failed)
  (ffi:c-inline (slot inner failed) (:int :pointer-void :long) :void
                "pbc_inner[#0] = (pbc_entry)#1; pbc_failed[#0] = (intptr_t)#2;" :one-liner nil))

(defun %trampoline-pointer (slot)
  (ffi:c-inline (slot) (:int) :pointer-void "(void *)pbc_tramps[#0]" :one-liner t))

(defmethod host-callback-pointer ((host ecl-host) name)
  (let ((entry (assoc name *python-callbacks*))
        (inner (cffi:get-callback name)))
    (if (not (and entry (%trampoline-shape-p (second entry) (third entry))))
        (error 'host-unsupported :host host
                                 :operation (list 'host-callback-pointer name
                                                  "callbacks from Python threads need at most 4 integer or pointer arguments"))
        (let ((slot (mp:with-lock (*trampoline-lock*)
                      (or (gethash name *trampoline-slots*)
                          (let ((n (hash-table-count *trampoline-slots*)))
                            (when (>= n 64)
                              (error 'host-unsupported :host host
                                                       :operation (list 'host-callback-pointer name "more than 64 callbacks")))
                            (setf (gethash name *trampoline-slots*) n))))))
          (%set-trampoline slot inner (if (eq (second entry) :pointer) 0 -1))
          (%trampoline-pointer slot)))))

(defun ecl-thread-imports ()
  "→ how many foreign threads the trampolines imported, how many were released."
  (values (ffi:c-inline () () :long "pbc_imports" :one-liner t)
          (ffi:c-inline () () :long "pbc_releases" :one-liner t)))

;;; Threads: the host's own, with a full-size stack.

(defparameter *thread-stack-size*
  (max (* 8 1024 1024) (+ (ext:get-limit 'ext:c-stack) (* 1024 1024)))
  "C stack of every thread the host starts: ECL's C stack limit plus a margin.")

(defvar *starting-threads* '()
  "Start arguments of threads not running yet: the C side holds them only as
a pointer, so they stay reachable here.")

(defun %start-ecl-thread (function name)
  "Start FUNCTION on a new thread with *THREAD-STACK-SIZE*; → its process."
  (let* ((lock (mp:make-lock :name "thread start"))
         (cv (mp:make-condition-variable))
         (process nil)
         (arg (list name
                    (lambda ()
                      (mp:with-lock (lock)
                        (setf process mp:*current-process*)
                        (mp:condition-variable-broadcast cv))
                      (funcall function))))
         (stack *thread-stack-size*))
    (mp:with-lock (*trampoline-lock*) (push arg *starting-threads*))
    (unwind-protect
         (mp:with-lock (lock)
           (let ((r (ffi:c-inline (arg stack) (:object :fixnum) :int
                                  "pbc_start_thread(#0, #1)" :one-liner t)))
             (unless (zerop r)
               (error "python-backend-cffi: pthread_create failed (~D) for thread ~S" r name)))
           (loop until process do (mp:condition-variable-wait cv lock)))
      (mp:with-lock (*trampoline-lock*)
        (setf *starting-threads* (delete arg *starting-threads* :test #'eq))))
    process))

(defmethod host-make-thread ((host ecl-host) function name)
  (%start-ecl-thread function name))

;;; Finalizers: one host thread runs them all.

(defvar *finalizer-process* nil "The thread that runs ECL's finalizers, once started.")

(defun %gc-invoke-finalizers ()
  (ffi:c-inline () () :int "GC_invoke_finalizers()" :one-liner t))

(defun %finalizer-loop ()
  (loop
    (ffi:c-inline () () :void "pbc_fin_wait();" :one-liner nil)
    (unwind-protect
         ;; A finalizer's error must not end this thread: report it, go on.
         (handler-bind ((serious-condition
                          (lambda (c)
                            (format *error-output* "~&;; python-backend-cffi: finalizer error: ~A~%" c)
                            (invoke-restart 'skip-finalizers))))
           (restart-case (%gc-invoke-finalizers)
             (skip-finalizers () nil)))
      (ffi:c-inline () () :void "pbc_fin_busy = 0;" :one-liner nil))))

(defun %start-finalizer-thread ()
  (unless *finalizer-process*
    (setf *finalizer-process* (%start-ecl-thread #'%finalizer-loop "python-backend-cffi finalizers"))
    (ffi:c-inline () () :void "pbc_fin_on_demand();" :one-liner nil)))

(defun ecl-finalizers-idle-p ()
  "True when no finalizer is pending or running (tests wait on it after a GC)."
  (ffi:c-inline () () :bool "!pbc_fin_busy && !pbc_fin_pending && !GC_should_invoke_finalizers()"
                :one-liner t))

(defmethod host-finalizer-thread-p ((host ecl-host))
  (eq mp:*current-process* *finalizer-process*))

;;; Float traps: Lisp code run from Python gets the loading thread's traps.

(defvar *lisp-fpe-bits* (ext:trap-fpe 'last nil)
  "ECL's trapped float exceptions for Lisp code run from Python: the loading thread's.")

(defmethod host-call-with-lisp-float-traps ((host ecl-host) function)
  (let ((saved (ext:trap-fpe 'last nil)))
    (unwind-protect
         (progn (ext:trap-fpe *lisp-fpe-bits* t)
                (funcall function))
      (ext:trap-fpe saved t))))

;;; Zero-copy: Boehm never moves an object, so a specialized vector's data
;;; stays where it is while the vector is reachable. No pinning.

(defmethod host-call-with-pinned-vector ((host ecl-host) vector function)
  (funcall function (si:make-foreign-data-from-array vector)))

;;; Names and compiling

(defmethod host-function-name ((host ecl-host) function)
  (if (compiled-function-p function)
      (si:compiled-function-name function)
      (nth-value 2 (function-lambda-expression function))))

;;; Module wrappers: ECL's bytecodes compiler (COERCE to FUNCTION). COMPILE
;;; runs the C compiler once per wrapper, about a second each, and its
;;; functions keep no name or lambda list; the wrappers only pass their
;;; arguments on.
(defmethod host-compile ((host ecl-host) form)
  (handler-bind ((warning #'muffle-warning))
    (coerce form 'function)))

;;; The module cache: bytecodes too (a .fasc file), for the same reasons.
(defmethod host-fasl-type ((host ecl-host)) "fasc")

(defmethod host-compile-file ((host ecl-host) source output)
  (handler-bind ((warning #'muffle-warning))
    (multiple-value-bind (file warnings-p failure-p)
        (ext::bc-compile-file source :output-file output :external-format :utf-8 :verbose nil :print nil)
      (declare (ignore warnings-p))
      (and file (not failure-p) file))))

;;; Module wrappers keep their docstring and lambda list:
;;; - ECL 26.5.5's (SETF (DOCUMENTATION symbol 'FUNCTION)) stores nothing
;;;   (plain ECL: (defun f () 1) (setf (documentation 'f 'function) "x")
;;;   (documentation 'f 'function) → NIL); SI::SET-DOCUMENTATION does.
;;; - functions from a compiled file keep no lambda list; ECL reads a
;;;   function's from the :LAMBDA-LIST annotation of its name (the wrapper's
;;;   name is its symbol), as DEFUN records it.
(defmethod host-define-function ((host ecl-host) symbol function doc lambda-list)
  (call-next-method)
  (si::set-documentation symbol 'function doc)
  (when lambda-list
    (ext:annotate symbol :lambda-list nil lambda-list))
  symbol)

(setf *host* (make-instance 'ecl-host))
(%start-finalizer-thread)
