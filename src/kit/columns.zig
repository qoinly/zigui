// How many columns text takes in a grid of equal cells, as in a terminal: a wide character (CJK,
// emoji) takes two, a mark drawn on the character before it none, any other one. What is drawn as
// one, an accented letter or a joined emoji, is one step, and no place is inside it.
const std = @import("std");
const builtin = @import("builtin");
const is_web = @import("../web.zig").is_web;
const char_at = @import("../utf8_char.zig").at;

pub const TAB: usize = 4; // columns between tab stops

pub const Place = struct { at: usize = 0, col: usize = 0 };

// Whether the text system draws several characters as one emoji; where it does not, each takes its
// own two columns. Linux joins flags and skin tones, but a family only when the text font lacks
// the joiner. Windows and Android draw every character by itself.
const joins_family = is_web or builtin.os.tag.isDarwin();
const joins_pair = joins_family or (builtin.os.tag == .linux and !builtin.abi.isAndroid());

const JOINER = 0x200D;
const EMOJI_STYLE = 0xFE0F; // asks for the emoji look of the character before it

const Range = [2]u32;

// The place after the character at `from`.
pub fn step(text: []const u8, from: Place) Place {
    std.debug.assert(from.at < text.len);
    const byte = text[from.at];
    if (byte == '\t') return .{ .at = from.at + 1, .col = (from.col / TAB + 1) * TAB };
    var at = from.at + 1;
    if (byte < 0x80 and (at == text.len or text[at] < 0x80)) {
        return .{ .at = at, .col = from.col + 1 };
    }
    const first = char_at(text, from.at);
    at = first.end;
    var cols = cols_of(first.cp);
    var prev = first.cp;
    var half_flag = joins_pair and is_flag_letter(prev);
    while (at < text.len) {
        const next = char_at(text, at);
        if (half_flag and is_flag_letter(next.cp)) {
            half_flag = false;
        } else if (joins_emoji(prev, next.cp) and has_emoji_form(first.cp)) {
            cols = 2;
        } else if (next.cp == EMOJI_STYLE and cols == 1) {
            cols = 2;
        } else if (cols_of(next.cp) != 0) break;
        prev = next.cp;
        at = next.end;
    }
    std.debug.assert(at > from.at);
    return .{ .at = at, .col = from.col + cols };
}

// A skin tone after its emoji, or the next emoji after a joiner.
fn joins_emoji(prev: u21, next: u21) bool {
    if (next >= 0x1F3FB and next <= 0x1F3FF) return joins_pair and has_emoji_form(prev);
    return joins_family and prev == JOINER and has_emoji_form(next);
}

// Wider than the real set, which only matters between a joiner or a skin tone and its emoji.
fn has_emoji_form(cp: u21) bool {
    return (cp >= 0x2190 and cp <= 0x2BFF) or (cp >= 0x1F000 and cp <= 0x1FAFF);
}

