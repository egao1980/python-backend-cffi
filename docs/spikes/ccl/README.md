# CCL spike (S2, 2026-12-10)

Experiments for the CCL host (R2) on CCL 1.14 arm64 (and x86-64 probes): exits in pure Lisp (`exits.lisp`, `q3-exits.lisp`), dlsym symbol lookup (`common.lisp`), buffers (`q5-buffers.lisp`), finalizer thread (`q8-finalizers.lisp`).
Each `q*.lisp` loads `common.lisp`; venv from `SPIKE_VENV` (default `venv-3.14`); `spike-ccl.asd.txt` is the spike's system (renamed so ASDF does not find it here).
Results: `results-all.txt` (all questions, 3.13 / 3.14 / 3.14t), `q1.out`, `q6.log`.
