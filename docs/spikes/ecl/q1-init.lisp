;;; Q1: CFFI on ECL loads libpython, starts CPython, runs code; float traps.
(in-package #:spike)
(report t "cffi method" cffi-sys::*cffi-ecl-method* (lisp-implementation-version))
(report t "lisp float traps at start" (float-features:with-float-traps-masked () :n) 
        (format nil "~S" (si::trap-fpe 'cl:last t)))
(load-python)
(report t "libpython loaded" *libpython*)
(init-python)
(report t "initialized" (subseq (%get-version) 0 30))
(report (zerop (run "import sys; assert sys.prefix.endswith('venv-' + sys.argv[0] if False else sys.prefix)")) "PyRun_SimpleString")
(report (zerop (run "import sys; print('   prefix', sys.prefix)")) "sys.prefix")
(report (zerop (run "
import math
a = 1e308 * 10; b = a - a; c = 1.0 / 3; d = math.exp(1000) if False else 2.0 ** 1000.5
assert math.isinf(a) and math.isnan(b)
print('   inf/nan ok', a, b)")) "inf/nan inside Python with traps masked")
;; Same without masking: ECL's default traps (overflow, invalid, div-by-zero) are on.
(report t "unmasked call next: expect SIGFPE → Lisp FLOATING-POINT-* condition")
(handler-case
    (progn (%run-simple-string "x = 1e308 * 10")
           (report t "unmasked: no trap (CPython code ran)"))
  (arithmetic-error (e) (report t "unmasked: Lisp got" (type-of e) "(so masking is required)")))
;; Is Python still sane after that?
(report (zerop (run "print('   after trap', 1+1)")) "Python usable after an unmasked trap")
(%eval-save-thread)
(report (zerop (with-gil (%run-simple-string "import threading; print('   gil ok', threading.current_thread().name)"))) "GILState ensure/release")
;; Lisp side after Python ran unmasked: ECL checks float ops in software too.
(report (handler-case (null (print (* 1d308 (read-from-string "10d0")) (make-broadcast-stream)))
          (floating-point-overflow () t))
        "Lisp overflow still signals in Lisp after Python calls (traps restored)")
(report t "machine" (machine-type) (software-type))