fn is_flag_letter(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

// The columns `text` takes from the start of a row.
pub fn width(text: []const u8) usize {
    var p: Place = .{};
    while (p.at < text.len) {
        const plain = plain_len(text[p.at..]);
        p = if (plain > 0) .{ .at = p.at + plain, .col = p.col + plain } else step(text, p);
    }
    std.debug.assert(p.at == text.len);
    return p.col;
}

// How many bytes at the start of `text` are ASCII characters of one column each, so code is
// placed and drawn in one go. The last one is left out when a mark follows and joins it.
pub fn plain_len(text: []const u8) usize {
    const LANES = 16;
    var n: usize = 0;
    while (n + LANES <= text.len) : (n += LANES) {
        const lanes: @Vector(LANES, u8) = text[n..][0..LANES].*;
        const tabs = lanes == @as(@Vector(LANES, u8), @splat('\t'));
        if (@reduce(.Max, lanes) >= 0x80 or @reduce(.Or, tabs)) break;
    }
    while (n < text.len and text[n] < 0x80 and text[n] != '\t') n += 1;
    if (n == 0 or n == text.len or text[n] < 0x80) return n;
    return if (cols_of(char_at(text, n).cp) == 0) n - 1 else n;
}

// How far from `from` to draw as one piece, up to about `to`: plain text as far as column `last`,
// one character that has to sit at its own column, or words of a script whose letters change
// shape next to each other.
pub fn piece(text: []const u8, from: Place, to: usize, last: usize) Place {
    std.debug.assert(from.at < to);
    const plain = plain_to(text, from, to, last);
    if (plain > 0) return .{ .at = from.at + plain, .col = from.col + plain };
    var end = step(text, from);
    if (!is_cursive(char_at(text, from.at).cp)) return end;
    while (true) {
        var next = end;
        while (next.at < to and is_neutral(text[next.at])) next = step(text, next);
        if (next.at >= to or !is_cursive(char_at(text, next.at).cp)) return end;
        end = step(text, next);
    }
}

// Spaces, digits and punctuation take the direction of the words around them.
fn is_neutral(byte: u8) bool {
    return byte < 0x80 and byte != '\t' and !std.ascii.isAlphabetic(byte);
}

// `plain_len` of text[from.at..to), as far as column `last`: a row can be far longer than what
// shows of it.
fn plain_to(text: []const u8, from: Place, to: usize, last: usize) usize {
    std.debug.assert(from.at <= to);
    std.debug.assert(to <= text.len);
    std.debug.assert(from.col < last);
    const most = @min(to - from.at, last - from.col);
    // Further only for a mark on the last character, at most four bytes.
    return @min(most, plain_len(text[from.at..@min(text.len, from.at + most + 4)]));
}

// How far from `from`, as far as column `last`, every character takes one column and none is of a
// joining script. A font that has them all at the grid's advance can draw them in one piece.
pub fn narrow_run(text: []const u8, from: Place, to: usize, last: usize) Place {
    var p = from;
    while (p.at < to and p.col < last) {
        const plain = plain_to(text, p, to, last);
        if (plain > 0) {
            p = .{ .at = p.at + plain, .col = p.col + plain };
            continue;
        }
        const next = step(text, p);
        if (next.col != p.col + 1 or text[p.at] == '\t') break;
        if (is_cursive(char_at(text, p.at).cp)) break;
        p = next;
    }
    return p;
}

// Hebrew and Arabic to Myanmar, Khmer and Mongolian, and the Arabic presentation forms: these
// read right to left, join up or reorder, so they are shaped a phrase at a time.
fn is_cursive(cp: u21) bool {
    return switch (cp) {
        0x0590...0x109F, 0x1780...0x18AF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC => true,
        else => false,
    };
}

// `at`, or the start of the UTF-8 character it is inside.
pub fn char_start(text: []const u8, at: usize) usize {
    std.debug.assert(at <= text.len);
    if (at == text.len or text[at] & 0xC0 != 0x80) return at;
    const before = @min(at, 3); // a character is at most four bytes
    for (at - before..at) |start| {
        if (char_at(text, start).end > at) return start;
    }
    return at;
}

fn cols_of(cp: u21) usize {
    if (cp < ZERO[0][0]) return 1;
    if ((cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0xAC00 and cp <= 0xD7A3)) return 2;
    if (in_table(&ZERO, cp)) return 0;
    return if (in_table(&WIDE, cp)) 2 else 1;
}

fn in_table(table: []const Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp > table[mid][1]) lo = mid + 1 else hi = mid;
    }
    std.debug.assert(lo == table.len or cp <= table[lo][1]);
    return lo < table.len and cp >= table[lo][0];
}

