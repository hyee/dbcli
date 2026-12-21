package org.dbcli;

import com.esotericsoftware.reflectasm.ClassAccess;
import com.hyee.ansirender.NativeRenderer;
import com.sun.jna.WString;
import com.naef.jnlua.LuaState;
import com.naef.jnlua.util.AbstractTableMap;
import org.jline.builtins.Commands;
import org.jline.builtins.Source;
import org.jline.keymap.KeyMap;
import org.jline.reader.*;
import org.jline.reader.impl.DefaultParser;
import org.jline.reader.impl.LineReaderImpl;
import org.jline.terminal.Attributes;
import org.jline.terminal.Size;
import org.jline.terminal.Terminal;
import org.jline.terminal.TerminalBuilder;
import org.jline.terminal.impl.AbstractTerminal;
import org.jline.terminal.impl.AbstractWindowsTerminal;
import org.jline.terminal.impl.DumbTerminal;
import org.jline.utils.*;
import org.jline.widget.AutosuggestionWidgets;

import java.awt.event.ActionEvent;
import java.awt.event.ActionListener;
import java.io.*;
import java.nio.charset.Charset;
import java.security.Provider;
import java.security.Security;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Collectors;

import static org.jline.reader.LineReader.DISABLE_HISTORY;
import static org.jline.reader.LineReader.SECONDARY_PROMPT_PATTERN;
import static org.jline.reader.impl.LineReaderImpl.BRACKETED_PASTE_OFF;
import static org.jline.reader.impl.LineReaderImpl.BRACKETED_PASTE_ON;


public final class Console {
    public final static Pattern ansiPattern = Pattern.compile("^\33\\[[\\d\\;]*[mK]$");
    public final static PrintStream stdout = System.out;
    public static Output writer;
    public static NonBlockingReader input;
    public static String charset = System.getProperty("sun.stdout.encoding");
    public static ClassAccess<LineReaderImpl> accessor = ClassAccess.access(LineReaderImpl.class);
    public static ClassAccess<AbstractWindowsTerminal> terminalAccess = ClassAccess.access(Terminal.class);
    protected static ScheduledExecutorService threadPool = Executors.newScheduledThreadPool(6);
    public AbstractTerminal terminal;
    public boolean isSubSystem = false;
    LineReaderImpl reader;
    Display display;
    long threadID;

    MyCompleter completer = new MyCompleter(this);
    boolean isPrompt = true;
    boolean isJNIConsole = false;
    ArrayList<AttributedString> titles = new ArrayList<>(2);
    private volatile LuaState lua;
    volatile private ScheduledFuture task;
    //read on the signal/event thread (callback) and written on the Lua thread (setEvents/setLua)
    private volatile ActionListener event;
    private char[] keys;
    /* Between readLine() calls the terminal reader has no consumer: the Windows pump only enqueues keys
       into terminal.reader() while a command (top's sleep, a running statement, an async call) holds the
       Lua thread. Loader passes the cancelling keys (q/Q, or '*') to setEvents, so this poller consumes a
       matching key and hands it to the listener -- the EventReader the JLine3 port dropped. Without it
       only Ctrl+C (a signal) could abort top and a typed q stayed in the queue until the next prompt.
       Non-matching bytes are left where they were for the line editor. */
    private final Runnable monitor = new Runnable() {
        @Override
        public void run() {
            try {
                final ActionListener listener;
                final int ch;
                /* Same monitor as setEvents: confirm the listener, the wanted keys and the key itself,
                   then consume it, all under the lock. Cancelling (or replacing) the poller therefore
                   cannot let a stale run consume a key meant for the new listener or for readLine. */
                synchronized (Console.this) {
                    listener = event;
                    char[] wanted = keys;
                    if (listener == null || wanted == null || !pause) return;
                    ch = input.peek(1L);
                    if (ch < 0) return;
                    boolean hit = false;
                    for (char k : wanted) {
                        if (k == '*' || ch == k) {
                            hit = true;
                            break;
                        }
                    }
                    if (!hit) return;
                    input.read(1L);
                }
                /* Outside the lock: the listener is foreign code that may call back into Console,
                   and setEvents may be waiting for this monitor to cancel the task -- calling out
                   under the lock could deadlock. The key was already consumed above, so a
                   cancelled poller never takes another one. */
                listener.actionPerformed(new ActionEvent(Console.this, ActionEvent.ACTION_PERFORMED,
                        Character.toChars(ch).toString()));
            } catch (Throwable ignored) {
            }
        }
    };
    private final EventCallback callback;
    private ParserCallback parserCallback;
    MyParser parser;
    private volatile boolean pause = false;
    private final MyHistory history = new MyHistory();

    private String colorPlan;
    private final KeyMap keyMap;
    protected volatile Status status;
    public Timer timer = new Timer(this);
    private Size prevSize = null;
    private Attributes originalAttributes = null;
    private Attributes savedAttributes = null;

    private static int envInt(String name, int def) {
        String value = System.getenv(name);
        if (value != null) {
            try {
                int i = Integer.parseInt(value.trim());
                if (i > 0) return i;
            } catch (NumberFormatException ignored) {
            }
        }
        return def;
    }

