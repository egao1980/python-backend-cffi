package pbabcl;

import org.armedbear.lisp.*;

/** Callback boundary for ABCL: stop a Lisp non-local exit (a ControlTransfer:
 *  Throw, Return, Go) at the boundary, keep it, rethrow it later. */
public final class Boundary {
    private Boundary() {}

    /** A stopped exit. Throw carries its own values; Return leaves them in
     *  the thread's _values, so they are copied here. */
    public static final class Pending {
        public final ControlTransfer transfer;
        public final LispObject[] values;
        public final LispThread thread;
        public boolean resumed;
        Pending(ControlTransfer transfer, LispObject[] values, LispThread thread) {
            this.transfer = transfer;
            this.values = values;
            this.thread = thread;
        }
        public String kind() { return transfer.getClass().getSimpleName(); }
    }

    /** (funcall call fn) → fn's values, or a JavaObject holding a Pending for
     *  the ControlTransfer that tried to leave fn. Special bindings made
     *  inside fn are undone first, as ABCL's own catch sites do. */
    public static final class Call extends Function {
        @Override
        public LispObject execute(LispObject fn) {
            final LispThread thread = LispThread.currentThread();
            final SpecialBindingsMark mark = thread.markSpecialBindings();
            try {
                return fn.execute();
            } catch (ControlTransfer ct) {
                LispObject[] values = thread._values == null ? null : thread._values.clone();
                thread.resetSpecialBindings(mark);
                thread._values = null;
                return new JavaObject(new Pending(ct, values, thread));
            }
        }
    }

    /** (funcall rethrow pending) → restores the values and throws the
     *  ControlTransfer again. Once only, and only on the thread it was
     *  stopped on; otherwise returns NIL (the caller signals lisp-exit-lost). */
    public static final class Rethrow extends Function {
        @Override
        public LispObject execute(LispObject held) {
            Pending p = (Pending) held.javaInstance();
            LispThread thread = LispThread.currentThread();
            if (p.resumed || p.thread != thread) return Lisp.NIL;
            p.resumed = true;
            thread._values = p.values;
            throw p.transfer;
        }
    }
}
