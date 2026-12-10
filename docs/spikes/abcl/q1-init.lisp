;;; Q1: CFFI (JNA) loads libpython, initializes CPython, runs code. Float traps.
;; common.lisp is compiled and loaded first by run.sh
(in-package #:spike)

(report "Q1" t "libpython loaded: ~A" *libpython*)
(let ((how (init-python)))
  (report "Q1" t "initialized via ~A: ~A" how (substitute #\Space #\Newline (py-get-version))))
(report "Q1" (zerop (py-run-simple-string "import sys, math; x = sum(range(10))"))
        "PyRun_SimpleString")
(report "Q1" (= 45 (py-eval-int "x")) "PyRun_String eval → ~A" (py-eval-int "x"))

;;; Float traps. CPython computes inf/nan freely; SBCL traps by default and
;;; masks around every call. On the JVM, Java requires non-trapping IEEE, so
;;; the FP control register should have traps off already.
(report "Q1" (= 1 (py-eval-int "int(math.isinf(1e308 * 10) and math.isnan(float('inf') * 0))"))
        "inf/nan arithmetic in Python without masking")
(report "Q1" (= 1 (py-eval-int "int(math.isinf(float('1e400')))")) "float('1e400') parse")
(report "Q1" (= 1 (py-eval-int "int(1.0/3.0 > 0)")) "plain division")
;; Python's own ZeroDivisionError is software, not a trap:
(report "Q1" (eq :error (let ((*error-output* (make-broadcast-stream))) (py-eval-int "1.0/0.0")))
        "1.0/0.0 → ZeroDivisionError (software check, no SIGFPE)")
;; What float-features does on ABCL:

(report "Q1" t "float-features:with-float-traps-masked on ABCL expands to: ~S"
        (macroexpand-1 '(float-features:with-float-traps-masked t (foo))))
(report "Q1" t "Lisp side after Python ran: (/ 1d0 0d0) → ~A"
        (handler-case (/ 1d0 0d0) (arithmetic-error (c) (type-of c))))
(report "Q1" t "Lisp side: (* most-positive-double-float 2) → ~A"
        (handler-case (* most-positive-double-float 2) (arithmetic-error (c) (type-of c))))
(report "Q1" t "ABCL default float modes: ~S" (ext:get-floating-point-modes))
(let ((inside (float-features:with-float-traps-masked t
                (list (ext:get-floating-point-modes)
                      (handler-case (* most-positive-double-float 2)
                        (arithmetic-error (c) (type-of c)))))))
  ;; Info only: ABCL's modes are Lisp-side software flags (and do not even stop
  ;; overflow to infinity); float-features "masks" by setting them to the
  ;; default list. Nothing here touches the CPU's FPCR, which Java keeps
  ;; non-trapping. So the ABCL host needs no float-trap code at all.
  (report "Q1" t "(info) inside with-float-traps-masked t: modes ~S, overflow → ~A"
          (first inside) (second inside)))
(ext:quit)
