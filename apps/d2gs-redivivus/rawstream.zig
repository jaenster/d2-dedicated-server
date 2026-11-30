//! The game stream as this realm serves it: raw.
//!
//! Every server in this fleet sends the 1.14d game stream uncompressed and unframed (the engine's
//! own raw send mode; see apps/d2gs/runtime/feature/nocompress.zig), and the realm's edge is built
//! on it: it greets the client with 0xAF00 before it has dialled a game server, which puts a stock
//! client in its raw receive path, and drops the server's own greeting. libredivivus_server sends
//! the stream the Battle.net way instead - 0xAF01, then Huffman-compressed, length-prefixed frames -
//! and has no switch for it yet. A client greeted raw reads those frames as garbage.
//!
//! So this program stands between the engine and the edge: it listens on its own port, dials the
//! engine on 127.0.0.1:4000, passes the client's bytes through untouched, and turns every frame the
//! engine sends back into the raw packets inside it. It goes away the day the library can be told
//! to send raw.
//!
//! The code is the engine's: a canonical Huffman code over byte values with Fog's fixed table of
//! code lengths, codes assigned longest first (the first gets 0, each next one is
//! (prev + 1) >> (len_prev - len_next)), bits MSB first, the last byte zero-padded. A frame is
//! prefixed with its total length: one byte below 0xF0, else two (0xF0 | high nibble, low byte).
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

const max_len = 11;

pub const codes: [256]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var order: [256]u8 = undefined;
    var n: usize = 0;
    var l: u8 = max_len;
    while (l >= 1) : (l -= 1) {
        for (0..256) |s| if (lengths[s] == l) {
            order[n] = @intCast(s);
            n += 1;
        };
    }
    var c: [256]u16 = undefined;
    c[order[0]] = 0;
    for (0..255) |i| c[order[i + 1]] = (c[order[i]] + 1) >> (lengths[order[i]] - lengths[order[i + 1]]);
    break :blk c;
};

/// Every 11-bit window to the symbol whose code it starts with, and that code's length.
const Entry = struct { sym: u8, len: u8 };
const table: [1 << max_len]Entry = blk: {
    @setEvalBranchQuota(1_000_000);
    var t: [1 << max_len]Entry = undefined;
    for (0..256) |s| {
        const shift = max_len - lengths[s];
        const first = @as(usize, codes[s]) << shift;
        for (first..first + (@as(usize, 1) << shift)) |i| t[i] = .{ .sym = s, .len = lengths[s] };
    }
    break :blk t;
};

/// Decode one frame body into `out`; the byte count, or null if `out` is too small. The padding at
/// the end never completes a code: zero bits lead only to the all-zero code, which is 11 bits long.
pub fn decode(in: []const u8, out: []u8) ?usize {
    const total_bits = in.len * 8;
    var pos: usize = 0;
    var o: usize = 0;
    while (pos < total_bits) {
        var window: u32 = 0;
        for (0..3) |k| {
            const byte_i = pos / 8 + k;
            window = (window << 8) | (if (byte_i < in.len) @as(u32, in[byte_i]) else 0);
        }
        const idx: usize = @intCast((window >> @intCast(24 - max_len - pos % 8)) & ((1 << max_len) - 1));
        const e = table[idx];
        if (pos + e.len > total_bits) break;
        if (o == out.len) return null;
        out[o] = e.sym;
        o += 1;
        pos += e.len;
    }
    return o;
}

/// The frame at the start of `buf`: its header length and total length, or null when the header is
/// not all here yet.
pub fn frameAt(buf: []const u8) ?struct { header: usize, total: usize } {
    if (buf.len == 0) return null;
    if (buf[0] < 0xf0) return .{ .header = 1, .total = buf[0] };
    if (buf.len < 2) return null;
    return .{ .header = 2, .total = (@as(usize, buf[0] & 0x0f) << 8) | buf[1] };
}

// the bridge

extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: c_uint) c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*c_uint) c_int;
extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: c_uint) c_int;
extern "c" fn recv(fd: c_int, buf: [*]u8, len: usize, flags: c_int) isize;
extern "c" fn send(fd: c_int, buf: [*]const u8, len: usize, flags: c_int) isize;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn setsockopt(fd: c_int, level: c_int, name: c_int, val: *const anyopaque, len: c_uint) c_int;

const sockaddr_in = extern struct {
    family: u16 = 2,
    port: u16,
    addr: [4]u8,
    zero: [8]u8 = @splat(0),
};

