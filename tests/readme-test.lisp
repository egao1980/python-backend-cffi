(defpackage #:python-backend-cffi/tests/readme
  (:use #:cl #:rove)
  (:local-nicknames (#:py #:python-backend-cffi))
  (:import-from #:python-backend-cffi/tests #:with-python-test #:numpy-available-p
                #:with-capabilities #:with-any-capability))
(in-package #:python-backend-cffi/tests/readme)

;;; README.md's examples, run as written (or as close as a test allows), so
;;; the docs fail here before they rot. Keep in step with the README.

;;; Modules as packages: top-level, as in a library (loads before Python runs).
(py:define-python-module "math" :package "PY-MATH" :functions ("sqrt" "pi"))
(py:define-python-module "json" :package "PY-JSON" :functions ("dumps"))

;;; Python classes from Lisp
(py:define-python-class bag ("collections.abc.Sized")
  (:doc "A bag of items.")
  (__init__ (self &rest items) (setf (py:py-attr self "items") items))
  (__len__ (self) (py:py-length (py:py-attr self "items" :raw t)))
  (add (self x) (py:py-method (py:py-attr self "items" :raw t) "append" x) self)
  (:property size (self) (py:py-length self)))

(py:define-python-class counted-bag (bag)
  (add (self x)
    (py:py-method (py:py-super 'counted-bag self) "add" x)))

(deftest readme-opening
  (with-python-test
    (ok (eql (py:py-call "math.sqrt" 16) 4d0))
    (ok (equal (py:py-eval "[x * x for x in range(4)]") '(0 1 4 9)))
    (ok (equal (py:py-call "sorted" '(3 1 2) :reverse t) '(3 2 1)))
    (ok (equal (py:py-call "list" (py:py-call "map" (lambda (x) (* x 10)) '(1 2 3)))
               '(10 20 30)))
    (if (not (numpy-available-p))
        (skip "numpy not importable")
        (progn
          (py:py-exec "import numpy as np; a = np.arange(6.0).reshape(2, 3)")
          (stack-buffer:with-buffer (b (py:py-buffer "a" :writable t))
            (setf (stack-buffer:buffer-ref b 0) 10d0))
          (ok (eql (py:py-eval "float(a.sum())") 25d0))))))

(deftest readme-calling-python
  (with-python-test
    (ok (eql (py:py-apply "max" '(3 9 4)) 9))
    (ok (equal (py:py-apply "sorted" '((3 1 2)) '(:reverse t)) '(3 2 1)))
    (ok (eql (py:py-attr (py:py-import "sys") "maxsize") (1- (expt 2 63))))
    (ok (equal (py:supported-python-versions) '("3.13" "3.14" "3.14t" "3.15" "3.15t")))))

(deftest readme-objects
  (with-python-test
    (ok (eql (py:py-item (py:py-eval "{'a': 1}" :raw t) "a") 1))
    (ok (equal (py:py+ "a" "b") "ab"))
    (ok (eq (py:py-compare :< 1 2) t))))

(deftest readme-iteration
  (with-python-test
    (ok (equal (with-output-to-string (*standard-output*)
                 (py:do-python (x (py:py-call "range" 3)) (print x)))
               (format nil "~%0 ~%1 ~%2 ")))
    (let ((next (py:py-iterator (py:py-call "iter" '(1 2)))))
      (ok (equal (multiple-value-list (funcall next)) '(1 t)))
      (funcall next :close))
    (ok (equal (py:py-call "list" (py:py-generator
                                   (let ((i 0))
                                     (lambda () (if (< i 3) (values (incf i) t) (values nil nil))))))
               '(1 2 3)))))

(deftest readme-context-managers
  (with-python-test
    (let ((path (merge-pathnames "python-backend-cffi-notes.txt" (uiop:temporary-directory))))
      (with-open-file (s path :direction :output :if-exists :supersede)
        (write-string "hello" s))
      (unwind-protect
           (ok (equal (py:with-python-context ((f (py:py-call "open" (uiop:native-namestring path))))
                        (py:py-method f "read"))
                      "hello"))
        (delete-file path)))))

(deftest readme-python-calls-lisp
  (with-python-test
    (py:py-exec "def apply(f, *a, **kw): return f(*a, **kw)")
    (ok (eql (py:py-call "apply" (lambda (x &key (scale 1)) (* x scale)) 3 :scale 2) 6))
    (ok (equal (py:py-call (py:py-function #'string-upcase :name "upcase") "abc") "ABC"))
    (let ((v (vector 1 2 3)))
      (ok (eq (py:py-call "apply" (lambda (x) (eq x v)) (py:py-proxy v)) t) "a proxy comes back EQ"))
    (ok (eql (py:py-eval "__import__('lisp').eval('(+ 1 2)')") 3))))

(deftest readme-zero-copy
  (with-python-test
    (if (not (numpy-available-p))
        (skip "numpy not importable")
        (progn
          (py:py-exec "import numpy as np")
          (let ((arr (py:py-eval "np.zeros((2, 3))" :raw t)))
            (stack-buffer:with-buffer (b (py:py-buffer arr :writable t))
              (setf (stack-buffer:buffer-ref b 4) 1d0)
              (ok (equal (py:py-buffer-shape b) '(2 3))))
            (ok (eql (py:py-call "float" (py:py-item arr (vector 1 1))) 1d0) "numpy sees it"))
          (let* ((b (stack-buffer:make-buffer 6 :element-type :f64 :kind :static))
                 (arr (let ((py:*convert* nil))
                        (py:py-call "numpy.asarray" (py:py-memoryview b :shape '(2 3))))))
            (ok (equalp (py:py-attr arr "shape") #(2 3)))
            (ok (equal (py:py-str (py:py-attr arr "dtype")) "float64"))
            (setf (stack-buffer:buffer-ref b 5) 7d0)
            (ok (eql (py:py-call "float" (py:py-item arr (vector 1 2))) 7d0) "same memory"))))))

(deftest readme-pinned-view
  (with-python-test
   (with-any-capability (:pinned-views :stable-lisp-buffers)
    (let ((b (stack-buffer:make-buffer 3 :element-type :f64 :initial-element 1d0)))
      (ok (equal (py:with-python-view (mv b)
                   (setf (py:py-item mv 0) 5d0)
                   (py:py-method mv "tolist"))
                 '(5d0 1d0 1d0)))
      (ok (eql (stack-buffer:buffer-ref b 0) 5d0) "the Lisp vector holds the write")))))

(deftest readme-modules
  (with-python-test
    (ok (eql (py-math:sqrt 16) 4d0))
    (ok (eql (py-math:pi) (coerce pi (quote double-float))) "pi as a double (ECL's PI is a long-float)")
    (ok (equal (py-json:dumps (vector 1 2) :sort-keys t) "[1, 2]"))))

(deftest readme-classes
  (with-python-test
    (ok (eql (py:py-length (bag 1 2 3)) 3))
    (let ((b (counted-bag 1)))
      (py:py-method b "add" 2)
      (ok (eql (py:py-attr b "size") 2)))
    (let ((square (py:py-make-class "Square" '()
                                    :methods (list (list "area" (lambda (self) (expt (py:py-attr self "side") 2)))))))
      (let ((s (py:py-funcall square)))
        (setf (py:py-attr s "side") 3)
        (ok (eql (py:py-method s "area") 9))))))

;;; Every export is documented (README tables + docstrings).

(defun condition-reader-p (symbol package)
  "SYMBOL is <condition>-<slot> for an exported, documented condition."
  (do-external-symbols (c package nil)
    (let ((prefix (concatenate 'string (symbol-name c) "-")))
      (when (and (find-class c nil)
                 (subtypep c 'condition)
                 (documentation c 'type)
                 (> (length (symbol-name symbol)) (length prefix))
                 (string= prefix (symbol-name symbol) :end2 (length prefix)))
        (return t)))))

(defun slot-reader-documented-p (symbol)
  (let ((f (fdefinition symbol)))
    (and (typep f 'generic-function)
         (every (lambda (m)
                  (and (typep m 'c2mop:standard-reader-method)
                       (documentation (c2mop:accessor-method-slot-definition m) t)))
                (c2mop:generic-function-methods f)))))

(defun undocumented (package)
  (let ((missing '()))
    (do-external-symbols (s package)
      (when (and (fboundp s)
                 (not (documentation s 'function))
                 (not (slot-reader-documented-p s))
                 (not (condition-reader-p s package)))
        (push (list s 'function) missing))
      (when (and (find-class s nil) (not (documentation s 'type)))
        (push (list s 'type) missing))
      (when (and (and (boundp s) (not (constantp s)))
                 (not (documentation s 'variable)))
        (push (list s 'variable) missing)))
    missing))

(deftest exports-documented
  (dolist (package '("PYTHON-BACKEND-CFFI" "PYTHON-BACKEND-CFFI/ASYNC"))
    (let ((missing (undocumented package)))
      (ok (null missing) (format nil "~A: no docstring for ~S" package missing)))))

;;; The README's first code block (the consumer .asd) defines a system.

(defun readme-first-lisp-form ()
  (with-open-file (s (asdf:system-relative-pathname "python-backend-cffi" "README.md"))
    (loop for line = (read-line s nil)
          until (or (null line) (string= line "```lisp")))
    (let ((*package* (find-package '#:asdf-user)))
      (read s))))

(deftest readme-asd-example
  (let ((form (readme-first-lisp-form)))
    (ok (eq (first form) 'asdf:defsystem))
    (unwind-protect
         ;; Already loaded: drop :defsystem-depends-on; give it a directory.
         (let ((system (eval `(asdf:defsystem ,(second form)
                                :pathname ,(uiop:temporary-directory)
                                ,@(loop for (k v) on (cddr form) by #'cddr
                                        unless (eq k :defsystem-depends-on) append (list k v))))))
           (ok (typep system 'asdf:system) "the example defines a system")
           (ok (asdf:find-component system "python-cffi"))
           (ok (member (asdf:find-component system "python-cffi")
                       (asdf:component-sideway-dependencies
                        (asdf:find-component system "analysis"))
                       :test (lambda (c name) (equal (asdf:component-name c) name)))
               "the file that calls Python waits for :cffi-python")
           (ok (equal (asdf:component-name
                       (py:cffi-python-source (asdf:find-component system "python-cffi")))
                      "python")
               ":cffi-python uses the requirements' venv"))
      (asdf:clear-system (second form)))))