    public Console(String historyLog) throws Exception {
        colorPlan = "dbcli";
        Charset encoding = null;
        try {
            encoding = Charset.forName(System.getProperty("file.encoding"));
        } catch (Exception e) {
            encoding = Charset.defaultCharset();
            System.out.println("Unsupported encoding: " + System.getProperty("file.encoding") + ", DBCLI will use the default encoding(" + encoding.name() + ") instead.");

        }
        String mode = System.getenv("ANSICON_DEF");
        if (mode == null || mode.equals("")) mode = "default";
        mode = mode.toLowerCase();
        if (!mode.equals("default")
                && !mode.equals("jni")
                && !mode.equals("jna")
                && !mode.equals("ffm")
                && !mode.equals("ansicon")
                && !mode.equals("render")) {
            mode = "default";
        }

        if (OSUtils.IS_WINDOWS
                && !(OSUtils.IS_CYGWIN || OSUtils.IS_MSYSTEM)
                && !"jna".equals(mode)
                && !"ffm".equals(mode)) {
            try {
                this.terminal = WinSysTerminal.createTerminal(colorPlan,
                        null,
                        "ansicon".equals(mode) || "render".equals(mode),
                        encoding, true,
                        Terminal.SignalHandler.SIG_IGN,
                        false);
            } catch (IOException e) {

                System.err.println("dbcli: no Windows console for this process (" + e.getMessage()
                        + "); using the generic terminal -- the native renderer is NOT in this session's write path.");
                this.terminal = null;
            }
        }
        if (this.terminal == null) {
            this.terminal = (AbstractTerminal) TerminalBuilder
                    .builder()
                    .system(true)
                    .name(colorPlan)
                    .encoding(encoding)
                    .jansi(false)
                    .jna("jna".equals(mode))
                    .jni("jni".equals(mode) || "ansicon".equals(mode) || "default".equals(mode))
                    // ffm stays out of the default mode set: it can warn on start up
                    .ffm("ffm".equals(mode))
                    .nativeSignals(true)
                    .signalHandler(Terminal.SignalHandler.SIG_IGN)
                    .build();
        }
        //A dumb terminal carries no size, which degenerates every width-dependent layout (grid/colwrap/line
        //trimming). DBCLI_BUFFER_COLS/DBCLI_BUFFER_ROWS (or COLUMNS/LINES) opt into a fixed size.
        if (this.terminal instanceof DumbTerminal) {
            int cols = envInt("DBCLI_BUFFER_COLS", envInt("COLUMNS", 0));
            int rows = envInt("DBCLI_BUFFER_ROWS", envInt("LINES", 0));
            if (cols > 0 && rows > 0) terminal.setSize(new Size(cols, rows));
        }
        //Capture the pristine (cooked) terminal state before dbcli ever enters raw mode; restored when handing the console to a native child.
        this.originalAttributes = terminal.getAttributes();
        Interrupter interrupter = new Interrupter();
        Interrupter.reset();
        Interrupter.handler = terminal.handle(Terminal.Signal.INT, interrupter);
        terminal.handle(Terminal.Signal.TSTP, interrupter);
        terminal.handle(Terminal.Signal.QUIT, interrupter);
        this.reader = (LineReaderImpl) LineReaderBuilder.builder().terminal(terminal).appName("dbcli").build();
        this.parser = new MyParser();
        this.reader.setParser(parser);
        this.reader.setHighlighter(parser);
        this.reader.setCompleter(completer);
        this.reader.setHistory(history);
        this.reader.unsetOpt(LineReader.Option.MOUSE);
        this.reader.unsetOpt(LineReader.Option.HISTORY_IGNORE_SPACE);
        this.reader.setOpt(LineReader.Option.DELAY_LINE_WRAP);
        this.reader.setOpt(LineReader.Option.DISABLE_EVENT_EXPANSION);
        this.reader.setOpt(LineReader.Option.CASE_INSENSITIVE);
        this.reader.setOpt(LineReader.Option.CASE_INSENSITIVE_SEARCH);
        this.reader.setOpt(LineReader.Option.AUTO_FRESH_LINE);
        this.reader.setOpt(LineReader.Option.LIST_ROWS_FIRST);
        this.reader.setOpt(LineReader.Option.INSERT_TAB);
        this.reader.setVariable(DISABLE_HISTORY, true);
        this.reader.setVariable(LineReader.HISTORY_FILE, historyLog);
        this.reader.setVariable(LineReader.HISTORY_FILE_SIZE, 2000);
        this.isJNIConsole = this.terminal instanceof WinSysTerminal;
        AutosuggestionWidgets autosuggestionWidgets = new AutosuggestionWidgets(reader);
        autosuggestionWidgets.enable();
        //terminal.echo(false); //fix paste issue of iTerm2 when past is off
        enableBracketedPaste("on");
        keyMap = reader.getKeyMaps().get(LineReader.MAIN);
        initTerminalKeys();

        input = terminal.reader();
        writer = new Output(terminal.writer());
        colorPlan = terminal.getType();

        threadID = Thread.currentThread().getId();
        callback = new EventCallback() {
            @Override
            public void call(Object... c) {
                increaseCancelSeq();
                if (c.length > 0) {
                    if (!pause && lua != null && threadID == Thread.currentThread().getId()) {
                        long[] keyData = new long[8];
                        final boolean isKeyArray = c[0] instanceof long[];
                        if (isKeyArray) {
                            System.arraycopy((long[]) c[0], 0, keyData, 0, keyData.length);
                        } else {
                            keyData[2] = '\3';
                        }
                        lua.getGlobal("TRIGGER_EVENT");
                        Object r = lua.call(keyData, c.length > 1 ? String.valueOf(c[1]) : "CTRL+C")[0];
                        //2 means "the key was consumed": write it back into the caller's key array, which only
                        //exists when the event arrived as one (a CTRL+C ActionEvent carries no key array).
                        if (isKeyArray && r instanceof Number && ((Number) r).intValue() == 2) {
                            ((long[]) c[0])[0] = 2;
                        }
                    } else if (event != null) {
                        //The event itself is c[0]; c[1] only carries the key name for the TRIGGER_EVENT call.
                        if (c[0] instanceof ActionEvent) event.actionPerformed((ActionEvent) c[0]);
                        else event.actionPerformed(new ActionEvent(this, ActionEvent.ACTION_PERFORMED, "\3"));
                    }
                }

                if (titles.size() > 0) {
                    new Thread(() -> {
                        try {
                            Thread.sleep(1000);
                        } catch (InterruptedException e) {
                        }
                        reader.redrawLine();
                        if (status != null) setStatus("flush", null);
                    }).start();
                }
            }
        };
        Interrupter.listen(this, callback);
        display = new Display(terminal, false);
        // Seed with the same quantity handleResize() gates on. This held getBufferWidth()/getScreenHeight()
        // -- buffer columns and window-minus-the-titles rows, neither of which a window resize moves -- so the
        // first WINCH always fell through the gate and the sizes it compared were not the ones on screen.
        Size start = terminal.getSize();
        prevSize = new Size(start.getColumns(), start.getRows());   //Size is (columns, rows); see :421
        terminal.handle(Terminal.Signal.WINCH, this::handleResize);
    }

    //Widgets to use for A/B/C/D (up/down/right/left), and the modifier numbers of the two CSI forms:
    //CSI 1;<n><final> and CSI <n><final>, where n-1 is SHIFT|ALT|CTRL (2=Shift 3=Alt 5=Ctrl 6=Ctrl+Shift ...).
    private static final String[] ARROW_WIDGETS = {
            LineReader.UP_HISTORY, LineReader.DOWN_HISTORY, LineReader.FORWARD_WORD, LineReader.BACKWARD_WORD};
    private static final char[] ARROW_FINALS = {'A', 'B', 'C', 'D'};
    private static final String[] ARROW_MODS =
            {"1;2", "1;3", "1;4", "1;5", "1;6", "1;7", "1;8", "2", "3", "4", "5", "6", "7", "8"};
    private static final String SENTINEL_INSERT = "dbcli-sentinel-insert";

    //Terminals disagree on how a modified arrow key is encoded, and the terminfo Linux/mac provides makes JLine
    //pre-bind the forms it knows (Shift+arrows end up on `beep`), so the encodings are bound here explicitly.
    private void initTerminalKeys() throws IOException {
        //Backspace: DEL, plus the "no character" sentinel U+FFFF ((char)-1) that MSYS/ConPTY terminals report for
        //the backspace key. A code point >= KeyMap.KEYMAP_LENGTH cannot live in a keymap, so the sentinel is only
        //reachable through the keymap's unicode fallback.
        setKeyCode(LineReader.BACKWARD_DELETE_CHAR, Character.toString('\177'));
        reader.getWidgets().put(SENTINEL_INSERT, this::insertOrDelete);
        keyMap.setUnicode(new Reference(SENTINEL_INSERT));
        //Delete a word: Ctrl+_, Ctrl+W, Alt+Backspace (ESC BS on the Windows console, ESC DEL elsewhere).
        for (String s : new String[]{"^_", "\027"}) setKeyCode(LineReader.BACKWARD_KILL_WORD, s);
        for (String s : new String[]{"^[^H", "^[\177"}) setKeyCode(LineReader.BACKWARD_KILL_WORD, s);
        //Word motion and history: the xterm CSI 1;<n><final> form (what JLine synthesises for the Windows console,
        //and what xterm/gnome-terminal/iTerm2/Windows Terminal send), the legacy CSI <n><final> form (rxvt, PuTTY,
        //Xshell's "CSI 5" mode, TERM=linux), rxvt's CSI a-d / SS3 a-d forms, and the ESC-prefixed forms of
        //terminals that pass Alt through as a leading ESC.
        for (String m : ARROW_MODS)
            for (int i = 0; i < ARROW_FINALS.length; i++) setKeyCode(ARROW_WIDGETS[i], "^[[" + m + ARROW_FINALS[i]);
        for (String p : new String[]{"^[[", "^[O"})
            for (int i = 0; i < ARROW_FINALS.length; i++) {
                setKeyCode(ARROW_WIDGETS[i], p + (char) ('a' + i));
                setKeyCode(ARROW_WIDGETS[i], "^[" + p + ARROW_FINALS[i]);
            }
        //A plain arrow keeps whatever the terminal capability bound (char motion, up-line-or-search); whose CSI/SS3
        //form is still free is worth binding, since that is then the only encoding the terminal can send.
        for (String p : new String[]{"^[[", "^[O"})
            for (int i = 0; i < ARROW_FINALS.length; i++)
                if (keyMap.getBound(KeyMap.translate(p + ARROW_FINALS[i])) == null)
                    setKeyCode(ARROW_WIDGETS[i], p + ARROW_FINALS[i]);
        //Home / End: xterm-style ^[[1~/^[[4~, plus the CSI form used by macOS Terminal.app and VT consoles.
        if (!OSUtils.IS_OSX) {
            setKeyCode(LineReader.BEGINNING_OF_LINE, "^[[1~");
            setKeyCode(LineReader.END_OF_LINE, "^[[4~");
        }
        for (String s : new String[]{"^[[H", "^[OH"}) setKeyCode(LineReader.BEGINNING_OF_LINE, s);
        for (String s : new String[]{"^[[F", "^[OF"}) setKeyCode(LineReader.END_OF_LINE, s);
        //alt+y / alt+z for redo / undo. The shifted (ESC Y / ESC Z) and the ^X^R / ^X^U chords are bound too:
        //a terminal that uppercases the Alt+letter would otherwise land on JLine's `do-lowercase-version` and
        //corrupt the line, and JLine's own ^X^R/^X^U only exist on its emacs keymap. On macOS Option+z/y types a
        //special character instead of ESC+z/y (profile setting), so the ^X^R / ^X^U pair is the reliable one there.
        for (String s : new String[]{"^[y", "^[Y", "^X^R"}) setKeyCode("redo", s);
        for (String s : new String[]{"^[z", "^[Z", "^X^U"}) setKeyCode("undo", s);
    }

