(in-package #:python-backend-cffi)

;;; The CCL host (Clozure CL 1.14, x86-64 and arm64): the host protocol of
;;; src/host.lisp on CCL internals. Capabilities: exact exits, foreign-thread
;;; callbacks. No pinned views (CCL pins only under WITHOUT-GCING, so a :LISP
;;; buffer takes the COPY-BUFFER path). Loaded by the umbrella system on CCL,
;;; after the core. Spike: docs/spikes/ccl/ (exits.lisp, probe-exits-x86.lisp).
;;; Guard test for the internals read here: tests/ccl-exits-test.lisp.

(defclass ccl-host (python-host) ()
  (:documentation "Clozure CL on x86-64 and arm64."))

(defmethod host-name ((host ccl-host)) "CCL")

;;; :FOREIGN-THREAD-CALLBACKS only where CCL keeps its thread record in TLS
;;; (Linux, FreeBSD x86-64). Elsewhere (macOS) it uses pthread TSD, which
;;; pthread clears before CCL's destructor runs: a Python thread that called
;;; Lisp and ends while another thread starts a GC takes the GC's suspend
;;; signal with no thread record, makes a new one under the lock the GC holds,
;;; and the image hangs (lisp-kernel/thread_manager.c, shutdown_thread_tcr and
;;; suspend_resume_handler). Callbacks from Python threads still run there;
;;; their end can hang.
(defmethod host-capability-list ((host ccl-host))
  #+(and x86-64 (or linux freebsd)) '(:exact-exits :foreign-thread-callbacks)
  #-(and x86-64 (or linux freebsd)) '(:exact-exits))

;;; Float traps. x86-64: real traps; CCL's ff-call keeps Lisp's MXCSR (not on
;;; Windows), so mask them around the call and clear the flags Python left.
;;; Callbacks run with the loading thread's traps. arm64: CCL never enables
;;; FP traps there, so there is nothing to do either way.

#+x86-64
(progn
  (defvar *lisp-fpu-mode* (ccl:get-fpu-mode)
    "FPU mode (traps) for Lisp code run from Python: the loading thread's.")

  (defun %call-with-fpu-mode (mode function)
    (let ((saved (ccl:get-fpu-mode)))
      (unwind-protect
           (progn (ccl::%set-mxcsr-status 0)
                  (apply #'ccl:set-fpu-mode mode)
                  (funcall function))
        (ccl::%set-mxcsr-status 0)
        (apply #'ccl:set-fpu-mode saved))))

  (defmethod host-call-with-foreign-float-traps ((host ccl-host) function)
    (%call-with-fpu-mode '(:overflow nil :underflow nil :division-by-zero nil
                           :invalid nil :inexact nil)
                         function))

  (defmethod host-call-with-lisp-float-traps ((host ccl-host) function)
    (%call-with-fpu-mode *lisp-fpu-mode* function)))

#-x86-64
(progn
  (defmethod host-call-with-foreign-float-traps ((host ccl-host) function)
    (funcall function))

  (defmethod host-call-with-lisp-float-traps ((host ccl-host) function)
    (funcall function)))

;;; Threads. Lisp threads run C on their pthread stack: CPython's own stack
;;; bounds are right, nothing to report. Python's threads call in natively.
;;;
;;; Finalizers (trivial-garbage → TERMINATE-WHEN-UNREACHABLE) run in the
;;; Initial process, from DRAIN-TERMINATION-QUEUE after a GC, which holds the
;;; termination lock while it calls them: that process holding that lock is
;;; "the finalizer thread". The Initial process calls Python freely otherwise.

;;; CCL 1.14: a foreign thread's first callback makes its process
;;; (%FOREIGN-THREAD-INITIALIZE → MAKE-PROCESS) under the all-processes lock.
;;; When another thread holds that lock (several Python threads entering Lisp
;;; at once, free-threaded builds), the wait reads the whostate cell of
;;; *CURRENT-PROCESS*, still NIL there: no applicable method, the image dies.
;;; A cell for "no process yet" lets the wait go on.
(defmethod ccl::process-whostate-cell ((process null))
  (list "Foreign thread start"))

(defmethod host-finalizer-thread-p ((host ccl-host))
  (eq (ccl::%%lock-owner ccl::*termination-population-lock*) ccl:*current-process*))

;;; Weak tables: a CCL hash table caches the last key it found or stored
;;; (nhash.vector.cache-key), strongly; a weak-key table then keeps that key
;;; alive (the last view in *BUFFER-INFO* held its exporter). Store and remove
;;; a key of our own: REMHASH of the cached key empties the cache.
;;; Not fixable here: CCL's GC also marks the key in a weak table's first
;;; pair strongly (lisp-kernel/gc-common.c, one word past the header; #41).

(defmethod host-forget-weak-key ((host ccl-host) table)
  (setf (gethash '%forget-weak-key table) nil)
  (remhash '%forget-weak-key table)
  nil)

;;; Names

(defmethod host-function-name ((host ccl-host) function)
  (ccl:function-name function))

;;; Non-local exits through Python frames.
;;;
;;; On CCL every exit that leaves a function (THROW, non-local RETURN-FROM and
;;; GO, INVOKE-RESTART, HANDLER-CASE) is a throw to a catch frame. RETURN-FROM
;;; and GO use a fresh cons as the tag, RESTART-CASE the restart cluster.
;;; The kernel's nthrow code calls each unwind-protect cleanup as a subroutine
;;; with its state on top of the temp stack: the values and the number of
;;; catch frames still to pass. The boundary's cleanup reads that state (the
;;; target catch frame, its tag, the values), then throws to a catch of its own,
;;; which supersedes the first throw. After Python has unwound, the exit is
;;; resumed by throwing again, once the target is checked to be live: same
;;; thread, its catch frame still on the chain, and the first one with its tag.
;;;
;;; Temp stack frame at a cleanup reached by .SPthrow (words from %CURRENT-TSP):
;;;   arm64:  [link, 0, nargs, v0 … vn-1, frame-count]
;;;   x86-64: one value [link, sp, ra, frame-count, v0];
;;;           more      [link, sp, nargs, ra, frame-count, v0 … vn-1]
;;;           (the layout CCL::%THROWING-THROUGH-CLEANUP-P reads; ra has no
;;;           function when .SPthrow called the nthrow code)

(defstruct (ccl-exit (:constructor %make-ccl-exit) (:copier nil))
  "A CCL throw stopped at a callback boundary."
  ;; TAG may be stack-allocated in the target's frame (RETURN-FROM, GO,
  ;; restarts): compared with EQ only, never printed or touched once the
  ;; target may be gone.
  (tag nil :read-only t)
  (frame 0 :read-only t)                ; address of the target catch frame
  (values '() :read-only t)
  (thread nil :read-only t))

(defmethod print-object ((exit ccl-exit) stream)
  (print-unreadable-object (exit stream :type t :identity t)
    (format stream "~D value~:P to catch frame #x~X"
            (length (ccl-exit-values exit)) (ccl-exit-frame exit))))

(defun %catch-frame-at (count)
  "The catch frame COUNT links below the top one."
  (let ((cf (ccl::%catch-top (ccl::%current-tcr))))
    (dotimes (i count cf)
      (setf cf (ccl::%svref cf target::catch-frame.link-cell)))))

(defun %make-exit-to (count values)
  (let ((cf (%catch-frame-at count)))
    (%make-ccl-exit :tag (ccl::%svref cf target::catch-frame.catch-tag-cell)
                    :frame (ccl::%address-of cf)
                    :values values
                    :thread ccl:*current-process*)))

(defun %plausible-count-p (x)
  (and (typep x 'fixnum) (<= 0 x 100000)))

#+arm64
(defun %capture-exit ()
  "Called from a boundary cleanup reached by a throw: the exit as a CCL-EXIT,
or NIL when the temp stack does not look as expected."
  (let* ((tsp (ccl::%current-tsp))
         (nodes (- (ccl::%lisp-word-ref tsp 0) tsp)))
    (declare (fixnum tsp nodes))
    (when (>= nodes 4)
      (let ((nargs (ccl::%lisp-word-ref tsp 2)))
        (when (and (typep nargs 'fixnum) (<= 0 nargs call-arguments-limit)
                   (< (+ 3 nargs) nodes))
          (let ((count (ccl::%lisp-word-ref tsp (+ 3 nargs))))
            (when (%plausible-count-p count)
              (%make-exit-to count (loop for i below nargs
                                         collect (ccl::%lisp-word-ref tsp (+ 3 i)))))))))))

#+x86-64
(defun %capture-exit ()
  "Called from a boundary cleanup reached by a throw: the exit as a CCL-EXIT,
or NIL when the temp stack does not look as expected."
  (let* ((tsp (ccl::%current-tsp))
         (single (not (typep (ccl::%lisp-word-ref tsp 2) 'fixnum)))
         (ra (ccl::%lisp-word-ref tsp (if single 2 3)))
         (count (ccl::%lisp-word-ref tsp (if single 3 4))))
    (declare (fixnum tsp))
    (when (and (null (ccl::%return-address-function ra))
               (%plausible-count-p count))
      (if single
          (%make-exit-to count (list (ccl::%lisp-word-ref tsp 4)))
          (let ((nargs (ccl::%lisp-word-ref tsp 2)))
            (when (<= 0 nargs call-arguments-limit)
              (%make-exit-to count (loop for i below nargs
                                         collect (ccl::%lisp-word-ref tsp (+ 5 i))))))))))

(defmacro with-exits-stopped ((pending) protected &body on-exit)
  "PROTECTED's values. A throw leaving PROTECTED is stopped here: ON-EXIT runs
with PENDING bound to the saved exit (NIL if it could not be read)."
  (let ((done (gensym "DONE")) (tag (gensym "TAG")) (drop (gensym "DROP")))
    `(let ((,done nil) (,tag (list :boundary)))
       (block ,drop
         (let ((,pending (catch ,tag
                           (unwind-protect
                                (return-from ,drop (multiple-value-prog1 ,protected (setf ,done t)))
                             (unless ,done
                               (throw ,tag (%capture-exit)))))))
           ,@on-exit)))))

(defun %call-stopping-exits (function)
  (block boundary
    (with-exits-stopped (pending)
        (values (funcall function) nil nil)
      (return-from boundary (values nil :exit pending)))))

(defmethod host-call-stopping-exits ((host ccl-host) function)
  (%call-stopping-exits function))

(defun %catch-chain-target (tag)
  "The first catch frame on this thread's chain whose tag is TAG (EQ), or NIL."
  (loop for cf = (ccl::%catch-top (ccl::%current-tcr))
          then (ccl::%svref cf target::catch-frame.link-cell)
        while (and cf (not (eql cf 0)))
        when (eq (ccl::%svref cf target::catch-frame.catch-tag-cell) tag)
          return cf))

(defmethod host-exit-live-p ((host ccl-host) (exit ccl-exit))
  (and (eq (ccl-exit-thread exit) ccl:*current-process*)
       (let ((cf (%catch-chain-target (ccl-exit-tag exit))))
         (and cf (= (ccl::%address-of cf) (ccl-exit-frame exit))))))

(defmethod host-resume-exit ((host ccl-host) (exit ccl-exit))
  (throw (ccl-exit-tag exit) (values-list (ccl-exit-values exit))))

(setf *host* (make-instance 'ccl-host))
