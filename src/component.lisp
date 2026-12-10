(in-package #:python-backend-cffi)

;;; (:cffi-python "name" [:from "python"]): at load-op, starts the embedded
;;; Python in the venv of the system's :PYTHON-REQUIREMENTS component. It
;;; depends on that component's load-op, so no :serial needed.

(defclass cffi-python (asdf:component)
  ((from :initarg :from :initform nil :reader cffi-python-from
         :documentation "Name of the system's :PYTHON-REQUIREMENTS component. NIL: the first."))
  (:documentation "Starts embedded CPython in a :PYTHON-REQUIREMENTS venv at load-op.
The consuming system must :defsystem-depends-on (\"python-backend-cffi\")."))

;;; ASDF resolves (:cffi-python ...) through ASDF/INTERFACE.
(setf (find-class (intern (symbol-name '#:cffi-python) '#:asdf/interface))
      (find-class 'cffi-python))

(defun cffi-python-source (component)
  "The :PYTHON-REQUIREMENTS component whose venv COMPONENT uses."
  (let* ((from (cffi-python-from component))
         (system (asdf:component-system component))
         (all (ap:system-python-requirements system))
         (found (if from
                    (find from all :key #'asdf:component-name :test #'string=)
                    (first all))))
    (or found
        (error "System ~A has no :python-requirements component~@[ named ~A~] for :cffi-python ~A."
               (asdf:component-name system) from (asdf:component-name component)))))

(defmethod asdf:component-depends-on ((op asdf:load-op) (component cffi-python))
  (cons (list 'asdf:load-op (cffi-python-source component))
        (call-next-method)))

(defmethod asdf:component-pathname ((component cffi-python)) nil)
(defmethod asdf:input-files ((op asdf:operation) (component cffi-python)) nil)
(defmethod asdf:output-files ((op asdf:operation) (component cffi-python)) (values nil t))
(defmethod asdf:perform ((op asdf:compile-op) (component cffi-python)) nil)
;; The interpreter lives in the image: start it in every image.
(defmethod asdf:operation-done-p ((op asdf:load-op) (component cffi-python)) nil)

(defmethod asdf:perform ((op asdf:load-op) (component cffi-python))
  (let ((source (cffi-python-source component)))
    (start-python (ap:system-venv (asdf:component-system component)
                                  (asdf:component-name source)))))