    //The keymap's unicode fallback: every unbound character lands here. U+FFFF is the backspace sentinel of the
    //console/ConPTY terminals, anything else is normal text.
    private boolean insertOrDelete() {
        if ("\uffff".equals(reader.getLastBinding())) reader.callWidget(LineReader.BACKWARD_DELETE_CHAR);
        else reader.callWidget(LineReader.SELF_INSERT);
        return true;
    }

    // The rows a dashboard holds back for the bar even while the bar is down. Set once, when the dashboard
    // takes the screen; see barRows() for why the bar's own state is not enough to answer that.
    // The bar's shape, stated once: a border row plus the single line setStatus builds (the timer's time
    // string and the title). setStatus uses it as the prospective height on the first draw, when
    // Status.size() can only answer 0 because the bar holds no lines yet -- see the lift there.
    private static final int BAR_ROWS = 2;

    private volatile int dashboardBarRows = 0;

    // One-time complaints. Both paths below are reachable from the timer tick as well as from a command, so
    // an unbounded System.err.println would print once per second into whatever screen is up: the fact is said
    // once, and the silence after it is the fact still standing.
    private static boolean resizeReadFailureReported;
    private static boolean barUnsupportedReported;

    public void initDisplay() {
        display = new Display(terminal, false);
        if (status != null) {
            // Ask before closing: close() hands the bar's rows back to the text area, so after it the bar can
            // only report the rows it is holding right now -- none. A frame measured against that number is
            // laid out for the whole window, and the bar's own 1 Hz tick then restores it (setStatus calls
            // restore(), which repaints and re-takes the rows). With a cursor_down that expands to a line
            // feed, that re-take scrolls the viewport and eats the first rows of the frame -- which is the
            // "top's first screen is two rows short" report. Reserving here makes the frame the same height
            // from the first tick as from the second, so nothing has to be taken back at all.
            dashboardBarRows = status.size();
            status.close();
            status.suspend();
        }
        display.setNoWrap(true);
        prevDisplay = null;
    }

    public void exitDisplay() {
        if (display == null) return;
        //display.exit();
        dashboardBarRows = 0;
        display.setNoWrap(false);
        prevDisplay = null;
        if (status != null) {
            liftCursorAboveBar(status.size());
            status.restore();
        }
        display.reset();
    }

    // The bar is about to take its bottom rows back and a prompt follows this call. If the hardware
    // cursor sits inside the rows the bar will claim, make room the way one more line of output would:
    // park on the window's last row and line-feed the difference -- each LF at the bottom of the still
    // full-height region scrolls it up and turns the evicted top row into history -- then address the
    // row just above the bar. Without this the next readLine draws its prompt on the bar's own border
    // row, and every LF written afterwards scrolls at the *window's* bottom instead of the region's,
    // the bar included: the "top Ctrl-C leaves the prompt in the status bar and output only scrolls
    // around it" report. The dashboard's own tick is not this: it repaints the whole screen every
    // second, so its parked cursor is covered for free and a scroll here would eat its title rows --
    // which is why the call sites are the three prompt-bound restores (exitDisplay, the pager's
    // un-pause, `set status on` outside a dashboard), never the tick, and why this makes room first
    // instead of just moving the cursor: lifting onto a row that still holds text was tried and it
    // overwrote the caller's last line (the conpty regress leg caught it 2/2).
    private void liftCursorAboveBar(int barRows) {
        liftCursorAboveBar(terminal, status, barRows);
    }

    // The static core, so the pager's own exit can lift at its restore too: More$Play.exit is the
    // fifth prompt-bound point (the pager parks the hardware cursor on its own bottom row, which is
    // inside the band the bar re-claims), and it lives in a different class than the other three.
    static void liftCursorAboveBar(Terminal terminal, org.jline.utils.Status status, int barRows) {
        if (barRows <= 0 || status == null) return;
        try {
            int col, row;
            if (terminal instanceof WinSysTerminal) {
                // The window-relative read; the plain getCursorPosition() is buffer-absolute and the
                // two differ by srWindow.top on any console whose buffer is taller than its window.
                int[] rc = ((WinSysTerminal) terminal).getRelativeCursorPosition();
                col = rc[0];
                row = rc[1];
            } else {
                /* No lift on a VT, because there is no read that would pay for it.
                   terminal.getCursorPosition() on a posix terminal is CursorSupport.getCursorPosition: it
                   writes `user7` and then loops on terminal.reader().read() with NO timeout, handing every
                   byte that is not part of the reply to the `discarded` consumer -- and the caller here
                   passes an empty one, while the LineReader is reading the very same reader. A 1 Hz tick
                   would therefore fight the line editor for the user's keystrokes once per second, and the
                   timer thread would block outright on a terminal that never answers.
                   Nor is there anything to ask: no VT reports its scrollback offset (checked against
                   ghostty/wezterm/microsoft-terminal 2026-10-13 -- the queryable set is DSR 5/6, DECRQM,
                   DECRQSS, XTWINOPS sizes and colours), and a cursor-position report answers the cursor's
                   row on the screen, which a user's wheel-up does not move. So on a VT the window cannot be
                   "scrolled away" from here at all.
                   And the remedy is the debt: this lift buys room with `scroll_forward` x n, each of which
                   pushes a row into the user's scrollback -- the same line feeds that
                   StatusTest.barRepaintMustNotFeedLineScrolls keeps out of the bar's own repaint.
                   NOT settled here: if a VT really can leave the hardware cursor inside the band the bar
                   re-claims (the conhost shape this was written for), the prompt lands on the bar's row and
                   there is no read left to catch it. Settle that with a pty leg on Linux, not with another
                   round-trip. */
                return;
            }
            int windowRows = terminal.getHeight();
            int bandTop = windowRows - 1 - barRows;
            /* bandTop < 0 means the band is the whole window (a 2-row bar on a 2-row window, or a resize to
               an extreme height): there is no row above the band to lift to. Without this term the loop ran
               `row - bandTop` times -- more line feeds than the screen has rows, pushing the user's own
               output into history -- and the last call emitted `\E[-1;<n>H`, a malformed cup every parser in
               scope answers by ignoring or by homing. Refuse the lift; the bar still draws. A failed size
               read (windowRows 0) lands here too, which is the other half of why this used to be silent. */
            if (bandTop < 0 || row < 0 || row >= windowRows || row <= bandTop) return;
            terminal.puts(InfoCmp.Capability.cursor_address, windowRows - 1, 0);
            for (int i = 0; i < row - bandTop; i++) {
                // scroll_forward is terminfo's `ind` (^J): at the bottom margin it scrolls the region,
                // anywhere else it just steps down -- which is why the cursor is parked on the window's
                // last row first.
                terminal.puts(InfoCmp.Capability.scroll_forward);
            }
            terminal.puts(InfoCmp.Capability.cursor_address, bandTop, col);
            terminal.flush();
        } catch (Throwable ignored) {
            // A terminal that cannot answer keeps today's behaviour; the bar still draws.
        }
    }

