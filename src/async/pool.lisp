(in-package #:python-backend-cffi/async)

;;; The default executor of Lisp async bodies: a thread pool that grows while
;;; its workers wait in PY-AWAIT (#14). A body that py-awaits a coroutine which
;;; awaits another Lisp async function needs a second worker; with a fixed pool
;;; nesting deeper than the pool deadlocked.
;;;
;;; Rule: a job waits in the queue only while *ASYNC-WORKERS* workers are busy
;;; and not blocked. A worker inside PY-AWAIT counts as blocked, so a new
;;; thread starts for the queued job, up to *ASYNC-MAX-WORKERS* in all. Threads
;;; beyond *ASYNC-WORKERS* exit after *ASYNC-KEEP-ALIVE* idle seconds.
;;; Compensation (as Java's ForkJoinPool managed blockers) belongs in
;;; cl-stack-executors (cl-stack-executors#4); this pool stays private until then.

(defvar *async-executor* nil
  "Executor (a CL-STACK-EXECUTORS:EXECUTOR) for PY-ASYNC-FUNCTION bodies. NIL:
the backend's own pool, which grows while bodies wait in PY-AWAIT
(*ASYNC-WORKERS*, *ASYNC-MAX-WORKERS*). An executor given here does not grow:
nesting deeper than its workers deadlocks.")

(defvar *async-workers* 16
  "Workers of the backend's own pool that are not blocked in PY-AWAIT. Read
when the pool is made (first use after START-PYTHON).")

(defvar *async-max-workers* 256
  "Most threads of the backend's own pool, blocked ones included. Nesting
Lisp ↔ Python deeper than this waits for a thread (deadlocks). Read when the
pool is made.")

(defvar *async-keep-alive* 30
  "Seconds a thread beyond *ASYNC-WORKERS* stays idle before it exits. Read
when the pool is made.")

(defvar *worker-pool* nil "In a pool thread: its pool, while not inside PY-AWAIT.")

(defstruct (job (:constructor %make-job (pool thunk)))
  pool
  thunk
  (state :pending))                     ; :pending → :running | :cancelled

(defstruct (pool (:constructor %make-pool (base max keep-alive name)))
  base max keep-alive name
  (lock (bt2:make-lock :name "python-async pool"))
  (cvar (bt2:make-condition-variable :name "python-async pool"))
  (queue '())
  (queue-tail '())
  (queued 0)
  (threads 0)                           ; live workers
  (idle 0)                              ; waiting for a job
  (blocked 0)                           ; inside PY-AWAIT
  (peak 0)
  (serial 0)
  (running t))

(defun make-async-pool (&key (workers *async-workers*) (max-workers *async-max-workers*)
                          (keep-alive *async-keep-alive*) (name "python-async"))
  (check-type workers (integer 1))
  (check-type max-workers (integer 1))
  (check-type keep-alive (real 0))
  (%make-pool workers (max workers max-workers) keep-alive name))

(defun %pool-stats (pool)
  "(:threads :idle :blocked :queued :peak) of POOL, now."
  (bt2:with-lock-held ((pool-lock pool))
    (list :threads (pool-threads pool) :idle (pool-idle pool) :blocked (pool-blocked pool)
          :queued (pool-queued pool) :peak (pool-peak pool))))

(defun %maybe-grow (pool)
  "Under POOL's lock: start a thread when a queued job would wait while fewer
than BASE workers are busy and unblocked."
  (when (and (pool-running pool)
             (> (pool-queued pool) (pool-idle pool))
             (< (- (pool-threads pool) (pool-blocked pool)) (pool-base pool))
             (< (pool-threads pool) (pool-max pool)))
    (incf (pool-threads pool))
    (setf (pool-peak pool) (max (pool-peak pool) (pool-threads pool)))
    (py::%make-thread (lambda () (%pool-worker pool))
                      :name (format nil "~A-~D" (pool-name pool) (incf (pool-serial pool))))))

(defun %pop-job (pool)
  "Under POOL's lock: the next queued job, or NIL."
  (let ((job (pop (pool-queue pool))))
    (when job
      (decf (pool-queued pool))
      (unless (pool-queue pool) (setf (pool-queue-tail pool) '())))
    job))

(defun %take-job (pool)
  "The next job to run (now :RUNNING), or NIL when this thread should exit."
  (let ((lock (pool-lock pool))
        (deadline nil))
    (bt2:with-lock-held (lock)
      (loop
        (loop for job = (%pop-job pool)
              while job
              when (eq (job-state job) :pending)
                do (setf (job-state job) :running)
                   (return-from %take-job job))
        (let ((now (get-internal-real-time)))
          (when (or (not (pool-running pool))
                    (and deadline (>= now deadline)
                         (> (pool-threads pool) (pool-base pool))))
            (decf (pool-threads pool))
            (return nil))
          (unless deadline
            (setf deadline (+ now (ceiling (* (pool-keep-alive pool) internal-time-units-per-second)))))
          (incf (pool-idle pool))
          (unwind-protect
               (bt2:condition-wait (pool-cvar pool) lock
                                   :timeout (max 0.001 (/ (- deadline now) internal-time-units-per-second)))
            (decf (pool-idle pool)))
          ;; A base thread never times out: start its wait over.
          (when (and (>= (get-internal-real-time) deadline)
                     (<= (pool-threads pool) (pool-base pool)))
            (setf deadline nil)))))))

(defun %pool-worker (pool)
  (let ((*worker-pool* pool)
        (counted t))
    (unwind-protect
         (loop
           (let ((job (%take-job pool)))
             (unless job
               (setf counted nil)        ; %TAKE-JOB took this thread off the count
               (return))
             (let ((thunk (shiftf (job-thunk job) nil)))
               ;; The thunk (%RUN-BODY) handles its own conditions.
               (ignore-errors (funcall thunk)))))
      ;; Left by a non-local exit (thread aborted): off the count too.
      (when counted
        (bt2:with-lock-held ((pool-lock pool))
          (decf (pool-threads pool)))))))

(defun %pool-submit (pool thunk)
  "Queue THUNK on POOL. → the job."
  (let ((job (%make-job pool thunk)))
    (bt2:with-lock-held ((pool-lock pool))
      (unless (pool-running pool)
        (error 'asyncio-loop-error :message "the async pool is shut down"))
      (let ((cell (list job)))
        (if (pool-queue pool)
            (setf (cdr (pool-queue-tail pool)) cell)
            (setf (pool-queue pool) cell))
        (setf (pool-queue-tail pool) cell))
      (incf (pool-queued pool))
      (%maybe-grow pool)
      (bt2:condition-notify (pool-cvar pool)))
    job))

(defun %job-cancel (job)
  "Drop JOB if it has not started. → T when it is now cancelled."
  (let ((pool (job-pool job)))
    (bt2:with-lock-held ((pool-lock pool))
      (case (job-state job)
        (:pending
         (setf (job-state job) :cancelled
               (job-thunk job) nil)
         (when (member job (pool-queue pool))
           (setf (pool-queue pool) (delete job (pool-queue pool))
                 (pool-queue-tail pool) (last (pool-queue pool)))
           (decf (pool-queued pool)))
         t)
        (:cancelled t)))))

(defun %pool-shutdown (pool)
  "Stop POOL: queued jobs are dropped, running ones finish, threads exit."
  (bt2:with-lock-held ((pool-lock pool))
    (setf (pool-running pool) nil)
    (loop for job = (%pop-job pool)
          while job
          do (setf (job-state job) :cancelled (job-thunk job) nil))
    (bt2:condition-broadcast (pool-cvar pool))))

(defun call-blocking (function)
  "Call FUNCTION, a wait; inside a pool thread the pool counts this thread as
blocked meanwhile, so a queued job gets another thread."
  (let ((pool *worker-pool*))
    (if (null pool)
        (funcall function)
        (let ((*worker-pool* nil))
          (bt2:with-lock-held ((pool-lock pool))
            (incf (pool-blocked pool))
            (%maybe-grow pool))
          (unwind-protect (funcall function)
            (bt2:with-lock-held ((pool-lock pool))
              (decf (pool-blocked pool))))))))

;;; The pool of the running interpreter

(defvar *own-executor* nil)

(defun %executor ()
  "*ASYNC-EXECUTOR*, else the backend's own pool (made here on first use)."
  (or *async-executor*
      (bt2:with-recursive-lock-held (*async-lock*)
        (or *own-executor* (setf *own-executor* (make-async-pool))))))

(defun %shutdown-executor ()
  (let ((pool (bt2:with-recursive-lock-held (*async-lock*) (shiftf *own-executor* nil))))
    (when pool (%pool-shutdown pool))))

(defun %submit (executor thunk)
  "Run THUNK on EXECUTOR (an executor or a pool). → a function of no
arguments that drops THUNK unless it has started."
  (etypecase executor
    (pool (let ((job (%pool-submit executor thunk)))
            (lambda () (%job-cancel job))))
    (ex:executor (let ((future (ex:executor-submit executor thunk)))
                   (lambda () (ex:future-cancel future))))))
