;;; Q4 (helper): the JVM's stack guard zones, to size the reserve given to CPython.
(in-package #:spike)
(let* ((bean (java:jstatic "getPlatformMXBean" "java.lang.management.ManagementFactory"
                           (java:jclass "com.sun.management.HotSpotDiagnosticMXBean")))
       (page (cffi:foreign-funcall "getpagesize" :int))
       (pages (loop for o in '("StackRedPages" "StackYellowPages" "StackReservedPages" "StackShadowPages")
                    collect (cons o (parse-integer (java:jcall (java:jmethod "com.sun.management.VMOption" "getValue") (java:jcall (java:jmethod "com.sun.management.HotSpotDiagnosticMXBean" "getVMOption" "java.lang.String") bean o)))))))
  (report "Q4" t "page ~D B; ~{~A=~A~^ ~}; guard (red+yellow+reserved) = ~D KiB, +shadow = ~D KiB"
          page (loop for (k . v) in pages append (list k v))
          (/ (* page (+ (cdr (assoc "StackRedPages" pages :test #'string=))
                        (cdr (assoc "StackYellowPages" pages :test #'string=))
                        (cdr (assoc "StackReservedPages" pages :test #'string=)))) 1024)
          (/ (* page (reduce #'+ pages :key #'cdr)) 1024)))
(ext:quit)