    private volatile String[] prevDisplay = null;

    public void display(String[] args) {
        int width = getBufferWidth();
        //A dashboard repaint does not need the line editor's diff: when the renderer can take it, the
        //whole screen goes out as one block (home, rows, erase to end of line). render.dll then paints
        //the damaged rows as rectangles in one flush instead of one cursor addressed write per row, which
        //is the difference between "the screen appears" and "the screen paints itself line by line".
        if (isBlockPaintEnabled(terminal)) {
            int height = getScreenHeight();
            List<AttributedString> lines = Arrays.stream(args)
                    .map(s -> s == null ? null : AttributedString.fromAnsi(s))
                    .collect(Collectors.toList());
            Attributes attrs = terminal.enterRawMode();
            terminal.writer().print(screenBlock(lines, height, width));
            terminal.writer().flush();
            terminal.setAttributes(attrs);
            prevDisplay = args;
            return;
        }
        display.clear();
        int height = getScreenHeight();
        /* A dashboard that opens while the bar was showing starts on the bar's top edge: the fresh
           Display this branch drives assumes cursorPos 0, so appending its frame from there lands it
           below the top and leaves the same number of old rows above it. Push the rows the frame is
           about to own into scrollback first (line feeds at the window's last row), then home. When
           the bar is actually showing it owns the bottom rows and nothing is moved. */
        if (prevDisplay == null && dashboardBarRows > 0 && height > 0 && terminal.getHeight() > 0) {
            Status bar = terminal.getStatus(false);
            boolean showing = bar != null && !bar.isClosed() && !bar.isHided() && !bar.isSuspended();
            if (!showing) {
                terminal.puts(InfoCmp.Capability.cursor_address, terminal.getHeight() - 1, 0);
                for (int i = 0; i < height; i++) {
                    terminal.puts(InfoCmp.Capability.scroll_forward);
                }
                terminal.puts(InfoCmp.Capability.cursor_address, 0, 0);
            }
        }
        display.resize(height, width);
        Attributes attrs = terminal.enterRawMode();
        List<AttributedString> lines = Arrays.stream(args)
                .map(s -> AttributedString.fromAnsi(s + (s.endsWith("\n") ? "" : "\n"))
                        .columnSubSequence(0, width)).collect(Collectors.toList());
        //Pad to the height the model claims, which is what screenBlock() already does on the way to the
        //renderer. A frame shorter than that leaves the rows below it owned by nobody: Display.update writes
        //min(rows, max(oldLines, newLines)) rows, and a row that was in neither list is a row it believes is
        //already empty, so it sends nothing there. With the status bar on that gap is not empty -- closing
        //the bar leaves behind the line the bar had scrolled up when it drew itself, and that line then
        //survives every frame of the dashboard.
        //
        //The padding has to be spaces, and not the AttributedString.NEWLINE Display itself uses for a row
        //beyond its lists: on the first frame such a row diffs empty against empty, Display emits nothing for
        //it, and the stale text stays. Only a write reaches the screen.
        for (int i = lines.size(); i < height; i++) {
            lines.add(blankRowOf(width));
        }
        /* Park the cursor at the left edge of the frame's last row, and do not let Display choose.
           With -1 the library moves to `currentPos`, which is wherever the last written row ended -- and a
           dashboard row is cut to exactly `width` columns while the pad rows above are `width` spaces, so the
           frame's end position is the right margin. jline reaches the right margin the only way it can: it
           writes a character into the last column (Display.moveVisualCursorTo's own comment says there is no
           portable way), which leaves the console in deferred-wrap at (last row, column == width) -- the block
           cursor parked in the bottom-right corner, visible through every frame of `top`, and the row the
           prompt is drawn on once the dashboard exits. Measured on a windows-vtp leg: frames 1-2 sit at
           [29,0] and every frame after that at [29,100] on a 100x30 screen.
           The block path never showed it because a block ends with home + erase-to-EOL, which lands at column
           zero by construction -- which is also why this only bites the terminals that parse the stream
           themselves (windows-vtp/`msfterm`, plain `windows`, anything the generic builder hands a dashboard).
           The stride is `width + 1` because Display counts one spare slot per row (columns1), and `height` is
           already the dashboard's own height -- getScreenHeight() subtracts the bar's rows -- so this target is
           the same cell the block path leaves the cursor in. */
        display.update(lines, height > 0 && width > 0 ? (height - 1) * (width + 1) : -1);
        terminal.setAttributes(attrs);
        prevDisplay = args;
    }

    //One row of the screen, blank across every column it has. Built once per width; a dashboard frame is
    //padded with it on every tick.
    private static final Map<Integer, AttributedString> blankRows = new HashMap<>();

    static AttributedString blankRowOf(int columns) {
        return blankRows.computeIfAbsent(columns, n -> {
            char[] spaces = new char[n];
            java.util.Arrays.fill(spaces, ' ');
            return new AttributedString(new String(spaces));
        });
    }

    /**
     * One screenful as a single sequential write: home, every row, erase to end of line. The native
     * renderer paints that as rectangles in one flush; a chunk it declines - or a session where the library
     * is switched off - still gets the whole screen as one raw write instead of one cursor addressed write
     * per row, which is the half of the gain that does not need a fast path at all.
     */
    static String screenBlock(List<AttributedString> lines, int rows, int columns) {
        StringBuilder sb = new StringBuilder(16 + (columns + 8) * (rows + 1));
        sb.append("\u001b[H");
        for (int i = 0; i < rows; i++) {
            if (i > 0) {
                sb.append("\r\n");
            }
            if (i < lines.size() && lines.get(i) != null) {
                sb.append(lines.get(i).columnSubSequence(0, columns).toAnsi());
            }
            sb.append("\u001b[K");
        }
        return sb.toString();
    }


    /**
     * Who may take the whole screen as one sequential block <em>when redrawing the dashboard</em>.
     *
     * <p>Deliberately narrower than {@link #isPagerBlockEnabled}, because the two callers want opposite
     * things from the same bytes. A block starts at the top of the viewport and writes over what is
     * there; the line-by-line path it replaces appends below the cursor, which pushes the previous output
     * up into the scrollback. For a dashboard that difference is the entire user experience -- the owner's
     * report of {@code top} clearing everything before it on a real ConEmu window is the block version of
     * that: every frame landing on top of what the user was reading instead of making room for it. The
     * renderer's own sessions are the ones carrying the takeover contract (#125: push the history up
     * first, then paint), so they keep the block and everyone else stays on the line-by-line path.
     */
    static boolean isBlockPaintEnabled(Terminal terminal) {
        return NativeRenderer.isEnabled()
                && AbstractWindowsTerminal.TYPE_WINDOWS_RENDER.equals(terminal.getType());
    }

    /**
     * Who may repaint the <em>pager</em> as one whole-screen block.
     *
     * <p>Wider than the dashboard's answer, and for the mirror-image reason: a pager is meant to own the
     * screen, so writing over the viewport is its semantics rather than a violation of it -- while its
     * alternative is {@code Display.update}'s fallback, which scrolls with {@code CSI <n>M} and therefore
     * deletes <em>buffer</em> rows. Measured on a real ConEmu window: one page turn took 23 rows out of the
     * scrollback and left {@code EDIT} followed by {@code RAC} in the grid, which is the scrambling
     * {@code more} shows there.
     *
     * <p>What the block itself needs is an addressable window, not a painter: {@code CSI H} resolving to
     * the viewport's top row rather than buffer row 0 (measured: it landed on 245), and a 56-row block
     * that left the viewport where it was with every history row above it intact -- byte for byte the
     * same with the console's VTP bit off and on. {@code ANSI_RENDER} stays the user's switch over both
     * paths.
     */
    static boolean isPagerBlockEnabled(Terminal terminal) {
        return NativeRenderer.isEnabled()
                && (AbstractWindowsTerminal.TYPE_WINDOWS_RENDER.equals(terminal.getType())
                        || AbstractWindowsTerminal.TYPE_WINDOWS_CONEMU.equals(terminal.getType()));
    }

