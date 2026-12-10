# ECL spike (S3, 2026-12-10)

Experiments for the ECL host (R3) on ECL 26.5.5, macOS arm64: exits through a C shim (`q3-exits.lisp`), callbacks on Python threads (`q2-callbacks.lisp`), zero-copy (`q5-zero-copy.lisp`), finalizers under a lock (`q6-finalizer-lock.lisp`), `:dlopen` calls (`q8b-dlopen.lisp`).
Run one with `./run.sh <file> [3.13|3.14|3.14t]` next to venvs named `venv-<version>`; `spike-ecl.asd.txt` is the spike's system (renamed so ASDF does not find it here). Results: `results/`, the plan's "Spike results" table.