const SOL_SOCKET = 1;
const SO_REUSEADDR = 2;
const IPPROTO_TCP = 6;
const TCP_NODELAY = 1;
const MSG_NOSIGNAL = 0x4000;

fn note(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const t = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = std.c.write(2, t.ptr, t.len);
}

var engine_port: u16 = 4000;

/// Listen on `port` (every interface) and bridge each connection to the engine on `engine`. One
/// thread and one poll over every socket: a connection costs two descriptors and a buffer, not
/// threads of its own.
pub fn start(port: u16, engine: u16) !void {
    engine_port = engine;
    const ls = socket(2, 1, 0);
    if (ls < 0) return error.Socket;
    const one: c_int = 1;
    _ = setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, @sizeOf(c_int));
    const sa = sockaddr_in{ .port = std.mem.nativeToBig(u16, port), .addr = .{ 0, 0, 0, 0 } };
    if (bind(ls, &sa, @sizeOf(sockaddr_in)) != 0 or listen(ls, 64) != 0) {
        _ = close(ls);
        return error.Bind;
    }
    _ = try std.Thread.spawn(.{}, run, .{ls}); // for the life of the process
}

const pollfd = extern struct { fd: c_int, events: i16, revents: i16 };
extern "c" fn poll(fds: [*]pollfd, n: c_ulong, timeout: c_int) c_int;
const POLLIN: i16 = 0x001;

/// More than the engine admits players (8 in each of 7 games), so a full table is never the limit.
const max_conns = 96;

const Conn = struct {
    client: c_int = -1,
    engine: c_int = -1,
    greeted: bool = false,
    /// Bytes each way, and why it ended: said once when the connection goes.
    up_bytes: usize = 0,
    down_frames: usize = 0,
    why: []const u8 = "",
    len: usize = 0,
    in: [0x2000]u8 = undefined,

    fn fail(c: *Conn, why: []const u8) bool {
        c.why = why;
        return false;
    }

    fn open(c: *const Conn) bool {
        return c.client >= 0;
    }

    fn end(c: *Conn) void {
        note("d2gs-redivivus: stream closed ({s}) after {d} client bytes and {d} engine frames\n", .{ c.why, c.up_bytes, c.down_frames });
        _ = close(c.client);
        _ = close(c.engine);
        c.* = .{};
    }
};

var conns: [max_conns]Conn = @splat(.{});

var unpacked: [0x1000 * 8]u8 = undefined;

fn run(ls: c_int) void {
    var fds: [1 + 2 * max_conns]pollfd = undefined;
    var owner: [1 + 2 * max_conns]?*Conn = undefined;
    while (true) {
        var n: usize = 0;
        fds[0] = .{ .fd = ls, .events = POLLIN, .revents = 0 };
        owner[0] = null;
        n = 1;
        for (&conns) |*c| {
            if (!c.open()) continue;
            fds[n] = .{ .fd = c.client, .events = POLLIN, .revents = 0 };
            owner[n] = c;
            fds[n + 1] = .{ .fd = c.engine, .events = POLLIN, .revents = 0 };
            owner[n + 1] = c;
            n += 2;
        }
        if (poll(&fds, n, 1000) <= 0) continue;
        if (fds[0].revents != 0) acceptOne(ls);
        for (fds[1..n], owner[1..n]) |f, o| {
            if (f.revents == 0) continue;
            const c = o.?;
            if (!c.open()) continue; // ended by its other half this pass
            const ok = if (f.fd == c.client) upstream(c) else downstream(c);
            if (!ok) c.end();
        }
    }
}

fn acceptOne(ls: c_int) void {
    const cs = accept(ls, null, null);
    if (cs < 0) return;
    const slot = for (&conns) |*c| {
        if (!c.open()) break c;
    } else {
        _ = close(cs);
        return;
    };
    const es = dialEngine();
    if (es < 0) {
        _ = close(cs);
        return;
    }
    nodelay(cs);
    slot.* = .{ .client = cs, .engine = es };
}

fn dialEngine() c_int {
    const es = socket(2, 1, 0);
    if (es < 0) return -1;
    const sa = sockaddr_in{ .port = std.mem.nativeToBig(u16, engine_port), .addr = .{ 127, 0, 0, 1 } };
    if (connect(es, &sa, @sizeOf(sockaddr_in)) != 0) {
        _ = close(es);
        return -1;
    }
    nodelay(es);
    return es;
}

