//! Embedded game-traffic edge — the lightweight, in-realmd version of d2ingress.
//!
//! Clients dial one public :4000; we speak `0xAF00` (`a7 01` to 1.07-1.09) for the not-yet-dialled
//! GS, read the GAMELOGON (0x68, 0x65 before 1.10) token, look up {gs_ip,gs_port,gameid} in the in-process store (no redis
//! hop), rewrite the token to the GS's real engine gameid, dial the GS, replay the first
//! packet, then splice both directions. Thread-per-connection fits the single-binary path;
//! enable with REALMD_GAME_PORT (0=off). d2cs records the token-route on CREATE/JOIN, shared
//! with d2ingress — only the splice is duplicated here.
const std = @import("std");
const net = @import("realm_infra").net;
const log = @import("realm_infra").log;
const store = @import("store.zig");
const Lock = @import("realm_infra").lock.Lock;

/// The greeting goes out before the client has said anything, and 1.08/1.09 clients want another
/// one than the rest: 0xAF00 puts a 1.10+ client in raw mode, while 1.08's D2Net keys on 0xA7 and
/// `a7 01` switches it (@0x6fc315e0) to the length-prefixed Huffman frames its engine then sends
/// (d2net huffman.zig); greeted 0xAF00 it waits ~10 s and joins in the wrong mode. A genuine 1.09
/// client's D2Net is the same. The MCP create/join that hands out the token comes from the same
/// address moments earlier, so d2cs notes which engine that address runs (`noteClient`). An
/// address not noted, and every 1.10+ client, gets 0xAF00 as before. Two clients of different
/// engines behind one address: the last create/join wins. A client whose version the realm maps
/// to no engine counts as 1.10+ (pre-1.10 clients are only told apart by that mapping), so its
/// create/join clears a legacy note on its address instead of leaving it in place.
///
/// All of it is off unless the realm hosts pre-1.10 clients (`REALMD_PRE109_GAME_EDGE`): without
/// it nothing is noted, every connection is greeted 0xAF00, only 0x68 is a logon and the engine's
/// greeting is always stripped, so the edge is byte for byte what it was.
pub var pre109 = false;
const greeting_legacy = [_]u8{ 0xa7, 0x01 };
const greeting_modern = [_]u8{ 0xaf, 0x00 };
const Seen = struct { ip: [4]u8 = .{ 0, 0, 0, 0 }, legacy: bool = false };
var seen: [64]Seen = @splat(.{});
var seen_next: usize = 0;
var seen_lock: Lock = .{};

pub fn noteClient(ip: [4]u8, engine: []const u8) void {
    if (!pre109 or std.mem.eql(u8, &ip, &[_]u8{ 0, 0, 0, 0 })) return;
    const legacy = legacyEngine(engine);
    seen_lock.lock();
    defer seen_lock.unlock();
    for (&seen) |*e| if (std.mem.eql(u8, &e.ip, &ip)) {
        e.legacy = legacy;
        return;
    };
    // An address not noted already reads as 1.10+, so a modern client takes no slot.
    if (!legacy) return;
    seen[seen_next] = .{ .ip = ip, .legacy = legacy };
    seen_next = (seen_next + 1) % seen.len;
}

fn legacyEngine(engine: []const u8) bool {
    for ([_][]const u8{ "1.07", "1.08", "1.09b", "1.09d" }) |e| if (std.mem.eql(u8, engine, e)) return true;
    return false;
}

fn legacyAddress(ip: [4]u8) bool {
    if (!pre109) return false;
    seen_lock.lock();
    defer seen_lock.unlock();
    for (seen) |e| if (std.mem.eql(u8, &e.ip, &ip)) return e.legacy;
    return false;
}

const GAMELOGON_ID: u8 = 0x68;
// 1.08/1.09 send the same layout under 0x65; the token sits at the same offset.
const GAMELOGON_LEGACY_ID: u8 = 0x65;
// Raw-wire layout: nId(u8,=0x68) ++ nGameHash(u32) ++ nGameToken(u16) ++ ... → token@5.
const TOKEN_OFFSET: usize = 5;
const MIN_LOGON_BYTES: usize = TOKEN_OFFSET + 2;

