package io.github.iamwilmar.mhriseport;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.time.Instant;

/** App-private, bounded line log shared only by the LAN diagnostics module. */
final class LanDiagnosticsLog {
    static final long MAX_BYTES = 1L << 20;
    private static final int MAX_MESSAGE_CHARS = 2048;
    private final File file;
    private final File previous;
    private final long maxBytes;

    LanDiagnosticsLog(File file) { this(file, MAX_BYTES); }

    LanDiagnosticsLog(File file, long maxBytes) {
        if (file == null) throw new IllegalArgumentException("log file is null");
        if (maxBytes < 1) throw new IllegalArgumentException("maxBytes must be positive");
        this.file = file;
        this.previous = new File(file.getParentFile(), file.getName() + ".1");
        this.maxBytes = maxBytes;
    }

    synchronized void append(String message) throws IOException {
        String safe = message == null ? "" : message.replace('\r', ' ').replace('\n', ' ');
        if (safe.length() > MAX_MESSAGE_CHARS) safe = safe.substring(0, MAX_MESSAGE_CHARS);
        byte[] line = (Instant.now().toString() + " " + safe + "\n").getBytes(StandardCharsets.UTF_8);
        File parent = file.getParentFile();
        if (parent != null && !parent.isDirectory() && !parent.mkdirs() && !parent.isDirectory())
            throw new IOException("create LAN diagnostics directory");
        if (file.isFile() && file.length() > maxBytes - Math.min(maxBytes, line.length)) rotate();
        try (FileOutputStream output = new FileOutputStream(file, true)) {
            output.write(line);
        }
    }

    private void rotate() throws IOException {
        Files.move(file.toPath(), previous.toPath(), StandardCopyOption.REPLACE_EXISTING);
    }
}
