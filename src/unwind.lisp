(in-package #:python-backend-cffi)

;;; Non-local exits through Python frames (SBCL internals, x86-64 and arm64).
;;;
;;; A throw / return-from / go / restart leaving a callback must not unwind the
;;; C frames below it. WITH-EXITS-STOPPED sits at the callback boundary: an
;;; unwind passing it is stopped, its target unwind block and values are saved
;;; in a PENDING-EXIT, and control goes to the boundary. Python then unwinds
;;; normally (LispUnwind exception); the outer WITH-PYTHON calls RESUME-EXIT,
;;; which restarts the same unwind on the Lisp side, values and all.
;;;
;;; How: SBCL runs an unwind-protect cleanup as a subroutine of the UNWIND
;;; assembly routine, which has pushed (block start count) right below the
;;; cleanup's stack pointer. The cleanup reads them (checked against the block
;;; the uwp entry hands over), copies the values, and transfers out. Resuming
;;; calls %UNWIND with the same block and the values laid out as a sender would.
;;; Single-value senders pass the value itself in START with COUNT 0.

(eval-when (:compile-toplevel :load-toplevel :execute)
  ;; SBCL 2.x: %CONTINUE-UNWIND takes no arguments (the unwind state is on the stack).
  (let ((type (sb-int:info :function :type 'sb-c::%continue-unwind)))
    (when (and (typep type 'sb-kernel:fun-type) (sb-kernel:fun-type-required type))
      (error "python-backend-cffi needs an SBCL whose %CONTINUE-UNWIND takes no arguments (2.2 or later)."))))

(defstruct (pending-exit (:constructor %make-pending-exit) (:copier nil) (:predicate pending-exit-p))
  "An unwind stopped at a callback boundary, to be resumed by the outer call."
  (block 0 :read-only t)                ; unwind block address, as a fixnum
  (start nil :read-only t)              ; COUNT 0: the single value (or junk)
  (count 0 :read-only t)
  (values '() :read-only t)
  (thread nil :read-only t)
  (resumed nil))

(defconstant +word+ sb-vm:n-word-bytes)

(defmacro %capture-unwind (next)
  "Inline at a cleanup entry, before any call: the in-flight unwind to NEXT as a
PENDING-EXIT, or NIL when the stack does not look as expected."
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
               (%make-pending-exit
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

(defmacro with-exits-stopped ((pending &key unless) protected &body on-exit)
  "PROTECTED's values. An unwind leaving PROTECTED (unless the form UNLESS is
true then) runs ON-EXIT with PENDING bound to the saved exit (NIL when it could
not be saved); ON-EXIT runs mid-unwind and must transfer control out."
  (let ((drop (gensym "DROP")) (exit (gensym "EXIT")) (next (gensym "NEXT")))
    `(block ,drop
       (let ((,next (block ,exit
                      (sb-c::%within-cleanup :unwind-protect
                        (sb-c::%unwind-protect (sb-c::%escape-fun ,exit) nil)
                        (return-from ,drop ,protected)))))
         (declare (optimize (sb-c::insert-debug-catch 0)))
         (unless ,unless
           (let ((,pending (%capture-unwind ,next)))
             ,@on-exit))
         (sb-c::%continue-unwind)))))

(defun %uwp-chain-member-p (uwp)
  "True when the unwind-protect block address UWP (0: none) is on this thread's chain."
  (or (zerop uwp)
      (loop for block = (sb-sys:sap-int (sb-di::current-uwp-block-sap))
              then (sb-sys:sap-ref-word (sb-sys:int-sap block) (* sb-vm:unwind-block-uwp-slot +word+))
            until (zerop block)
            thereis (= block uwp))))

(defun %exit-live-p (pending)
  "Is the target still on this thread's stack, below us? (As SBCL's own check.)"
  (let* ((block (sb-kernel:get-lisp-obj-address (pending-exit-block pending)))
         (sp (sb-sys:sap-int (sb-kernel:current-sp)))
         (start (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-start*))
         (end (sb-kernel:get-lisp-obj-address sb-vm:*control-stack-end*)))
    (and (eq (pending-exit-thread pending) sb-thread:*current-thread*)
         (< start block end)
         #+x86-64 (> block sp)
         #-x86-64 (< block sp)
         (%uwp-chain-member-p
          (sb-sys:sap-ref-word (sb-sys:int-sap block) (* sb-vm:unwind-block-uwp-slot +word+))))))

(defun resume-exit (pending)
  "Restart the unwind PENDING describes. Does not return."
  (unless (and (not (pending-exit-resumed pending)) (%exit-live-p pending))
    (error 'lisp-exit-lost :exit pending))
  (setf (pending-exit-resumed pending) t)
  (let ((block (pending-exit-block pending)))
    (if (zerop (pending-exit-count pending))
        (sb-c:%unwind block (pending-exit-start pending) 0)
        (apply (lambda (sb-int:&more context count)
                 ;; x86-64 senders point one word above the first value.
                 (sb-c:%unwind block
                               (sb-kernel:%make-lisp-obj
                                (+ (sb-kernel:get-lisp-obj-address context)
                                   #+x86-64 +word+ #-x86-64 0))
                               count))
               (pending-exit-values pending)))))