pub fn handle(fd: net.Socket, tag: []const u8) void {
    // Speak 0xAF00 (ack-only) for the GS we haven't dialled yet — the client needs a
    // connection-established packet to advance, but we can't route until we read its
    // GAMELOGON token. This is the client's only greeting: the GS's own is dropped from the
    // splice (see `pump`), as d2ingress does, because a second one reaches the client's
    // handler again and the join never goes on.
    const legacy = legacyAddress(net.peerIp(fd));
    if (!net.writeAll(fd, if (legacy) &greeting_legacy else &greeting_modern)) return;

    // Accumulate the client's first packet until the GAMELOGON token is readable.
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    while (len < MIN_LOGON_BYTES) {
        const n = net.readSome(fd, buf[len..]);
        if (n == 0) return;
        len += n;
    }
    if (buf[0] != GAMELOGON_ID and !(pre109 and buf[0] == GAMELOGON_LEGACY_ID)) {
        log.line(tag, "game edge: first byte 0x{x:0>2} is no GAMELOGON (0x68, or 0x65 before 1.10), dropping", .{buf[0]});
        return;
    }
    const token = std.mem.readInt(u16, buf[TOKEN_OFFSET..][0..2], .little);
    const route = store.lookupTokenRoute(token) orelse {
        log.line(tag, "game edge: no route for token {d} (expired/unknown), dropping", .{token});
        return;
    };
    // Rewrite the realm-minted token to the GS's real engine gameid (truncate u32→u16).
    std.mem.writeInt(u16, buf[TOKEN_OFFSET..][0..2], @truncate(route.gameid), .little);

    // Dial the owning GS (internal address) and replay the rewritten first packet.
    var ipbuf: [16]u8 = undefined;
    const ipz = std.mem.printSentinel(&ipbuf, "{d}.{d}.{d}.{d}", .{
        route.gs_ip[0], route.gs_ip[1], route.gs_ip[2], route.gs_ip[3],
    }, 0) catch return;
    const gs = net.connectTcp(ipz, route.gs_port) catch {
        log.line(tag, "game edge: dial GS {s}:{d} failed", .{ ipz, route.gs_port });
        return;
    };
    defer net.closeSocket(gs);
    if (!net.writeAll(gs, buf[0..len])) return;
    log.line(tag, "game edge: token {d} -> GS {s}:{d} gameid {d}, splicing", .{ token, ipz, route.gs_port, route.gameid });

    // Bidirectional splice: a thread pumps GS→client; this thread pumps client→GS. On
    // either side's EOF the pump shuts BOTH fds down so the partner unblocks and returns.
    var sp = Splice{ .cli = fd, .gs = gs, .strip_greeting = !legacy };
    sp.up.store(len, .monotonic);
    const t = std.Thread.spawn(.{}, pump, .{ &sp, gs, fd, tag, "GS->client" }) catch return;
    pump(&sp, fd, gs, tag, "client->GS");
    t.join();
    log.line(tag, "game edge: token {d} closed, {d} bytes client->GS, {d} bytes GS->client", .{ token, sp.up.load(.monotonic), sp.down.load(.monotonic) });
}

/// How many leading bytes of the GS's first output are its 0xAF greeting frame: 2 for 0xAF00, else byte[1]+1 (the
/// client's packet demux). 0 when `buf` does not begin with a complete one. The edge has already greeted the client
/// (0xAF00, before the logon could be read), so the engine's own greeting must not reach it: a second one reaches
/// the client's handler again and the join never goes on (d2ingress strips it the same way).
fn greetingStripLen(buf: []const u8) usize {
    if (buf.len < 2 or buf[0] != 0xaf) return 0;
    const n: usize = if (buf[1] == 0) 2 else @as(usize, buf[1]) + 1;
    return if (n <= buf.len) n else 0;
}

