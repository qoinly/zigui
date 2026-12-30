// The unread count drawn as the small icon the taskbar lays over the app's own. Digits are a
// bitmap: at this size a font would blur.
const std = @import("std");

pub const size: u32 = 32;
pub const buf_len: usize = size * size * 4;

// 3x5 bitmap glyphs packed row-major, 3 bits per row (LSB = right column).
const digits = [10][5]u8{
    .{ 0b111, 0b101, 0b101, 0b101, 0b111 },
    .{ 0b010, 0b110, 0b010, 0b010, 0b111 },
    .{ 0b111, 0b001, 0b111, 0b100, 0b111 },
    .{ 0b111, 0b001, 0b111, 0b001, 0b111 },
    .{ 0b101, 0b101, 0b111, 0b001, 0b001 },
    .{ 0b111, 0b100, 0b111, 0b001, 0b111 },
    .{ 0b111, 0b100, 0b111, 0b101, 0b111 },
    .{ 0b111, 0b001, 0b001, 0b001, 0b001 },
    .{ 0b111, 0b101, 0b111, 0b101, 0b111 },
    .{ 0b111, 0b101, 0b111, 0b001, 0b111 },
};
const glyph_plus = [5]u8{ 0b000, 0b010, 0b111, 0b010, 0b000 };

pub fn label_for(count: u32, out: *[3]u8) []const u8 {
    std.debug.assert(count > 0);
    if (count > 99) {
        out.* = "99+".*;
        return out[0..3];
    }
    const text = std.fmt.bufPrint(out, "{d}", .{count}) catch unreachable;
    std.debug.assert(text.len >= 1 and text.len <= 2);
    return text;
}

pub fn render_bgra(count: u32, out: *[buf_len]u8) void {
    std.debug.assert(count > 0);
    std.debug.assert(out.len == buf_len);
    const center: f32 = 16.0;
    const radius: f32 = 15.0;
    for (0..size) |y| {
        for (0..size) |x| {
            var cov: u32 = 0;
            for (0..4) |sy| {
                const py = @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(sy)) + 0.5) * 0.25;
                const dy = py - center;
                for (0..4) |sx| {
                    const px = @as(f32, @floatFromInt(x)) +
                        (@as(f32, @floatFromInt(sx)) + 0.5) * 0.25;
                    const dx = px - center;
                    if (dx * dx + dy * dy <= radius * radius) cov += 1;
                }
            }
            const o = (y * size + x) * 4;
            const alpha: u8 = @intCast((cov * 255 + 8) / 16);
            out[o + 0] = 0x30; // B
            out[o + 1] = 0x3B; // G
            out[o + 2] = 0xFF; // R
            out[o + 3] = alpha;
        }
    }
    var lbl_buf: [3]u8 = undefined;
    const text = label_for(count, &lbl_buf);
    draw_text(out, text);
}

fn draw_text(out: *[buf_len]u8, text: []const u8) void {
    std.debug.assert(text.len >= 1 and text.len <= 3);
    const scale: usize = if (text.len == 3) 2 else 3;
    const gw: usize = 3 * scale;
    const gh: usize = 5 * scale;
    const gap: usize = scale;
    const total_w = text.len * gw + (text.len - 1) * gap;
    std.debug.assert(total_w <= size);
    const x0 = (size - total_w) / 2;
    const y0 = (size - gh) / 2;
    for (text, 0..) |ch, idx| {
        const rows: [5]u8 = if (ch == '+') glyph_plus else digits[ch - '0'];
        const gx0 = x0 + idx * (gw + gap);
        for (rows, 0..) |row, ry| {
            for (0..3) |rx| {
                const bit: u3 = @intCast(2 - rx);
                if (((row >> bit) & 1) == 0) continue;
                fill_rect(out, gx0 + rx * scale, y0 + ry * scale, scale);
            }
        }
    }
}

fn fill_rect(out: *[buf_len]u8, x0: usize, y0: usize, side: usize) void {
    std.debug.assert(x0 + side <= size);
    std.debug.assert(y0 + side <= size);
    for (y0..y0 + side) |y| {
        for (x0..x0 + side) |x| {
            const o = (y * size + x) * 4;
            out[o + 0] = 255;
            out[o + 1] = 255;
            out[o + 2] = 255;
            out[o + 3] = 255;
        }
    }
}

test "badge_icon: renders opaque white glyph over red circle and caps at 99+" {
    var lbl: [3]u8 = undefined;
    try std.testing.expectEqualStrings("1", label_for(1, &lbl));
    try std.testing.expectEqualStrings("42", label_for(42, &lbl));
    try std.testing.expectEqualStrings("99+", label_for(150, &lbl));

    var buf: [buf_len]u8 = undefined;
    render_bgra(1, &buf);
    try std.testing.expectEqual(@as(u8, 0), buf[3]); // corner transparent
    var red_px: usize = 0;
    var white_px: usize = 0;
    var i: usize = 0;
    while (i < buf.len) : (i += 4) {
        if (buf[i + 3] == 255 and buf[i + 2] == 255 and buf[i] == 255) white_px += 1;
        if (buf[i + 3] == 255 and buf[i + 2] == 255 and buf[i] == 0x30) red_px += 1;
    }
    try std.testing.expect(red_px > 200);
    try std.testing.expect(white_px > 20);
}