// From Unicode 18; a gap no character is assigned to is closed. Marks and format characters
// (Mn, Me, Cf) and the vowels and finals of decomposed Hangul. Left out are the ones drawn in a
// place of their own: the soft hyphen and the Arabic, Syriac and Kaithi number and verse signs.
const ZERO = [_]Range{
    .{ 0x300, 0x36F },     .{ 0x483, 0x489 },     .{ 0x591, 0x5BD },     .{ 0x5BF, 0x5BF },
    .{ 0x5C1, 0x5C2 },     .{ 0x5C4, 0x5C5 },     .{ 0x5C7, 0x5C9 },     .{ 0x610, 0x61A },
    .{ 0x61C, 0x61C },     .{ 0x64B, 0x65F },     .{ 0x670, 0x670 },     .{ 0x6D6, 0x6DC },
    .{ 0x6DF, 0x6E4 },     .{ 0x6E7, 0x6E8 },     .{ 0x6EA, 0x6ED },     .{ 0x711, 0x711 },
    .{ 0x730, 0x74A },     .{ 0x7A6, 0x7B0 },     .{ 0x7EB, 0x7F3 },     .{ 0x7FD, 0x7FD },
    .{ 0x816, 0x819 },     .{ 0x81B, 0x823 },     .{ 0x825, 0x827 },     .{ 0x829, 0x82D },
    .{ 0x859, 0x85B },     .{ 0x897, 0x89F },     .{ 0x8CA, 0x8E1 },     .{ 0x8E3, 0x902 },
    .{ 0x93A, 0x93A },     .{ 0x93C, 0x93C },     .{ 0x941, 0x948 },     .{ 0x94D, 0x94D },
    .{ 0x951, 0x957 },     .{ 0x962, 0x963 },     .{ 0x981, 0x981 },     .{ 0x9BC, 0x9BC },
    .{ 0x9C1, 0x9C4 },     .{ 0x9CD, 0x9CD },     .{ 0x9E2, 0x9E3 },     .{ 0x9FE, 0xA02 },
    .{ 0xA3C, 0xA3C },     .{ 0xA41, 0xA51 },     .{ 0xA70, 0xA71 },     .{ 0xA75, 0xA75 },
    .{ 0xA81, 0xA82 },     .{ 0xABC, 0xABC },     .{ 0xAC1, 0xAC8 },     .{ 0xACD, 0xACD },
    .{ 0xAE2, 0xAE3 },     .{ 0xAFA, 0xB01 },     .{ 0xB3C, 0xB3C },     .{ 0xB3F, 0xB3F },
    .{ 0xB41, 0xB44 },     .{ 0xB4D, 0xB56 },     .{ 0xB62, 0xB63 },     .{ 0xB82, 0xB82 },
    .{ 0xBC0, 0xBC0 },     .{ 0xBCD, 0xBCD },     .{ 0xC00, 0xC00 },     .{ 0xC04, 0xC04 },
    .{ 0xC3C, 0xC3C },     .{ 0xC3E, 0xC40 },     .{ 0xC46, 0xC56 },     .{ 0xC62, 0xC63 },
    .{ 0xC81, 0xC81 },     .{ 0xCBC, 0xCBC },     .{ 0xCBF, 0xCBF },     .{ 0xCC6, 0xCC6 },
    .{ 0xCCC, 0xCCD },     .{ 0xCE2, 0xCE3 },     .{ 0xD00, 0xD01 },     .{ 0xD3B, 0xD3C },
    .{ 0xD41, 0xD44 },     .{ 0xD4D, 0xD4D },     .{ 0xD62, 0xD63 },     .{ 0xD81, 0xD81 },
    .{ 0xDCA, 0xDCA },     .{ 0xDD2, 0xDD6 },     .{ 0xE31, 0xE31 },     .{ 0xE34, 0xE3A },
    .{ 0xE47, 0xE4E },     .{ 0xEB1, 0xEB1 },     .{ 0xEB4, 0xEBC },     .{ 0xEC8, 0xECE },
    .{ 0xF18, 0xF19 },     .{ 0xF35, 0xF35 },     .{ 0xF37, 0xF37 },     .{ 0xF39, 0xF39 },
    .{ 0xF71, 0xF7E },     .{ 0xF80, 0xF84 },     .{ 0xF86, 0xF87 },     .{ 0xF8D, 0xFBC },
    .{ 0xFC6, 0xFC6 },     .{ 0x102D, 0x1030 },   .{ 0x1032, 0x1037 },   .{ 0x1039, 0x103A },
    .{ 0x103D, 0x103E },   .{ 0x1058, 0x1059 },   .{ 0x105E, 0x1060 },   .{ 0x1071, 0x1074 },
    .{ 0x1082, 0x1082 },   .{ 0x1085, 0x1086 },   .{ 0x108D, 0x108D },   .{ 0x109D, 0x109D },
    .{ 0x1160, 0x11FF },   .{ 0x135D, 0x135F },   .{ 0x1712, 0x1714 },   .{ 0x1732, 0x1733 },
    .{ 0x1752, 0x1753 },   .{ 0x1772, 0x1773 },   .{ 0x17B4, 0x17B5 },   .{ 0x17B7, 0x17BD },
    .{ 0x17C6, 0x17C6 },   .{ 0x17C9, 0x17D3 },   .{ 0x17DD, 0x17DD },   .{ 0x180B, 0x180F },
    .{ 0x1885, 0x1886 },   .{ 0x18A9, 0x18A9 },   .{ 0x1920, 0x1922 },   .{ 0x1927, 0x1928 },
    .{ 0x1932, 0x1932 },   .{ 0x1939, 0x193B },   .{ 0x1A17, 0x1A18 },   .{ 0x1A1B, 0x1A1B },
    .{ 0x1A56, 0x1A56 },   .{ 0x1A58, 0x1A60 },   .{ 0x1A62, 0x1A62 },   .{ 0x1A65, 0x1A6C },
    .{ 0x1A73, 0x1A7F },   .{ 0x1AB0, 0x1B03 },   .{ 0x1B34, 0x1B34 },   .{ 0x1B36, 0x1B3A },
    .{ 0x1B3C, 0x1B3C },   .{ 0x1B42, 0x1B42 },   .{ 0x1B6B, 0x1B73 },   .{ 0x1B80, 0x1B81 },
    .{ 0x1BA2, 0x1BA5 },   .{ 0x1BA8, 0x1BA9 },   .{ 0x1BAB, 0x1BAD },   .{ 0x1BE6, 0x1BE6 },
    .{ 0x1BE8, 0x1BE9 },   .{ 0x1BED, 0x1BED },   .{ 0x1BEF, 0x1BF1 },   .{ 0x1C2C, 0x1C33 },
    .{ 0x1C36, 0x1C37 },   .{ 0x1CD0, 0x1CD2 },   .{ 0x1CD4, 0x1CE0 },   .{ 0x1CE2, 0x1CE8 },
    .{ 0x1CED, 0x1CED },   .{ 0x1CF4, 0x1CF4 },   .{ 0x1CF8, 0x1CF9 },   .{ 0x1DC0, 0x1DFF },
    .{ 0x200B, 0x200F },   .{ 0x202A, 0x202E },   .{ 0x2060, 0x206F },   .{ 0x20D0, 0x20F0 },
    .{ 0x2CEF, 0x2CF1 },   .{ 0x2D7F, 0x2D7F },   .{ 0x2DE0, 0x2DFF },   .{ 0x302A, 0x302D },
    .{ 0x3099, 0x309A },   .{ 0xA66F, 0xA672 },   .{ 0xA674, 0xA67D },   .{ 0xA69E, 0xA69F },
    .{ 0xA6F0, 0xA6F1 },   .{ 0xA802, 0xA802 },   .{ 0xA806, 0xA806 },   .{ 0xA80B, 0xA80B },
    .{ 0xA825, 0xA826 },   .{ 0xA82C, 0xA82C },   .{ 0xA8C4, 0xA8C5 },   .{ 0xA8E0, 0xA8F1 },
    .{ 0xA8FF, 0xA8FF },   .{ 0xA926, 0xA92D },   .{ 0xA947, 0xA951 },   .{ 0xA980, 0xA982 },
    .{ 0xA9B3, 0xA9B3 },   .{ 0xA9B6, 0xA9B9 },   .{ 0xA9BC, 0xA9BD },   .{ 0xA9E5, 0xA9E5 },
    .{ 0xAA29, 0xAA2E },   .{ 0xAA31, 0xAA32 },   .{ 0xAA35, 0xAA36 },   .{ 0xAA43, 0xAA43 },
    .{ 0xAA4C, 0xAA4C },   .{ 0xAA7C, 0xAA7C },   .{ 0xAAB0, 0xAAB0 },   .{ 0xAAB2, 0xAAB4 },
    .{ 0xAAB7, 0xAAB8 },   .{ 0xAABE, 0xAABF },   .{ 0xAAC1, 0xAAC1 },   .{ 0xAAEC, 0xAAED },
    .{ 0xAAF6, 0xAAF6 },   .{ 0xABE5, 0xABE5 },   .{ 0xABE8, 0xABE8 },   .{ 0xABED, 0xABED },
    .{ 0xD7B0, 0xD7FB },   .{ 0xFB1E, 0xFB1E },   .{ 0xFE00, 0xFE0F },   .{ 0xFE20, 0xFE2F },
    .{ 0xFEFF, 0xFEFF },   .{ 0xFFF9, 0xFFFB },   .{ 0x101FD, 0x101FD }, .{ 0x102E0, 0x102E0 },
    .{ 0x10376, 0x1037A }, .{ 0x10A01, 0x10A0F }, .{ 0x10A38, 0x10A3F }, .{ 0x10AE5, 0x10AE6 },
    .{ 0x10D24, 0x10D27 }, .{ 0x10D69, 0x10D6D }, .{ 0x10EAB, 0x10EAC }, .{ 0x10ECB, 0x10ECF },
    .{ 0x10EF0, 0x10EFF }, .{ 0x10F46, 0x10F50 }, .{ 0x10F82, 0x10F85 }, .{ 0x11001, 0x11001 },
    .{ 0x11038, 0x11046 }, .{ 0x11070, 0x11070 }, .{ 0x11073, 0x11074 }, .{ 0x1107F, 0x11081 },
    .{ 0x110B3, 0x110B6 }, .{ 0x110B9, 0x110BA }, .{ 0x110C2, 0x110C2 }, .{ 0x11100, 0x11102 },
    .{ 0x11127, 0x1112B }, .{ 0x1112D, 0x11134 }, .{ 0x11173, 0x11173 }, .{ 0x11180, 0x11181 },
    .{ 0x111B6, 0x111BE }, .{ 0x111C9, 0x111CC }, .{ 0x111CF, 0x111CF }, .{ 0x1122F, 0x11231 },
    .{ 0x11234, 0x11234 }, .{ 0x11236, 0x11237 }, .{ 0x1123E, 0x1123E }, .{ 0x11241, 0x11241 },
    .{ 0x112DF, 0x112DF }, .{ 0x112E3, 0x112EA }, .{ 0x11300, 0x11301 }, .{ 0x1133B, 0x1133C },
    .{ 0x11340, 0x11340 }, .{ 0x11366, 0x11374 }, .{ 0x113BB, 0x113C0 }, .{ 0x113CE, 0x113CE },
    .{ 0x113D0, 0x113D0 }, .{ 0x113D2, 0x113D2 }, .{ 0x113E1, 0x113E2 }, .{ 0x11438, 0x1143F },
    .{ 0x11442, 0x11444 }, .{ 0x11446, 0x11446 }, .{ 0x1145E, 0x1145E }, .{ 0x114B3, 0x114B8 },
    .{ 0x114BA, 0x114BA }, .{ 0x114BF, 0x114C0 }, .{ 0x114C2, 0x114C3 }, .{ 0x115B2, 0x115B5 },
    .{ 0x115BC, 0x115BD }, .{ 0x115BF, 0x115C0 }, .{ 0x115DC, 0x115DD }, .{ 0x11633, 0x1163A },
    .{ 0x1163D, 0x1163D }, .{ 0x1163F, 0x11640 }, .{ 0x116AB, 0x116AB }, .{ 0x116AD, 0x116AD },
    .{ 0x116B0, 0x116B5 }, .{ 0x116B7, 0x116B7 }, .{ 0x1171D, 0x1171D }, .{ 0x1171F, 0x1171F },
    .{ 0x11722, 0x11725 }, .{ 0x11727, 0x1172B }, .{ 0x1182F, 0x11837 }, .{ 0x11839, 0x1183A },
    .{ 0x1193B, 0x1193C }, .{ 0x1193E, 0x1193E }, .{ 0x11943, 0x11943 }, .{ 0x119D4, 0x119DB },
    .{ 0x119E0, 0x119E0 }, .{ 0x11A01, 0x11A0A }, .{ 0x11A33, 0x11A38 }, .{ 0x11A3B, 0x11A3E },
    .{ 0x11A47, 0x11A47 }, .{ 0x11A51, 0x11A56 }, .{ 0x11A59, 0x11A5B }, .{ 0x11A8A, 0x11A96 },
    .{ 0x11A98, 0x11A99 }, .{ 0x11B60, 0x11B60 }, .{ 0x11B62, 0x11B64 }, .{ 0x11B66, 0x11B66 },
    .{ 0x11C30, 0x11C3D }, .{ 0x11C3F, 0x11C3F }, .{ 0x11C92, 0x11CA7 }, .{ 0x11CAA, 0x11CB0 },
    .{ 0x11CB2, 0x11CB3 }, .{ 0x11CB5, 0x11CB6 }, .{ 0x11D31, 0x11D45 }, .{ 0x11D47, 0x11D47 },
    .{ 0x11D90, 0x11D91 }, .{ 0x11D95, 0x11D95 }, .{ 0x11D97, 0x11D97 }, .{ 0x11DF0, 0x11DF0 },
    .{ 0x11EF3, 0x11EF4 }, .{ 0x11F00, 0x11F01 }, .{ 0x11F36, 0x11F3A }, .{ 0x11F40, 0x11F40 },
    .{ 0x11F42, 0x11F42 }, .{ 0x11F5A, 0x11F5A }, .{ 0x13430, 0x13440 }, .{ 0x13447, 0x13455 },
    .{ 0x1611E, 0x16129 }, .{ 0x1612D, 0x1612F }, .{ 0x16AF0, 0x16AF4 }, .{ 0x16B30, 0x16B36 },
    .{ 0x16F4F, 0x16F4F }, .{ 0x16F8F, 0x16F92 }, .{ 0x16FE4, 0x16FE4 }, .{ 0x1BC9D, 0x1BC9E },
    .{ 0x1BCA0, 0x1BCA3 }, .{ 0x1CF00, 0x1CF46 }, .{ 0x1D127, 0x1D128 }, .{ 0x1D167, 0x1D169 },
    .{ 0x1D173, 0x1D182 }, .{ 0x1D185, 0x1D18B }, .{ 0x1D1AA, 0x1D1AD }, .{ 0x1D242, 0x1D244 },
    .{ 0x1D25B, 0x1D25C }, .{ 0x1DA00, 0x1DA36 }, .{ 0x1DA3B, 0x1DA6C }, .{ 0x1DA75, 0x1DA75 },
    .{ 0x1DA84, 0x1DA84 }, .{ 0x1DA9B, 0x1DAAF }, .{ 0x1E000, 0x1E02A }, .{ 0x1E08F, 0x1E08F },
    .{ 0x1E130, 0x1E136 }, .{ 0x1E2AE, 0x1E2AE }, .{ 0x1E2EC, 0x1E2EF }, .{ 0x1E4EC, 0x1E4EF },
    .{ 0x1E5EE, 0x1E5EF }, .{ 0x1E6E3, 0x1E6E3 }, .{ 0x1E6E6, 0x1E6E6 }, .{ 0x1E6EE, 0x1E6EF },
    .{ 0x1E6F5, 0x1E6F5 }, .{ 0x1E8D0, 0x1E8D6 }, .{ 0x1E944, 0x1E94A }, .{ 0xE0001, 0xE01EF },
};

