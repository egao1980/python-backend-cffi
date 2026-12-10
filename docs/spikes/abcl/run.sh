#!/bin/bash
# usage: SPIKE_PY=3.14 ./run.sh q1-init.lisp   (compiles common.lisp and the experiment, then loads them)
cd /private/tmp/claude-501/s/098316215317/scratchpad/spike-abcl && PATH=/private/tmp/claude-501/s/098316215317/scratchpad/spike-abcl/bin:$PATH exec cl-repo abcl --batch --eval '(setf *debugger-hook* (lambda (c h) (declare (ignore h)) (format t "~&DEBUGGER: ~A~%" c) (finish-output) (ext:quit :status 3)))' \
  --eval '(let ((*compile-verbose* nil) (*compile-print* nil)) (handler-bind ((warning (function muffle-warning))) (load (compile-file "common.lisp" :output-file "/private/tmp/claude-501/s/098316215317/scratchpad/spike-abcl/fasl/common.abcl"))))' \
  --eval "(let ((*compile-verbose* nil) (*compile-print* nil)) (handler-bind ((warning (function muffle-warning))) (load (compile-file \"$1\" :output-file \"/private/tmp/claude-501/s/098316215317/scratchpad/spike-abcl/fasl/${1%.lisp}.abcl\"))))" 2>&1
