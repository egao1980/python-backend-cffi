(in-package #:python-backend-cffi)

;;; Python exception → PYTHON-ERROR. All under the GIL; the condition is thrown
;;; to WITH-PYTHON, which signals it after the GIL is released.

(defun %utf8-string (pointer)
  "Borrowed str at POINTER → Lisp string."
  (cffi:with-foreign-object (size :ssize)
    (let ((data (%py-unicode-as-utf8-and-size pointer size)))
      (when (cffi:null-pointer-p data)
        (%raise-python-error))
      (cffi:foreign-string-to-lisp data :count (cffi:mem-ref size :ssize) :encoding :utf-8))))

(defvar *in-fetch* nil "True while building a PYTHON-ERROR.")

(defun %string-result (pointer)
  "New-reference str at POINTER → Lisp string (reference dropped)."
  (%check-new pointer)
  (unwind-protect (%utf8-string pointer)
    (%py-decref pointer)))

(defun %safe-string (thunk fallback)
  "THUNK's string, or FALLBACK when Python fails (indicator cleared)."
  (let ((result (catch '%python-failure (funcall thunk))))
    (if (stringp result) result fallback)))

(defun %call-function-1 (function argument)
  "FUNCTION(ARGUMENT) → new reference (borrowed inputs)."
  (let ((args (%check-new (%py-tuple-new 1))))
    (%py-incref argument)
    (%py-tuple-set-item args 0 argument)
    (unwind-protect (%check-new (%py-object-call function args (cffi:null-pointer)))
      (%py-decref args))))

(defun %format-traceback (exception)
  (let ((module (%check-new (%py-import-import-module "traceback"))))
    (unwind-protect
         (let ((function (%check-new (%py-object-get-attr-string module "format_exception"))))
           (unwind-protect
                (let ((lines (%call-function-1 function exception)))
                  (unwind-protect
                       (%string-result
                        (%py-unicode-join (%py-get-constant-borrowed +py-constant-empty-str+) lines))
                    (%py-decref lines)))
             (%py-decref function)))
      (%py-decref module))))

(defun %exception-payload (exception class attribute)
  "EXCEPTION.ATTRIBUTE as a Lisp value when EXCEPTION is a CLASS instance, else :NONE."
  (if (and class (= 1 (%py-err-given-exception-matches exception class)))
      (let ((value (%py-object-get-attr-string exception attribute)))
        (if (cffi:null-pointer-p value)
            (progn (%py-err-clear) nil)
            (%consume value t)))
      :none))

(defun %lisp-payload (exception)
  "For lisp.LispError: its condition; lisp.LispUnwind: its PENDING-EXIT (or a
LISP-EXIT-LOST when none). Else NIL."
  (let ((condition (%exception-payload exception *lisp-error-class* "condition")))
    (if (typep condition 'condition)
        condition
        (let ((exit (%exception-payload exception *lisp-unwind-class* "exit")))
          (cond ((pending-exit-p exit) exit)
                ((eq exit :none) nil)
                (t (make-condition 'lisp-exit-lost :exit exit)))))))

(defun %fetch-python-error ()
  "The raised exception as a PYTHON-ERROR (or, for a Lisp callback's error or
exit, the original condition / PENDING-EXIT); the indicator is cleared."
  (let ((exception (%py-err-get-raised-exception)))
    (if (cffi:null-pointer-p exception)
        (make-condition 'python-error :type-name "SystemError"
                                      :message "a call failed without setting an exception")
        (or (let ((payload (catch '%python-failure (%lisp-payload exception))))
              (when (or (typep payload 'condition) (pending-exit-p payload))
                (%py-decref exception)
                payload))
            (make-condition 'python-error
                        :type-name (%safe-string (lambda () (%type-name exception)) "?")
                        :message (%safe-string (lambda () (%string-result (%py-object-str exception)))
                                               "<unprintable>")
                        :traceback (%safe-string (lambda () (%format-traceback exception)) nil)
                        :exception (wrap-pointer exception))))))

(defun %raise-python-error ()
  "Leave the current WITH-PYTHON with the raised exception."
  (throw '%python-failure
         (if *in-fetch*
             ;; A helper of %FETCH-PYTHON-ERROR failed: no nested report.
             (progn (%py-err-clear) :failed)
             (let ((*in-fetch* t))
               (prog1 (%fetch-python-error)
                 (%py-err-clear))))))

(defun %check-error-indicator ()
  (unless (cffi:null-pointer-p (%py-err-occurred))
    (%raise-python-error)))

(defun %check-new (pointer)
  "POINTER, or raise when it is NULL."
  (if (cffi:null-pointer-p pointer)
      (%raise-python-error)
      pointer))

(defun %check-status (code)
  "CODE, or raise when it is negative."
  (if (minusp code)
      (%raise-python-error)
      code))
