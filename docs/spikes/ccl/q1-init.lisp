;;; Q1: load libpython, init (PEP 741 / Py_InitializeEx), PyRun_SimpleString, float traps.
(load (merge-pathnames "common.lisp" *load-truename*))
(in-package :spike)
(format t "~&lisp ~A; python ~A~:[~;t~] ~A~%" (lisp-implementation-version) *version* *free-threaded* *libpython*)
(format t "~&CCL fpu mode at start: ~S~%" (ccl:get-fpu-mode))
(let ((how (start)))
  (result "Q1.init" t "~A" how))
(result "Q1.simple-string" (zerop (with-gil (py-run-simple-string "import sys; print('  hello from', sys.version.split()[0], sys.prefix)"))) "PyRun_SimpleString")
(result "Q1.eval" (= 9 (with-gil (py-eval-int "sum([2,3,4])"))) "PyRun_String eval")

;; Float traps: Python makes inf / nan freely. First unmasked.
(defun try-unmasked (what code)
  (handler-case (progn (with-gil (py-exec code)) (format t "~&  unmasked ~A: no Lisp condition; fpu ~S~%" what (ccl:get-fpu-mode)) :none)
    (arithmetic-error (e) (format t "~&  unmasked ~A: ~S~%" what (type-of e)) (type-of e))))
(defvar *u1* (try-unmasked "overflow 1e308*10" "x = 1e308 * 10"))
(defvar *u2* (try-unmasked "invalid inf-inf" "y = float('inf') - float('inf')"))
(defvar *u3* (try-unmasked "underflow/inexact" "z = 1e-308 / 1e10"))
;; Does a sticky flag left by C leak into the next Lisp float op?
(defvar *leak* (handler-case (progn (* 1.5d0 2d0) :none) (arithmetic-error (e) (type-of e))))
(format t "~&  next Lisp float op after unmasked call: ~S~%" *leak*)
;; Masked
(defvar *masked-ok*
  (handler-case (float-features:with-float-traps-masked t
                  (with-gil (and (py-exec "x = 1e308 * 10; y = x - x; z = 1e-308/1e10")
                                 (py-eval-str "(x, y, z)"))))
    (arithmetic-error (e) (format nil "~S" e))))
(format t "~&  masked: ~A; fpu after ~S~%" *masked-ok* (ccl:get-fpu-mode))
(result "Q1.float-traps-masked" (equal *masked-ok* "(inf, nan, 1e-318)") "with-float-traps-masked → ~A" *masked-ok*)
(defun %div (a b) (/ a b))
(defvar *lisp-trap* (handler-case (%div 1d0 0d0) (division-by-zero () :trapped)))
;; Finding: on darwin-arm64 CCL 1.14 reports traps on but never signals them (Apple
;; silicon FPCR trap-enable bits are RAZ/WI; CCL arm64 does no software check).
;; On x86-64 CCL (MXCSR) the traps are real, so masking around calls is needed there.
(result "Q1.lisp-traps-after" t "Lisp (/ 1d0 0d0) after the masked call → ~S (~A)" *lisp-trap*
        (if (eq *lisp-trap* :trapped) "traps restored" "no hardware traps on this platform: masking is a no-op here"))
;; ccl:set-fpu-mode as an alternative
(defvar *ccl-way*
  (let ((saved (ccl:get-fpu-mode)))
    (unwind-protect
         (progn (ccl:set-fpu-mode :overflow nil :underflow nil :division-by-zero nil :invalid nil :inexact nil)
                (handler-case (with-gil (py-exec "w = 1e308 * 10") (py-eval-str "w")) (arithmetic-error (e) (format nil "~S" e))))
      (apply #'ccl:set-fpu-mode saved))))
(result "Q1.ccl-set-fpu-mode" (equal *ccl-way* "inf") "ccl:set-fpu-mode masking → ~A" *ccl-way*)
(ccl:quit 0)