    public void handleResize(Terminal.Signal signal) {
        // The window, not the buffer. Dragging a classic console's edge does not touch its buffer, which on
        // this user's terminals is 2000x9001, so gating on getBufferSize() compared the last size against a
        // quantity that never changes: the first resize ran the body, stored 2000x9001, and every resize after
        // it returned here and did nothing -- leaving the status bar painted at the bottom of the window as it
        // was *then*, somewhere above the new bottom edge, with the rows between it and that edge untouched.
        Size size;
        try {
            size = terminal.getSize();
        } catch (Throwable unreadable) {
            /* This is a signal handler: WinSysTerminal.getSize() throws IOError when
               GetConsoleScreenBufferInfo fails (deliberately -- a 0 answer used to be read as "one row, two
               billion columns" by the bar and as "no status bar" below), and an unchecked throwable escaping
               from here ends the thread that dispatches signals, which takes the keyboard with it. Say it
               once, keep the geometry we last saw. */
            if (!resizeReadFailureReported) {
                resizeReadFailureReported = true;
                System.err.println("resize: cannot read the window size (" + unreadable
                        + "); keeping the last geometry");
            }
            return;
        }
        if (prevSize != null && size.getRows() > 1
                && prevSize.getColumns() == size.getColumns()
                && prevSize.getRows() == size.getRows()) {
            return;
        }

        if (prevSize == null) prevSize = new Size(size.getColumns(), size.getRows());   //a WINCH before the ctor
        else prevSize.copy(size);

        // A dashboard frame owns everything above the bar and is re-painted from the saved rows, so it goes
        // first: display() derives its height from the live window, and the wipe it does on the way in
        // (visual cursor to the end of the screen) reaches the rows the bar lives on. The bar is an overlay,
        // so it is the last thing drawn, never the first.
        if (prevDisplay != null) {
            display.moveVisualCursorTo(0);
            terminal.puts(InfoCmp.Capability.clr_eos);
            display.empty();
            display(prevDisplay);
        }

        // Status.resize() moves a showing bar to the new bottom edge itself -- it erases the rows the bar drew
        // at the old geometry and draws it again at the new one -- and leaves a bar that is down alone. Closing
        // it here instead, which is what this did until 2026-09-25, left the bar down until something called
        // setStatus() again, and a session sitting at a prompt does not: a resize lost the bar outright
        // (measured in Windows Terminal, where the gate above does fire, and the bar was still gone after an
        // Enter). Note that this handler is not the one that runs while the line editor owns the terminal --
        // LineReaderImpl installs its own for the duration of readLine(); see handleSignal there.
        if (status != null) {
            status.resize();
        }
    }

    public void enableMouse(String val) {
        if ("off".equals(val)) {
            reader.unsetOpt(LineReader.Option.MOUSE);
            return;
        }
        // The click handler resolves a release into an edit by asking the terminal where its cursor is
        // (LineReaderImpl.mouse(): getCursorPosition(...), then cursor.getY() with no null check), so a
        // terminal that cannot answer turns the user's first click into a NullPointerException. There are
        // two ways to answer that question: WinSysTerminal reads the console grid locally, and every
        // POSIX-ish terminal (AbstractPosixTerminal:123, ExternalTerminal:215 -- Linux, macOS, a ssh/pty
        // session, and the cygwin/msys ones the generic builder picks) answers through CursorSupport, which
        // needs `u6` and `u7` and gets them from those terminals' own entries. The gate is therefore "can
        // this terminal answer", not "is this my Windows class": the old `!isJNIConsole` refused a working
        // mouse on every non-Windows session, which is the shape of a bug where a library's silence was
        // read as a missing capability. Asking getCursorPosition() directly is not the test -- on a terminal
        // that will not reply it blocks reading for an answer that never comes.
        if (!isJNIConsole
                && (terminal.getStringCapability(InfoCmp.Capability.user6) == null
                    || terminal.getStringCapability(InfoCmp.Capability.user7) == null)) {
            System.out.println("mouse is not available on this terminal: it cannot report the cursor"
                    + " position, which a click needs (terminal=" + terminal.getType() + ")");
            return;
        }
        reader.setOpt(LineReader.Option.MOUSE);
    }

    public void enableBracketedPaste(String val) {
        if ("off".equals(val)) {
            reader.unsetOpt(LineReader.Option.BRACKETED_PASTE);
            terminal.writer().write(BRACKETED_PASTE_OFF);
        } else {
            reader.setOpt(LineReader.Option.BRACKETED_PASTE);
            terminal.writer().write(BRACKETED_PASTE_ON);
        }
        terminal.writer().flush();
        if (isJNIConsole) ((WinSysTerminal) terminal).enablePaste(!"off".equals(val));
    }

    public void setLua(LuaState lua) {
        this.lua = lua;
        completer.reset();
        parserCallback = null;
    }

    public void setKeywords(AbstractTableMap<String, ?> keywords) {
        HashMap<String, ?> map = (HashMap) keywords.toJavaObject();
        completer.loadKeyWords(map, 700);
        //addCompleters(keywords, false);
    }

    public void setCommands(AbstractTableMap<String, Object> commands) {
        HashMap<String, Object> map = (HashMap) commands.toJavaObject();
        Object o = new Object();
        map.forEach((k, v) -> parser.commands.put(k, o));
        completer.setCommands(map);
        commands.unRef();
    }

    public void setSubCommands(AbstractTableMap<String, Object> commands) {
        HashMap<String, Object> map = (HashMap) commands.toJavaObject();
        Object o = new Object();
        map.forEach((k, v) -> parser.commands.put(k, o));
        commands.unRef();
        completer.loadCommands(map, 300);
        //map.forEach((k, v) ->parser.commands.put(k, v));
    }

    public void renameCommand(String[] oldNames, String[] newNames) {
        for (String name : oldNames) parser.commands.remove(name);
        Object o = new Object();
        for (String name : newNames) parser.commands.put(name, o);
        completer.renameCommands(oldNames, newNames);
    }

    public String getPlatform() {
        if (OSUtils.IS_CYGWIN) return "cygwin";
        if (OSUtils.IS_MSYSTEM) return "mingw";
        if (OSUtils.IS_CONEMU) return "conemu";
        if (OSUtils.IS_OSX) return "mac";
        if (OSUtils.IS_WINDOWS) return "windows";
        return "linux";
    }

    private volatile String prevTitle = "";
    private volatile String prevTime = "";
    private volatile String prevColor = "";

