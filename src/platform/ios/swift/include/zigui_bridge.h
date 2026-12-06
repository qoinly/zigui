#include <stddef.h>
#include <stdint.h>

// Queues one message for the app's Zig (zigui.napi.swift.take) and wakes its loop. Any thread.
void zigui_bridge_post(const uint8_t *channel, size_t channel_len, const uint8_t *body, size_t body_len);
