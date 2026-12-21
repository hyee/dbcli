package org.dbcli;
import org.jline.terminal.impl.AbstractWindowsConsoleWriter;
import static org.jline.nativ.Kernel32.WriteConsoleW;
public final class WinConsoleWriter extends AbstractWindowsConsoleWriter {
    private final long console;
    private final int[] writtenChars = new int[1];
    public WinConsoleWriter(long console) {
        super();
        this.console = console;
    }
    @Override
    protected void writeConsole(char[] text, int len) {
        WriteConsoleW(console, text, len, writtenChars, 0);
    }
}
