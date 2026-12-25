package io.qoinly.zigui;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;

// The app's own Java hands native a message: a channel name and a body, from any thread.
// Native queues it, and the app takes it on a later frame with napi.java.take(channel).
// The body goes over as UTF-8 bytes, not JNI's modified UTF-8, so any text arrives intact.
public final class ZiguiBridge {
    private ZiguiBridge() {}

    // Native copies the body before nativePost returns; the bytes made for it are zeroed then,
    // as the body may be a secret (the String itself the caller holds can't be).
    public static void post(String channel, String body) {
        byte[] bytes = body.getBytes(StandardCharsets.UTF_8);
        try {
            nativePost(channel.getBytes(StandardCharsets.UTF_8), bytes);
        } finally {
            Arrays.fill(bytes, (byte) 0);
        }
    }

    private static native void nativePost(byte[] channel, byte[] body);
}
