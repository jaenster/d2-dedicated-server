//! The game stream's packet compression, as 1.08 and 1.09 clients need it.
//!
//! 1.08's client D2Net has no raw receive path: its recv loop (@0x6fc31443) always reads a length
//! prefix and hands the body to Fog's decompressor. So the server must do what the stock D2Net send
//! (@0x6fc32270) does: compress with Fog @10223 and frame. The code is a canonical Huffman code over
//! byte values; the lengths are Fog's default table (Fog 1.08 .data @0x6ff822bc, a complete prefix
//! code), and the codes are assigned the way Fog @10219 assigns them: symbols ordered longest code
//! first (by value within a length), the first gets 0, each next one (prev + 1) >> (len_prev -
//! len_next). Bits go out MSB first, the last byte zero-padded.
const std = @import("std");

pub const lengths = [256]u8{
    1,  4,  6,  7,  7,  6,  7,  7,  7,  8,  7,  8,  8,  7,  9,  8,
    8,  8,  7,  6,  6,  7,  8,  8,  8,  9,  9,  10, 10, 8,  7,  8,
    8,  10, 10, 10, 10, 9,  10, 10, 9,  10, 10, 10, 10, 10, 10, 11,
    9,  9,  10, 10, 10, 10, 10, 10, 10, 10, 10, 9,  10, 10, 10, 10,
    9,  10, 10, 9,  10, 9,  10, 10, 10, 10, 10, 10, 9,  9,  10, 11,
    9,  8,  9,  10, 11, 9,  9,  10, 9,  10, 10, 10, 11, 10, 10, 10,
    10, 10, 9,  9,  9,  10, 10, 7,  7,  7,  10, 9,  8,  7,  10, 10,
    10, 11, 10, 10, 10, 10, 10, 10, 10, 10, 10, 11, 10, 10, 10, 10,
    7,  10, 10, 10, 11, 11, 11, 11, 11, 10, 10, 11, 11, 11, 11, 10,
    9,  11, 11, 10, 11, 9,  9,  9,  10, 11, 11, 11, 11, 11, 11, 11,
    10, 11, 10, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    10, 11, 11, 11, 11, 11, 11, 11, 10, 11, 11, 11, 11, 11, 11, 11,
    10, 11, 10, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 10, 11,
    11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    10, 11, 10, 11, 11, 11, 11, 11, 10, 11, 11, 11, 11, 11, 11, 11,
    10, 11, 11, 11, 11, 11, 11, 11, 10, 11, 11, 11, 11, 11, 11, 6,
};

pub const codes: [256]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var order: [256]u8 = undefined;
    var n: usize = 0;
    var l: u8 = 15;
    while (l >= 1) : (l -= 1) {
        for (0..256) |s| if (lengths[s] == l) {
            order[n] = @intCast(s);
            n += 1;
        };
    }
    var c: [256]u16 = undefined;
    c[order[0]] = 0;
    for (0..255) |i| {
        const shift = lengths[order[i]] - lengths[order[i + 1]];
        c[order[i + 1]] = (c[order[i]] + 1) >> @intCast(shift);
    }
    break :blk c;
};

/// Compress `in` into `out`; returns the byte count, or null if `out` is too small.
pub fn compress(in: []const u8, out: []u8) ?usize {
    var acc: u32 = 0;
    var bits: u5 = 0;
    var o: usize = 0;
    for (in) |b| {
        acc = (acc << @intCast(lengths[b])) | codes[b];
        bits += @intCast(lengths[b]);
        while (bits >= 8) {
            bits -= 8;
            if (o >= out.len) return null;
            out[o] = @truncate(acc >> bits);
            o += 1;
        }
        acc &= (@as(u32, 1) << bits) - 1;
    }
    if (bits > 0) {
        if (o >= out.len) return null;
        out[o] = @truncate(acc << (8 - @as(u5, bits)));
        o += 1;
    }
    return o;
}