    public boolean setStatus(String title, String color) {
        if(OSUtils.IS_CONEMU||terminal.getType().equals("windows")) return false;
        try {
            final int width = getScreenWidth() - 1;
            this.status = terminal.getStatus(title != null && !title.equals("") && !title.equals("flush"));
            if (this.status == null || width <= 0)
                return false;
            if (!this.status.isSupported() && !barUnsupportedReported) {
                barUnsupportedReported = true;
                System.err.println("status bar cannot draw: the terminal entry for type '"
                        + terminal.getType() + "' has no scroll region (csr) or cursor save/restore,"
                        + " which jline's Status needs (csr, sc, rc, cup)");
            }
            if (title == null || title.equals("")) {
                this.status.close();
                this.status.suspend();
                this.status = null;
                return false;
            }
            if (terminal.paused()) return false;
            // A spinner tick ("flush") must not reach the bar while a full-screen consumer owns it: the
            // pager closes and suspends the bar for the whole session, and restore() here would un-suspend
            // and repaint into whatever screen that consumer holds -- the alt-screen viewport included --
            // while the save/DECSTBM/cursor dance around the update moves the shared cursor under the app's
            // feet (the prompt can then print rows above where the app restored it). The time string is
            // already current; the consumer's own exit repaint brings the bar back with it. A real title
            // ("set status on") must keep taking this path.
            if ("flush".equals(title) && (this.status.isClosed() || this.status.isSuspended())) {
                return false;
            }
            // A tick must not repaint a bar the user cannot see. What this guard is NOT: it is not the fix for
            // a measured overwrite. Measured 2026-10-13 with a real wheel (cache/barscroll/where2b.log): on a
            // conhost whose window is scrolled nine rows above the prompt, one heartbeat repaint -- save_cursor,
            // `CSI <rows>;1H`, a full-width row, restore_cursor -- landed on the PROMPT's buffer row (80), not
            // on the scrolled window's bottom row (71), and every history row in between came back unchanged.
            // conhost resolves CUP against `GetVirtualViewport()` (`_virtualBottom`, whose own comment says it
            // is "not affected by the user scrolling"), i.e. it already keeps the two apart the way ghostty and
            // wezterm do. What does re-anchor onto the history is `SetConsoleWindowInfo` (cache/barscroll/legE.log:
            // same repaint, landed on row 71, and the restore left the caller's cursor there) -- so a program
            // that moves the window, not a user who wheels it, produces that shape. #98's report is therefore
            // still open, and its old repro (SetConsoleWindowInfo as a "mechanical equivalent of the wheel")
            // does not stand.
            // So this guard buys two things that are true regardless: no full-width write goes out for rows
            // nobody is looking at (the multi-tab "activity" tick report in the reference notes is exactly that
            // write), and a console whose window was moved under us -- by anything, including a geometry
            // restore -- is left where the user put it instead of being painted over. A real title still draws:
            // it means the user typed, and every host in scope returns the view to the cursor on a keystroke.
            // Skipping the whole tick also skips restore/resize/update, so nothing has to be undone on the way
            // back -- the first in-view tick takes the full branch (prevTime has moved on) and redraws the rows.
            if ("flush".equals(title) && terminal instanceof WinSysTerminal
                    && ((WinSysTerminal) terminal).isCursorBelowWindow()) {
                return false;
            }
            // The off branch suspends, and Status.update() returns while suspended -- so a real title, which
            // is all "set status on" delivers, reached an update() that drew nothing. The bar came back only
            // when some other path happened to call restore() (pause/resume, ttop), and by then the prompt had
            // already been laid out for a screen without the bar, which is the stray empty prompt line left
            // one row above the command.
            // A dashboard (top/snap) also reaches here through its real-title tick -- with the whole screen
            // repainted every second, a lift would only eat its title rows -- so the lift is prompt-bound:
            // only when no dashboard holds the bottom rows.
            if (dashboardBarRows == 0) {
                /* Ask what the bar is about to hold, not what it holds. Status.size() is
                   size(lines) = lines.isEmpty() ? 0 : lines.size() + border, so before the very first draw of
                   a session (and again after `set status off`, which drops the Status) it reports 0 -- and a
                   lift of 0 rows returns at once, leaving the hardware cursor exactly where the previous
                   program put it. resize() then takes the bottom rows and restores that saved cursor to a
                   row *below* the region it just created; a DEC terminal confines RESTORE CURSOR to the
                   scrolling region and so hides the mistake, conhost does not, and every line printed
                   afterwards is pinned to the bar's own content row. That is the "start dbcli with the
                   cursor on the last row and the prompt lands in the status area" report: measured
                   2026-10-10 through Status's own trace -- cursor 41 before, homed to 12 by the DECSTBM,
                   restored to 41 at grow-end, region 0..27.
                   This bar is one border row plus the single line built below (time + title), so the
                   prospective height is BAR_ROWS; everywhere size() already answers, it wins. */
                liftCursorAboveBar(Math.max(this.status.size(), BAR_ROWS));
            }
            this.status.restore();
            String time = timer.getTime();
            this.status.resize();
            /* `titles` must hold no geometry: the flush path hands the cached rows straight back to the bar
               without remeasuring, and Status.update() pads each row to the current width with spaces, so a
               row built from an old width repaints stale and looks right. That is why the rule below is a
               border template rather than a string cut here. */
            if ("flush".equals(title) && prevTime.equals(time)) {
                this.status.update(titles);
            } else {
                if ("flush".equals(title)) {
                    title = prevTitle;
                } else {
                    prevTitle = title;
                }
                prevTime = time;
                if (color != null && !color.equals("") && !color.equals(prevColor)) {
                    prevColor = color;
                }
                // overflow -1 is the "must be width -1 to avoid cursor position issue, don't know why" the
                // row used to carry: the library retiles the rule to width-1 from the live geometry.
                this.status.setBorder(AttributedString.fromAnsi(prevColor + "-"), -1);
                titles.clear();
                AttributedStringBuilder asb = new AttributedStringBuilder();
                asb.append(time).ansiAppend(title);
                titles.add(asb.toAttributedString());
                this.status.update(titles);
            }
            //manually flush or cursor position is incorrect
            terminal.flush();
            return true;
        } catch (Throwable e) {
            e.printStackTrace();
            return false;
        }
    }

    public Map getSecurityProviders() {
        Provider[] providerList = Security.getProviders();
        Map names = new HashMap<String, String>();
        for (Provider provider : providerList) {
            names.put(provider.getName(), provider.getInfo());
        }
        return names;
    }


    public int getBufferWidth() {
        // The grid formats its rows to this width. On a console it is the screen buffer width, which on
        // this user's terminals is deliberately much wider than the window (2000 columns) so that output
        // stays readable in the scrollback. A pty has no such thing: Terminal.getBufferSize() defaults to
        // getSize(), i.e. the window, and nothing inside the pty can see the console's buffer either, so
        // DBCLI_BUFFER_COLS (or COLUMNS) is how that width is stated - dbcli.sh carries a commented out export
        // for the 2000 column case.
        int cols = envInt("DBCLI_BUFFER_COLS", envInt("COLUMNS", 0));
        return cols > 0 ? cols : terminal.getBufferSize().getColumns();
    }

    public int getScreenWidth() {
        return terminal.getWidth();
    }

    /**
     * The rows a statement may use -- the window minus whatever the bar is holding right now.
     *
     * <p>It used to subtract {@code titles.size()}, which is the number of lines last handed to the bar, not
     * the number of lines the bar is drawing. Those two part company in both directions: after
     * {@code set status off} nothing is drawn and yet {@code titles} keeps its two entries, so the session
     * laid itself out two rows short of the screen it had; and a bar that adds a border draws a row more
     * than it was handed.
     */
    public int getScreenHeight() {
        return terminal.getHeight() - barRows();
    }

    private int barRows() {
        Status bar = terminal.getStatus(false);
        if (bar == null || bar.isClosed() || bar.isHided() || bar.isSuspended()) {
            return dashboardBarRows;
        }
        return Math.max(dashboardBarRows, bar.size());
    }


    public int wcwidth(String str) {
        if (str == null || str.equals("")) return 0;
        return display.wcwidth(str);
    }

    public void less(String output, int titleLines, int spaces, int lines) {
        More less = new More(terminal, null);
        //Less less=new Less(terminal, null);
        less.noInit = true;
        less.veryQuiet = true;
        //Digits of the largest line number, not ceil(log10(n)): log10 comes out one short at 1000,
        //10000, ... and every numbered row is then one column wider than the budget.
        less.numWidth = Math.max(3, String.valueOf(lines < 10 ? 10 : lines).length());
        less.padding = spaces;
        less.setTitleLines(titleLines);
        less.chopLongLines = true;
        less.quitIfOneScreen = true;
        less.ignoreCaseAlways = true;
        try {
            //The text is already a String: runText() avoids output.getBytes() (a second full copy and
            //a silent '?' for anything the platform charset cannot encode).
            less.runText("", output);
        } catch (Throwable e) {
            //Throwable, not Exception: an Error (the OOM a huge result set raises in the pager) is not
            //an Exception. And report on the terminal, not to stderr - a database session has no
            //visible stderr, so a stack trace printed there is a command that appears to do nothing.
            try {
                println("");
                println("[more failed: " + e + "]");
            } catch (Throwable ignored) {
                //nothing else we can do while reporting a failure
            }
            e.printStackTrace();
        }
    }

