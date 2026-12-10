#!/bin/bash
# run.sh <experiment.lisp> [python-version]  — one ECL process, compiled files.
cd "$(dirname "$0")"
f="$1"; export SPIKE_PY="${2:-3.14}"
exec cl-repo ecl --norc \
  --eval '(progn (setf *compile-verbose* nil *load-verbose* nil c::*suppress-compiler-messages* t) (handler-bind ((warning (function muffle-warning))) (asdf:load-system "cffi") (asdf:load-system "float-features") (asdf:load-system "bordeaux-threads")))' \
  --eval '(handler-bind ((warning (function muffle-warning))) (load (compile-file "common.lisp" :output-file (merge-pathnames "build/common.fas" (truename ".")))))' \
  --eval '(handler-bind ((warning (function muffle-warning))) (load (compile-file "pyapi.lisp" :output-file (merge-pathnames "build/pyapi.fas" (truename ".")))))' \
  --eval "(handler-bind ((warning (function muffle-warning))) (load (compile-file \"$f\" :output-file (merge-pathnames \"build/$(basename "$f" .lisp).fas\" (truename \".\")))))" \
  --eval '(ext:quit 0)'
