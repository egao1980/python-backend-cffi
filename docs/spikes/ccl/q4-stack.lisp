;;; Q4: which stack does CCL run foreign code on, and are CPython 3.14+'s stack
;;; bounds right on Lisp-made threads? Evidence: Lisp frame pointer vs the pthread
;;; stack, prompt deallocation (weakref finalizer runs at once), RecursionError.
(load (merge-pathnames "common.lisp" *load-truename*))
(in-package :spike)
(format t "~&python ~A~:[~;t~]~%" *version* *free-threaded*)
(start)

(defun pthread-stack ()
  "→ low, high of this thread's pthread stack (macOS / Linux)."
  #+darwin
  (let* ((self (cffi:foreign-funcall-pointer (py-sym "pthread_self") () :pointer))
         (high (cffi:pointer-address (cffi:foreign-funcall-pointer (py-sym "pthread_get_stackaddr_np") () :pointer self :pointer)))
         (size (cffi:foreign-funcall-pointer (py-sym "pthread_get_stacksize_np") () :pointer self :size)))
    (values (- high size) high))
  #+linux
  (cffi:with-foreign-objects ((attr :char 128) (addr :pointer) (size :size))
    (cffi:foreign-funcall-pointer (py-sym "pthread_getattr_np") () :pointer (cffi:foreign-funcall-pointer (py-sym "pthread_self") () :pointer) :pointer attr :int)
    (cffi:foreign-funcall-pointer (py-sym "pthread_attr_getstack") () :pointer attr :pointer addr :pointer size :int)
    (let ((lo (cffi:pointer-address (cffi:mem-ref addr :pointer))))
      (values lo (+ lo (cffi:mem-ref size :size))))))

(defun lisp-sp () (ash (ccl::%current-frame-ptr) target::fixnum-shift))

(defun probe-thread (label)
  (multiple-value-bind (lo hi) (pthread-stack)
    (let* ((sp (lisp-sp))
           (inside (< lo sp hi))
           (prompt (with-gil
                     (py-exec "import weakref, gc
class O: pass
fired = []
o = O(); weakref.finalize(o, fired.append, 1); del o
nested = []
for i in range(1000): nested = [nested]
del nested")
                     (py-eval-str "fired")))
           (recursion (with-gil (py-exec "def deep(n): return deep(n + 1)
try:
    deep(0); rec = 'none'
except RecursionError:
    rec = 'RecursionError'")
                        (py-eval-str "rec"))))
      (format t "~&  ~A: pthread stack ~X..~X (~D KB), Lisp sp ~X inside: ~A~%" label lo hi (floor (- hi lo) 1024) sp inside)
      (result (format nil "Q4.~A" label) (and inside (string= prompt "[1]") (string= recursion "RecursionError"))
              "Lisp frames on the pthread stack: ~A; dealloc prompt: ~A; deep recursion → ~A" inside prompt recursion))))

(probe-thread "init-thread")
(bt2:join-thread (bt2:make-thread (lambda () (probe-thread "bt2-thread")) :name "lisp-made"))
;; deep Lisp recursion first, then a call: Python sees the deeper sp, still in bounds
(defun dig (n) (if (zerop n) (progn (probe-thread "bt2-thread-deep-lisp") 0) (1+ (dig (1- n)))))
(bt2:join-thread (bt2:make-thread (lambda () (dig 5000)) :name "lisp-deep"))
;; is PyUnstable_ThreadState_SetStackProtection there (3.14+)?
(unless (string= *version* "3.13")
  (result "Q4.set-stack-protection-symbol" (py-sym "PyUnstable_ThreadState_SetStackProtection") "symbol resolves (not needed on CCL: bounds already right)"))
(ccl:quit 0)
