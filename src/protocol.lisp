(in-package #:python-backend-cffi)

;;; The python-object protocol: calls, items, sizes, printing, hashing,
;;; comparison, operators, iteration, context managers.
;;;
;;; The object operated on (first argument) is a designator, as for PY-ATTR: a
;;; PYTHON-OBJECT, a name string ("os.environ"), or another Lisp value
;;; (converted). Operands, keys and items are values: a string is a str.
;;; Results convert by the usual rules; RAW / *CONVERT* NIL keep the
;;; PYTHON-OBJECT.

(defmacro %with-ref ((var form) &body body)
  "VAR bound to the new reference FORM returns, dropped after BODY."
  `(let ((,var ,form))
     (unwind-protect (progn ,@body)
       (%py-decref ,var))))

(defmacro %with-refs (bindings &body body)
  (if bindings
      `(%with-ref ,(first bindings) (%with-refs ,(rest bindings) ,@body))
      `(progn ,@body)))

;;; Calls

(defun py-funcall (callable &rest arguments)
  "Call CALLABLE (designator) with ARGUMENTS, all positional: keywords are
values here (lisp.Object proxies), not keyword arguments."
  (let ((convert *convert*))
    (with-python
      (%consume (%call-designator callable arguments '()) convert))))

(defun %keyword-plist (kwargs)
  "KWARGS (a plist or a hash table; keys keywords or strings) → a plist."
  (etypecase kwargs
    (list (when (oddp (length kwargs))
            (error 'odd-keyword-arguments :arguments kwargs))
          kwargs)
    (hash-table (let ((plist '()))
                  (maphash (lambda (k v) (push v plist) (push k plist)) kwargs)
                  plist))))

(defun py-apply (callable arguments &optional kwargs)
  "CALLABLE(*ARGUMENTS, **KWARGS). ARGUMENTS: a list, all positional (nothing
is read as a keyword). KWARGS: a plist or a hash table, keys keywords
(:max-size → max_size) or strings (taken as they are)."
  (let ((convert *convert*)
        (keywords (%keyword-plist kwargs)))
    (with-python
      (%consume (%call-designator callable arguments keywords) convert))))

;;; Items, size, membership

(defun py-item (object key &key (raw (not *convert*)))
  "OBJECT[KEY]."
  (with-python
    (%with-refs ((target (%object-ref object)) (k (lisp-to-python key)))
      (%consume (%check-new (%py-object-get-item target k)) (not raw)))))

(defun (setf py-item) (value object key)
  "OBJECT[KEY] = VALUE. → VALUE."
  (with-python
    (%with-refs ((target (%object-ref object)) (k (lisp-to-python key)) (v (lisp-to-python value)))
      (%check-status (%py-object-set-item target k v))))
  value)

(defun py-delete-item (object key)
  "del OBJECT[KEY]. → NIL."
  (with-python
    (%with-refs ((target (%object-ref object)) (k (lisp-to-python key)))
      (%check-status (%py-object-del-item target k))))
  nil)

(defun py-length (object)
  "len(OBJECT)."
  (with-python
    (%with-ref (target (%object-ref object))
      (%check-status (%py-object-size target)))))

(defun py-contains (container item)
  "ITEM in CONTAINER. → T or NIL."
  (with-python
    (%with-refs ((target (%object-ref container)) (i (lisp-to-python item)))
      (= 1 (%check-status (%py-sequence-contains target i))))))

;;; Text, hash, truth, types

(defun py-str (object)
  "str(OBJECT), a Lisp string."
  (with-python
    (%with-ref (target (%object-ref object))
      (%string-result (%py-object-str target)))))

(defun py-repr (object)
  "repr(OBJECT), a Lisp string."
  (with-python
    (%with-ref (target (%object-ref object))
      (%string-result (%py-object-repr target)))))

(defun py-hash (object)
  "hash(OBJECT), an integer."
  (with-python
    (%with-ref (target (%object-ref object))
      (let ((h (%py-object-hash target)))
        (when (= h -1) (%check-error-indicator))
        h))))

(defun py-true-p (object)
  "bool(OBJECT). → T or NIL."
  (with-python
    (%with-ref (target (%object-ref object))
      (= 1 (%check-status (%py-object-is-true target))))))

(defun py-isinstance (object class)
  "isinstance(OBJECT, CLASS); CLASS is a designator too (\"int\",
\"collections.abc.Mapping\", a tuple of classes as a PYTHON-OBJECT)."
  (with-python
    (%with-refs ((target (%object-ref object)) (c (%object-ref class)))
      (= 1 (%check-status (%py-object-is-instance target c))))))

(defun py-type (object)
  "type(OBJECT), a PYTHON-OBJECT."
  (with-python
    (%with-ref (target (%object-ref object))
      (wrap-pointer (%py-object-type target)))))

(defun py-dir (object)
  "dir(OBJECT), a list of strings."
  (with-python
    (%with-ref (target (%object-ref object))
      (%consume (%check-new (%py-object-dir target)) t))))

;;; Comparison: one function, the operator as a keyword

(defun %compare-op (op)
  (ecase op
    (:< +py-lt+) (:<= +py-le+) (:= +py-eq+) (:/= +py-ne+) (:> +py-gt+) (:>= +py-ge+)))

(defun py-compare (op a b &key (raw (not *convert*)))
  "A OP B with Python's rich comparison; OP is one of :< :<= := :/= :> :>=.
The result converts (T / NIL for plain values; numpy gives an array)."
  (let ((code (%compare-op op)))
    (with-python
      (%with-refs ((x (lisp-to-python a)) (y (lisp-to-python b)))
        (%consume (%check-new (%py-object-rich-compare x y code)) (not raw))))))

(defun py-equal (a b)
  "A == B, as a truth value. → T or NIL."
  (with-python
    (%with-refs ((x (lisp-to-python a)) (y (lisp-to-python b)))
      (= 1 (%check-status (%py-object-rich-compare-bool x y +py-eq+))))))

;;; Operators: one function, through the operator module; named ones on top

(defparameter *python-operators*
  '((:+ . "add") (:- . "sub") (:* . "mul") (:/ . "truediv") (:// . "floordiv")
    (:% . "mod") (:** . "pow") (:@ . "matmul") (:<< . "lshift") (:>> . "rshift")
    (:& . "and_") (:\| . "or_") (:^ . "xor")
    (:neg . "neg") (:pos . "pos") (:invert . "invert") (:abs . "abs"))
  "Operator keyword → function name in Python's operator module.")

(defun py-operator (op a &optional (b nil b-p))
  "Python operator OP on A (and B): binary :+ :- :* :/ :// :% :** :@ :<< :>> :&
:\\| :^, unary :neg :pos :invert :abs. Honours *CONVERT*."
  (let ((name (or (cdr (assoc op *python-operators*))
                  (error 'type-error :datum op
                                     :expected-type `(member ,@(mapcar #'car *python-operators*)))))
        (convert *convert*))
    (with-python
      (%consume (%call-designator (format nil "operator.~A" name) (if b-p (list a b) (list a)) '())
                convert))))

(defun py+ (a b) "A + B." (py-operator :+ a b))
(defun py- (a b) "A - B." (py-operator :- a b))
(defun py* (a b) "A * B." (py-operator :* a b))
(defun py/ (a b) "A / B (true division)." (py-operator :/ a b))
(defun py// (a b) "A // B." (py-operator :// a b))
(defun py% (a b) "A % B." (py-operator :% a b))
(defun py** (a b) "A ** B." (py-operator :** a b))
(defun py-neg (a) "-A." (py-operator :neg a))
(defun py-abs (a) "abs(A)." (py-operator :abs a))

;;; Printing: a bounded repr; the printer never signals.

(defvar *python-print-length* 120
  "PRINT-OBJECT shows at most this many characters of a PYTHON-OBJECT's repr.")

(defun %printable-repr (object)
  (let ((pointer (slot-value object 'pointer)))
    (cond ((null pointer) "released")
          ((not (python-running-p)) "stale")
          (t
           ;; A printer must not signal: any failure prints as "?".
           (let ((text (handler-case (with-python (%string-result (%py-object-repr pointer)))
                         (error () nil))))
             (cond ((null text) "?")
                   ((and *python-print-length* (> (length text) *python-print-length*))
                    (concatenate 'string (subseq text 0 *python-print-length*) "…"))
                   (t text)))))))

(defmethod print-object ((object python-object) stream)
  (print-unreadable-object (object stream :type t :identity t)
    (write-string (%printable-repr object) stream)))

;;; Iteration: Python → Lisp

(defun %close-iterator (pointer)
  "Call POINTER's close() when it has one (generators). Under the GIL."
  (let ((close (%py-object-get-attr-string pointer "close")))
    (if (cffi:null-pointer-p close)
        (if (= 1 (%py-err-exception-matches (cffi:mem-ref (%py-exc-attribute-error-cell) :pointer)))
            (%py-err-clear)
            (%raise-python-error))
        (%with-ref (function close)
          (%with-ref (args (%check-new (%py-tuple-new 0)))
            (%py-decref (%check-new (%py-object-call function args (cffi:null-pointer)))))))))

(defun py-iterator (iterable)
  "A closure over iter(ITERABLE) (designator): each call → (values item T), then
(values NIL NIL) once exhausted (the iterator is released then). Call it with
:CLOSE to stop early: the iterator's close() runs when it has one (a
generator's finally blocks run now, not at some later GC), then it is
released. Items convert by *CONVERT* as it is now."
  (let* ((convert *convert*)
         (iterator (with-python
                     (%with-ref (target (%object-ref iterable))
                       (wrap-pointer (%check-new (%py-object-get-iter target))))))
         (end '#:end))
    (flet ((drop ()
             (when iterator
               (py-release (shiftf iterator nil)))
             (values nil nil)))
      (lambda (&optional command)
        (cond ((null iterator) (values nil nil))
              ((eq command :close)
               (unwind-protect
                    (with-python (with-object-pointer (p iterator) (%close-iterator p)))
                 (drop)))
              (t (let ((item (with-python
                               (with-object-pointer (p iterator)
                                 (let ((next (%py-iter-next p)))
                                   (if (cffi:null-pointer-p next)
                                       (progn (%check-error-indicator) end)
                                       (%consume next convert)))))))
                   (if (eq item end)
                       (drop)
                       (values item t)))))))))

(defmacro do-python ((var iterable &optional result) &body body)
  "Run BODY with VAR bound to each item of the Python ITERABLE (designator), as
DOLIST: an implicit block NIL, RESULT at the end. Leaving early (RETURN,
THROW, an error) closes the iterator: close() when it has one (generators),
then released."
  (let ((next (gensym "NEXT")) (more (gensym "MORE"))
        (declarations (loop while (and (consp (first body)) (eq (first (first body)) 'declare))
                            collect (pop body))))
    `(let ((,next (py-iterator ,iterable)))
       (unwind-protect
            (block nil
              (loop
                (multiple-value-bind (,var ,more) (funcall ,next)
                  ,@declarations
                  (unless ,more
                    (return (let ((,var nil)) (declare (ignorable ,var)) ,result)))
                  (tagbody ,@body))))
         (funcall ,next :close)))))

;;; Iteration: Lisp → Python

(defun py-generator (function)
  "A Python iterator (a PYTHON-OBJECT) calling FUNCTION (no arguments) for each
item: it returns (values item T), or (values NIL NIL) to stop. FUNCTION is not
called again once it stopped. The GIL is released while it runs."
  (check-type function function)
  (with-python (wrap-pointer (%new-iterator function :user t))))

;;; Context managers

(defun %exit-arguments (condition)
  "(type value traceback), new references, for __exit__. CONDITION: :NORMAL,
the condition that left the body, or NIL (a non-local exit)."
  (if (eq condition :normal)
      (loop repeat 3 collect (%borrowed-constant +py-constant-none+))
      (let ((exception
              (cond ((and (typep condition 'python-error) (python-error-exception condition))
                     (lisp-to-python (python-error-exception condition)))
                    (condition
                     (%call *lisp-error-class* (list (%condition-text condition) condition) '()))
                    (t (%call *lisp-unwind-class* (list "Lisp non-local exit") '())))))
        (list (%py-object-type exception)
              exception
              (%py-object-get-attr-string exception "__traceback__")))))

(defun %exit-result (exit condition)
  "EXIT(type, value, traceback) for CONDITION (see %EXIT-ARGUMENTS). → its
result, a PYTHON-OBJECT (an awaitable for __aexit__)."
  (with-python
    (with-object-pointer (function exit)
      (let ((items (%exit-arguments condition)))
        (when (some #'cffi:null-pointer-p items)
          (mapc (lambda (p) (unless (cffi:null-pointer-p p) (%py-decref p))) items)
          (%raise-python-error))
        (%with-ref (args (%check-new (%py-tuple-new 3)))
          (loop for p in items for i from 0 do (%py-tuple-set-item args i p)) ; steals
          (wrap-pointer (%check-new (%py-object-call function args (cffi:null-pointer)))))))))

(defun %call-exit (exit condition)
  "EXIT(type, value, traceback) for CONDITION. → its truth."
  (let ((result (%exit-result exit condition)))
    (unwind-protect (py-true-p result)
      (py-release result))))

(defun %call-with-context (manager function enter call-exit exit-name)
  "The body of `with` / `async with`: ENTER (object) → the value for FUNCTION;
CALL-EXIT (exit condition) → true to suppress. EXIT-NAME: \"__exit__\" or
\"__aexit__\". See CALL-WITH-PYTHON-CONTEXT."
  (let* ((object (with-python (wrap-pointer (%object-ref manager))))
         (exit (py-attr object exit-name :raw t))
         (value (funcall enter object))
         (exited nil))
    (block context
      (unwind-protect
           (multiple-value-prog1
               (handler-bind ((error (lambda (c)
                                       (unless exited
                                         (setf exited t)
                                         (when (funcall call-exit exit c)
                                           (return-from context nil))))))
                 (funcall function value))
             (unless exited
               (setf exited t)
               (funcall call-exit exit :normal)))
        (unless exited
          (setf exited t)
          (funcall call-exit exit nil))))))

(defun call-with-python-context (manager function)
  "Python's `with MANAGER as x:` (MANAGER a designator). FUNCTION gets
__enter__'s value (converted by *CONVERT*). Normal exit: __exit__(None, None,
None). An error leaving FUNCTION's own handlers calls __exit__ at once, before
handlers outside run, as Python does: a PYTHON-ERROR as its exception, a Lisp
error as lisp.LispError; a true result suppresses the error (→ NIL). If an
outer handler then resumes the body through a restart, the context stays
exited. Any other non-local exit (THROW, RETURN-FROM …): __exit__ gets a
lisp.LispUnwind, its result is ignored, the exit continues."
  (%call-with-context manager function
                     (lambda (object) (py-method object "__enter__"))
                     #'%call-exit "__exit__"))

(defmacro with-python-context (bindings &body body)
  "Python's `with`: BINDINGS ((var manager) ...) enter in order (nested, as
`with a as x, b as y`); VAR is bound to __enter__'s value (VAR NIL: unused).
See CALL-WITH-PYTHON-CONTEXT for exits."
  (if (null bindings)
      `(progn ,@body)
      (destructuring-bind (var manager) (first bindings)
        (let ((var (or var (gensym "IGNORED"))))
          `(call-with-python-context
            ,manager
            (lambda (,var)
              (declare (ignorable ,var))
              ,@(if (rest bindings)
                    `((with-python-context ,(rest bindings) ,@body))
                    body)))))))
