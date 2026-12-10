(defsystem "python-backend-cffi-fixture"
  :defsystem-depends-on ("python-backend-cffi")
  :components ((:python-requirements "python" :packages ("pyb-demo"))
               (:cffi-python "python-cffi")))

(defsystem "python-backend-cffi-fixture/named"
  :defsystem-depends-on ("python-backend-cffi")
  :components ((:python-requirements "first" :packages ("pyb-demo") :venv "one")
               (:python-requirements "second" :packages ("pyb-demo") :venv "two")
               (:cffi-python "python-cffi" :from "second")))

(defsystem "python-backend-cffi-fixture/none"
  :defsystem-depends-on ("python-backend-cffi")
  :components ((:cffi-python "python-cffi")))
