package com.hyee.ansirender;
public final class NativeRenderer {
    private static final int GIVEUP = -1, RAW = 0, PAINTED = 1, UNSAFE = -2;
    private static final int SLOT_UNSUPPORTED = 17;
    private static final int SLOT_TITLES = 30;
    private static final int SLOT_TITLES_TRUNC = 31;
    private static final int SLOT_TITLES_APPLIED = 32;
    private static final int SLOT_ALT = 33;
    private static final int SLOT_ALT_REFUSED = 34;
    private static final int SLOT_PROMPT_MARKS = 35;
    private static final int SLOT_LAST_EXIT = 36;
    private static final int SLOT_SNAP = 40;
    private static final int SLOT_SYNC_ENGAGES = 41;
    private static final int SLOT_SYNC_NESTED = 42;
    private static final int SLOT_SYNC_HELD = 43;
    private static final int SLOT_SYNC_TIMEOUT = 44;
    private static final int SLOT_SYNC_OVERFLOW = 45;
    private static final int SLOT_SYNC_DECLINED = 46;
    private static final int SLOT_SYNC_ON = 47;
    private static final int SLOT_CLIP_ARMED = 48;
    private static final int SLOT_CLIP_DECODE = 49;
    private static final int SLOT_CLIP_SELECTION = 50;
    private static final int SLOT_CLIP_READ = 51;
    private static final int SLOT_CLIP_WRITES = 52;
    private static final int SLOT_CLIP_FAILS = 53;
    private static final int SLOT_CLIP_POLICY = 54;
    private static final int SLOT_ARGTRUNC = 55;
    private static final int SLOT_BP = 56;
    private static final int SLOT_SHAPE = 57;
    private static final int SLOT_LAST = 58;
    private static final String[] UNMODELLED = {"escape", "scroll region", "alt buffer", "mouse tracking", "mode", "bracketed paste", "private OSC 9", "other OSC", "DCS", "report request", "colon subparameter", "clipboard refused", "charset named but not drawable"};
    private static final long EXIT_UNKNOWN = -1, EXIT_UNPARSABLE = 0x7FFFFFFFL;
    public static boolean isEnabled() {
        return enabled("ANSI_RENDER");
    }
    private static boolean enabled(String key) {
        String v = System.getenv(key);
        return v == null
                || !(v.equals("0")
                        || v.equalsIgnoreCase("off")
                        || v.equalsIgnoreCase("false")
                        || v.equalsIgnoreCase("no"));
    }
    private static final Object LOAD_LOCK = new Object();
    private static boolean loaded;
    private static String loadError;
    static {
        loadLibrary();
        if (loaded && clipboardWriteAllowed()) {
            try {
                setClipboardPolicy(true);
            } catch (Throwable ignored) {
            }
        }
    }
    public static boolean clipboardWriteAllowed() {
        final String v = System.getenv("ANSI_CLIPBOARD");
        return v != null && (v.equals("1") || v.equalsIgnoreCase("on")
                || v.equalsIgnoreCase("true") || v.equalsIgnoreCase("yes"));
    }
    public static synchronized void setClipboardPolicy(final boolean allow) {
        if (!loadLibrary()) {
            return;
        }
        try {
            setClipboardPolicy0(allow);
        } catch (Throwable ignored) {
        }
    }
    public static synchronized boolean clipboardPolicy() {
        if (!loadLibrary()) {
            return false;
        }
        try {
            return clipboardPolicy0();
        } catch (Throwable ignored) {
            return false;
        }
    }
    public static native String build();
    public synchronized boolean write(char[] text, int len) {
        if (h == 0 || len <= 0 || stopped != null) {
            return false;
        }
        final int r = render(h, text, 0, len);
        if (r == PAINTED) {
            return true;
        }
        if (r == UNSAFE) {
            throw new java.io.UncheckedIOException(new java.io.IOException(
                    "Cannot restore a safe console output position; this chunk was not written"));
        }
        if (r == GIVEUP) {
            stopped = stopReason(h);
        }
        return false;
    }
    // Captured writes take the PrintStream lock first. Snapshot under this monitor, then diagnose outside it.
    public void snapOnInput() {
        final String missing;
        synchronized (this) {
            if (h == 0 || stopped != null || snapMissing) {
                return;
            }
            try {
                snap(h);
                return;
            } catch (UnsatisfiedLinkError e) {
                snapMissing = true;
                missing = e.getMessage();
            }
        }
        StandardStreams.diagnostics().println("native renderer: no snap-on-input -- " + missing
                + " (the library is older than the jar that loaded it; repaints are unaffected)");
    }
    private boolean snapMissing;
    public void report() {
        final long[] s;
        synchronized (this) {
            if (h == 0) {
                return;
            }
            s = stats(h);
        }
        if (s[0] == 0 && s[2] == 0) {
            return;
        }
        StandardStreams.diagnostics().println("native renderer: " + s[0] + " flush(es), " + s[1] + " rectangle(s), "
                + s[5] + " cell(s), " + s[6] + " scroll(s), " + s[4] + " align(s); " + s[2]
                + " decline(s), " + s[3] + " console call(s) failed, " + s[16]
                + " SGR capture overflow(s)" + unmodelled(s) + snapped(s));
    }
    // Capture is opt-in for library clients. Only the actual Windows console streams qualify.
    static native java.io.OutputStream consoleSink0(java.io.PrintStream stream, java.io.FileDescriptor descriptor, boolean error);
    static native java.io.OutputStream diagnosticSink0(java.io.PrintStream stream, java.io.FileDescriptor descriptor);
    public synchronized boolean captureStandardStreams() {
        if (h == 0 || stopped != null) return false;
        try {
            return enabled("ANSI_RENDER_STDIO") && StandardStreams.install(this);
        } catch (SecurityException | LinkageError unavailable) {
            // Security policy, older renderer or an unknown JVM stream layout: keep the originals.
            return false;
        }
    }
    public synchronized void restoreStandardStreams() {
        StandardStreams.restore(this);
    }
    public synchronized void close() {
        restoreStandardStreams();
        if (h != 0) {
            close(h);
            h = 0;
        }
    }
    public synchronized boolean isAvailable() {
        return h != 0;
    }
    public synchronized boolean isStopped() {
        return h != 0 && stopped != null;
    }
    public synchronized String unavailableReason() {
        if (loadError != null) {
            return loadError;
        }
        if (stopped != null) {
            return stopped;
        }
        if (h != 0) {
            return null;
        }
        return "native renderer refused the console: " + openReason();
    }
    public static void reportFallbackDiagnostic(String message) {
        StandardStreams.fallbackDiagnostic(message);
    }
    public static native long open(long console, int cols, int rows, int defAttr);
    private static synchronized long openClaimed(long console, int cols, int rows, int defAttr) {
        return open(console, cols, rows, defAttr);
    }
    public static native boolean isPseudoConsole();
    public static Boolean pseudoConsole() {
        if (!loadLibrary()) {
            return null;
        }
        try {
            return Boolean.valueOf(isPseudoConsole());
        } catch (Throwable ignored) {
            return null;
        }
    }
    private static native int render(long h, char[] text, int off, int len);
    public static native String openReason();
    private static native String stopReason(long h);
    public static native long[] stats(long h);
    public static long[] taskbar(long h) {
        if (!loadLibrary()) {
            return null;
        }
        try {
            return taskbar0(h);
        } catch (Throwable ignored) {
            return null;
        }
    }
    private static native long[] taskbar0(long h);
    public static String workingDirectory(long h) {
        if (!loadLibrary()) {
            return null;
        }
        try {
            return workingDirectory0(h);
        } catch (Throwable ignored) {
            return null;
        }
    }
    private static native String workingDirectory0(long h);
    private static native void setClipboardPolicy0(boolean allow);
    private static native boolean clipboardPolicy0();
    public static native void close(long h);
    public static native int feed(long h, char[] text, int off, int len);
    public static native int flush(long h);
    public static native char[] sgr(long h);
    public static native int align(long h);
    public static native int snap(long h);
    public static native int openStatus();
    public static native void setPainting(long h, boolean on);
    public int encodeMouse(int x, int y, int px, int py,
                           int buttonState, int eventFlags, int ctrlKeyState, char[] out) {
        try {
            synchronized (this) {
                if (h == 0 || stopped != null) {
                    return -2;
                }
                return encodeMouse0(h, x, y, px, py, buttonState, eventFlags, ctrlKeyState, out);
            }
        } catch (UnsatisfiedLinkError e) {
            reportMissingEncode(e);
            return -2;
        }
    }
    public int encodeFocus(boolean focused, char[] out) {
        try {
            synchronized (this) {
                if (h == 0 || stopped != null) {
                    return -2;
                }
                return encodeFocus0(h, focused ? 1 : 0, out);
            }
        } catch (UnsatisfiedLinkError e) {
            reportMissingEncode(e);
            return -2;
        }
    }
    private static native int encodeMouse0(long h, int x, int y, int px, int py,
                                           int buttonState, int eventFlags, int ctrlKeyState, char[] out);
    private static native int encodeFocus0(long h, int focused, char[] out);
    public synchronized int mouseModes() {
        if (h == 0) {
            return -1;
        }
        try {
            return mouseModes0(h);
        } catch (UnsatisfiedLinkError e) {
            return -1;
        }
    }
    private static native int mouseModes0(long h);
    public synchronized int reassertMouse() {
        if (h == 0 || stopped != null) return -1;
        try { return reassertMouse0(h); }
        catch (UnsatisfiedLinkError e) { return -1; }
    }
    private static native int reassertMouse0(long h);
    private static void reportMissingEncode(UnsatisfiedLinkError e) {
        if (encodeMissing.compareAndSet(false, true)) {
            StandardStreams.diagnostics().println("native renderer: no input-report seam -- " + e.getMessage()
                    + " (the library is older than the jar that loaded it; mouse reports fall back to X10)");
        }
    }
    private static final java.util.concurrent.atomic.AtomicBoolean encodeMissing =
            new java.util.concurrent.atomic.AtomicBoolean();
    private final long console;
    private long h;
    private String stopped;
    private boolean paintingOff;
    public NativeRenderer(long console) {
        this.console = console;
        if (!loadLibrary()) {
            return;
        }
        h = openClaimed(console, 0, 0, -1);
        if (h == 0) {
            return;
        }
        if (align(h) == 0) {
            close(h);
            h = 0;
            stopped = "native renderer could not adopt the console";
        }
    }
    public synchronized void setPainting(boolean on) {
        if (h != 0) {
            setPainting(h, on);
            paintingOff = !on;
        }
    }
    public synchronized boolean isPaintingOff() {
        return h != 0 && paintingOff;
    }
    private static String unmodelled(long[] s) {
        StringBuilder b = new StringBuilder();
        if (!has(s, SLOT_UNSUPPORTED + UNMODELLED.length - 1)) {
            return "; the loaded renderer reports no sequence counters";
        }
        for (int i = 0; i < UNMODELLED.length; i++) {
            if (s[SLOT_UNSUPPORTED + i] == 0) {
                continue;
            }
            b.append(b.length() == 0 ? "; not modelled: " : ", ").append(UNMODELLED[i])
                    .append(' ').append(s[SLOT_UNSUPPORTED + i]);
        }
        if (has(s, SLOT_TITLES_APPLIED) && s[SLOT_TITLES] != 0) {
            b.append("; ").append(s[SLOT_TITLES]).append(" title(s) set");
            if (s[SLOT_TITLES_APPLIED] != s[SLOT_TITLES]) {
                b.append(", ").append(s[SLOT_TITLES_APPLIED]).append(" reached the console");
            }
            if (s[SLOT_TITLES_TRUNC] != 0) {
                b.append(", ").append(s[SLOT_TITLES_TRUNC]).append(" truncated");
            }
        }
        if (has(s, SLOT_ALT_REFUSED) && s[SLOT_ALT] != 0) {
            b.append("; ").append(s[SLOT_ALT]).append(" alt-screen switch(es)");
            if (s[SLOT_ALT_REFUSED] != 0) {
                b.append(", ").append(s[SLOT_ALT_REFUSED]).append(" refused");
            }
        }
        if (has(s, SLOT_PROMPT_MARKS) && s[SLOT_PROMPT_MARKS] != 0) {
            b.append("; ").append(s[SLOT_PROMPT_MARKS]).append(" prompt(s) marked");
        }
        if (has(s, SLOT_LAST_EXIT) && s[SLOT_LAST_EXIT] != EXIT_UNKNOWN) {
            b.append("; last exit ");
            b.append(s[SLOT_LAST_EXIT] == EXIT_UNPARSABLE ? "?not a number"
                    : Long.toString(s[SLOT_LAST_EXIT]));
        }
        if (has(s, SLOT_SYNC_TIMEOUT) && s[SLOT_SYNC_TIMEOUT] != 0) {
            b.append("; ").append(s[SLOT_SYNC_TIMEOUT])
                    .append(" synchronized update(s) timed out (a BSU without its ESU)");
        }
        if (has(s, SLOT_SYNC_OVERFLOW) && s[SLOT_SYNC_OVERFLOW] != 0) {
            b.append("; ").append(s[SLOT_SYNC_OVERFLOW])
                    .append(" frame(s) painted early to keep the scrollback gutter from overflowing");
        }
        if (has(s, SLOT_SYNC_ON) && s[SLOT_SYNC_ON] != 0) {
            b.append("; still inside a synchronized update at close");
        }
        b.append(clipboard(s));
        if (has(s, SLOT_ARGTRUNC) && s[SLOT_ARGTRUNC] != 0) {
            b.append("; ").append(s[SLOT_ARGTRUNC])
                    .append(" parameter(s) dropped by a CSI list longer than the parser holds");
        }
        if (has(s, SLOT_BP) && s[SLOT_BP] != 0) {
            b.append("; bracketed paste agreed (CSI ?2004h) -- the markers themselves are the host's input leg");
        }
        if (has(s, SLOT_SHAPE) && s[SLOT_SHAPE] > 0) {
            b.append("; this handle asked kernel32 for ")
                    .append(s[SLOT_SHAPE] == 2 ? "a vertical bar" : "the block shape again")
                    .append(" (DECSCUSR 5/6) -- the console offers no getter to confirm it");
        }
        return b.toString();
    }
    private static String clipboard(long[] s) {
        if (!has(s, SLOT_CLIP_POLICY)) {
            return "";
        }
        final StringBuilder b = new StringBuilder();
        if (s[SLOT_CLIP_WRITES] != 0) {
            b.append("; ").append(s[SLOT_CLIP_WRITES]).append(" clipboard write(s) by OSC 52");
        }
        if (s[SLOT_CLIP_FAILS] != 0) {
            b.append(", ").append(s[SLOT_CLIP_FAILS]).append(" refused by the clipboard itself");
        }
        final long refused = s[SLOT_CLIP_DECODE] + s[SLOT_CLIP_SELECTION] + s[SLOT_CLIP_READ];
        if (refused != 0) {
            b.append("; OSC 52 refused ").append(refused).append(" request(s)");
            if (s[SLOT_CLIP_DECODE] != 0) {
                b.append(" (").append(s[SLOT_CLIP_DECODE]).append(" encoding, cap or NUL)");
            }
            if (s[SLOT_CLIP_SELECTION] != 0) {
                b.append(" +").append(s[SLOT_CLIP_SELECTION]).append(" other selection");
            }
            if (s[SLOT_CLIP_READ] != 0) {
                b.append(" +").append(s[SLOT_CLIP_READ]).append(" read");
            }
        }
        b.append("; OSC 52 writes ").append(s[SLOT_CLIP_POLICY] != 0 ? "allowed" : "refused by default")
                .append(" (ANSI_CLIPBOARD, or NativeRenderer.setClipboardPolicy)");
        return b.toString();
    }
    private static boolean has(long[] s, int i) {
        return s.length > i;
    }
    private static String snapped(long[] s) {
        return has(s, SLOT_SNAP) && s[SLOT_SNAP] != 0
                ? "; " + s[SLOT_SNAP] + " view(s) snapped back on input"
                : "";
    }
    private static boolean loadLibrary() {
        synchronized (LOAD_LOCK) {
            if (loaded) {
                return true;
            }
            try {
                System.loadLibrary("render");
                loaded = true;
                return true;
            } catch (Throwable e) {
                loadError = "render.dll could not be loaded from java.library.path or PATH: " + e;
                return false;
            }
        }
    }
}
