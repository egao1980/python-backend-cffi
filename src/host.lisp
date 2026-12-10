(in-package #:python-backend-cffi)

;;; The host protocol: what the core needs from the Lisp it runs on.
;;;
;;; The core (system python-backend-cffi/core) is portable Common Lisp plus
;;; CFFI. Everything that differs between Lisps goes through the generic
;;; functions below, called on *HOST*. This file is the spec: the docstrings
;;; say what each operation must do. The methods on PYTHON-HOST are the
;;; defaults (the "null host": portable, no capability). A host for one Lisp
;;; (src/hosts/<lisp>.lisp, system python-backend-cffi/<lisp>) subclasses
;;; PYTHON-HOST, overrides what it can do better, lists its capabilities and
;;; sets *HOST* at load. The umbrella system python-backend-cffi loads the core
;;; plus the host for the running Lisp.
;;;
;;; Capabilities ((host-capabilities) → a list):
;;;   :exact-exits              a non-local exit out of a callback is stopped at
;;;                             the boundary and resumed exactly after Python
;;;                             unwinds (else it ends as LISP-EXIT-LOST)
;;;   :pinned-views             HOST-CALL-WITH-PINNED-VECTOR works (WITH-PYTHON-VIEW
;;;                             shares :LISP buffers; pin threads for escaped views)
;;;   :stable-lisp-buffers      the GC never moves a specialized vector: :LISP
;;;                             buffers are shared without pinning, PY-MEMORYVIEW
;;;                             takes them too
;;;   :foreign-thread-callbacks Python threads the Lisp did not make may call Lisp

(defclass python-host () ()
  (:documentation "A Lisp implementation as the core sees it. An instance of this
class is the null host: every operation has its portable default and the host
has no capability. A host for one Lisp subclasses it and sets *HOST*."))

(defvar *host* (make-instance 'python-host)
  "The host of this image. The null host until a host system loads.")

(defgeneric host-name (host)
  (:documentation "A short name for messages: \"SBCL\".")
  (:method ((host python-host)) "null host"))

(defgeneric host-capability-list (host)
  (:documentation "HOST's capabilities: a list of keywords (see src/host.lisp).
Default: none.")
  (:method ((host python-host)) '()))

(defun host-capabilities ()
  "The running host's capabilities, a list such as (:EXACT-EXITS :PINNED-VIEWS
:FOREIGN-THREAD-CALLBACKS)."
  (host-capability-list *host*))

(defun host-capable-p (capability)
  "True when the running host has CAPABILITY."
  (and (member capability (host-capabilities)) t))

;;; Float traps

(defgeneric host-call-with-foreign-float-traps (host function)
  (:documentation "Call FUNCTION (no arguments) with every float trap masked, as
CPython expects, and restore the traps after. Wraps every call into Python.
Default: FLOAT-FEATURES:WITH-FLOAT-TRAPS-MASKED.")
  (:method ((host python-host) function)
    (float-features:with-float-traps-masked t (funcall function))))

(defgeneric host-call-with-lisp-float-traps (host function)
  (:documentation "Inside a callback (Python calls Lisp, traps masked): call
FUNCTION with the traps Lisp code expects, and restore Python's after.
Default: no change (Lisp code runs with the traps masked).")
  (:method ((host python-host) function)
    (funcall function)))

;;; Starting Python

(defgeneric host-check-python (host version-list free-threaded)
  (:documentation "Called by START-PYTHON before libpython loads, with the
venv's Python version (a list such as (3 13 5)) and whether it is a
free-threaded build. Signal HOST-CANNOT-RUN-PYTHON (with a CONTINUE restart)
when this host cannot run that Python safely as the Lisp is set up now (ABCL:
Python 3.13 with small Java thread stacks). Default: nothing.")
  (:method ((host python-host) version-list free-threaded)
    (declare (ignore version-list free-threaded))
    nil))

;;; Threads

(defgeneric host-thread-stack-bounds (host)
  (:documentation "→ start address, size in bytes of the C stack CPython may use
on the calling thread, or NIL. Reported to CPython 3.14+ (through
SET-THREAD-STACK-LIMITS) for a Lisp thread's first call and a foreign
thread's first callback: it compares stack addresses, and wrong bounds defer
every deallocation or let it run into guard pages. A Lisp that runs C off the
pthread stack (SBCL) gives that stack; one with guard zones of its own on the
pthread stack (the JVM) gives the pthread stack minus them. Default: NIL.")
  (:method ((host python-host)) nil))

(defgeneric host-make-thread (host function name)
  (:documentation "Start a thread named NAME calling FUNCTION (no arguments);
→ the thread. Used for every thread the core starts (pin threads, the async
pool). The thread must survive any non-serious condition FUNCTION signals and
nobody handles. Default: BT2:MAKE-THREAD without condition trapping (with
trapping, bt2 ends the thread at the first signalled condition, even a note:
bordeaux-threads#140).")
  (:method ((host python-host) function name)
    (bt2:make-thread function :name name :trap-conditions nil)))

(defun %make-thread (function &key (name "python-backend-cffi"))
  "Start a core thread through the host."
  (host-make-thread *host* function name))

(defgeneric host-attach-callback-thread (host)
  (:documentation "Called at the start of every callback, on the calling thread
(thread state attached). → true when this call attached the thread to the
Lisp just now (its first callback, a thread the Lisp did not make): the core
then reports its stack (HOST-THREAD-STACK-BOUNDS) and arranges
HOST-DETACH-CALLBACK-THREAD for when Python ends the thread. A host whose
callback entry attaches by itself (a C trampoline) may do nothing here.
Default: NIL.")
  (:method ((host python-host)) nil))

(defgeneric host-detach-callback-thread (host)
  (:documentation "Called on a thread HOST-ATTACH-CALLBACK-THREAD attached, as
Python ends it (from a callback: the last one on that thread). Undo the
attach (ABCL: Native.detach). Default: nothing.")
  (:method ((host python-host)) nil))

(defgeneric host-finalizer-thread-p (host)
  (:documentation "True when the calling thread is one that must not call
Python: a dedicated finalizer thread. Releases from there are queued.
Default: NIL.")
  (:method ((host python-host)) nil))

;;; Non-local exits at the callback boundary

(defgeneric host-call-stopping-exits (host function)
  (:documentation "Call FUNCTION (no arguments, one value) as a callback body;
nothing may unwind past this call (C frames are below it). → VALUE OUTCOME DATUM:
- FUNCTION returned: its value, NIL, NIL.
- a non-local exit (throw, return-from, go, invoke-restart) left FUNCTION:
  stop it here, after the cleanups between, and return NIL, :EXIT and a state
  from which HOST-RESUME-EXIT restarts the same exit with the same values (NIL
  when it could not be read). How is the host's: a stack walk (SBCL), a catch
  frame (CCL), a C frame (ECL), a caught Java ControlTransfer rethrown later
  (ABCL; special bindings made inside are undone here).
- a host-level failure no Lisp handler saw (ABCL: a Java StackOverflowError):
  NIL, :ERROR and a Lisp condition for it; Python gets lisp.LispError.
Default: an UNWIND-PROTECT whose cleanup leaves to this call, so the exit is
dropped and its state is NIL; the outer call then signals LISP-EXIT-LOST.")
  (:method ((host python-host) function)
    (let ((done nil))
      (block boundary
        (unwind-protect
             (return-from boundary
               (values (multiple-value-prog1 (funcall function) (setf done t)) nil nil))
          (unless done
            (return-from boundary (values nil :exit nil))))))))

(defgeneric host-exit-live-p (host state)
  (:documentation "True when the exit STATE (from HOST-CALL-STOPPING-EXITS) can
be resumed here: same thread, target still live (on the stack, the catch
chain …). Default: NIL.")
  (:method ((host python-host) state)
    (declare (ignore state))
    nil))

(defgeneric host-resume-exit (host state)
  (:documentation "Restart the exit STATE describes, values and all. Does not
return. Called once, after HOST-EXIT-LIVE-P. Default: HOST-UNSUPPORTED.")
  (:method ((host python-host) state)
    (declare (ignore state))
    (error 'host-unsupported :host host :operation 'host-resume-exit)))

(defstruct (pending-exit (:constructor %make-pending-exit (state)) (:copier nil))
  "A non-local exit stopped at a callback boundary, to be resumed by the outer
call into Python. STATE is the host's (NIL: it could not be read)."
  (state nil :read-only t)
  (resumed nil))

(defun resume-exit (pending)
  "Restart the exit PENDING describes, or signal LISP-EXIT-LOST. Does not return."
  (let ((state (pending-exit-state pending)))
    (unless (and state
                 (not (pending-exit-resumed pending))
                 (host-exit-live-p *host* state))
      (error 'lisp-exit-lost :exit pending))
    (setf (pending-exit-resumed pending) t)
    (host-resume-exit *host* state)))

;;; Zero-copy views of Lisp vectors

(defgeneric host-call-with-pinned-vector (host vector function)
  (:documentation "Call FUNCTION with a pointer to the data of VECTOR (a
specialized vector, element 0); the data must not move while FUNCTION runs,
callbacks into Lisp and other threads' GCs included. With
:STABLE-LISP-BUFFERS the pointer stays good while VECTOR is reachable.
Needed for :PINNED-VIEWS or :STABLE-LISP-BUFFERS. Default: HOST-UNSUPPORTED.")
  (:method ((host python-host) vector function)
    (declare (ignore vector function))
    (error 'host-unsupported :host host :operation 'host-call-with-pinned-vector)))

;;; Foreign code

(defgeneric host-foreign-symbol-pointer (host name)
  (:documentation "Address of the C symbol NAME (exact, no prefix) in the
loaded libraries, or NIL. Every libpython symbol is resolved through it.
Default: CFFI:FOREIGN-SYMBOL-POINTER.")
  (:method ((host python-host) name)
    (cffi:foreign-symbol-pointer name)))

(defgeneric host-callback-definition (host name return-type args body)
  (:documentation "The form defining the C callback NAME (RETURN-TYPE, ARGS as
in CFFI:DEFCALLBACK, BODY a list of forms). Called when a callback macro
expands, so it applies to callbacks compiled after the host loaded; the
core's own are compiled before (see HOST-CALLBACK-POINTER and
*PYTHON-CALLBACKS*). Default: CFFI:DEFCALLBACK.")
  (:method ((host python-host) name return-type args body)
    `(cffi:defcallback ,name ,return-type ,args ,@body)))

(defgeneric host-callback-pointer (host name)
  (:documentation "The C entry point Python is given for the callback NAME.
A host that must wrap callbacks (a trampoline that attaches a foreign thread)
returns its wrapper here; *PYTHON-CALLBACKS* lists every callback with its
signature. Default: CFFI:GET-CALLBACK.")
  (:method ((host python-host) name)
    (cffi:get-callback name)))

(defvar *boundary-callbacks* '()
  "Names of the callbacks whose body runs behind the callback boundary
(DEFINE-PYTHON-CALLBACK). Only these call HOST-ATTACH-CALLBACK-THREAD and arm
the detach sentinel; a host that keeps foreign threads attached does so for
these only (others, such as tp_dealloc, may run on a thread after its
sentinel fired).")

(defvar *python-callbacks* '()
  "(name return-type arg-types) of every callback the core and its users
defined, newest first.")

(defun %note-callback (name return-type arg-types)
  (setf *python-callbacks*
        (cons (list name return-type arg-types)
              (remove name *python-callbacks* :key #'first))))

(defmacro define-foreign-callback (name return-type (&rest args) &body body)
  "A C callback, defined through the host (HOST-CALLBACK-DEFINITION)."
  `(progn
     ,(host-callback-definition *host* name return-type args body)
     (%note-callback ',name ',return-type ',(mapcar #'second args))
     ',name))

(defmacro python-callback (name)
  "The C pointer of the callback NAME, through the host."
  `(host-callback-pointer *host* ',name))

;;; Compiled code

(defgeneric host-function-name (host function)
  (:documentation "The name of FUNCTION (a symbol, a list such as (SETF X), or
NIL). Default: the third value of FUNCTION-LAMBDA-EXPRESSION.")
  (:method ((host python-host) function)
    (nth-value 2 (function-lambda-expression function))))

(defgeneric host-compile (host form)
  (:documentation "COMPILE the lambda FORM quietly (no notes, no style output):
the module wrappers. → the function. Default: COMPILE.")
  (:method ((host python-host) form)
    (compile nil form)))

(defgeneric host-define-function (host symbol function doc lambda-list)
  (:documentation "Make FUNCTION (a module wrapper) the global function SYMBOL
with docstring DOC, so DOCUMENTATION returns it. LAMBDA-LIST is FUNCTION's (NIL:
unknown), for a host whose compiled functions do not keep theirs. Default:
(SETF FDEFINITION), (SETF DOCUMENTATION).")
  (:method ((host python-host) symbol function doc lambda-list)
    (declare (ignore lambda-list))
    (setf (fdefinition symbol) function)
    (setf (documentation symbol 'function) doc)
    symbol))

(defgeneric host-class-slot-names (host class)
  (:documentation "Names of the slots of CLASS (finalized), a standard or
structure class. Default: CLOSER-MOP:SLOT-DEFINITION-NAME of each
CLOSER-MOP:CLASS-SLOTS.")
  (:method ((host python-host) class)
    (mapcar #'c2mop:slot-definition-name (c2mop:class-slots class))))

(defgeneric host-fasl-type (host)
  (:documentation "Pathname type of the files HOST-COMPILE-FILE writes (the
module cache). Default: \"fasl\".")
  (:method ((host python-host)) "fasl"))

(defgeneric host-compile-file (host source output)
  (:documentation "Compile the file SOURCE (UTF-8, module wrappers) into OUTPUT
(type HOST-FASL-TYPE) quietly, so that LOAD of OUTPUT defines what SOURCE does
and the functions keep their names and lambda lists. → OUTPUT, or NIL when
compiling failed. Default: COMPILE-FILE.")
  (:method ((host python-host) source output)
    (compile-file source :output-file output :external-format :utf-8
                         :verbose nil :print nil)))

;;; Weak tables

(defgeneric host-forget-weak-key (host table)
  (:documentation "Called after every lookup or store in the weak-key hash
table TABLE (from %MAKE-SHARED-HASH-TABLE): drop any strong reference the
table keeps to the key just used, so a key nothing else holds can still be
collected. CCL: its hash tables cache the last key strongly. Default:
nothing.")
  (:method ((host python-host) table)
    (declare (ignore table))
    nil))

(defun %weak-gethash (key table &optional default)
  "GETHASH on a weak-key table, through HOST-FORGET-WEAK-KEY."
  (multiple-value-prog1 (gethash key table default)
    (host-forget-weak-key *host* table)))

(defun (setf %weak-gethash) (value key table &optional default)
  (declare (ignore default))
  (prog1 (setf (gethash key table) value)
    (host-forget-weak-key *host* table)))

(defun %weak-remhash (key table)
  "REMHASH on a weak-key table, through HOST-FORGET-WEAK-KEY."
  (prog1 (remhash key table)
    (host-forget-weak-key *host* table)))

;;; Portable helpers

(defun %make-shared-hash-table (&rest args &key weakness &allow-other-keys)
  "A hash table several threads use at once: :SYNCHRONIZED where the Lisp takes
that keyword (CCL's tables are shared already). ARGS: MAKE-HASH-TABLE's, plus
:WEAKNESS (trivial-garbage)."
  (declare (ignore weakness))
  (handler-case (apply #'tg:make-weak-hash-table :synchronized t args)
    (program-error ()
      (apply #'tg:make-weak-hash-table args))))
