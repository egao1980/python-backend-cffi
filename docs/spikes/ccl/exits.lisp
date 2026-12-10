;;; CCL host: stop a non-local exit at the callback boundary, resume it later.
;;;
;;; On CCL every exit that leaves a function (THROW, non-local RETURN-FROM and GO,
;;; INVOKE-RESTART, HANDLER-CASE) is a THROW through .SPthrow to a catch frame:
;;; RETURN-FROM / GO use a fresh (NIL) cons as the tag, RESTART-CASE the restart
;;; cluster list. .SPthrow → .SPnthrowvalues calls each unwind-protect cleanup as a
;;; subroutine with a boxed temp-stack frame on top: [link, 0, nargs, v0 … vn-1,
;;; remaining-frame-count]. CCL's own CCL::%THROWING-THROUGH-CLEANUP-P reads it.
;;;
;;; A cleanup at the boundary reads (target catch frame, tag, values), then throws
;;; to a catch of its own (a throw from a cleanup supersedes the first one; the
;;; nthrow subroutine frame and its temp-stack frame are dropped). After Python
;;; has unwound, RESUME-EXIT checks that the target frame is still on this
;;; thread's catch chain and is the first frame with that tag, then THROWs again.
(in-package :spike)

;; RETURN-FROM / GO tags and restart clusters are stack-allocated in the target's
;; frame: never print or touch TAG once the target may be gone (EQ only).
(defstruct (pending-exit (:print-object (lambda (p s) (print-unreadable-object (p s :type t)
                                                         (format s "~D value~:P to frame #x~X" (length (pending-exit-values p)) (pending-exit-frame-address p))))))
  tag values frame-address thread (resumed nil))

(defun %catch-chain ()
  (loop for cf = (ccl::%catch-top (ccl::%current-tcr)) then (ccl::%svref cf target::catch-frame.link-cell)
        while (and cf (not (eql cf 0)))
        collect cf))

(defun %capture-exit ()
  "Inside a boundary cleanup reached by a throw: the exit as a PENDING-EXIT, or NIL."
  (let* ((tsp (ccl::%current-tsp))
         (nodes (- (ccl::%lisp-word-ref tsp 0) tsp)))
    (declare (fixnum tsp nodes))
    (when (>= nodes 6)
      (let ((nargs (ccl::%lisp-word-ref tsp 2)))
        (when (and (typep nargs 'fixnum) (<= 1 nargs call-arguments-limit)
                   (< (+ 3 nargs) nodes))
          (let ((count (ccl::%lisp-word-ref tsp (+ 3 nargs))))
            (when (and (typep count 'fixnum) (<= 0 count 100000))
              (let ((cf (ccl::%catch-top (ccl::%current-tcr))))
                (dotimes (i count) (setf cf (ccl::%svref cf target::catch-frame.link-cell)))
                (make-pending-exit
                 :tag (ccl::%svref cf target::catch-frame.catch-tag-cell)
                 :frame-address (ccl::%address-of cf)
                 :values (loop for i below nargs collect (ccl::%lisp-word-ref tsp (+ 3 i)))
                 :thread ccl:*current-process*)))))))))

(defmacro with-exits-stopped ((pending &key unless) protected &body on-exit)
  "PROTECTED's values. A throw leaving PROTECTED is stopped here: ON-EXIT runs with
PENDING bound to the saved exit (NIL if it could not be read), and its value is
returned. A throw while the form UNLESS is true passes (the boundary's own exits)."
  (let ((done (gensym "DONE")) (tag (gensym "TAG")) (drop (gensym "DROP")))
    `(let ((,done nil) (,tag (list :boundary)))
       (block ,drop
         (let ((,pending (catch ,tag
                           (unwind-protect
                                (return-from ,drop (multiple-value-prog1 ,protected (setf ,done t)))
                             (unless (or ,done ,unless)
                               (throw ,tag (%capture-exit)))))))
           ,@on-exit)))))

(defun exit-live-p (p)
  "Same thread, target frame on the catch chain, and the first frame with its tag."
  (and (eq (pending-exit-thread p) ccl:*current-process*)
       (let ((first (find (pending-exit-tag p) (%catch-chain)
                          :key (lambda (cf) (ccl::%svref cf target::catch-frame.catch-tag-cell)))))
         (and first (= (ccl::%address-of first) (pending-exit-frame-address p))))))

(define-condition lisp-exit-lost (control-error) ((exit :initarg :exit :reader lost-exit))
  (:report (lambda (c s) (format s "Lisp exit ~S can no longer be resumed" (lost-exit c)))))

(defun resume-exit (p)
  (unless (and (not (pending-exit-resumed p)) (exit-live-p p))
    (error 'lisp-exit-lost :exit p))
  (setf (pending-exit-resumed p) t)
  (throw (pending-exit-tag p) (values-list (pending-exit-values p))))