fn nodelay(fd: c_int) void {
    const one: c_int = 1;
    _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, @sizeOf(c_int));
}

fn sendAll(fd: c_int, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = send(fd, bytes.ptr + off, bytes.len - off, MSG_NOSIGNAL);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// Client to engine: untouched.
fn upstream(c: *Conn) bool {
    var buf: [4096]u8 = undefined;
    const n = recv(c.client, &buf, buf.len, 0);
    if (n <= 0) return c.fail("the client hung up");
    c.up_bytes += @intCast(n);
    return sendAll(c.engine, buf[0..@intCast(n)]) or c.fail("the engine stopped reading");
}

/// Engine to client: the greeting made 0xAF00, every frame unpacked.
fn downstream(c: *Conn) bool {
    const n = recv(c.engine, c.in[c.len..].ptr, c.in.len - c.len, 0);
    if (n <= 0) return c.fail("the engine hung up");
    c.len += @intCast(n);
    var off: usize = 0;
    defer {
        std.mem.copyForwards(u8, c.in[0 .. c.len - off], c.in[off..c.len]);
        c.len -= off;
    }
    while (off < c.len) {
        const rest = c.in[off..c.len];
        if (!c.greeted) {
            if (rest.len < 2) break;
            if (rest[0] == 0xaf) {
                if (!sendAll(c.client, &.{ 0xaf, 0x00 })) return c.fail("the client stopped reading");
                off += 2;
            }
            c.greeted = true;
            continue;
        }
        const f = frameAt(rest) orelse break;
        if (f.total < f.header) return c.fail("the engine sent something that is not a frame");
        if (rest.len < f.total) break;
        const m = decode(rest[f.header..f.total], &unpacked) orelse return c.fail("a frame unpacked past its buffer");
        if (!sendAll(c.client, unpacked[0..m])) return c.fail("the client stopped reading");
        c.down_frames += 1;
        off += f.total;
    }
    return true;
}

// tests

fn encode(in: []const u8, out: []u8) usize {
    var acc: u32 = 0;
    var bits: u5 = 0;
    var o: usize = 0;
    for (in) |b| {
        acc = (acc << @intCast(lengths[b])) | codes[b];
        bits += @intCast(lengths[b]);
        while (bits >= 8) {
            bits -= 8;
            out[o] = @truncate(acc >> bits);
            o += 1;
        }
        acc &= (@as(u32, 1) << bits) - 1;
    }
    if (bits > 0) {
        out[o] = @truncate(acc << @intCast(8 - @as(u8, bits)));
        o += 1;
    }
    return o;
}

test "the code is complete and prefix-free" {
    var kraft: f64 = 0;
    for (lengths) |l| kraft += std.math.pow(f64, 2, -@as(f64, @floatFromInt(l)));
    try std.testing.expectEqual(@as(f64, 1.0), kraft);
}

test "a frame the 1.14d engine sent: GameFlags, then the state the client answers" {
    // Captured from libredivivus_server after a game logon: 06 7a 09 a5 f5 c0.
    const wire = [_]u8{ 0x06, 0x7a, 0x09, 0xa5, 0xf5, 0xc0 };
    const f = frameAt(&wire).?;
    try std.testing.expectEqual(@as(usize, 6), f.total);
    var out: [32]u8 = undefined;
    const n = decode(wire[f.header..f.total], &out).?;
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x00, 0x04, 0x00, 0x10, 0x00, 0x01, 0x00, 0x00, 0x02 }, out[0..n]);
}

test "every byte value survives, at every padding" {
    var src: [700]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @truncate(i * 7 + i / 3);
    var packed_buf: [1400]u8 = undefined;
    var back: [700]u8 = undefined;
    for (1..40) |len| {
        const m = encode(src[0..len], &packed_buf);
        try std.testing.expectEqual(len, decode(packed_buf[0..m], &back).?);
        try std.testing.expectEqualSlices(u8, src[0..len], back[0..len]);
    }
    const m = encode(&src, &packed_buf);
    try std.testing.expectEqual(src.len, decode(packed_buf[0..m], &back).?);
    try std.testing.expectEqualSlices(u8, &src, &back);
}

test "two-byte frame headers" {
    try std.testing.expectEqual(@as(usize, 0x123), frameAt(&.{ 0xf1, 0x23 }).?.total);
    try std.testing.expectEqual(@as(usize, 2), frameAt(&.{ 0xf1, 0x23 }).?.header);
    try std.testing.expect(frameAt(&.{0xf1}) == null);
}