// East Asian Wide and Fullwidth, and the characters that are emoji by default:
const WIDE = [_]Range{
    .{ 0x1100, 0x115F },   .{ 0x231A, 0x231B },   .{ 0x2329, 0x232A },   .{ 0x23E9, 0x23EC },
    .{ 0x23F0, 0x23F0 },   .{ 0x23F3, 0x23F3 },   .{ 0x25FD, 0x25FE },   .{ 0x2614, 0x2615 },
    .{ 0x2630, 0x2637 },   .{ 0x2648, 0x2653 },   .{ 0x267F, 0x267F },   .{ 0x268A, 0x268F },
    .{ 0x2693, 0x2693 },   .{ 0x26A1, 0x26A1 },   .{ 0x26AA, 0x26AB },   .{ 0x26BD, 0x26BE },
    .{ 0x26C4, 0x26C5 },   .{ 0x26CE, 0x26CE },   .{ 0x26D4, 0x26D4 },   .{ 0x26EA, 0x26EA },
    .{ 0x26F2, 0x26F3 },   .{ 0x26F5, 0x26F5 },   .{ 0x26FA, 0x26FA },   .{ 0x26FD, 0x26FD },
    .{ 0x2705, 0x2705 },   .{ 0x270A, 0x270B },   .{ 0x2728, 0x2728 },   .{ 0x274C, 0x274C },
    .{ 0x274E, 0x274E },   .{ 0x2753, 0x2755 },   .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },
    .{ 0x27B0, 0x27B0 },   .{ 0x27BF, 0x27BF },   .{ 0x2B1B, 0x2B1C },   .{ 0x2B50, 0x2B50 },
    .{ 0x2B55, 0x2B55 },   .{ 0x2E80, 0x3029 },   .{ 0x302E, 0x303E },   .{ 0x3041, 0x3096 },
    .{ 0x309B, 0x3247 },   .{ 0x3250, 0xA4C6 },   .{ 0xA960, 0xA97C },   .{ 0xAC00, 0xD7A3 },
    .{ 0xF900, 0xFAFF },   .{ 0xFE10, 0xFE19 },   .{ 0xFE30, 0xFE6B },   .{ 0xFF01, 0xFF60 },
    .{ 0xFFE0, 0xFFE6 },   .{ 0x16FE0, 0x16FE3 }, .{ 0x16FF0, 0x191D2 }, .{ 0x1AFF0, 0x1B2FB },
    .{ 0x1D300, 0x1D376 }, .{ 0x1F004, 0x1F004 }, .{ 0x1F0CF, 0x1F0CF }, .{ 0x1F18E, 0x1F18E },
    .{ 0x1F191, 0x1F19A }, .{ 0x1F1AE, 0x1F320 }, .{ 0x1F32D, 0x1F335 }, .{ 0x1F337, 0x1F37C },
    .{ 0x1F37E, 0x1F393 }, .{ 0x1F3A0, 0x1F3CA }, .{ 0x1F3CF, 0x1F3D3 }, .{ 0x1F3E0, 0x1F3F0 },
    .{ 0x1F3F4, 0x1F3F4 }, .{ 0x1F3F8, 0x1F43E }, .{ 0x1F440, 0x1F440 }, .{ 0x1F442, 0x1F4FC },
    .{ 0x1F4FF, 0x1F53D }, .{ 0x1F54B, 0x1F54E }, .{ 0x1F550, 0x1F567 }, .{ 0x1F57A, 0x1F57A },
    .{ 0x1F595, 0x1F596 }, .{ 0x1F5A4, 0x1F5A4 }, .{ 0x1F5FB, 0x1F64F }, .{ 0x1F680, 0x1F6C5 },
    .{ 0x1F6CC, 0x1F6CC }, .{ 0x1F6D0, 0x1F6D2 }, .{ 0x1F6D5, 0x1F6DF }, .{ 0x1F6EB, 0x1F6EC },
    .{ 0x1F6F4, 0x1F6FC }, .{ 0x1F7DA, 0x1F7DA }, .{ 0x1F7E0, 0x1F7F0 }, .{ 0x1F90C, 0x1F93A },
    .{ 0x1F93C, 0x1F945 }, .{ 0x1F947, 0x1F9FF }, .{ 0x1FA70, 0x1FAFA }, .{ 0x20000, 0x3FFFD },
};

