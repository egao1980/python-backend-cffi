(in-package #:python-backend-cffi)

;;; The SBCL host (x86-64, arm64): the host protocol of src/host.lisp on SBCL
;;; internals. Capabilities: exact exits, pinned views, foreign-thread
;;; callbacks. Loaded by the umbrella system on SBCL, after the core.

(eval-when (:compile-toplevel :load-toplevel :execute)
  ;; SBCL 2.x: %CONTINUE-UNWIND takes no arguments (the unwind state is on the stack).
  (let ((type (sb-int:info :function :type 'sb-c::%continue-unwind)))
    (when (and (typep type 'sb-kernel:fun-type) (sb-kernel:fun-type-required type))
      (error "python-backend-cffi needs an SBCL whose %CONTINUE-UNWIND takes no arguments (2.2 or later)."))))

(defclass sbcl-host (python-host) ()
  (:documentation "SBCL on x86-64 and arm64."))

(defmethod host-name ((host sbcl-host)) "SBCL")

(defmethod host-capability-list ((host sbcl-host))
  '(:exact-exits :pinned-views :foreign-thread-callbacks))

;;; Float traps: the loading thread's traps for Lisp code run from Python.

(defvar *lisp-float-traps* (getf (sb-int:get-floating-point-modes) :traps)
  "Float traps for Lisp code run from Python: those of the loading thread.")

(defmethod host-call-with-lisp-float-traps ((host sbcl-host) function)
  (let ((saved (sb-int:get-floating-point-modes)))
    (unwind-protect
         (progn
           (sb-int:set-floating-point-modes :traps *lisp-float-traps*
                                            :accrued-exceptions '() :current-exceptions '())
           (funcall function))
      (apply #'sb-int:set-floating-point-modes saved))))

;;; Threads

(defmethod host-finalizer-thread-p ((host sbcl-host))
  (eq sb-thread:*current-thread* sb-impl::*finalizer-thread*))

;;; SBCL threads run C on their own stack (arm64: the alien stack; x86-64: the
;;; control stack), not the pthread stack Python measures. 3.14+ compares stack
;;; addresses: with wrong bounds it defers every deallocation on the thread.
;;; (Plain functions: PCL's method walker refuses SBCL's internal special forms.)
(defun %native-stack-region ()
  "→ start, size of the C stack the calling thread is on, or NIL."
  (let ((sp #+arm64 (sb-kernel:get-lisp-obj-address (sb-c::%primitive sb-vm::current-nsp))
            #-arm64 (sb-sys:sap-int (sb-kernel:current-sp))))
    (multiple-value-bind (start end)
        #+arm64 (let ((start (sb-sys:sap-ref-word (sb-thread::current-thread-sap)
                                                  (* sb-vm::thread-alien-stack-start-slot sb-vm:n-word-bytes))))
                  (values start (+ start (sb-alien:extern-alien "thread_alien_stack_size" sb-alien:unsigned-int))))
        #-arm64 (values (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-start*)
                        (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-end*))
      (when (< start sp end)
        (values start (- end start))))))

(defmethod host-thread-stack-bounds ((host sbcl-host))
  (%native-stack-region))

;;; Pinned views: a pinned extent on the calling thread's stack pins the
;;; vector for every thread's GC.

(defmethod host-call-with-pinned-vector ((host sbcl-host) vector function)
  (sb-sys:with-pinned-objects (vector)
    (funcall function (sb-sys:vector-sap vector))))

;;; Names and compiling

(defmethod host-function-name ((host sbcl-host) function)
  (sb-kernel:%fun-name function))

(defmethod host-compile ((host sbcl-host) form)
  (handler-bind ((sb-ext:compiler-note #'muffle-warning))
    (compile nil form)))

;;; Non-local exits through Python frames.
;;;
;;; A throw / return-from / go / restart leaving a callback must not unwind the
;;; C frames below it. WITH-EXITS-STOPPED sits at the callback boundary: an
;;; unwind passing it is stopped, its target unwind block and values are saved
;;; in an SBCL-EXIT, and control goes to the boundary. Python then unwinds
;;; normally (LispUnwind exception); the outer WITH-PYTHON calls RESUME-EXIT,
;;; which restarts the same unwind on the Lisp side, values and all.
;;;
;;; How: SBCL runs an unwind-protect cleanup as a subroutine of the UNWIND
;;; assembly routine, which has pushed (block start count) right below the
;;; cleanup's stack pointer. The cleanup reads them (checked against the block
;;; the uwp entry hands over), copies the values, and transfers out. Resuming
;;; calls %UNWIND with the same block and the values laid out as a sender would.
;;; Single-value senders pass the value itself in START with COUNT 0.

(defstruct (sbcl-exit (:constructor %make-sbcl-exit) (:copier nil))
  "An SBCL unwind stopped at a callback boundary."
  (block 0 :read-only t)                ; unwind block address, as a fixnum
  (start nil :read-only t)              ; COUNT 0: the single value (or junk)
  (count 0 :read-only t)
  (values '() :read-only t)
  (thread nil :read-only t))

(defconstant +word+ sb-vm:n-word-bytes)

(defmacro %capture-unwind (next)
  "Inline at a cleanup entry, before any call: the in-flight unwind to NEXT as an
SBCL-EXIT, or NIL when the stack does not look as expected."
  `(let* ((sp (sb-sys:sap-int (sb-kernel:current-sp)))
          (block-raw (sb-kernel:get-lisp-obj-address ,next)))
     (multiple-value-bind (block-offset start-offset count-offset)
         #+x86-64 (values (* 3 +word+) (* 2 +word+) +word+)
         #+arm64 (values (* -4 +word+) (* -3 +word+) (* -2 +word+))
         #-(or x86-64 arm64) (values nil nil nil)
       (sb-sys:without-gcing
         (when (and block-offset
                    (= block-raw (sb-sys:sap-ref-word (sb-sys:int-sap sp) block-offset)))
           (let ((count (ash (sb-sys:sap-ref-word (sb-sys:int-sap sp) count-offset)
                             (- sb-vm:n-fixnum-tag-bits)))
                 (start-raw (sb-sys:sap-ref-word (sb-sys:int-sap sp) start-offset)))
             (when (<= 0 count call-arguments-limit)
               (%make-sbcl-exit
                :block ,next
                :count count
                :start (if (zerop count)
                           (sb-sys:sap-ref-lispobj (sb-sys:int-sap sp) start-offset)
                           nil)
                :values (loop for i below count
                              collect #+x86-64 (sb-sys:sap-ref-lispobj (sb-sys:int-sap start-raw)
                                                                       (- (* +word+ (1+ i))))
                                      #-x86-64 (sb-sys:sap-ref-lispobj (sb-sys:int-sap start-raw)
                                                                       (* +word+ i)))
                :thread sb-thread:*current-thread*))))))))

(defmacro with-exits-stopped ((pending) protected &body on-exit)
  "PROTECTED's values. An unwind leaving PROTECTED runs ON-EXIT with PENDING
bound to the saved exit (NIL when it could not be saved); ON-EXIT runs
mid-unwind and must transfer control out."
  (let ((drop (gensym "DROP")) (exit (gensym "EXIT")) (next (gensym "NEXT")))
    `(block ,drop
       (let ((,next (block ,exit
                      (sb-c::%within-cleanup :unwind-protect
                        (sb-c::%unwind-protect (sb-c::%escape-fun ,exit) nil)
                        (return-from ,drop ,protected)))))
         (declare (optimize (sb-c::insert-debug-catch 0)))
         (let ((,pending (%capture-unwind ,next)))
           ,@on-exit)
         (sb-c::%continue-unwind)))))

(defun %call-stopping-exits (function)
  (block boundary
    (with-exits-stopped (pending)
        (values (funcall function) nil nil)
      (return-from boundary (values nil :exit pending)))))

(defmethod host-call-stopping-exits ((host sbcl-host) function)
  (%call-stopping-exits function))

(defun %uwp-chain-member-p (uwp)
  "True when the unwind-protect block address UWP (0: none) is on this thread's chain."
  (or (zerop uwp)
      (loop for block = (sb-sys:sap-int (sb-di::current-uwp-block-sap))
              then (sb-sys:sap-ref-word (sb-sys:int-sap block) (* sb-vm:unwind-block-uwp-slot +word+))
            until (zerop block)
            thereis (= block uwp))))

(defmethod host-exit-live-p ((host sbcl-host) (exit sbcl-exit))
  ;; Is the target still on this thread's stack, below us? (As SBCL's own check.)
  (let* ((block (sb-kernel:get-lisp-obj-address (sbcl-exit-block exit)))
         (sp (sb-sys:sap-int (sb-kernel:current-sp)))
         (start (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-start*))
         (end (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-end*)))
    (and (eq (sbcl-exit-thread exit) sb-thread:*current-thread*)
         (< start block end)
         #+x86-64 (> block sp)
         #-x86-64 (< block sp)
         (%uwp-chain-member-p
          (sb-sys:sap-ref-word (sb-sys:int-sap block) (* sb-vm:unwind-block-uwp-slot +word+))))))

(defmethod host-resume-exit ((host sbcl-host) (exit sbcl-exit))
  (let ((block (sbcl-exit-block exit)))
    (if (zerop (sbcl-exit-count exit))
        (sb-c:%unwind block (sbcl-exit-start exit) 0)
        (apply (lambda (sb-int:&more context count)
                 ;; x86-64 senders point one word above the first value.
                 (sb-c:%unwind block
                               (sb-kernel:%make-lisp-obj
                                (+ (sb-kernel:get-lisp-obj-address context)
                                   #+x86-64 +word+ #-x86-64 0))
                               count))
               (sbcl-exit-values exit)))))

(setf *host* (make-instance 'sbcl-host))
