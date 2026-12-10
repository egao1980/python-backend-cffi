;;; Q3: a non-local exit leaving a callback is stopped at the callback boundary,
;;; Python unwinds normally (exception + finally), then the exit is resumed
;;; exactly, values included. ECL internals, through a small C shim.
;;;
;;; ECL: ecl_unwind(env, fr) walks the frame stack from the top, stops at the
;;; first ECL_PROTECT_TAG frame (an unwind-protect) and longjmps there, with
;;; env->frs_stack.nlj_fr = the final target and the values in env->values.
;;; The shim pushes its own PROTECT frame at the boundary: when an unwind lands
;;; there it records the target (as an index: the frame stack may be
;;; reallocated) and the values, pops its frame and returns normally. Resuming
;;; is ecl_unwind to the same frame with the values put back.
(in-package #:spike)

(ffi:clines "
#include <ecl/ecl.h>

/* Call THUNK. Normal: (:values v...). An unwind leaving it: (:exit env index tag n (v...)). */
static cl_object spike_call_stopping_exits(cl_object thunk)
{
  const cl_env_ptr env = ecl_process_env();
  volatile cl_object out = ECL_NIL;
  {
    ecl_frs_push(env, ECL_PROTECT_TAG);
    if (__ecl_frs_push_result == 0) {
      cl_object v = ecl_function_dispatch(env, thunk)(0);
      cl_index n = env->nvalues, i;
      cl_object list = ECL_NIL;
      env->values[0] = v;
      for (i = n; i-- > 0; ) list = ecl_cons(env->values[i], list);
      out = ecl_cons(ecl_make_keyword(\"VALUES\"), list);
    } else {
      /* ecl_unwind has reset the bds / run stack / ihs to this frame already. */
      ecl_frame_ptr target = env->frs_stack.nlj_fr;
      cl_index n = env->nvalues, i;
      cl_object list = ECL_NIL;
      for (i = n; i-- > 0; ) list = ecl_cons(env->values[i], list);
      out = cl_list(6, ecl_make_keyword(\"EXIT\"),
                    ecl_make_fixnum((cl_fixnum)(cl_index)env),
                    ecl_make_fixnum(target - env->frs_stack.org),
                    target->frs_val, ecl_make_fixnum(n), list);
    }
    ecl_frs_pop(env);
  }
  env->nvalues = 1;
  return out;
}

/* Resume (:exit env index tag n values). Returns NIL only when the target is gone. */
static cl_object spike_resume_exit(cl_object exit)
{
  const cl_env_ptr env = ecl_process_env();
  cl_object e = ECL_CONS_CDR(exit);
  cl_index owner = ecl_fixnum(ECL_CONS_CAR(e)); e = ECL_CONS_CDR(e);
  cl_index index = ecl_fixnum(ECL_CONS_CAR(e)); e = ECL_CONS_CDR(e);
  cl_object tag = ECL_CONS_CAR(e); e = ECL_CONS_CDR(e);
  cl_index n = ecl_fixnum(ECL_CONS_CAR(e)); e = ECL_CONS_CDR(e);
  cl_object vals = ECL_CONS_CAR(e);
  ecl_frame_ptr fr = env->frs_stack.org + index;
  cl_index i = 0;
  if (owner != (cl_index)env || fr > env->frs_stack.top || fr->frs_val != tag
      || tag == ECL_PROTECT_TAG || tag == ECL_DUMMY_TAG) {
    env->nvalues = 1;
    return ECL_NIL;
  }
  for (; vals != ECL_NIL && i < ECL_MULTIPLE_VALUES_LIMIT; vals = ECL_CONS_CDR(vals))
    env->values[i++] = ECL_CONS_CAR(vals);
  env->nvalues = n;
  ecl_unwind(env, fr);
  return ECL_NIL; /* not reached */
}
")

(defun call-stopping-exits (thunk)
  (ffi:c-inline (thunk) (:object) :object "spike_call_stopping_exits(#0)" :one-liner t))
(defun resume-exit (exit)
  (ffi:c-inline (exit) (:object) :object "spike_resume_exit(#0)" :one-liner t)
  (error "exit target lost: ~S" exit))

;;; Callback boundary + outer call, as python-backend-cffi does it.
(defvar *body* nil)
(defvar *pending* nil)
(defvar *log* '())
(defvar *grow-before-resume* nil)

(cffi:defcallback lisp-cb :pointer ((self :pointer) (args :pointer) (kw :pointer))
  (declare (ignore self args kw))
  (let ((r (call-stopping-exits *body*)))
    (cond ((eq (car r) :exit)
           (setf *pending* r)
           (%err-set-string (exc "BaseException") "lisp.LispUnwind (non-local exit)")
           (cffi:null-pointer))
          (t (%long-from-long (or (second r) 0))))))

(defun call-python (code body)
  "Run CODE, whose lisp_cb() calls BODY. An exit out of BODY resumes here."
  (let ((pending nil))
    (let ((*body* body) (*pending* nil))
      (with-gil (%run-simple-string code))
      (setf pending *pending*))
    (when (and pending *grow-before-resume*)
      ;; Reallocate the frame stack between saving and resuming the exit.
      (let ((old (ffi:c-inline () () :unsigned-long "(unsigned long)ecl_process_env()->frs_stack.org" :one-liner t)))
        (ext:set-limit 'ext:frame-stack (* 8 (ext:get-limit 'ext:frame-stack)))
        (push (if (/= old (ffi:c-inline () () :unsigned-long "(unsigned long)ecl_process_env()->frs_stack.org" :one-liner t))
                  :frame-stack-moved :frame-stack-not-moved)
              *log*)))
    (when pending (push :resuming *log*) (resume-exit pending))
    :returned-normally))

(defparameter *py-code* "
log = []
def outer():
    try:
        lisp_cb()
        log.append('py-after-call')
    finally:
        log.append('py-finally')
try:
    outer()
except BaseException as e:
    log.append('py-saw:' + type(e).__name__)
logs = ','.join(log)
")

(defun py-log () (with-gil (main-attr-string "logs")))

(start)
(with-gil (install-function "lisp_cb" (cffi:callback lisp-cb)))

(defmacro check (label form expected-values expected-log)
  `(progn
     (setf *log* '())
     (let ((vals (multiple-value-list ,form)))
       (let ((ok (and (equal vals ,expected-values) (equal (reverse *log*) ,expected-log)
                      (string= (py-log) "py-finally,py-saw:BaseException"))))
         (report ok ,label (format nil "values=~S lisp-log=~S py-log=~A" vals (reverse *log*) (py-log)))))))

;; throw, 3 values, cleanups inside and outside the callback.
(check "throw (3 values) resumed exactly"
       (catch 'tag
         (unwind-protect
              (call-python *py-code* (lambda () (unwind-protect (throw 'tag (values 1 2 3)) (push :inner-cleanup *log*))))
           (push :outer-cleanup *log*)))
       '(1 2 3) '(:inner-cleanup :resuming :outer-cleanup))

;; return-from a block of an outer function.
(defun rf ()
  (block out
    (unwind-protect
         (call-python *py-code* (lambda () (unwind-protect (return-from out (values :a :b)) (push :inner-cleanup *log*))))
      (push :outer-cleanup *log*))
    :not-reached))
(check "return-from (2 values) resumed exactly" (rf) '(:a :b) '(:inner-cleanup :resuming :outer-cleanup))

;; go to an outer tagbody tag.
(defun gt ()
  (let ((n 0))
    (tagbody
     again
       (incf n)
       (when (= n 2) (go done))
       (unwind-protect
            (call-python *py-code* (lambda () (unwind-protect (go again) (push :inner-cleanup *log*))))
         (push :outer-cleanup *log*))
     done)
    n))
(check "go resumed exactly" (gt) '(2) '(:inner-cleanup :resuming :outer-cleanup))

;; invoke-restart of an outer restart-case.
(check "invoke-restart (with arguments) resumed exactly"
       (restart-case
           (unwind-protect
                (call-python *py-code* (lambda () (unwind-protect (invoke-restart 'my-restart 7 8) (push :inner-cleanup *log*))))
             (push :outer-cleanup *log*))
         (my-restart (a b) (list :restarted a b)))
       '((:restarted 7 8)) '(:inner-cleanup :resuming :outer-cleanup))

;; handler-case outside, error inside: the handler's exit crosses the boundary.
(check "handler-case exit (error in callback) resumed exactly"
       (handler-case
           (unwind-protect
                (call-python *py-code* (lambda () (unwind-protect (error "boom") (push :inner-cleanup *log*))))
             (push :outer-cleanup *log*))
         (simple-error (e) (list :handled (princ-to-string e))))
       '((:handled "boom")) '(:inner-cleanup :resuming :outer-cleanup))

;; Interpreted (bytecode) code throws: same frame stack.
(check "throw from interpreted code resumed exactly"
       (catch 'itag
         (call-python *py-code* (lambda () (eval '(unwind-protect (throw 'itag (values 4 5)) (push :inner-cleanup *log*))))))
       '(4 5) '(:inner-cleanup :resuming))

;; Special bindings: restored on both legs.
(defvar *sp* :global)
(check "special bindings unwound and restored around the exit"
       (let ((*sp* :outer))
         (list (catch 'sp
                 (call-python *py-code* (lambda () (let ((*sp* :inner)) (throw 'sp *sp*)))))
               *sp*))
       '((:inner :outer)) '(:resuming))

;; A deep frame stack between (forces frame-stack growth after the exit was saved).
(defun deep (n thunk) (if (zerop n) (funcall thunk) (catch (gensym) (deep (1- n) thunk))))
(check "exit from 1000 catch frames deep resumed"
       (catch 'grow
         (call-python *py-code* (lambda () (deep 1000 (lambda () (throw 'grow :grown))))))
       '(:grown) '(:resuming))

;; The frame stack reallocated (moved) between saving and resuming: the index holds.
(check "frame stack reallocated between save and resume: target found by index"
       (let ((*grow-before-resume* t))
         (catch 'moved
           (call-python *py-code* (lambda () (throw 'moved :still-exact)))))
       '(:still-exact) '(:frame-stack-moved :resuming))

;; A stale exit (its target already gone) is refused, not jumped to.
(defvar *saved* nil)
(catch 'gone (let ((*body* (lambda () (throw 'gone 1)))) (setf *saved* (call-stopping-exits *body*))))
(report (handler-case (resume-exit *saved*) (error () t)) "stale exit refused (target frame gone)")

;; Normal return still works and values are passed.
(setf *log* '())
(report (eq (call-python "lisp_cb()" (lambda () 42)) :returned-normally) "normal return through the boundary")
