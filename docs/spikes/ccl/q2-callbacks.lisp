;;; Q2: Python calls a Lisp function through a CFFI callback in a PyMethodDef,
;;; on the calling thread and on a thread Python made (threading.Thread).
(load (merge-pathnames "common.lisp" *load-truename*))
(in-package :spike)
(format t "~&python ~A~:[~;t~]~%" *version* *free-threaded*)
(start)

(defvar *seen* '())
(defvar *seen-lock* (bt2:make-lock))

;; METH_VARARGS: (self, args-tuple) → new reference
(cffi:defcallback lisp-add :pointer ((self :pointer) (args :pointer))
  (declare (ignore self))
  (let ((sum (loop for i below (tuple-size args) sum (long-as (tuple-get-item args i))))
        (th (bt2:current-thread)))
    (bt2:with-lock-held (*seen-lock*)
      (push (list :name (bt2:thread-name th) :thread th
                  :process ccl:*current-process*
                  :whostate (ccl:process-whostate ccl:*current-process*))
            *seen*))
    (long-from sum)))

(defun make-method-def (name callback)
  (let ((def (cffi:foreign-alloc :pointer :count 4)))
    (setf (cffi:mem-aref def :pointer 0) (cffi:foreign-string-alloc name)
          (cffi:mem-aref def :pointer 1) callback
          (cffi:mem-aref def :pointer 2) (cffi:make-pointer 1) ; METH_VARARGS, padded int
          (cffi:mem-aref def :pointer 3) (cffi:null-pointer))
    def))

(with-gil
  (let ((f (cfunction-new (make-method-def "lisp_add" (cffi:callback lisp-add)) (cffi:null-pointer) (cffi:null-pointer))))
    (dict-set-item-string *main-dict* "lisp_add" f)
    (decref f)))

(defvar *same* (with-gil (py-eval-int "lisp_add(1, 2, 3)")))
(result "Q2.same-thread" (= *same* 6) "lisp_add(1,2,3) on the calling thread → ~A; bt2 sees ~A" *same*
        (getf (first *seen*) :name))
(setf *seen* '())

(defvar *threaded*
  (with-gil
    (py-exec "import threading
out = []
def work(i):
    for _ in range(3): out.append(lisp_add(i, 100))
ts = [threading.Thread(target=work, args=(i,), name='py-%d' % i) for i in range(4)]
for t in ts: t.start()
for t in ts: t.join()
")
    (py-eval-str "sorted(out)")))
(result "Q2.python-threads" (string= *threaded* "[100, 100, 100, 101, 101, 101, 102, 102, 102, 103, 103, 103]")
        "4 threading.Thread x 3 calls → ~A" *threaded*)
(let* ((threads (remove-duplicates (mapcar (lambda (s) (getf s :thread)) *seen*)))
       (names (remove-duplicates (mapcar (lambda (s) (getf s :name)) *seen*) :test #'equal)))
  (format t "~&  bt2 saw ~D distinct Lisp thread objects for 12 calls on 4 Python threads; names ~S~%"
          (length threads) names)
  (format t "~&  sample: ~S~%" (first *seen*))
  (format t "~&  bt2:all-threads now (Python threads joined): ~D~%" (length (bt2:all-threads)))
  (result "Q2.foreign-thread-identity" (<= (length threads) 4)
          "each Python thread maps to one Lisp process (~D for 4)" (length threads)))
;; bt2 functions inside a foreign-thread callback: specials, locks, make-thread
(cffi:defcallback lisp-probe :pointer ((self :pointer) (args :pointer))
  (declare (ignore self args))
  (let* ((v (bt2:join-thread (bt2:make-thread (lambda () 41) :name "child-of-foreign")))
         (ok (and (eql v 41) (null *seen*) )))
    (long-from (if ok 1 0))))
(setf *seen* nil)
(with-gil
  (let ((f (cfunction-new (make-method-def "lisp_probe" (cffi:callback lisp-probe)) (cffi:null-pointer) (cffi:null-pointer))))
    (dict-set-item-string *main-dict* "lisp_probe" f) (decref f)))
(defvar *probe* (with-gil (py-exec "r = []
t = threading.Thread(target=lambda: r.append(lisp_probe())); t.start(); t.join()") (py-eval-str "r")))
(result "Q2.bt2-in-foreign-callback" (string= *probe* "[1]") "make-thread + join-thread + global special inside a Python-thread callback → ~A" *probe*)
(ccl:quit 0)