test "without the pre-1.09 setting no address is noted" {
    pre109 = false;
    noteClient(.{ 192, 0, 2, 9 }, "1.08");
    pre109 = true;
    defer pre109 = false;
    try std.testing.expect(!legacyAddress(.{ 192, 0, 2, 9 }));
}

test "only a 1.07-1.09 client's address is greeted a7 01" {
    pre109 = true;
    defer pre109 = false;
    noteClient(.{ 192, 0, 2, 1 }, "1.08");
    noteClient(.{ 192, 0, 2, 2 }, "1.13c");
    noteClient(.{ 192, 0, 2, 3 }, "1.09d");
    try std.testing.expect(legacyAddress(.{ 192, 0, 2, 1 }));
    try std.testing.expect(!legacyAddress(.{ 192, 0, 2, 2 }));
    try std.testing.expect(legacyAddress(.{ 192, 0, 2, 3 }));
    try std.testing.expect(!legacyAddress(.{ 192, 0, 2, 4 })); // never seen
    noteClient(.{ 192, 0, 2, 1 }, "1.14d"); // the same address, now on a 1.14d client
    try std.testing.expect(!legacyAddress(.{ 192, 0, 2, 1 }));
}

test "a client with no mapped engine clears its address's legacy note" {
    pre109 = true;
    defer pre109 = false;
    noteClient(.{ 192, 0, 2, 5 }, "1.08");
    try std.testing.expect(legacyAddress(.{ 192, 0, 2, 5 }));
    noteClient(.{ 192, 0, 2, 5 }, "");
    try std.testing.expect(!legacyAddress(.{ 192, 0, 2, 5 }));
    noteClient(.{ 192, 0, 2, 6 }, ""); // never noted: still reads as 1.10+
    try std.testing.expect(!legacyAddress(.{ 192, 0, 2, 6 }));
}

test "greetingStripLen: the engine's greeting is dropped, its payload kept" {
    try std.testing.expectEqual(@as(usize, 2), greetingStripLen(&.{ 0xaf, 0x00 }));
    try std.testing.expectEqual(@as(usize, 2), greetingStripLen(&.{ 0xaf, 0x00, 0x01, 0x02 }));
    try std.testing.expectEqual(@as(usize, 0), greetingStripLen(&.{0xaf}));
    try std.testing.expectEqual(@as(usize, 0), greetingStripLen(&.{ 0x01, 0xaf }));
}

/// `strip_greeting` is off for a 1.08/1.09 client: that engine sends no 0xAF greeting, its stream
/// starts with a frame length, which may happen to be 0xaf.
const Splice = struct {
    cli: net.Socket,
    gs: net.Socket,
    strip_greeting: bool,
    up: std.atomic.Value(usize) = .init(0),
    down: std.atomic.Value(usize) = .init(0),
};

fn pump(sp: *Splice, from: net.Socket, to: net.Socket, tag: []const u8, dir: []const u8) void {
    var buf: [16384]u8 = undefined;
    var first = from == sp.gs and sp.strip_greeting; // the engine's greeting leads its first output only
    const counter = if (from == sp.cli) &sp.up else &sp.down;
    var chunks: usize = 0;
    while (true) {
        const n = net.readSome(from, &buf);
        if (n == 0) break;
        var off: usize = 0;
        if (first) {
            first = false;
            off = greetingStripLen(buf[0..n]);
        }
        if (off < n and !net.writeAll(to, buf[off..n])) break;
        // The first few chunks each way are logged (opcode and length): what a join looks like on the wire.
        if (chunks < 8) {
            chunks += 1;
            log.line(tag, "game edge: {s} chunk {d}: {d} bytes, first byte 0x{x:0>2}", .{ dir, chunks, n, buf[0] });
        }
        _ = counter.fetchAdd(n, .monotonic);
    }
    net.shutdownSocket(sp.cli);
    net.shutdownSocket(sp.gs);
}
