package com.hyee.ansirender;

import java.io.FileDescriptor;
import java.io.IOException;
import java.io.OutputStream;
import java.io.PrintStream;
import java.io.UncheckedIOException;
import java.io.UnsupportedEncodingException;
import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.Charset;
import java.nio.charset.CharsetDecoder;
import java.nio.charset.CodingErrorAction;
import java.util.concurrent.CompletableFuture;

/** One JVM-wide lease. Installation and removal run under the owning renderer lock.
 * Never lock the replacement PrintStream from there: writers take those locks in reverse order. */
final class StandardStreams {
    private static volatile StandardStreams active;
    private final NativeRenderer owner;
    private final Bridge out, err;

    private StandardStreams(NativeRenderer owner) throws UnsupportedEncodingException {
        this.owner = owner;
        out = bridge(System.out, false);
        err = bridge(System.err, true);
    }

    private Bridge bridge(PrintStream original, boolean error) throws UnsupportedEncodingException {
        if (original == null || original.getClass() != PrintStream.class) return null;
        OutputStream sink = NativeRenderer.consoleSink0(original, error ? FileDescriptor.err : FileDescriptor.out, error);
        if (sink == null) return null;
        String key = error ? "stderr.encoding" : "stdout.encoding";
        String name = System.getProperty(key, System.getProperty("sun." + key));
        Charset encoding = name == null ? Charset.defaultCharset() : Charset.forName(name);
        return new Bridge(owner, original, sink, encoding);
    }

    static synchronized boolean install(NativeRenderer owner) {
        if (active != null) return active.owner == owner;
        final StandardStreams lease;
        try {
            lease = new StandardStreams(owner);
        } catch (UnsupportedEncodingException | IllegalArgumentException invalidEncoding) {
            return false;
        }
        if (lease.out == null && lease.err == null) return false;
        active = lease;
        try {
            if (lease.out != null && System.out == lease.out.original) System.setOut(lease.out.proxy);
            if (lease.err != null && System.err == lease.err.original) System.setErr(lease.err.proxy);
            return true;
        } catch (SecurityException denied) {
            restore(owner);
            return false;
        }
    }

    static synchronized void restore(NativeRenderer owner) {
        StandardStreams lease = active;
        if (lease == null || lease.owner != owner) return;
        if (lease.out != null) lease.out.detach(false);
        if (lease.err != null) lease.err.detach(true);
        active = null;
    }

    static PrintStream diagnostics() {
        PrintStream stream = System.err;
        StandardStreams lease = active;
        return lease != null && lease.err != null && stream == lease.err.proxy ? lease.err.fallback : stream;
    }

    static void fallbackDiagnostic(String message) {
        PrintStream target = System.err;
        if (target == null) return;
        PrintStream stream = privateError(target);
        if (stream != null) {
            stream.println(message);
            return;
        }
        CompletableFuture.runAsync(() -> {
            target.println(message);
            target.flush();
        });
    }

    private static PrintStream privateError(PrintStream current) {
        StandardStreams lease = active;
        if (lease != null && lease.err != null && current == lease.err.proxy) {
            return lease.err.fallback;
        }
        if (current.getClass() != PrintStream.class) return null;
        try {
            OutputStream sink;
            try {
                sink = NativeRenderer.diagnosticSink0(current, FileDescriptor.err);
            } catch (UnsatisfiedLinkError older) {
                sink = NativeRenderer.consoleSink0(current, FileDescriptor.err, true);
            }
            if (sink == null) return null;
            return new PrintStream(sink, true, diagnosticEncoding().name());
        } catch (LinkageError | SecurityException | IllegalArgumentException | UnsupportedEncodingException unavailable) {
            return null;
        }
    }

    private static Charset diagnosticEncoding() {
        String key = "stderr.encoding";
        String name = System.getProperty(key, System.getProperty("sun." + key));
        if (name != null) {
            try {
                return Charset.forName(name);
            } catch (IllegalArgumentException unsupported) {
            }
            if ("cp65001".equalsIgnoreCase(name) || "65001".equals(name)) {
                return Charset.forName("UTF-8");
            }
        }
        return Charset.defaultCharset();
    }

    private static final class Bridge extends OutputStream {
        private final PrintStream original, proxy, fallback;
        private final CharsetDecoder decoder;
        private final ByteBuffer bytes = ByteBuffer.allocate(8192);
        private final CharBuffer chars;
        private final NativeRenderer owner;
        private boolean detached;

        Bridge(NativeRenderer owner, PrintStream original, OutputStream sink, Charset charset) throws UnsupportedEncodingException {
            this.owner = owner;
            this.original = original;
            // Share the original byte buffer, NOT the externally lockable PrintStream monitor.
            // Neither this private view nor the underlying descriptor is closed by the lease.
            fallback = new PrintStream(sink, true, charset.name());
            fallback.flush();
            decoder = charset.newDecoder().onMalformedInput(CodingErrorAction.REPLACE)
                    .onUnmappableCharacter(CodingErrorAction.REPLACE);
            chars = CharBuffer.allocate((int)Math.ceil(bytes.capacity() * decoder.maxCharsPerByte()));
            proxy = new PrintStream(this, true, charset.name());
        }

        @Override public void write(int b) throws IOException {
            write(new byte[] { (byte)b }, 0, 1);
        }

        @Override public void write(byte[] data, int off, int len) throws IOException {
            if (off < 0 || len < 0 || off > data.length - len) throw new IndexOutOfBoundsException();
            synchronized (owner) {
                if (detached) {
                    fallback.write(data, off, len);
                    return;
                }
                while (len > 0) {
                    int n = Math.min(bytes.remaining(), len);
                    bytes.put(data, off, n);
                    off += n;
                    len -= n;
                    bytes.flip();
                    chars.clear();
                    decoder.decode(bytes, chars, false);
                    // After flip(), position is precisely the number of source bytes consumed.
                    // A RAW/GIVEUP replay must not re-encode a replacement character.
                    int consumed = bytes.position();
                    if (chars.position() > 0) {
                        final boolean painted;
                        try {
                            painted = owner.write(chars.array(), chars.position());
                        } catch (UncheckedIOException unsafe) {
                            bytes.clear();
                            throw unsafe.getCause();
                        }
                        if (!painted) {
                            fallback.write(bytes.array(), 0, consumed);
                        }
                    }
                    bytes.compact(); // a partial multibyte character survives even an auto-flush
                }
            }
        }

        @Override public void flush() {
            fallback.flush();
        }

        // Cached references keep working after removal. Do not close the JVM's descriptors.
        void detach(boolean error) {
            detached = true;
            if (bytes.position() != 0) fallback.write(bytes.array(), 0, bytes.position());
            fallback.flush();
            try {
                if (error && System.err == proxy) System.setErr(original);
                if (!error && System.out == proxy) System.setOut(original);
            } catch (SecurityException denied) {
                // Policy changed since installation: the detached bridge is now a pass-through.
            }
        }
    }
}
