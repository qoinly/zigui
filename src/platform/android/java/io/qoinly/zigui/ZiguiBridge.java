package io.qoinly.zigui;

import java.nio.charset.StandardCharsets;

// The app's own Java hands native a message: a channel name and a body, from any thread.
// Native queues it, and the app takes it on a later frame with napi.java.take(channel).
// The body goes over as UTF-8 bytes, not JNI's modified UTF-8, so any text arrives intact.
public final class ZiguiBridge {
    private ZiguiBridge() {}

    public static void post(String channel, String body) {
        nativePost(channel.getBytes(StandardCharsets.UTF_8),
            body.getBytes(StandardCharsets.UTF_8));
    }

    private static native void nativePost(byte[] channel, byte[] body);
}