const testing = std.testing;

fn expect_places(text: []const u8, want: []const Place) !void {
    var p: Place = .{};
    for (want) |w| {
        p = step(text, p);
        try testing.expectEqual(w, p);
    }
    try testing.expectEqual(text.len, p.at);
    try testing.expectEqual(p.col, width(text));
}

test "a wide character takes two columns, a mark none, a tab goes to its stop" {
    try expect_places("a\u{d55c}b", &.{ .{ .at = 1, .col = 1 }, .{ .at = 4, .col = 3 }, .{
        .at = 5,
        .col = 4,
    } });
    try expect_places("e\u{301}x", &.{ .{ .at = 3, .col = 1 }, .{ .at = 4, .col = 2 } });
    try expect_places("\u{65e5}\tz", &.{ .{ .at = 3, .col = 2 }, .{ .at = 4, .col = 4 }, .{
        .at = 5,
        .col = 5,
    } });
    try expect_places("\u{301}\u{ff08}", &.{ .{ .at = 2, .col = 0 }, .{ .at = 5, .col = 2 } });
    try expect_places("\u{1112}\u{1161}\u{11ab}", &.{.{ .at = 9, .col = 2 }});
    try expect_places("\u{e9}\u{2192}", &.{ .{ .at = 2, .col = 1 }, .{ .at = 5, .col = 2 } });
    try expect_places("\xff\xe4a", &.{ .{ .at = 1, .col = 1 }, .{ .at = 2, .col = 2 }, .{
        .at = 3,
        .col = 3,
    } });
}

