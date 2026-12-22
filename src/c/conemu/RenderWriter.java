import com.hyee.ansirender.NativeRenderer;
import org.dbcli.ConEmuWriter;
import org.jline.nativ.Kernel32;
import java.io.*;
import java.lang.reflect.Field;

public class RenderWriter {
    static NativeRenderer renderer(ConEmuWriter writer) throws Exception {
        Field f = ConEmuWriter.class.getDeclaredField("nativeRenderer");
        f.setAccessible(true);
        return (NativeRenderer) f.get(writer);
    }
    static long handle(NativeRenderer r) throws Exception {
        Field f = NativeRenderer.class.getDeclaredField("h");
        f.setAccessible(true);
        return f.getLong(r);
    }
    static int count(String s, String x) {
        int n = 0;
        for (int i = s.indexOf(x); i >= 0; i = s.indexOf(x, i + x.length())) n++;
        return n;
    }
    static String rows(int n) {
        StringBuilder b = new StringBuilder();
        for (int i = 0; i < n; i++) b.append(RenderStreams.row(i, 200)).append('|');
        return b.toString();
    }
    static NativeRenderer open(ConEmuWriter writer, PrintStream out, PrintStream err) throws Exception {
        NativeRenderer r = renderer(writer);
        RenderStreams.check(r != null && !r.isStopped() && r.unavailableReason() == null, "renderer must paint");
        RenderStreams.check(r.captureStandardStreams() && System.out != out && System.err != err,
                "writer must capture both streams");
        RenderStreams.clear(r);
        return r;
    }
    static void transientFault(PrintStream out, PrintStream err) throws Exception {
        RenderStreams.check(Render.setGeometry(200, 300, 100, 25, 7) != 0, "geometry");
        try (ConEmuWriter writer = new ConEmuWriter(Kernel32.GetStdHandle(-11), false)) {
            NativeRenderer r = open(writer, out, err);
            long h = handle(r);
            writer.write("SQL> ");
            RenderStreams.expect(0, "SQL> ");
            RenderStreams.check(count(RenderStreams.row(0, 200), "output is plain text") == 0, "prompt was warned");
            RenderStreams.check(Kernel32.SetConsoleTextAttribute(Kernel32.GetStdHandle(-11), (short) 0x0A) != 0,
                    "attribute");
            RenderStreams.check(Render.consoleView()[4] == 10 && Render.consoleView()[5] == 5, "attribute-only drift");
            RenderStreams.check(Render.faultRead(h, 2) == 2, "faultRead");
            writer.write("select 1");
            writer.write("!");
            long[] s = NativeRenderer.stats(h);
            String all = rows(3);
            RenderStreams.check(s[2] == 1, "expected one decline, got " + s[2]);
            RenderStreams.check(!r.isStopped() && r.unavailableReason() == null,
                    "transient RAW reported stopped: " + r.unavailableReason());
            RenderStreams.check(count(all, "output is plain text") == 0, "transient decline warned: " + all);
            RenderStreams.check(RenderStreams.row(0, 200).startsWith("SQL> select 1!"), "prompt and echo split: " + all);
            writer.write("\033[32mR\033[0m");
            long[] c = Render.readCells(14, RenderStreams.top(), 1, 1);
            RenderStreams.check(c != null && c.length == 1 && (c[0] & 0xFFFF) == 'R'
                    && ((c[0] >>> 16) & 0xFFFF) == 0x02, "painting did not resume: " + rows(3));
            RenderStreams.check(NativeRenderer.stats(h)[2] == 1, "recovery declined again");
        }
        RenderStreams.check(System.out == out && System.err == err, "close must restore both streams");
    }
    static void latePaintingOff(PrintStream out, PrintStream err) throws Exception {
        RenderStreams.check(Render.setGeometry(200, 300, 100, 25, 7) != 0, "geometry");
        try (ConEmuWriter writer = new ConEmuWriter(Kernel32.GetStdHandle(-11), false)) {
            NativeRenderer r = open(writer, out, err);
            writer.write("SQL> ");
            RenderStreams.expect(0, "SQL> ");
            RenderStreams.check(count(RenderStreams.row(0, 200), "output is plain text") == 0, "prompt was warned");
            r.setPainting(false);
            writer.write("select 1");
            writer.write("!");
            RenderStreams.expect(0, "SQL> select 1!");
            writer.write("\r");
            RenderStreams.expect(0, "SQL> select 1!");
            RenderStreams.check(!rows(3).contains("output is plain text"), "a bare CR is not a fresh line");
            writer.write("\nRESULT\r");
            RenderStreams.expect(1, "RESULT");
            writer.write("\n");
            writer.write("NEXT");
            RenderStreams.expect(0, "SQL> select 1!");
            RenderStreams.expect(1, "RESULT");
            RenderStreams.expect(2, "output is plain text:");
            RenderStreams.expect(3, "NEXT");
            RenderStreams.check(count(rows(5), "output is plain text") == 1, "expected one deferred warning");
        }
        RenderStreams.check(System.out == out && System.err == err, "close must restore both streams");
    }
    static void proxyLock(PrintStream out, PrintStream err) throws Exception {
        RenderStreams.check(Render.setGeometry(200, 300, 100, 25, 7) != 0, "geometry");
        try (ConEmuWriter writer = new ConEmuWriter(Kernel32.GetStdHandle(-11), false)) {
            NativeRenderer r = open(writer, out, err);
            PrintStream proxy = System.err;
            RenderStreams.check(proxy != err, "no captured proxy");
            r.setPainting(false);
            RenderStreams.diagnostic("writer proxy monitor", r, writer, proxy, () -> {
                writer.write("PROXY-TEST");
                r.report();
            });
            writer.write("\r\nNEXT");
            String all = rows(6);
            RenderStreams.check(all.startsWith("output is plain text:") && all.contains("PROXY-TEST") && all.contains("native renderer:")
                    && all.contains("NEXT"), "missing or blocked output: " + all);
        }
        RenderStreams.check(System.out == out && System.err == err, "close must restore both streams");
    }
    public static void main(String[] args) throws Throwable {
        try (PrintWriter log = new PrintWriter(args[0], "UTF-8")) {
            try {
                if (NativeRenderer.isPseudoConsole() || Render.setGeometry(200, 300, 100, 25, 7) == 0)
                    throw new AssertionError("need an independent classic conhost");
                PrintStream out = System.out, err = System.err;
                boolean enabled = NativeRenderer.isEnabled();
                try (ConEmuWriter writer = new ConEmuWriter(Kernel32.GetStdHandle(-11), false)) {
                    NativeRenderer r = renderer(writer);
                    if (enabled) {
                        RenderStreams.check(r != null && r.captureStandardStreams()
                                && System.out != out && System.err != err, "writer must capture both streams");
                        RenderStreams.clear(r);
                        r.setPainting(false);
                    } else {
                        RenderStreams.check(r == null && System.out == out && System.err == err,
                                "ANSI_RENDER=off must leave no renderer and both streams untouched");
                    }
                    RenderStreams.diagnostic("first stripped prompt", r, writer, err, () -> writer.write("SQL> "));
                    String warn = RenderStreams.row(0, 200);
                    RenderStreams.check(warn.startsWith("output is plain text:")
                            && warn.contains("render.dll is not painting"), "warning not first on its row: " + warn);
                    RenderStreams.expect(1, "SQL> ");
                    long[] v = Render.consoleView();
                    RenderStreams.check(v[5] == 5 && v[6] - v[0] == 1,
                            "prompt cursor " + v[5] + "," + (v[6] - v[0]));
                    writer.write("select 1");
                    RenderStreams.expect(1, "SQL> select 1");
                    v = Render.consoleView();
                    RenderStreams.check(v[5] == 13 && v[6] - v[0] == 1,
                            "echo cursor " + v[5] + "," + (v[6] - v[0]));
                    String all = RenderStreams.row(0, 200) + RenderStreams.row(1, 200) + RenderStreams.row(2, 200);
                    RenderStreams.check(count(all, "output is plain text") == 1,
                            "warning count " + count(all, "output is plain text"));
                }
                RenderStreams.check(System.out == out && System.err == err, "close must restore both streams");
                if (enabled) {
                    transientFault(out, err);
                    latePaintingOff(out, err);
                    proxyLock(out, err);
                }
                log.println("PASS checks=" + RenderStreams.checks);
            } catch (Throwable t) {
                log.println("FAIL after " + RenderStreams.checks + " checks");
                t.printStackTrace(log);
                throw t;
            }
        }
    }
}