    public PrintWriter getOutput() {
        return writer;
    }

    public void write(String msg) {
        if (writer == null) return;
        writer.write(msg);
        writer.flush();
    }

    public void println(String msg) {
        if (writer == null) return;
        writer.print(msg + System.lineSeparator());
        writer.flush();
    }

    public Object invokeMethod(String method, Object... o) {
        return accessor.invoke(reader, method, o);
    }


    private String currentBuffer;
    private String firstPrompt = "SQL> ";
    private int promptWidth = 5;
    private int cancelSeq = 0;

    public synchronized void increaseCancelSeq() {
        if (cancelSeq == 0) ++cancelSeq;
    }

    public String readLine(String prompt, String buffer) {
        try {
            setEvents(null, null);
            terminal.echo(false);
            terminal.resume();
            terminal.puts(InfoCmp.Capability.cursor_visible);
            terminal.flush();
            isPrompt = buffer != null && ansiPattern.matcher(buffer).find();
            if (isPrompt) {
                parser.setAnsi(buffer);
                buffer = null;
            }
            pause = false;
            currentBuffer = buffer;
            if (prompt != null && !prompt.equals(parser.secondPrompt)) {
                firstPrompt = prompt;
                promptWidth = wcwidth(firstPrompt);
            }
            prevDisplay = null;
            String line = reader.readLine(prompt, null, buffer);

            if (line != null) {
                line = parser.getLines();
                if (line == null) return readLine(parser.secondPrompt, null);
            }
            cancelSeq *= 0;
            if (pause) {
                terminal.echo(true);
                terminal.pause();
            } else {
                pause = true;
            }
            return line;
        } catch (EndOfFileException eof) {
            //Ctrl+D on a console, or the end of a redirected/piped stdin: not an error. Still counts towards
            //the limit so a prompt loop that keeps re-reading (env.ask) cannot spin forever, but reports
            //"no more input" instead of "" -- input.lua then runs env.exit() and the session closes cleanly.
            ++cancelSeq;
            return null;
        } catch (Throwable e) {
            timer.stop();
            ++cancelSeq;
            try {
                if (cancelSeq >= 5) {
                    System.out.println("Detected 5 readLine errors, terminating the console to avoid blocking in background.");
                    System.out.flush();
                    if (status != null) {
                        this.status.close();
                        this.status.suspend();
                    }
                    return null;
                } else {
                    terminal.puts(InfoCmp.Capability.cursor_up);
                    terminal.puts(InfoCmp.Capability.delete_line);
                    terminal.raise(Terminal.Signal.INT);
                }
            } catch (Throwable e1) {
            }
            return "";
        } finally {
            try {
                if (cancelSeq >= 5) {
                    System.exit(0);
                } else {
                    if (status != null) status.redraw(true);
                }
            } catch (Throwable e2) {
                ++cancelSeq;
            }

        }
    }

    public String readLine(String prompt) {
        return readLine(prompt, null);
    }

    public String readLine() {
        return readLine(null, null);
    }

    public Boolean isRunning() {
        return pause;
    }

    public Boolean isBroken() {
        return cancelSeq >= 5;
    }

    public int setLastHistory() {
        return history.setIndex();
    }

    public void updateLastHistory(String line) {
        history.updateLast(line);
    }

    /* Stop drawing and stop reading, for the rest of this process's life: the environment is being torn
       down (exit, or a reload that will come back through load()), and the only writes left are the
       farewell lines the unload callbacks print.

       This is deliberately NOT suspend(true). That one hands the real console to a native child, so it
       owes cooked input and no VT processing on output -- sqlplus 21c picks its own line editor on a VT
       console and loses conhost's up-arrow history. Nothing takes over this console after a teardown: the
       process is about to exit, and jline's own close hook restores the mode this process was started
       with. Clearing the parser here therefore buys nothing and costs the last lines of the session,
       because the parser is what turns the per-line reset (ansi.lua's NOR, "\E[39;49;0m") into nothing.
       Measured 2026-10-10 with the clear on this path: `exit` printed "Working directory changed to ..."
       and "Database disconnected." with a literal "<-[39;49;0m" in front of them, in a classic conhost
       window and in Windows Terminal alike, and the same teardown left the next dbcli in that window
       drawing its prompt on the status bar's row. */
    public void teardown() {
        if (status != null) {
            status.hide();
            status.suspend();
        }
        terminal.pause();
        if (terminal instanceof WinSysTerminal) {
            //Record what the console is set to now, so a reload's suspend(false) restores this exact mode
            //instead of one left over from the last child handover. Nothing is changed here.
            ((WinSysTerminal) terminal).saveConsoleMode();
        }
        pause = true;
    }

    /* Hand the console over to a native child (and take it back). For a session that is only ending, use
       teardown() -- see the reason recorded there. */
    public void suspend(boolean enable) {
        if (terminal.paused() == enable && pause == enable) return;
        if (enable) {
            if (status != null) {
                status.hide();
                status.suspend();
            }
            terminal.pause();
            //Save the current console mode before restoring to original mode for native child
            if (terminal instanceof WinSysTerminal) {
                ((WinSysTerminal) terminal).saveConsoleMode();
                ((WinSysTerminal) terminal).restoreOrgConsoleMode();
            } else {
                savedAttributes = terminal.getAttributes();
                terminal.setAttributes(originalAttributes);
            }
        } else {
            if (isBroken()) {
                System.exit(0);
                return;
            }
            if (savedAttributes != null) {
                terminal.setAttributes(savedAttributes);
            }
            //Restore the console mode that was active before pause
            if (terminal instanceof WinSysTerminal) {
                ((WinSysTerminal) terminal).resumeConsoleMode();
            }
            terminal.resume();
            terminal.echo(false);
            if (status != null) {
                liftCursorAboveBar(status.size());
                status.restore();
                setStatus("flush", "");
            }
        }
        pause = enable;
    }

    public synchronized void setEvents(ActionListener event, char[] keys) {
        this.event = event;
        this.keys = keys;
        if (this.task != null) {
            this.task.cancel(true);
            this.task = null;
        }
        if (this.event != null && this.keys != null) {
            this.task = this.threadPool.scheduleWithFixedDelay(this.monitor, 100, 100, TimeUnit.MILLISECONDS);
        }
    }

    public void setEvents() {
        setEvents(null, null);
    }

    public String getKeyMap(String[] options) throws Exception {
        ByteArrayOutputStream stream = new ByteArrayOutputStream();
        // Both ends pinned to UTF-8 rather than to the platform default. The pair used to agree, so
        // it round-tripped anything the code page could represent and replaced the rest with '?': an
        // action name of U+20000 came back as 3F on JDK 8/17/21 and survives intact now. Key
        // sequences were never at risk -- KeyMap.display escapes every character >= 128 as
        // backslash-u-hex -- so this covers action names only. The flush is by the book, not a bug
        // seen: new PrintStream(bos) pushed every byte through before flush on all three JDKs.
        PrintStream out = new PrintStream(stream, true, "UTF-8");
        Commands.keymap(reader, out, System.err, options);
        out.flush();
        return stream.toString("UTF-8");
    }