test "an emoji drawn as one takes two columns and one step" {
    try expect_places("\u{1F600}", &.{.{ .at = 4, .col = 2 }});
    try expect_places("\u{2764}", &.{.{ .at = 3, .col = 1 }});
    try expect_places("\u{2764}\u{FE0F}", &.{.{ .at = 6, .col = 2 }});
    try expect_places("1\u{FE0F}\u{20E3}", &.{.{ .at = 7, .col = 2 }});
    try testing.expectEqual(@as(usize, 2), step("\u{1F600}\u{1F600}", .{}).col);
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    try testing.expectEqual(@as(usize, if (joins_family) 2 else 6), width(family));
    const heart = "\u{2764}\u{FE0F}\u{200D}\u{1F525}";
    try testing.expectEqual(@as(usize, if (joins_family) 2 else 4), width(heart));
    const flags = "\u{1F1EE}\u{1F1E9}\u{1F1F0}\u{1F1F7}";
    try testing.expectEqual(@as(usize, if (joins_pair) 4 else 8), width(flags));
    if (joins_pair) try testing.expectEqual(@as(usize, 8), step(flags, .{}).at);
    const thumb = "\u{1F44D}\u{1F3FD}";
    try testing.expectEqual(@as(usize, if (joins_pair) 2 else 4), width(thumb));
}

