;;; Plain ECL repro: deep recursion on a thread made by mp:process-run-function.
;;; Expected: STACK-OVERFLOW (a STORAGE-CONDITION), as on the main thread.
(defun deep (n) (if (zerop n) 0 (1+ (deep (1- n)))))
(defun try () (handler-case (progn (deep 100000000) :no-overflow) (storage-condition (e) (type-of e))))
(format t "~&main: ~S~%" (try)) (finish-output)
(format t "~&c-stack limit ~D on the thread~%" (mp:process-join (mp:process-run-function "w" (lambda () (ext:get-limit 'ext:c-stack))))) (finish-output)
(format t "~&thread: ~S~%" (mp:process-join (mp:process-run-function "w" #'try))) (finish-output)
(ext:quit 0)
