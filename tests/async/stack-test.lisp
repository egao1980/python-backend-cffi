(in-package #:python-backend-cffi/async/tests)

;;; py-promise composes with the stack: gather and task groups on a real
;;; event loop (libuv). Delivery hops to the loop (:loop), where AWAIT runs.

(defun libuv ()
  (make-instance 'event-backend-libuv:libuv-backend))

(deftest gather-on-a-libuv-loop
  (with-async-test
    (let* ((start (get-internal-real-time))
           (values (evp:run-promise
                    (lambda ()
                      (apply #'evp:gather
                             (loop for i below 100
                                   collect (pa:py-promise (py:py-call "asyncio.sleep" 0.2d0 :result i)
                                                          :loop ev:*event-loop*))))
                    :backend (libuv) :timeout 20))
           (elapsed (seconds-since start)))
      (ok (equal values (loop for i below 100 collect i)) "gather: values in order")
      (ok (< elapsed 3) (format nil "100 sleeps of 0.2 s in ~,2F s" elapsed)))
    (ok (signals (evp:run-promise
                  (lambda ()
                    (evp:gather (pa:py-promise (py:py-call "pbc_add" 1 2) :loop ev:*event-loop*)
                                (pa:py-promise (py:py-call "pbc_fail" "in gather") :loop ev:*event-loop*)))
                  :backend (libuv) :timeout 20)
                 'py:python-error)
        "gather rejects with the Python error")))

(deftest task-group-cancels-python-siblings
  (with-async-test
    (let ((condition
            (handler-case
                (evp:run-promise
                 (lambda ()
                   (evp:with-task-group (g :timeout 20)
                     (dotimes (i 3)
                       (let ((key (format nil "tg~D" i)))
                         (evp:spawn-task g (lambda (token)
                                             (pa:py-promise (py:py-call "pbc_sleep_flag" key 30)
                                                            :loop ev:*event-loop* :token token)))))
                     (evp:spawn-task g (lambda (token)
                                         (pa:py-promise (py:py-call "pbc_fail" "child failed")
                                                        :loop ev:*event-loop* :token token)))))
                 :backend (libuv) :timeout 30)
              (evp:task-group-error (e) e))))
      (ok (typep condition 'evp:task-group-error) "the group fails")
      (ok (and condition (= 1 (length (evp:task-group-errors condition)))
               (typep (first (evp:task-group-errors condition)) 'py:python-error))
          "one failure, the Python error; cancelled siblings are not failures")
      (ok (wait-for (lambda () (and (flag "tg0") (flag "tg1") (flag "tg2"))) :timeout 5)
          "the sleeping Python tasks saw CancelledError"))))
