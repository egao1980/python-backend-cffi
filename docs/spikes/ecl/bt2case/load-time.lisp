(defvar *lt* (bt2:join-thread (bt2:make-thread (lambda () :made-at-load))))
(defvar *lt2* (bt2:join-thread (bt2:make-thread (lambda () (compile nil '(lambda () 1)) :compiled-in-thread))))
