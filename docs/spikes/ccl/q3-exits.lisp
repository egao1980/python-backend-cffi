;;; Q3: non-local exits out of a callback, stopped at the boundary, resumed after
;;; Python has returned. throw / return-from / go / invoke-restart / handler-case,
;;; cleanups counted on both sides; a fallback when the target is gone.
(load (merge-pathnames "common.lisp" *load-truename*))
(load (merge-pathnames "exits.lisp" *load-truename*))
(in-package :spike)
(format t "~&python ~A~:[~;t~]~%" *version* *free-threaded*)
(start)

;;; Boundary + outer call, a minimal version of python-backend-cffi's.
(defvar *pending* nil "Exit stopped by the innermost callback, for the WITH-PYTHON that called Python.")
(defvar *closures* (make-hash-table))
(defvar *log* '())
(defun note (x) (push x *log*))

(defun set-exception (kind datum)
  (with-gil
    (let ((cls (py-eval-raw (if (eq kind :exit) "LispUnwind" "LispError"))))
      (err-set-string cls (princ-to-string datum))
      (decref cls))))

(defvar *trace* nil)
(defun tr (x) (when *trace* (format t "~&  [trace] ~A~%" x) (force-output)))
(defun call-from-python (thunk)
  "→ a new reference, or NULL with an exception set. Never unwinds into C."
  (let ((outcome nil))
    (let ((value (catch '%callback-exit
                   (with-exits-stopped (pending :unless outcome)
                       (handler-bind ((serious-condition
                                        (lambda (c) (setf outcome (cons :error c)) (throw '%callback-exit nil))))
                         (funcall thunk))
                     (tr (list :stopped pending)) (setf outcome (cons :exit pending)) nil))))
      (cond ((null outcome) (long-from value))
            ((eq (car outcome) :exit)
             (setf *pending* (cdr outcome))
             (set-exception :exit (if (cdr outcome) "Lisp exit" "Lisp exit (unreadable)"))
             (cffi:null-pointer))
            (t (set-exception :error (cdr outcome)) (cffi:null-pointer))))))

(cffi:defcallback lisp-call :pointer ((self :pointer) (args :pointer))
  (declare (ignore self))
  (let ((f (gethash (long-as (tuple-get-item args 0)) *closures*)))
    (call-from-python f)))

(defun with-python (code)
  "Run CODE (an expression) in Python. A stopped exit is resumed here."
  (let ((*pending* nil) (result nil) (failed nil))
    (with-gil
      (let ((r (py-eval-raw-quiet code)))
        (if (cffi:null-pointer-p r)
            (setf failed (fetch-error))
            (setf result (prog1 (py-obj-to-lisp r) (decref r))))))
    (tr (list :back failed *pending*))
    (cond ((and failed *pending*) (resume-exit *pending*))
          (failed (error "Python: ~A" failed))
          (t result))))

(defun py-eval-raw-quiet (code) (py-run-string code 258 *main-dict* *main-dict*))
(defpy ("PyErr_GetRaisedException" err-get-raised) :pointer)
(defun fetch-error () (let* ((e (err-get-raised)) (s (object-str e))) (prog1 (unicode-as-utf8 s) (decref s) (decref e))))
(defun py-obj-to-lisp (r) (let ((s (object-str r))) (prog1 (unicode-as-utf8 s) (decref s))))

(defvar *next* 0)
(defvar *next-lock* (bt2:make-lock))
(defun lisp-callable (f) (bt2:with-lock-held (*next-lock*) (let ((i (incf *next*))) (setf (gethash i *closures*) f) i)))
(defun py-run (f)
  "Python calls F through `run`, which logs its finally clause."
  (with-python (format nil "run(~D)" (lisp-callable f))))

(with-gil
  (py-exec "class LispUnwind(BaseException): pass
class LispError(Exception): pass
pylog = []
def run(i):
    try:
        return lisp_call(i)
    finally:
        pylog.append('py-finally')")
  (let ((f (cfunction-new (let ((def (cffi:foreign-alloc :pointer :count 4)))
                            (setf (cffi:mem-aref def :pointer 0) (cffi:foreign-string-alloc "lisp_call")
                                  (cffi:mem-aref def :pointer 1) (cffi:callback lisp-call)
                                  (cffi:mem-aref def :pointer 2) (cffi:make-pointer 1)
                                  (cffi:mem-aref def :pointer 3) (cffi:null-pointer))
                            def)
                          (cffi:null-pointer) (cffi:null-pointer))))
    (dict-set-item-string *main-dict* "lisp_call" f) (decref f)))

(defun pylog () (prog1 (with-gil (py-eval-str "pylog")) (with-gil (py-exec "pylog.clear()"))))

(defun check (name expected-value expected-log thunk)
  (setf *log* '())
  (let* ((value (handler-case (multiple-value-list (funcall thunk))
                  (error (e) (list :error (type-of e) (princ-to-string e)))))
         (log (reverse *log*))
         (py (pylog)))
    (result (format nil "Q3.~A" name)
            (and (equal value expected-value) (equal log expected-log) (string= py (if (string= name "nested") "['py-finally', 'py-finally']" "['py-finally']")))
            "values ~S; lisp cleanups ~S; python ~A" value log py)))

;; normal value through the boundary
(check "normal" '("42") '() (lambda () (py-run (lambda () 42))))

;; throw, 3 values, a cleanup inside the callback and one between call site and catch
(check "throw" '(:a :b :c) '(:inner :outer)
       (lambda () (catch 'tg
                    (unwind-protect
                         (py-run (lambda () (unwind-protect (throw 'tg (values :a :b :c)) (note :inner))))
                      (note :outer)))))

;; return-from a block of the caller, 2 values
(check "return-from" '(:x :y) '(:inner :outer)
       (lambda () (block outer
                    (unwind-protect
                         (py-run (lambda () (unwind-protect (return-from outer (values :x :y)) (note :inner))))
                      (note :outer))
                    :not-reached)))

;; 40 values (SBCL's test uses 40)
(check "return-from-40" (loop for i below 40 collect i) '(:inner)
       (lambda () (block outer
                    (py-run (lambda () (unwind-protect (return-from outer (values-list (loop for i below 40 collect i)))
                                         (note :inner)))))))

;; go
(check "go" '(:went) '(:inner :outer)
       (lambda () (let ((r :not-went))
                    (tagbody
                       (unwind-protect
                            (py-run (lambda () (unwind-protect (go out) (note :inner))))
                         (note :outer))
                     out (setf r :went))
                    r)))

;; invoke-restart from a handler around the Python call
(check "invoke-restart" '((7 8)) '(:inner :outer)
       (lambda () (restart-case
                      (unwind-protect
                           (py-run (lambda () (unwind-protect (invoke-restart 'r 7 8) (note :inner))))
                        (note :outer))
                    (r (a b) (list a b)))))

;; error inside the callback, handler-case outside: becomes LispError in Python by
;; design (the boundary's handler-bind sees it first); a Lisp handler-case that
;; unwinds from INSIDE the callback (here: nested) is a plain throw.
(check "handler-case-inner-exit" '(:caught) '(:inner :outer)
       (lambda () (block b
                    (unwind-protect
                         (py-run (lambda () (unwind-protect (handler-case (signal 'simple-error) (error () (return-from b :caught)))
                                              (note :inner))))
                      (note :outer)))))

;; nested: Lisp → Python → Lisp → Python → Lisp, throw from the innermost to the outermost
(check "nested" '(:deep) '(:inner :middle :outer)
       (lambda () (catch 'tg
                    (unwind-protect
                         (py-run (lambda ()
                                   (unwind-protect
                                        (py-run (lambda () (unwind-protect (throw 'tg :deep) (note :inner))))
                                     (note :middle))))
                      (note :outer)))))

;; fallback: a target that is not on this thread (callback runs on a Python thread):
;; THROW finds no catch frame there → control-error → LispError in Python.
(defvar *ft* (with-gil (py-exec (format nil "import threading
fres = []
def ft():
    try: fres.append(run(~D))
    except BaseException as e: fres.append(type(e).__name__)
th = threading.Thread(target=ft); th.start(); th.join()" (lisp-callable (lambda () (throw 'not-here 1)))))
  (prog1 (with-gil (py-eval-str "fres")) (pylog))))
(result "Q3.foreign-thread-throw" (string= *ft* "['LispError']") "throw to a tag not on the Python thread → ~A (control-error before any unwinding)" *ft*)

;; stress: 5000 exits through Python, a full GC every 500, from 4 Lisp threads at once
(defvar *stress*
  (let ((threads (loop repeat 4 collect
                   (bt2:make-thread
                    (lambda ()
                      (loop for i below 1250
                            count (eql i (catch 'tg (py-run (lambda () (when (zerop (mod i 500)) (ccl:gc)) (throw 'tg i)))))))))))
    (mapcar #'bt2:join-thread threads)))
(pylog)
(result "Q3.stress" (equal *stress* '(1250 1250 1250 1250)) "4 Lisp threads x 1250 throws through Python with GCs → ~S" *stress*)

;; fallback: exit-live-p refuses a target that is gone
(defvar *stale* nil)
(catch 'gone
  (setf *stale* (with-exits-stopped (p) (throw 'gone 1) p)))
(result "Q3.lost-exit" (and *stale* (handler-case (progn (resume-exit *stale*) nil) (lisp-exit-lost () t)))
        "resume of an exit whose catch frame is gone → LISP-EXIT-LOST")
(ccl:quit 0)
