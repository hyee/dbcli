import com.hyee.ansirender.NativeRenderer;
import java.io.*;
import java.lang.management.*;
import java.util.concurrent.*;

public class RenderStreams {
    static int checks;
    static void check(boolean ok, String what) { checks++; if (!ok) throw new AssertionError(what); }
    static void put(NativeRenderer r, String s) { char[] c = s.toCharArray(); check(r.write(c, c.length), "native write: " + s); }
    static int top() { return (int) Render.consoleView()[0]; }
    static String row(int dy, int n) {
        long[] c = Render.readCells(0, top() + dy, n, 1);
        check(c != null && c.length == n, "unreadable row " + (top() + dy));
        StringBuilder b = new StringBuilder();
        for (long v : c) b.append((char) (v & 0xFFFF));
        return b.toString();
    }
    static void expect(int dy, String want) {
        String got = row(dy, want.length());
        check(got.equals(want), "row " + dy + " got \"" + got + "\" want \"" + want + "\"");
    }
    static void clear(NativeRenderer r) {
        put(r, "\033[0m\033[2J\033[H");
        long[] v = Render.consoleView();
        check(v[5] == 0 && v[6] == v[0], "home cursor after clear");
    }
    static void mix(NativeRenderer r, PrintStream p, String x) {
        clear(r); put(r, "A"); p.print(x); p.flush(); put(r, "B"); expect(0, "A" + x + "B");
    }
    interface Diagnostic { void run() throws Exception; }
    static void diagnostic(String name, NativeRenderer r, PrintStream err, Diagnostic emit) throws Exception {
        diagnostic(name, r, null, err, emit);
    }
    static void diagnostic(String name, NativeRenderer r, Object guarded, PrintStream err, Diagnostic emit) throws Exception {
        ThreadMXBean mx = ManagementFactory.getThreadMXBean();
        FutureTask<Void> task = new FutureTask<>(() -> { emit.run(); return null; });
        Thread worker = new Thread(task, name);
        worker.setDaemon(true);
        ThreadInfo blocked = null;
        // Observe the dangerous edge without completing the cycle by calling a proxy ourselves.
        synchronized (err) {
            worker.start();
            long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3);
            while (!task.isDone()) {
                if (System.nanoTime() - deadline >= 0) throw new AssertionError(name + ": stalled before stderr");
                ThreadInfo t = mx.getThreadInfo(new long[]{worker.getId()}, true, false)[0];
                if (t != null && t.getThreadState() == Thread.State.BLOCKED && t.getLockOwnerId() == Thread.currentThread().getId()
                        && t.getLockInfo().getIdentityHashCode() == System.identityHashCode(err)) {
                    blocked = t;
                    break;
                }
                worker.join(1);
            }
        }
        task.get(3, TimeUnit.SECONDS); // Propagate failures; waiting on stderr outside the renderer is fine.
        if (blocked == null) return;
        for (MonitorInfo m : blocked.getLockedMonitors()) {
            if (holds(m, r))
                throw new AssertionError(name + ": held renderer while waiting for stderr\n" + blocked);
            if (holds(m, guarded))
                throw new AssertionError(name + ": held writer while waiting for stderr\n" + blocked);
        }
    }
    static boolean holds(MonitorInfo m, Object owner) {
        return owner != null && m.getClassName().equals(owner.getClass().getName())
                && m.getIdentityHashCode() == System.identityHashCode(owner);
    }
    static void reportLock(boolean replace) throws Exception {
        String name = replace ? "report (replaced stderr)" : "report (stdout only)";
        PrintStream out = System.out, err = System.err;
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        PrintStream custom = new PrintStream(bytes, true, "UTF-8");
        NativeRenderer r = new NativeRenderer(0);
        try {
            if (!replace) System.setErr(custom);
            check(r.captureStandardStreams() && System.out != out, name + ": capture stdout");
            check(replace ? System.err != err : System.err == custom, name + ": unexpected stderr");
            if (replace) System.setErr(custom);
            put(r, "A"); // report() is silent until a flush or decline.
            diagnostic(name, r, custom, r::report);
            check(bytes.toString("UTF-8").contains("native renderer:"), name + ": missing diagnostic");
        } finally {
            r.close();
            System.setErr(err);
        }
    }
    public static void main(String[] args) throws Throwable {
        try (PrintWriter log = new PrintWriter(args[0], "UTF-8")) {
            try {
                if (NativeRenderer.isPseudoConsole() || Render.setGeometry(160, 300, 100, 25, 7) == 0)
                    throw new AssertionError("need an independent classic conhost");
                PrintStream rawOut = System.out, rawErr = System.err;
                NativeRenderer previous = new NativeRenderer(0);
                try {
                    check(previous.captureStandardStreams() && System.out != rawOut && System.err != rawErr, "capture before close");
                } finally {
                    previous.close();
                }
                check(!previous.isAvailable() && System.out == rawOut && System.err == rawErr, "close restores both streams");
                NativeRenderer r = new NativeRenderer(0);
                try {
                    check(r.captureStandardStreams(), "capture standard streams");
                    PrintStream capOut = System.out, capErr = System.err;
                    check(capOut != rawOut && capErr != rawErr, "both streams captured");
                    previous.close();
                    check(System.out == capOut && System.err == capErr, "repeated close leaves the next capture intact");
                    check(r.captureStandardStreams() && System.out == capOut && System.err == capErr, "repeated capture");
                    mix(r, System.out, "X");
                    mix(r, System.err, "X");
                    mix(r, rawOut, "Y");
                    mix(r, rawErr, "Y");
                    clear(r);
                    System.out.print("\033[3"); System.out.flush();
                    System.out.print("1mR"); System.out.flush();
                    System.out.println("ED\033[0m");
                    System.out.println("NEXT");
                    expect(0, "RED"); expect(1, "NEXT");
                    long[] red = Render.readCells(0, top(), 1, 1);
                    check(red != null && red.length == 1 && (red[0] & 0xFFFF) == 'R'
                            && ((red[0] >>> 16) & 0xFFFF) == 0x04, "split ANSI SGR painted red");
                    clear(r); put(r, "A");
                    System.out.write(0xE4); System.out.flush(); System.out.write(0xB8); System.out.flush();
                    System.out.write(0xAD); System.out.flush(); put(r, "B");
                    expect(0, "A\u4e2d\u4e2dB");
                    // A logger may hold the saved PrintStream while it calls the proxy.
                    // Removal must not wait on that public monitor under the renderer lock.
                    Thread restore = new Thread(r::restoreStandardStreams, "restore-test");
                    synchronized (rawOut) {
                        restore.start();
                        restore.join(3000);
                        check(!restore.isAlive(), "restore waited for the saved stream lock");
                    }
                    check(System.out == rawOut && System.err == rawErr, "streams restored");
                    mix(r, capOut, "Y");
                    mix(r, capErr, "Y");
                    check(r.captureStandardStreams() && System.out != rawOut && System.err != rawErr, "recapture after restore");
                    r.restoreStandardStreams();
                    check(System.out == rawOut && System.err == rawErr, "second restore");
                    ByteArrayOutputStream javaOut = new ByteArrayOutputStream(), javaErr = new ByteArrayOutputStream();
                    PrintStream beforeOut = new PrintStream(javaOut, true, "UTF-8");
                    PrintStream beforeErr = new PrintStream(javaErr, true, "UTF-8");
                    System.setOut(beforeOut); System.setErr(beforeErr);
                    check(!r.captureStandardStreams(), "does not capture pre-customized streams");
                    check(System.out == beforeOut && System.err == beforeErr, "pre-customized streams untouched");
                    System.out.print("JAVA-OUT"); System.out.flush(); System.err.print("JAVA-ERR"); System.err.flush();
                    check("JAVA-OUT".equals(javaOut.toString("UTF-8")) && "JAVA-ERR".equals(javaErr.toString("UTF-8")), "pre-customized streams deliver");
                    System.setErr(rawErr);
                    ByteArrayOutputStream oneOut = new ByteArrayOutputStream();
                    PrintStream customOut = new PrintStream(oneOut, true, "UTF-8");
                    System.setOut(customOut);
                    check(r.captureStandardStreams(), "capture console stderr beside custom stdout");
                    check(System.out == customOut && System.err != rawErr, "custom stdout kept, console stderr captured");
                    mix(r, System.err, "X");
                    System.out.print("KEEP"); System.out.flush();
                    check("KEEP".equals(oneOut.toString("UTF-8")), "custom stdout still delivers");
                    r.restoreStandardStreams();
                    check(System.out == customOut && System.err == rawErr, "restore keeps custom stdout");
                    System.setOut(rawOut);
                    check(r.captureStandardStreams(), "capture before third-party replacement");
                    ByteArrayOutputStream thirdOutBytes = new ByteArrayOutputStream(), thirdErrBytes = new ByteArrayOutputStream();
                    PrintStream thirdOut = new PrintStream(thirdOutBytes, true, "UTF-8");
                    PrintStream thirdErr = new PrintStream(thirdErrBytes, true, "UTF-8");
                    System.setOut(thirdOut); System.setErr(thirdErr);
                    r.close();
                    check(System.out == thirdOut && System.err == thirdErr, "close keeps third-party streams");
                    thirdOut.print("THIRD-OUT"); thirdOut.flush(); thirdErr.print("THIRD-ERR"); thirdErr.flush();
                    check("THIRD-OUT".equals(thirdOutBytes.toString("UTF-8"))
                            && "THIRD-ERR".equals(thirdErrBytes.toString("UTF-8")), "third-party streams deliver");
                    System.setOut(rawOut); System.setErr(rawErr);
                } finally {
                    r.close();
                }
                reportLock(false);
                reportLock(true);
                log.println("PASS checks=" + checks);
            } catch (Throwable t) {
                log.println("FAIL after " + checks + " checks");
                t.printStackTrace(log);
                throw t;
            }
        }
    }
}