/// Compress and prefix with the length the client's recv loop reads: one byte when the whole
/// frame is under 0xF0, else two (0xF0 | high nibble, low byte), as the stock send does.
pub fn frame(in: []const u8, out: []u8) ?usize {
    if (out.len < 2) return null;
    const n = compress(in, out[2..]) orelse return null;
    if (n + 1 < 0xf0) {
        std.mem.copyForwards(u8, out[1 .. 1 + n], out[2 .. 2 + n]);
        out[0] = @intCast(n + 1);
        return n + 1;
    }
    const total = n + 2;
    if (total > 0xfff) return null;
    out[0] = 0xf0 | @as(u8, @intCast(total >> 8));
    out[1] = @truncate(total);
    return total;
}

// A plain decoder, only for the tests. It reads to the end of `in`: the zero bits padding the last
// byte never complete a code, because the only all-zero code is the first (longest, 11 bits) one.
fn decode(in: []const u8, out: []u8) usize {
    var k: usize = 0;
    var v: u16 = 0;
    var len: u8 = 0;
    for (0..in.len * 8) |bitpos| {
        v = (v << 1) | ((in[bitpos / 8] >> @intCast(7 - bitpos % 8)) & 1);
        len += 1;
        for (0..256) |s| if (lengths[s] == len and codes[s] == v) {
            out[k] = @intCast(s);
            k += 1;
            v = 0;
            len = 0;
            break;
        };
    }
    return k;
}

test "the code is complete and prefix-free" {
    var kraft: f64 = 0;
    for (lengths) |l| kraft += std.math.pow(f64, 2, -@as(f64, @floatFromInt(l)));
    try std.testing.expectEqual(@as(f64, 1.0), kraft);
    // Fog keeps each code in a byte; every one must fit or its table would differ from ours.
    for (codes) |c| try std.testing.expect(c < 256);
    for (0..256) |a| for (0..256) |b| {
        if (a == b or lengths[a] > lengths[b]) continue;
        try std.testing.expect(codes[b] >> @intCast(lengths[b] - lengths[a]) != codes[a]);
    };
}

test "round trip, short and long frames" {
    var src: [600]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @truncate(i * 7 + i / 3);
    var buf: [1200]u8 = undefined;
    var back: [600]u8 = undefined;
    for ([_]usize{ 1, 9, 100, 600 }) |len| {
        const n = frame(src[0..len], &buf).?;
        const hdr: usize = if (buf[0] < 0xf0) 1 else 2;
        const total: usize = if (hdr == 1) buf[0] else (@as(usize, buf[0] & 0x0f) << 8) | buf[1];
        try std.testing.expectEqual(n, total);
        try std.testing.expectEqual(len, decode(buf[hdr..n], &back));
        try std.testing.expectEqualSlices(u8, src[0..len], back[0..len]);
    }
}

test "a recorded 1.08 join: every frame decodes and frames back byte for byte" {
    // test/fixtures/pre109/1.08-game.txt, recorded from a genuine 1.08 client that joined and
    // played on these frames. The first server line is the greeting, which is not a frame.
    var lines = std.mem.tokenizeScalar(u8, @embedFile("fixture_108_game"), '\n');
    var wire: [0x1000]u8 = undefined;
    var plain: [0x1000]u8 = undefined;
    var again: [0x1000]u8 = undefined;
    var frames: usize = 0;
    var greeted = false;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "s ")) continue;
        const w = try std.fmt.hexToBytes(&wire, line[2..]);
        if (!greeted) {
            try std.testing.expectEqualSlices(u8, &.{ 0xa7, 0x01 }, w);
            greeted = true;
            continue;
        }
        const hdr: usize = if (w[0] < 0xf0) 1 else 2;
        const total: usize = if (hdr == 1) w[0] else (@as(usize, w[0] & 0x0f) << 8) | w[1];
        try std.testing.expectEqual(w.len, total);
        const n = decode(w[hdr..], &plain);
        if (frames == 0) try std.testing.expectEqual(@as(u8, 0x01), plain[0]); // game flags lead
        if (frames == 2) { // the player's own assignment carries the character's name
            try std.testing.expectEqual(@as(u8, 0x59), plain[0]);
            try std.testing.expect(std.mem.indexOf(u8, plain[0..n], "Fixture") != null);
        }
        try std.testing.expectEqualSlices(u8, w, again[0..frame(plain[0..n], &again).?]);
        frames += 1;
    }
    try std.testing.expectEqual(@as(usize, 28), frames);
}
