(in-package #:python-backend-cffi/async)

;;; async for / async with

(defun %stop-async-iteration-p (condition)
  (and (typep condition 'py:python-error)
       (string= (py:python-error-type-name condition) "StopAsyncIteration")))

(defun py-async-iterator (iterable &key timeout)
  "A closure over ITERABLE.__aiter__() (ITERABLE a designator, as for
PY-ITERATOR): each call awaits __anext__() (PY-AWAIT, TIMEOUT seconds per
step) → (values item T), then (values NIL NIL) at StopAsyncIteration. Call it
with :CLOSE to stop early: aclose() is awaited when the iterator has one (an
async generator's finally blocks run now). Items convert by *CONVERT* as it
is now."
  (let ((convert py:*convert*)
        (iterator (let ((py:*convert* nil)) (py:py-method iterable "__aiter__"))))
    (flet ((drop ()
             (when iterator (py:py-release (shiftf iterator nil)))
             (values nil nil)))
      (lambda (&optional command)
        (cond ((null iterator) (values nil nil))
              ((eq command :close)
               (unwind-protect
                    (when (py:py-funcall "hasattr" iterator "aclose")
                      (py-await (let ((py:*convert* nil)) (py:py-method iterator "aclose"))
                                :timeout timeout))
                 (drop)))
              (t
               (let ((step (let ((py:*convert* nil)) (py:py-method iterator "__anext__"))))
                 (handler-case (values (let ((py:*convert* convert)) (py-await step :timeout timeout))
                                       t)
                   (py:python-error (c)
                     (if (%stop-async-iteration-p c)
                         (drop)
                         (error c)))))))))))

(defmacro do-python-async ((var async-iterable &optional result) &body body)
  "`async for`: BODY with VAR bound to each item of ASYNC-ITERABLE, as DOLIST
(block NIL, RESULT at the end). Each step blocks this thread (PY-AWAIT).
Leaving early (RETURN, THROW, an error) awaits aclose() when there is one."
  (let ((next (gensym "NEXT")) (more (gensym "MORE"))
        (declarations (loop while (and (consp (first body)) (eq (first (first body)) 'declare))
                            collect (pop body))))
    `(let ((,next (py-async-iterator ,async-iterable)))
       (unwind-protect
            (block nil
              (loop
                (multiple-value-bind (,var ,more) (funcall ,next)
                  ,@declarations
                  (unless ,more
                    (return (let ((,var nil)) (declare (ignorable ,var)) ,result)))
                  (tagbody ,@body))))
         (funcall ,next :close)))))

(defun py-async-generator (function &key close executor)
  "A Python async iterator (a lisp.AsyncIterator PYTHON-OBJECT) calling
FUNCTION (no arguments) for each item: (values item T), or (values NIL NIL)
to stop. FUNCTION may block: it runs on EXECUTOR (as PY-ASYNC-FUNCTION
bodies), one step at a time, never on the asyncio thread. aclose() calls
CLOSE (no arguments) the same way, once, unless the iterator already ended."
  (check-type function function)
  (let ((step (py-async-function (lambda ()
                                   (multiple-value-bind (item more) (funcall function)
                                     (if more (vector t item) (vector nil nil))))
                                 :name "step" :executor executor))
        (closer (and close (py-async-function (lambda () (funcall close) nil)
                                              :name "aclose" :executor executor))))
    (let ((py:*convert* nil))
      (py:py-funcall (%helper "AsyncIterator") step (or closer :none)))))

(defun call-with-python-async-context (manager function)
  "`async with MANAGER as x:`, as PY:CALL-WITH-PYTHON-CONTEXT with
__aenter__ / __aexit__ awaited (PY-AWAIT) instead of called."
  (py::%call-with-context
   manager function
   (lambda (object)
     (py-await (let ((py:*convert* nil)) (py:py-method object "__aenter__"))))
   (lambda (exit condition)
     (let ((result (let ((py:*convert* nil))
                     (py-await (py::%exit-result exit condition)))))
       (py:py-true-p result)))
   "__aexit__"))

(defmacro with-python-async-context (bindings &body body)
  "`async with`: BINDINGS ((var manager) ...) enter in order, nested; VAR gets
__aenter__'s awaited value (VAR NIL: unused). Exits as WITH-PYTHON-CONTEXT."
  (if (null bindings)
      `(progn ,@body)
      (destructuring-bind (var manager) (first bindings)
        (let ((var (or var (gensym "IGNORED"))))
          `(call-with-python-async-context
            ,manager
            (lambda (,var)
              (declare (ignorable ,var))
              ,@(if (rest bindings)
                    `((with-python-async-context ,(rest bindings) ,@body))
                    body)))))))
