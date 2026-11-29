//! Embedded game-traffic edge — the lightweight, in-realmd version of d2ingress.
//!
//! Clients dial one public :4000; we speak `0xAF00` for the not-yet-dialled GS, read the
//! GAMELOGON (0x68) token, look up {gs_ip,gs_port,gameid} in the in-process store (no redis
//! hop), rewrite the token to the GS's real engine gameid, dial the GS, replay the first
//! packet, then splice both directions. Thread-per-connection fits the single-binary path;
//! enable with REALMD_GAME_PORT (0=off). d2cs records the token-route on CREATE/JOIN, shared
//! with d2ingress — only the splice is duplicated here.
const std = @import("std");
const net = @import("realm_infra").net;
const log = @import("realm_infra").log;
const store = @import("store.zig");
const Lock = @import("realm_infra").lock.Lock;

/// What the client is greeted with before its logon. 0xAF00 (default) puts a 1.09+ client in raw
/// mode. 1.08 numbers it 0xA7 and has no raw mode for the world: `a7 01` switches its D2Net
/// (@0x6fc315e0) to length-prefixed Huffman frames with the default table, which is what the 1.08
/// game server then sends (d2net huffman.zig). Without it the 1.08 client waits ~10s, then joins
/// in the wrong mode.
var greeting_buf: [2]u8 = .{ 0xaf, 0x00 };
var greeting_len: usize = 2;

/// From REALMD_GAME_GREETING, hex (e.g. "a701"). Anything unparsable keeps the default.
pub fn setGreeting(hex: []const u8) void {
    var b: [2]u8 = undefined;
    const got = std.fmt.hexToBytes(&b, hex) catch {
        log.line("game", "REALMD_GAME_GREETING '{s}' is not 1-2 hex bytes, keeping af00", .{hex});
        return;
    };
    if (got.len == 0) return;
    @memcpy(greeting_buf[0..got.len], got);
    greeting_len = got.len;
    log.line("game", "game edge greeting {x}", .{greeting_buf[0..greeting_len]});
}

/// 1.08 and 1.09+ clients share one :4000 but want different greetings, and the greeting goes out
/// before the client has said anything. The MCP create/join that hands out the token comes from the
/// same address moments earlier, so d2cs notes which engine that address runs (`noteClient`). An
/// address not seen falls back to the configured greeting, so a single-engine realm is unchanged.
/// Two clients of different engines behind one NAT address: the last join wins.
const Seen = struct { ip: [4]u8 = .{ 0, 0, 0, 0 }, greeting: []const u8 = &greeting_modern };
var seen: [64]Seen = [_]Seen{.{}} ** 64;
var seen_next: usize = 0;
var seen_lock: Lock = .{};
const greeting_legacy = [_]u8{ 0xa7, 0x01 };
const greeting_modern = [_]u8{ 0xaf, 0x00 };

pub fn noteClient(ip: [4]u8, engine: []const u8) void {
    if (std.mem.eql(u8, &ip, &[_]u8{ 0, 0, 0, 0 })) return;
    seen_lock.lock();
    defer seen_lock.unlock();
    if (engine.len == 0) {
        // Engine unknown: forget the address, so it gets the configured greeting again.
        for (&seen) |*e| if (std.mem.eql(u8, &e.ip, &ip)) {
            e.* = .{};
        };
        return;
    }
    const legacy = std.mem.eql(u8, engine, "1.07") or std.mem.eql(u8, engine, "1.08");
    const g: []const u8 = if (legacy) &greeting_legacy else &greeting_modern;
    for (&seen) |*e| if (std.mem.eql(u8, &e.ip, &ip)) {
        e.greeting = g;
        return;
    };
    seen[seen_next] = .{ .ip = ip, .greeting = g };
    seen_next = (seen_next + 1) % seen.len;
}

fn greetingFor(ip: [4]u8) []const u8 {
    seen_lock.lock();
    defer seen_lock.unlock();
    for (seen) |e| if (std.mem.eql(u8, &e.ip, &ip)) return e.greeting;
    return greeting_buf[0..greeting_len];
}

const GAMELOGON_ID: u8 = 0x68;
// Pre-1.09 clients (1.08) send the same layout under 0x65; the token sits at the same offset.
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
    if (!net.writeAll(fd, greetingFor(net.peerIp(fd)))) return;

    // Accumulate the client's first packet until the GAMELOGON token is readable.
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    while (len < MIN_LOGON_BYTES) {
        const n = net.readSome(fd, buf[len..]);
        if (n == 0) return;
        len += n;
    }
    if (buf[0] != GAMELOGON_ID and buf[0] != GAMELOGON_LEGACY_ID) {
        log.line(tag, "game edge: first byte 0x{x:0>2} != GAMELOGON (0x68), dropping ({d} bytes: {x})", .{ buf[0], len, buf[0..@min(len, 64)] });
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
    const ipz = std.fmt.bufPrintZ(&ipbuf, "{d}.{d}.{d}.{d}", .{
        route.gs_ip[0], route.gs_ip[1], route.gs_ip[2], route.gs_ip[3],
    }) catch return;
    const gs = net.connectTcp(ipz, route.gs_port) catch {
        log.line(tag, "game edge: dial GS {s}:{d} failed", .{ ipz, route.gs_port });
        return;
    };
    defer net.closeSocket(gs);
    if (!net.writeAll(gs, buf[0..len])) return;
    log.line(tag, "game edge: token {d} -> GS {s}:{d} gameid {d}, splicing", .{ token, ipz, route.gs_port, route.gameid });

    // Bidirectional splice: a thread pumps GS→client; this thread pumps client→GS. On
    // either side's EOF the pump shuts BOTH fds down so the partner unblocks and returns.
    var sp = Splice{ .cli = fd, .gs = gs };
    const t = std.Thread.spawn(.{}, pump, .{ &sp, gs, fd }) catch return;
    pump(&sp, fd, gs);
    t.join();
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

test "greetingStripLen: the engine's greeting is dropped, its payload kept" {
    try std.testing.expectEqual(@as(usize, 2), greetingStripLen(&.{ 0xaf, 0x00 }));
    try std.testing.expectEqual(@as(usize, 2), greetingStripLen(&.{ 0xaf, 0x00, 0x01, 0x02 }));
    try std.testing.expectEqual(@as(usize, 0), greetingStripLen(&.{0xaf}));
    try std.testing.expectEqual(@as(usize, 0), greetingStripLen(&.{ 0x01, 0xaf }));
}

const Splice = struct { cli: net.Socket, gs: net.Socket };

fn pump(sp: *Splice, from: net.Socket, to: net.Socket) void {
    var buf: [16384]u8 = undefined;
    // The engine's greeting leads its first output only. A 1.08 engine has none: its stream
    // starts with a frame length, which may happen to be 0xaf, so leave it alone there.
    var first = from == sp.gs and greeting_buf[0] == 0xaf;
    while (true) {
        const n = net.readSome(from, &buf);
        if (n == 0) break;
        var off: usize = 0;
        if (first) {
            first = false;
            off = greetingStripLen(buf[0..n]);
        }
        if (off < n and !net.writeAll(to, buf[off..n])) break;
    }
    net.shutdownSocket(sp.cli);
    net.shutdownSocket(sp.gs);
}