    public String setKeyCode(String keyEvent, String keyCode) throws IOException {
        String keySeq;
        if (keyCode == null) {
            write("Input key code for '" + keyEvent + "'(hit Enter to complete): ");
            int c;
            StringBuilder sb = new StringBuilder();
            boolean isPause = terminal.paused();
            if (isPause) terminal.resume();
            while (true) {
                c = terminal.reader().read();
                if (c > 0) {
                    if (c == 10 || c == 13) break;
                    sb.appendCodePoint(c);
                }
            }
            if (isPause) terminal.pause();
            keySeq = sb.toString();
            keyCode = KeyMap.display(keySeq);
            if (keyCode.equals("\"\"") && !keySeq.equals("")) {
                keyCode = "\"";
                c = Character.codePointCount(keySeq, 0, keySeq.length());
                for (int i = 0; i < c; i++) {
                    keyCode += "\\" + Integer.toOctalString(Character.codePointAt(keySeq, i));
                }
                keyCode += "\"";
            }
            write(keyCode + "\n");
        } else keySeq = KeyMap.translate(keyCode);
        if (keyCode.equals("")) return keyCode;
        keyMap.unbind(keySeq);
        keyMap.bind(new Reference(keyEvent), keySeq);
        return keyCode;
    }

    interface ParserCallback {
        Object[] call(Object... e);
    }

    class MyParser extends DefaultParser implements Highlighter {
        public static final String DEFAULT_HIGHLIGHTER_COLORS = "rs=1:st=2:nu=3:co=4:va=5:vn=6:fu=7:bf=8:re=9";
        public final Pattern numPattern = Pattern.compile("([0-9]+)");
        final String NOR = "\033[0m";
        public String buffer = null;
        public Map<String, String> colors = Arrays.stream(DEFAULT_HIGHLIGHTER_COLORS.split(":"))
                .collect(Collectors.toMap(s -> s.substring(0, s.indexOf('=')),
                        s -> s.substring(s.indexOf('=') + 1)));
        public Map<String, Object> commands = new HashMap();
        volatile String secondPrompt = "    ";
        volatile int lines = 0;
        StringBuffer sb = new StringBuffer(32767);
        boolean enabled = true;
        Pattern p1 = Pattern.compile("^(\\s*\\.?)([^\\s\\w]+|\\w[^\\s\\|;/]*)(.*)$", Pattern.DOTALL);
        AttributedStringBuilder asb = new AttributedStringBuilder();
        final AttributedString empty = asb.toAttributedString();
        private String ansi = null;
        private String errorAnsi = null;
        private volatile String prev = null;
        private volatile int sub = 0;

        public MyParser() {
            super();
            setAnsi(NOR);
            super.setEofOnEscapedNewLine(true);
            reader.setVariable(SECONDARY_PROMPT_PATTERN, secondPrompt);
            quoteChars(new char[]{'\'', '"', '`'}).escapeChars(new char[]{});
            Interrupter.listen(MyParser.this, c -> {
                lines = 0;
                sb.setLength(0);
            });
        }

        @Override
        public boolean isDelimiterChar(CharSequence buffer, int pos) {
            final char c = buffer.charAt(pos);
            return Character.isWhitespace(c) || (c != '.' && c != '_' && c != '$' && c != '#' && !(c >= '0' && c <= '9') && !(c >= 'A' && c <= 'Z') && !(c >= 'a' && c <= 'z'));
        }

        public final String getLines() {
            if (lines < 0) ++lines;
            return lines > 0 ? null : sb.toString();
        }

        public final ParsedLine parse(final String line, final int cursor, final ParseContext context) {
            if (!isPrompt && line == null) return null;
            if (Thread.currentThread().isInterrupted()) return super.parse("", 0, context);
            if (context == ParseContext.COMPLETE) return super.parse(line, cursor, context);
            if (context != ParseContext.ACCEPT_LINE) return null;

            if (lines <= 0) sb.setLength(0);
            else sb.append('\n');
            sb.append(line);

            if (parserCallback == null) {
                lua.load("return {call=env.parse_line}", "proxy");
                lua.call(0, 1);
                parserCallback = lua.getProxy(-1, ParserCallback.class);
                lua.pop(1);
            }
            Object[] result = parserCallback.call(line);
            lines += (int) result[3];
            if ((Boolean) result[0]) {
                if (result.length > 1 && !secondPrompt.equals(result[1])) {
                    String prompt = (String) result[1];
                    if (!prompt.equals(secondPrompt)) {
                        secondPrompt = prompt;
                        reader.setVariable(SECONDARY_PROMPT_PATTERN, secondPrompt);
                    }
                }
                return null;
            }
            if (lines <= terminal.getHeight() - 10 && currentBuffer == null) {
                reader.setVariable(DISABLE_HISTORY, false);
                history.add(sb.toString());
                reader.setVariable(DISABLE_HISTORY, true);
            }
            lines = 0;
            if ((Boolean) result[2]) {
                pause = true;
            }
            return null;
        }


        public final void setAnsi(final String ansi) {
            if (ansi.equals(this.ansi)) return;
            this.ansi = ansi;
            Matcher m = numPattern.matcher(ansi);
            //A colour sequence needs no parameter ("\33[m" is a plain reset), and ansiPattern accepts that,
            //so fall back to the default red instead of letting group(1) throw out of highlight setup.
            int severity = m.find() ? Integer.parseInt(m.group(1)) : 0;
            this.errorAnsi = severity > 50 ? "\33[91m" : "\33[31m";
            enabled = !ansi.equals(NOR);
            for (String key : colors.keySet()) {
                String value;
                switch (key) {
                    case "bf":
                        value = "\33[91m";
                        break;
                    case "fu":
                        value = ansi;
                        break;
                    case "rs":
                        value = "\33[95m";
                        break;
                    default:
                        value = ansi;
                        break;
                }
                colors.put(key, value);
            }
        }

        private final AttributedStringBuilder process(final String buffer, final int index) {
            char c;
            boolean found;
            if (!enabled) asb.append(index > 0 ? buffer.substring(index) : buffer);
            else {
                final int n = buffer.length();
                if (n > 2048) {
                    asb.append(index > 0 ? buffer.substring(index) : buffer);
                    return asb;
                }
                for (int i = index; i < n; i++) {
                    c = buffer.charAt(i);
                    found = c == '(' || c == ')' || c == '{' || c == '}' || c == ',';
                    if (found) asb.ansiAppend(NOR);
                    asb.append(c);
                    if (found) asb.ansiAppend(ansi);
                }
            }
            return asb;
        }

        public final AttributedString highlight(final LineReader reader, final String buffer) {
            try {
                final int len = buffer.length();
                if (sub > 0 && len >= sub && buffer.startsWith(prev)) {
                    if (len > sub) {
                        process(buffer, sub);
                        sub = len;
                        prev = buffer;
                    }
                    return asb.toAttributedString();
                }
                sub *= 0;
                prev = null;
                asb.setLength(0);

                if (len == 0) {
                    return empty;
                } else if (buffer.charAt(0) == '\33') {
                    asb.ansiAppend(buffer);
                } else if (!enabled) {
                    asb.ansiAppend(ansi).append(buffer);
                } else {
                    if (Console.this.isSubSystem || lines != 0) {
                        asb.ansiAppend(ansi);
                        process(buffer, 0);
                        sub = len;
                        prev = buffer;
                    } else {
                        //Handling command name
                        final Matcher m = p1.matcher(buffer);
                        if (m.find()) {
                            asb.ansiAppend(NOR);
                            if (!commands.containsKey(m.group(2).toUpperCase())) {
                                asb.ansiAppend(m.group(1)).ansiAppend(errorAnsi).append(m.group(2)).ansiAppend(ansi);
                                process(m.group(3), 0);
                            } else {
                                asb.ansiAppend(ansi);
                                process(buffer, 0);
                            }
                            if (!m.group(3).equals("")) {
                                prev = buffer;
                                sub = len;
                            }
                        } else process(buffer, 0);
                    }
                }
                return asb.toAttributedString();
            } catch (Exception e) {
                e.printStackTrace();
                throw e;
            } finally {

            }
        }

        @Override
        public void setErrorPattern(Pattern errorPattern) {

        }

        @Override
        public void setErrorIndex(int errorIndex) {

        }
    }
}
