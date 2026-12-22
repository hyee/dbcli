package org.dbcli;
import com.hyee.ansirender.NativeRenderer;
import org.jline.nativ.Kernel32;
import org.jline.terminal.impl.AbstractWindowsConsoleWriter;
import java.io.IOException;
import java.io.UncheckedIOException;
public final class ConEmuWriter extends AbstractWindowsConsoleWriter {
    private final long console;
    private final NativeRenderer nativeRenderer;
    private final boolean hostParses;
    private boolean stoppedReported;
    private boolean strippedReported;
    private boolean warningDeferred;
    public ConEmuWriter(long console, boolean hostParses) {
        super();
        this.console = console;
        this.hostParses = hostParses;
        NativeRenderer r = NativeRenderer.isEnabled() ? new NativeRenderer(console) : null;
        if (r != null && !r.isAvailable()) {
            java.io.PrintStream err = System.err;
            if (err != null) err.println(r.unavailableReason());
            r = null;
        }
        this.nativeRenderer = r;
    }
    void captureStandardStreams() {
        if (nativeRenderer != null) nativeRenderer.captureStandardStreams();
    }
    @Override
    protected synchronized void writeConsole(char[] text, int len) throws IOException {
        if (len <= 0) {
            return;
        }
        if (nativeRenderer == null) {
            fallback(text, len);
            return;
        }
        synchronized (nativeRenderer) {
            final boolean painted;
            try {
                painted = nativeRenderer.write(text, len);
            } catch (UncheckedIOException unsafe) {
                throw unsafe.getCause();
            }
            if (painted) {
                warningDeferred = false;
            } else {
                fallback(text, len);
            }
        }
    }
    private void fallback(char[] text, int len) {
        final NativeRenderer r = nativeRenderer;
        final String reason = r == null || stoppedReported ? null : r.unavailableReason();
        final boolean wantStripped = !hostParses && !strippedReported
                && (r == null || reason != null || r.isPaintingOff());
        if (reason == null && !wantStripped) {
            warningDeferred = false;
        } else if (!warningDeferred && atLineStart()) {
            emitFallbackWarning(reason, wantStripped);
        } else {
            warningDeferred = true;
        }
        final int n = hostParses ? len : stripSequences(text, len);
        writeRaw(text, 0, n);
        if (warningDeferred && n > 0 && text[n - 1] == '\n' && atLineStart()) {
            emitFallbackWarning(reason, wantStripped);
        }
    }
    private void emitFallbackWarning(String reason, boolean wantStripped) {
        warningDeferred = false;
        if (reason != null) stoppedReported = true;
        if (wantStripped) {
            strippedReported = true;
            reason = reason == null ? strippedMessage() : reason + System.lineSeparator() + strippedMessage();
        }
        NativeRenderer.reportFallbackDiagnostic(reason);
    }
    private boolean atLineStart() {
        try {
            Kernel32.CONSOLE_SCREEN_BUFFER_INFO info = new Kernel32.CONSOLE_SCREEN_BUFFER_INFO();
            return Kernel32.GetConsoleScreenBufferInfo(console, info) != 0 && info.cursorPosition.x == 0;
        } catch (LinkageError | RuntimeException unavailable) {
            return false;
        }
    }
    public void snapOnInput() {
        if (nativeRenderer != null) {
            nativeRenderer.snapOnInput();
        }
    }
    public static final int MOUSE_BIT_1000 = 1 << 0;
    public static final int MOUSE_BIT_1002 = 1 << 1;
    public static final int MOUSE_BIT_1003 = 1 << 2;
    public static final int MOUSE_BIT_1005 = 1 << 3;
    public static final int MOUSE_BIT_1006 = 1 << 4;
    public static int mouseModeBits(org.jline.terminal.Terminal.MouseTracking tracking) {
        if (tracking == null) {
            return 0;
        }
        switch (tracking) {
            case Normal:
                return MOUSE_BIT_1000 | MOUSE_BIT_1005 | MOUSE_BIT_1006;
            case Button:
                return MOUSE_BIT_1002 | MOUSE_BIT_1005 | MOUSE_BIT_1006;
            case Any:
                return MOUSE_BIT_1003 | MOUSE_BIT_1005 | MOUSE_BIT_1006;
            default:
                return 0;
        }
    }
    public synchronized int modelMouseModes() {
        return nativeRenderer == null ? -1 : nativeRenderer.mouseModes();
    }
    public synchronized int armMouseMode(org.jline.terminal.Terminal.MouseTracking tracking) {
        if (nativeRenderer == null || tracking == null
                || tracking == org.jline.terminal.Terminal.MouseTracking.Off) {
            return -1;
        }
        final int bits = mouseModeBits(tracking);
        if (bits == 0) {
            return -1;
        }
        final int before = nativeRenderer.mouseModes();
        if (!writeMouseMode(tracking)) {
            return -1;
        }
        return before >= 0 ? (bits & ~before) : bits;
    }
    public synchronized boolean writeMouseMode(org.jline.terminal.Terminal.MouseTracking tracking) {
        if (nativeRenderer == null) {
            return false;
        }
        final String seq;
        switch (tracking) {
            case Normal:
                seq = "\033[?1005h\033[?1006h\033[?1000h";
                break;
            case Button:
                seq = "\033[?1005h\033[?1006h\033[?1002h";
                break;
            case Any:
                seq = "\033[?1005h\033[?1006h\033[?1003h";
                break;
            default:
                return false;
        }
        return writeMouseSequence(seq);
    }
    public synchronized boolean writeMouseDisable(int mask) {
        if (mask == 0) {
            return true;
        }
        if (nativeRenderer == null) {
            return false;
        }
        final StringBuilder seq = new StringBuilder(40);
        if ((mask & MOUSE_BIT_1000) != 0) {
            seq.append("\033[?1000l");
        }
        if ((mask & MOUSE_BIT_1002) != 0) {
            seq.append("\033[?1002l");
        }
        if ((mask & MOUSE_BIT_1003) != 0) {
            seq.append("\033[?1003l");
        }
        if ((mask & MOUSE_BIT_1005) != 0) {
            seq.append("\033[?1005l");
        }
        if ((mask & MOUSE_BIT_1006) != 0) {
            seq.append("\033[?1006l");
        }
        if (seq.length() == 0) {
            return true;
        }
        return writeMouseSequence(seq.toString());
    }
    private boolean writeMouseSequence(String seq) {
        try {
            return nativeRenderer.write(seq.toCharArray(), seq.length());
        } catch (UncheckedIOException unavailable) {
            return false;
        }
    }
    public synchronized boolean reassertMouse() {
        return nativeRenderer != null && nativeRenderer.reassertMouse() > 0;
    }
    public boolean writeMouseReport(int buttonState, int eventFlags, int ctrlKeyState,
                                    int x, int y, java.io.Writer pipe) throws java.io.IOException {
        final char[] buf = new char[40];
        final int n = encodeMouseInto(buf, x, y, buttonState, eventFlags, ctrlKeyState);
        if (n == -2) {
            return false;
        }
        if (n > 0) {
            pipe.write(buf, 0, n);
        }
        return true;
    }
    private synchronized int encodeMouseInto(char[] buf, int x, int y, int buttonState, int eventFlags,
                                             int ctrlKeyState) {
        if (nativeRenderer == null) {
            return -2;
        }
        return nativeRenderer.encodeMouse(x, y, -1, -1, buttonState, eventFlags, ctrlKeyState, buf);
    }
    public boolean writeFocusReport(boolean focused, java.io.Writer pipe) throws java.io.IOException {
        final char[] buf = new char[3];
        final int n = encodeFocusInto(buf, focused);
        if (n == -2) {
            return false;
        }
        if (n > 0) {
            pipe.write(buf, 0, n);
        }
        return true;
    }
    private synchronized int encodeFocusInto(char[] buf, boolean focused) {
        if (nativeRenderer == null) {
            return -2;
        }
        return nativeRenderer.encodeFocus(focused, buf);
    }
    static int stripSequences(char[] text, int len) {
        int out = 0;
        int i = 0;
        while (i < len) {
            char c = text[i];
            if (c != 0x1B) {
                text[out++] = text[i++];
                continue;
            }
            if (i + 1 >= len) {
                i++;
                continue;
            }
            char d = text[i + 1];
            if (d == '[') {
                i += 2;
                while (i < len && (text[i] < 0x40 || text[i] > 0x7E)) {
                    i++;
                }
                if (i < len) {
                    i++;
                }
            } else if (d == ']') {
                i += 2;
                while (i < len) {
                    if (text[i] == 0x07) {
                        i++;
                        break;
                    }
                    if (text[i] == 0x1B && i + 1 < len && text[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i++;
                }
            } else if (d == 'P' || d == 'X' || d == '^' || d == '_') {
                i += 2;
                while (i < len) {
                    if (text[i] == 0x1B && i + 1 < len && text[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i++;
                }
            } else if (d == '(' || d == ')' || d == '*' || d == '+' || d == '#') {
                i += 3;
            } else {
                i += 2;
            }
        }
        return out;
    }
    private static String strippedMessage() {
        return "output is plain text: this console parses no escape sequences and "
                + "render.dll is not painting (ANSI_RENDER=" + System.getenv("ANSI_RENDER")
                + ", ANSICON_DEF=" + System.getenv("ANSICON_DEF")
                + "); colour and cursor positioning are unavailable here";
    }
    private void writeRaw(char[] text, int off, int len) {
        if (len <= 0) {
            return;
        }
        try {
            char[] rest = text;
            if (off != 0 || text.length != len) {
                rest = new char[len];
                System.arraycopy(text, off, rest, 0, len);
            }
            Kernel32.WriteConsoleW(console, rest, len, new int[1], 0L);
        } catch (Throwable ignored) {
        }
    }
    @Override
    public synchronized void close() {
        if (nativeRenderer != null) {
            nativeRenderer.close();
        }
        super.close();
    }
}
