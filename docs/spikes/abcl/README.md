# ABCL spike (S1, 2026-12-10)

Experiments for the ABCL host (R1) on ABCL 1.9.3 + JNA 5.14.0, macOS arm64: exits by catching the Java ControlTransfer (`q3-exits.lisp`, `boundary-bytecode.lisp`, `java/pbabcl/Boundary.java`), callbacks and thread attach/detach (`q2-callbacks.lisp`), stack bounds with a JVM reserve (`q4-stack.lisp`), buffers (`q5-buffers.lisp`).
Run with `SPIKE_PY=3.14 ./run.sh <file>` (`bin/abcl` puts JNA on the class path; jars, venvs and fasls not copied); `spike-abcl.asd.txt` is the spike's system, renamed so ASDF does not find it here. Results: `results/`.
