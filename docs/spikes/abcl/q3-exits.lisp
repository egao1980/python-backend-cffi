;;; Q3: non-local exits out of a callback (throw, return-from, go, invoke-restart,
;;; handler-case) are stopped at the callback boundary, Python unwinds (finally
;;; runs), and the exit is rethrown in the Lisp caller, landing at the original
;;; target with its values; unwind-protect cleanups run once each.
(in-package #:spike)
(defvar *boundary* (or (uiop:getenv "SPIKE_BOUNDARY") "javac"))
(let ((t0 (get-internal-real-time)))
  (load (merge-pathnames (format nil "boundary-~A.lisp" *boundary*) (uiop:getcwd)))
  (report "Q3" t "boundary helper: ~A, ready in ~,2F s" *boundary*
          (/ (- (get-internal-real-time) t0) internal-time-units-per-second 1.0)))

(init-python)
(py-run-simple-string "
log = []
class LispUnwind(BaseException):
    pass
def call_through(f, *a):
    try:
        return f(*a)
    finally:
        log.append('py-finally')
")
(defvar *lisp-unwind* (py-object-get-attr-string (py-import-add-module "__main__") "LispUnwind"))

(defvar *action* nil "Closure the callback runs.")
(defvar *log* '())
(defvar *pending* nil "ControlTransfer stopped at the boundary, per thread.")
(defvar *x* :global)

(defun control-transfer-p (r)
  (and (java:java-object-p r) (java:jinstance-of-p r "pbabcl.Boundary$Pending")))

;;; The boundary, as %CALL-FROM-PYTHON would do it on ABCL.
(cffi:defcallback lisp-exit :pointer ((self :pointer) (args :pointer))
  (declare (ignore self args))
  (multiple-value-bind (r pending)
      (boundary-call (lambda ()
                       (unwind-protect (funcall *action*)
                         (push :inner-cleanup *log*))))
    (cond (pending
           (push (list :stopped (pending-kind pending) :x-at-boundary *x*) *log*)
           (setf *pending* pending)
           (py-err-set-string *lisp-unwind* "Lisp non-local exit")
           (cffi:null-pointer))
          (t (py-long-from-long-long r)))))
(make-py-function "lisp_exit" (cffi:callback lisp-exit))

(defun python-exception-name ()
  "Fetch and clear the Python error; → its type name."
  (let ((e (cffi:foreign-funcall "PyErr_GetRaisedException" :pointer)))
    (if (cffi:null-pointer-p e)
        nil
        (let* ((type (py-object-get-attr-string e "__class__"))
               (name (py-object-get-attr-string type "__name__")))
          (prog1 (cffi:foreign-funcall "PyUnicode_AsUTF8" :pointer name :string)
            (py-decref e))))))

;;; The outer WITH-PYTHON: run Python, then resume a stopped exit.
(defun call-python (code)
  (let* ((*pending* nil)
         (r (py-run-string code 258 (main-dict) (main-dict)))
         (exc (when (cffi:null-pointer-p r) (python-exception-name))))
    (push (list :python-returned exc) *log*)
    (when *pending*
      (resume (shiftf *pending* nil))
      (error "lisp-exit-lost"))
    (if (cffi:null-pointer-p r) :python-error (prog1 (py-long-as-long-long r) (py-decref r)))))

(defun py-log ()
  (py-eval-int "len(log)"))

(defmacro check-exit (name form expected expected-log)
  `(progn
     (setf *log* '())
     (py-run-simple-string "log.clear()")
     (let* ((result (multiple-value-list ,form))
            (log (reverse *log*))
            (ok (and (equal result ,expected)
                     (= 1 (py-log))
                     (equal (mapcar (lambda (e) (if (consp e) (first e) e)) log) ,expected-log))))
       (report "Q3" ok "~A → ~S; log ~S; Python finally ran ~D time(s)" ,name result log (py-log)))))

;; 1. throw, three values
(check-exit "throw"
            (catch 'tag
              (unwind-protect
                   (let ((*action* (lambda () (throw 'tag (values 1 2 3)))))
                     (call-python "call_through(lisp_exit)")
                     :fell-through)
                (push :outer-cleanup *log*)))
            '(1 2 3)
            '(:inner-cleanup :stopped :python-returned :outer-cleanup))

;; 2. return-from, two values, through a special binding made in the callback
(check-exit "return-from"
            (block b
              (unwind-protect
                   (let ((*action* (lambda () (let ((*x* :inner)) (return-from b (values :r 7))))))
                     (call-python "call_through(lisp_exit)")
                     :fell-through)
                (push :outer-cleanup *log*)))
            '(:r 7)
            '(:inner-cleanup :stopped :python-returned :outer-cleanup))
(report "Q3" (and (eq *x* :global)
                  (eq :global (getf (cddr (find :stopped *log* :key (lambda (e) (and (consp e) (first e))))) :x-at-boundary)))
        "special binding made inside the callback is undone at the boundary (x = ~S)" *x*)

;; 3. go
(check-exit "go"
            (let ((n 0))
              (tagbody
                 (unwind-protect
                      (let ((*action* (lambda () (go out))))
                        (call-python "call_through(lisp_exit)")
                        (setf n :fell-through))
                   (push :outer-cleanup *log*))
               out
                 (incf n 10))
              n)
            '(10)
            '(:inner-cleanup :stopped :python-returned :outer-cleanup))

;; 4. invoke-restart with an argument
(check-exit "invoke-restart"
            (restart-case
                (unwind-protect
                     (let ((*action* (lambda () (invoke-restart 'use-value 5))))
                       (call-python "call_through(lisp_exit)")
                       :fell-through)
                  (push :outer-cleanup *log*))
              (use-value (v) (list :restarted v)))
            '((:restarted 5))
            '(:inner-cleanup :stopped :python-returned :outer-cleanup))

;; 5. handler-case around Python, error signalled in the callback (the real
;; backend's handler-bind would turn it into lisp.LispError first; here it is
;; the outer handler-case's own unwind that crosses the boundary).
(check-exit "handler-case"
            (handler-case
                (unwind-protect
                     (let ((*action* (lambda () (error "boom"))))
                       (call-python "call_through(lisp_exit)")
                       :fell-through)
                  (push :outer-cleanup *log*))
              (simple-error (c) (list :handled (princ-to-string c))))
            '((:handled "boom"))
            '(:inner-cleanup :stopped :python-returned :outer-cleanup))

;; 6. Nested: Lisp → Python → Lisp (catch here) → Python → Lisp throws to it.
(setf *log* '())
(let ((r (catch 'outer-tag
           (let ((*action*
                   (lambda ()
                     (catch 'inner-tag
                       (let ((*action* (lambda () (throw 'inner-tag 41))))
                         (call-python "call_through(lisp_exit)")
                         0)))))
             (call-python "call_through(lisp_exit)")))))
  (report "Q3" (eql r 41) "nested callbacks: inner exit resumes at the inner caller → ~S" r))

;; 6b. return-from with 40 values; throw with zero values.
(setf *log* '())
(let ((r (multiple-value-list
          (block many
            (let ((*action* (lambda () (return-from many (values-list (loop for i below 40 collect i))))))
              (call-python "call_through(lisp_exit)"))))))
  (report "Q3" (equal r (loop for i below 40 collect i)) "return-from with 40 values → ~D values back" (length r)))
(let ((r (multiple-value-list
          (catch 'zero
            (let ((*action* (lambda () (throw 'zero (values)))))
              (call-python "call_through(lisp_exit)"))))))
  (report "Q3" (null r) "throw with zero values → ~S" r))

;; 6c. An exit from a Python-made thread: a throw to a tag only the main
;; thread has is a control-error on that thread (ABCL checks catch tags before
;; throwing); a return-from to a main-thread block is stopped at that thread's
;; boundary, and a rethrow on another thread is refused (→ lisp-exit-lost).
(defvar *foreign-pending* nil)
(defvar *foreign-results* '())
(cffi:defcallback lisp-exit-foreign :pointer ((self :pointer) (args :pointer))
  (declare (ignore self args))
  (multiple-value-bind (r pending) (boundary-call *action*)
    (cond (pending
           (setf *foreign-pending* pending)
           (py-err-set-string *lisp-unwind* "Lisp non-local exit")
           (cffi:null-pointer))
          (t (push r *foreign-results*) (py-long-from-long-long 0)))))
(make-py-function "lisp_exit_foreign" (cffi:callback lisp-exit-foreign))
(py-run-simple-string "
import threading
def in_thread():
    try:
        lisp_exit_foreign()
        log.append('returned')
    except BaseException as e:
        log.append(type(e).__name__)
")
(defvar *saved-action* *action*)
;; Python's thread sees global values: set *ACTION* globally (a LET binding is per thread).
(catch 'main-only
  (setf (symbol-value '*action*) (lambda () (handler-case (throw 'main-only 1) (control-error () :control-error))))
  (py-run-simple-string "log.clear(); t = threading.Thread(target=in_thread); t.start(); t.join()"))
(report "Q3" (equal *foreign-results* '(:control-error))
        "throw from a Python thread to a main-thread tag → ~S" *foreign-results*)
(let ((lost nil))
  (block main-block
    (setf (symbol-value '*action*) (lambda () (return-from main-block :wrong-thread)))
    (py-run-simple-string "log.clear(); t = threading.Thread(target=in_thread); t.start(); t.join()"))
  (setf (symbol-value '*action*) nil)
  (when *foreign-pending*
    (setf lost (null (resume *foreign-pending*))))
  (report "Q3" (and lost (= 1 (py-eval-int "int(log == ['LispUnwind'])")))
          "return-from from a Python thread: stopped there (Python saw LispUnwind), rethrow on main refused → lisp-exit-lost"))

;; 6d. No boundary: what JNA does with a ControlTransfer escaping a callback.
(cffi:defcallback lisp-raw :pointer ((self :pointer) (args :pointer))
  (declare (ignore self args))
  (funcall *action*)
  (py-long-from-long-long 0))
(make-py-function "lisp_raw" (cffi:callback lisp-raw))
(setf *log* '())
(let ((r (catch 'raw-tag
           (let ((*action* (lambda () (throw 'raw-tag :caught))))
             (call-python "call_through(lisp_raw)")))))
  (report "Q3" t "(info) WITHOUT a boundary: catch got ~S; Python saw ~S (JNA's handler printed the throwable, the callback returned NULL)"
          r (second (find :python-returned *log* :key (lambda (e) (and (consp e) (first e)))))))

;; 7. A normal return still works, and the boundary costs little.
(let ((*action* (lambda () 99)))
  (report "Q3" (= 99 (call-python "call_through(lisp_exit)")) "normal return through the boundary"))
(let* ((n 20000) (*action* (lambda () 1))
       (t0 (get-internal-real-time)))
  (dotimes (i n) (boundary-call *action*))
  (report "Q3" t "(info) boundary call overhead: ~,2F us"
          (/ (* 1e6 (/ (- (get-internal-real-time) t0) internal-time-units-per-second)) n)))
(ext:quit)