test "plain text ends at a tab, at a character past ASCII, and before a letter with a mark" {
    const code = "const x = 1; // sixteen bytes and more";
    try testing.expectEqual(code.len, plain_len(code));
    try testing.expectEqual(@as(usize, 0), plain_len("\tx"));
    try testing.expectEqual(@as(usize, 20), plain_len("12345678901234567890\tx"));
    try testing.expectEqual(@as(usize, 20), plain_len("12345678901234567890\u{d55c}"));
    try testing.expectEqual(@as(usize, 19), plain_len("12345678901234567890\u{301}"));
}

test "a piece is plain text, one character, or a phrase of joined letters" {
    const row = "ab\u{d55c}\u{ae00} \u{633}\u{644} \u{645} x";
    const ends = [_]usize{ 2, 5, 8, 9, 16, 18 };
    var p: Place = .{};
    for (ends) |end| {
        p = piece(row, p, row.len, 99);
        try testing.expectEqual(end, p.at);
    }
    try testing.expectEqual(width(row), p.col);
    try testing.expectEqual(@as(usize, 1), piece(row, .{}, 1, 99).at);
}

test "words read right to left are one piece with what is between them" {
    const row = "\u{5e9}\u{5dc}, 12 - \u{5e2}\u{5dd}. x";
    const p = piece(row, .{}, row.len, 99);
    try testing.expectEqualStrings("\u{5e9}\u{5dc}, 12 - \u{5e2}\u{5dd}", row[0..p.at]);
    try testing.expectEqual(@as(usize, 4), piece("\u{5e9}\u{5dc}\t\u{5e2}", .{}, 7, 99).at);
    try testing.expectEqual(@as(usize, 4), piece("\u{5e9}\u{5dc} a \u{5e2}", .{}, 9, 99).at);
}

test "a stray byte is a character of its own" {
    const row = "say \x93hi\x94 now";
    try testing.expectEqual(row.len, width(row));
    try testing.expectEqual(Place{ .at = 1, .col = 1 }, step("y\x93", .{}));
    try testing.expectEqual(@as(usize, 1), char_start("y\x93", 1));
    try testing.expectEqual(@as(usize, 1), char_start("y\u{d55c}", 3));
}

test "every walk over a text counts the same columns, broken bytes too" {
    const parts = [_][]const u8{
        "a",       "b ",       "\t",        "\xff",      "\x93",     "\xe4\xb8",
        "\u{301}", "\u{d55c}", "\u{1F600}", "\u{200D}",  "\u{FE0F}", "\u{5e9}",
        ", ",      "\u{e9}",   "\u{1F1EE}", "\u{1F3FD}", "\u{2764}", "long ascii words here",
    };
    var random_state = std.Random.DefaultPrng.init(7);
    const random = random_state.random();
    for (0..4000) |_| {
        var bytes: [256]u8 = undefined;
        var len: usize = 0;
        for (0..random.uintLessThan(usize, 10)) |_| {
            const part = parts[random.uintLessThan(usize, parts.len)];
            @memcpy(bytes[len..][0..part.len], part);
            len += part.len;
        }
        const text = bytes[0..len];
        var by_step: Place = .{};
        while (by_step.at < len) by_step = step(text, by_step);
        var by_piece: Place = .{};
        while (by_piece.at < len) {
            const to = random.intRangeAtMost(usize, by_piece.at + 1, len);
            const last = by_piece.col + random.intRangeAtMost(usize, 1, 40);
            const run = narrow_run(text, by_piece, to, last);
            try testing.expect(run.col <= last);
            by_piece = if (run.at > by_piece.at) run else piece(text, by_piece, to, last);
        }
        try testing.expectEqual(by_step.col, width(text));
        try testing.expectEqual(by_step, by_piece);
    }
}

test "the width tables are sorted, apart, and share no character" {
    for ([_][]const Range{ &ZERO, &WIDE }) |table| {
        for (table, 0..) |r, i| {
            try testing.expect(r[0] <= r[1]);
            if (i > 0) try testing.expect(table[i - 1][1] < r[0]);
        }
    }
    for (WIDE) |r| {
        for (r) |cp| try testing.expect(!in_table(&ZERO, @intCast(cp)));
    }
}
