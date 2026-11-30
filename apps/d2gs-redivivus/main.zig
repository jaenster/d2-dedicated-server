//! The 1.14d game server on Redivivus: the engine is libredivivus_server (the recovered 1.14d
//! QServer and D2Game, built from source for Linux), and this program is its realm.
//!
//! Two threads. The SERVER thread is the library's: `rd_server_run` owns it, and everything this
//! program does to the engine happens there, in a realm callback, in `on_tick`, or in a function
//! handed to `rd_server_post`. The REALM thread is ours: it is the only thread that talks to redis.
//! It publishes this server, takes create/join from `realmd:gsq:<gsid>` and answers on
//! `realmd:gsreply:<seq>`, loads and stores characters, and reports what happened on
//! `realmd:gsev` - the same contract apps/d2gs and apps/d2gs-native meet, so a fleet can mix them.
//!
//! The callbacks never wait on the network. What they learn goes into one ordered queue
//! (`tables.Ring`) and the realm thread carries it to the store, in the order the engine produced
//! it; what the realm thread decides comes back through the library's [any thread] calls
//! (`rd_character_deliver`, `rd_server_post`).
const std = @import("std");
const rd = @cImport(@cInclude("redivivus/server.h"));
const store = @import("gs_store_posix");
const health = @import("gs_health_posix");
const presence_mod = @import("gs_presence");
const p = @import("realm_proto").protocol;
const tables = @import("tables.zig");
const netaddr = @import("netaddr.zig");

extern "c" fn usleep(usec: c_uint) c_int;
extern "c" fn signal(sig: c_int, handler: ?*const fn (c_int) callconv(.c) void) ?*anyopaque;

// configuration

const Config = struct {
    data_dir: ?[:0]const u8 = null,
    engine_args: ?[:0]const u8 = null,
    max_games: u32 = rd.RD_ENGINE_MAX_GAMES,
    realm: bool = false,
    redis_ip: [4]u8 = .{ 127, 0, 0, 1 },
    redis_port: u16 = 6379,
    public_ip: [4]u8 = .{ 127, 0, 0, 1 },
    public_port: u16 = 4000,
    gsid: u32 = 0,
    /// Where the engine listens for game clients.
    port: u16 = 4000,
    /// Connections the engine takes from one address; negative for no limit. Every client of a
    /// realm arrives through its edge, so from one address, and the engine's own default (1)
    /// drops every second one.
    connections_per_ip: i32 = -1,
    /// How long a played game may stand empty before it is closed. See `tables.Games.due`.
    empty_close_ms: i64 = 0,
    /// How long a game the realm made may wait for its first player.
    unjoined_close_ms: i64 = 30_000,
    log_level: i32 = rd.RD_LOG_INFO,
};

var cfg: Config = .{};

fn env(name: [*:0]const u8) ?[:0]const u8 {
    const v = std.c.getenv(name) orelse return null;
    const s = std.mem.span(v);
    return if (s.len == 0) null else s;
}

fn envInt(comptime T: type, name: [*:0]const u8, default: T) T {
    const s = env(name) orelse return default;
    return std.fmt.parseInt(T, s, 0) catch {
        note("d2gs-redivivus: {s}=\"{s}\" is not a number, using {d}\n", .{ name, s, default });
        return default;
    };
}

fn configure() bool {
    cfg.data_dir = env("D2_MPQ_DIR");
    cfg.engine_args = env("D2GS_ENGINE_ARGS");
    cfg.max_games = @min(@max(envInt(u32, "D2GS_MAX_GAMES", rd.RD_ENGINE_MAX_GAMES), 1), rd.RD_ENGINE_MAX_GAMES);
    cfg.empty_close_ms = envInt(i64, "D2GS_EMPTY_CLOSE_MS", cfg.empty_close_ms);
    cfg.unjoined_close_ms = envInt(i64, "D2GS_UNJOINED_CLOSE_MS", cfg.unjoined_close_ms);
    cfg.log_level = envInt(i32, "D2GS_LOG_LEVEL", cfg.log_level);

    cfg.port = envInt(u16, "D2GS_PORT", cfg.port);
    cfg.connections_per_ip = envInt(i32, "D2GS_CONNECTIONS_PER_IP", cfg.connections_per_ip);
    var default_addr: [32]u8 = undefined;
    const advertised = env("D2GS_GS_ADDR") orelse
        (std.fmt.bufPrint(&default_addr, "127.0.0.1:{d}", .{cfg.port}) catch unreachable);
    if (!parseRetrying("D2GS_GS_ADDR", advertised, &cfg.public_ip, &cfg.public_port)) return false;
    if (cfg.public_port != cfg.port) {
        // The advertised address only changes what the realm tells clients. A mismatch reads as
        // "the join was accepted and then nothing arrived", so say it at boot rather than let it be
        // found that way.
        note("d2gs-redivivus: advertising port {d}, but the engine listens on {d} - map {d} to {d} outside this process\n", .{ cfg.public_port, cfg.port, cfg.public_port, cfg.port });
    }

    if (env("D2GS_REDIS_ADDR")) |a| {
        if (!parseRetrying("D2GS_REDIS_ADDR", a, &cfg.redis_ip, &cfg.redis_port)) return false;
        cfg.realm = true;
    }
    cfg.gsid = identity();
    return true;
}

/// `host:port`, retried for a while when the name does not resolve yet: in compose and in a
/// cluster this container's own Service name can come up a moment after the container does.
fn parseRetrying(what: []const u8, text: []const u8, ip: *[4]u8, port: *u16) bool {
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        netaddr.parse(text, ip, port) catch |e| {
            if (e == error.NotResolved and tries < 30) {
                _ = usleep(1_000_000);
                continue;
            }
            note("d2gs-redivivus: {s}=\"{s}\" is not a reachable host:port ({s})\n", .{ what, text, @errorName(e) });
            return false;
        };
        return true;
    }
}

/// One id per server in the fleet: D2GS_GSID, or FNV-1a over the host name and the advertised port,
/// which is how the wine server derives it, so two servers on one host do not collide.
fn identity() u32 {
    if (env("D2GS_GSID")) |s| {
        if (std.fmt.parseInt(u32, s, 0)) |v| return v else |_| {}
    }
    var name: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = std.posix.gethostname(&name) catch name[0..0];
    var h: u32 = 2166136261;
    for (host) |c| h = (h ^ c) *% 16777619;
    var port_le: [2]u8 = undefined;
    std.mem.writeInt(u16, &port_le, cfg.public_port, .little);
    for (port_le) |c| h = (h ^ c) *% 16777619;
    return h;
}

// shared state

/// Guards `games`, `joins` and `presence`, which both threads touch. Held across table updates
/// only - never across a store round trip or an engine call, so neither thread can make the other
/// wait on the network or on a game.
const Lock = struct {
    v: std.atomic.Value(bool) = .init(false),
    fn acquire(l: *Lock) void {
        while (l.v.swap(true, .acquire)) _ = usleep(50);
    }
    fn release(l: *Lock) void {
        l.v.store(false, .release);
    }
};

var lock: Lock = .{};
var games: tables.Games = .{};
var joins: tables.Joins = .{};
var presence: presence_mod.Table = .{};
var ring: tables.Ring(64) = .{};

var server: ?*rd.rd_server = null;
var live_games = std.atomic.Value(u32).init(0);
var publish_now = std.atomic.Value(bool).init(true);
var stopping = std.atomic.Value(bool).init(false);
var event_seq = std.atomic.Value(u32).init(0);

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) *% 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// Unbuffered on purpose: a line that matters is the one before a halt, and a buffer loses it.
fn note(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = std.c.write(2, s.ptr, s.len);
}

fn rs(rc: rd.rd_result) []const u8 {
    return span(rd.rd_result_string(rc));
}

fn span(s: [*c]const u8) []const u8 {
    return if (s == null) "" else std.mem.span(@as([*:0]const u8, @ptrCast(s)));
}

// the queue to the realm thread

/// A slot in the ring, waited for if it is full. The wait is the realm thread moving what it holds
/// into the store; it only lasts while the store is unreachable, and dropping a save instead is the
/// one outcome worse than a game that stalls until the store is back.
fn reserve() *tables.Work {
    var warned = false;
    while (true) {
        if (ring.reserve()) |w| return w;
        if (!warned) {
            warned = true;
            note("d2gs-redivivus: the realm queue is full (store unreachable?) - the engine waits\n", .{});
        }
        _ = usleep(1000);
    }
}

fn header(t: p.Type, size: usize) p.Header {
    return p.header(t, @intCast(size), event_seq.fetchAdd(1, .monotonic) +% 1);
}

fn emit(bytes: []const u8) void {
    if (!cfg.realm) return;
    const w = reserve();
    w.* = .{ .kind = .event, .len = @intCast(bytes.len) };
    @memcpy(w.data[0..bytes.len], bytes);
    ring.commit();
}

const info_max = @sizeOf(p.UpdateGameInfo) + tables.char_max + tables.account_max;

/// UPDATEGAMEINFO: the fixed part, then the character and the account as cstrs - what
/// `apps/d2gs/realmclient/d2cs.zig` sends, so realmd's roster and seat leases read it the same.
fn gameInfo(buf: *[info_max]u8, flag: u32, gid: u32, players: u32, level: u32, class: u32, char: []const u8, acct: []const u8) []const u8 {
    var r = std.mem.zeroes(p.UpdateGameInfo);
    r.flag = flag;
    r.gameid = gid;
    r.players = players;
    r.charlevel = level;
    r.charclass = class;
    var total: usize = @sizeOf(p.UpdateGameInfo);
    const cn: usize = @min(char.len, tables.char_max - 1);
    @memcpy(buf[total..][0..cn], char[0..cn]);
    buf[total + cn] = 0;
    total += cn + 1;
    const an: usize = @min(acct.len, tables.account_max - 1);
    @memcpy(buf[total..][0..an], acct[0..an]);
    buf[total + an] = 0;
    total += an + 1;
    r.h = header(.updategameinfo, total);
    @memcpy(buf[0..@sizeOf(p.UpdateGameInfo)], std.mem.asBytes(&r));
    return buf[0..total];
}

fn emitGameInfo(flag: u32, gid: u32, players: u32, level: u32, class: u32, char: []const u8, acct: []const u8) void {
    var buf: [info_max]u8 = undefined;
    emit(gameInfo(&buf, flag, gid, players, level, class, char, acct));
}

fn emitCloseGame(gid: u32) void {
    var c = std.mem.zeroes(p.CloseGame);
    c.h = header(.closegame, @sizeOf(p.CloseGame));
    c.gameid = gid;
    emit(std.mem.asBytes(&c));
}

// realm callbacks (server thread)

fn validateJoin(_: ?*anyopaque, req: [*c]const rd.rd_join_request, grant: [*c]rd.rd_join_grant) callconv(.c) i32 {
    const gid = req.*.game_id;
    const char = span(req.*.char_name);
    var acct: tables.AccountName = .{};
    const verdict: enum { ok, no_game, no_join } = blk: {
        lock.acquire();
        defer lock.release();
        if (games.get(gid) == null) break :blk .no_game;
        if (!joins.take(gid, char, nowMs(), &acct)) break :blk .no_join;
        games.admitted(gid);
        break :blk .ok;
    };
    switch (verdict) {
        .ok => {
            @memcpy(grant.*.account_name[0..acct.len], acct.slice());
            note("d2gs-redivivus: join game {d} \"{s}\" admitted (account {s})\n", .{ gid, char, acct.slice() });
            return 1;
        },
        .no_game => note("d2gs-redivivus: join game {d} \"{s}\" refused - no such game here\n", .{ gid, char }),
        .no_join => note("d2gs-redivivus: join game {d} \"{s}\" refused - the realm authorised no such join\n", .{ gid, char }),
    }
    return 0;
}

/// A save read at the realm's JOINGAMEREQ, kept for the load that follows it. Answering the load
/// from here, inside the callback, leaves the engine no window between asking and getting: a
/// second client's game logon landing while a load is outstanding was dropping both clients.
const Prefetch = struct {
    used: bool = false,
    char: tables.CharName = .{},
    account: tables.AccountName = .{},
    ver: u64 = 0,
    at_ms: i64 = 0,
    len: u32 = 0,
    data: [tables.save_max]u8 = undefined,
};
var prefetched: [16]Prefetch = @splat(.{});

/// Realm thread, under `lock`.
fn keepPrefetch(char: []const u8, acct: []const u8, bytes: []const u8, ver: u64) void {
    const now = nowMs();
    var slot: *Prefetch = &prefetched[0];
    for (&prefetched) |*e| {
        if (e.used and std.ascii.eqlIgnoreCase(e.char.slice(), char) and std.mem.eql(u8, e.account.slice(), acct)) {
            slot = e;
            break;
        }
        if (!e.used or now - e.at_ms > tables.join_ttl_ms) slot = e;
    }
    slot.* = .{ .used = true, .ver = ver, .at_ms = now, .len = @intCast(bytes.len) };
    if (!slot.char.set(char) or !slot.account.set(acct)) {
        slot.used = false;
        return;
    }
    @memcpy(slot.data[0..bytes.len], bytes);
}

fn loadCharacter(_: ?*anyopaque, req: [*c]const rd.rd_character_request) callconv(.c) void {
    if (!cfg.realm) {
        _ = rd.rd_character_refuse(server, req.*.request_id);
        return;
    }
    const char = span(req.*.char_name);
    const acct = span(req.*.account_name);
    var ver: ?u64 = null;
    {
        lock.acquire();
        defer lock.release();
        for (&prefetched) |*e| {
            if (!e.used or !std.ascii.eqlIgnoreCase(e.char.slice(), char) or !std.mem.eql(u8, e.account.slice(), acct)) continue;
            e.used = false;
            if (nowMs() - e.at_ms > tables.join_ttl_ms) break;
            const rc = rd.rd_character_deliver(server, req.*.request_id, &e.data, e.len);
            note("d2gs-redivivus: loaded {s}/{s} ({d} bytes, v{d}) -> {s}\n", .{ acct, char, e.len, e.ver, rs(rc) });
            ver = e.ver;
            break;
        }
    }
    const w = reserve();
    w.* = .{ .kind = if (ver != null) .loaded else .load, .request_id = ver orelse req.*.request_id, .game = req.*.game_id };
    if (!w.char.set(char) or !w.account.set(acct)) {
        if (ver == null) _ = rd.rd_character_refuse(server, req.*.request_id);
        return; // not committed: the slot is handed out again
    }
    ring.commit();
}

fn saveCharacter(_: ?*anyopaque, save: [*c]const rd.rd_character_save) callconv(.c) void {
    const s = save.*;
    const char = span(s.char_name);
    const acct = span(s.account_name);
    if (s.size == 0 or s.size > tables.save_max or acct.len == 0) {
        note("d2gs-redivivus: save of \"{s}\" ({d} bytes, account \"{s}\") cannot be stored - DROPPED\n", .{ char, s.size, acct });
        return;
    }
    if (!cfg.realm) return;
    const w = reserve();
    w.* = .{ .kind = .save, .game = s.game_id, .len = s.size };
    if (!w.char.set(char) or !w.account.set(acct)) {
        note("d2gs-redivivus: save of \"{s}\" has a name that does not fit - DROPPED\n", .{char});
        return;
    }
    @memcpy(w.data[0..s.size], s.data[0..s.size]);
    ring.commit();
}

fn releaseCharacter(_: ?*anyopaque, gid: rd.rd_game_id, char_name: [*c]const u8, account_name: [*c]const u8) callconv(.c) void {
    const players = blk: {
        lock.acquire();
        defer lock.release();
        games.abandoned(gid, nowMs());
        break :blk presence.countIn(gid);
    };
    note("d2gs-redivivus: join game {d} \"{s}\" failed after it was admitted\n", .{ gid, span(char_name) });
    emitGameInfo(p.GAMEINFO_LEAVE, gid, players, 0, 0, span(char_name), span(account_name));
}

fn onPlayerEnter(_: ?*anyopaque, info: [*c]const rd.rd_player_info) callconv(.c) void {
    const i = info.*;
    const char = span(i.char_name);
    const acct = span(i.account_name);
    const players = blk: {
        lock.acquire();
        defer lock.release();
        _ = games.entered(i.game_id);
        presence.enter(i.game_id, acct, char, i.char_level, i.char_class);
        rememberHome(char, i.game_id);
        break :blk presence.countIn(i.game_id);
    };
    note("d2gs-redivivus: game {d} + \"{s}\" (level {d}), {d} in it\n", .{ i.game_id, char, i.char_level, players });
    emitGameInfo(p.GAMEINFO_ENTER, i.game_id, players, i.char_level, i.char_class, char, acct);
}

fn onPlayerLeave(_: ?*anyopaque, info: [*c]const rd.rd_player_info) callconv(.c) void {
    const i = info.*;
    const char = span(i.char_name);
    const acct = span(i.account_name);
    const players = blk: {
        lock.acquire();
        defer lock.release();
        const before = presence.countIn(i.game_id);
        presence.leave(i.game_id, char);
        const after = presence.countIn(i.game_id);
        // One the engine never reported entering left while loading: it was incoming, not playing.
        if (after < before) _ = games.left(i.game_id, nowMs()) else games.abandoned(i.game_id, nowMs());
        break :blk after;
    };
    // An emptied game is capacity the realm can use again; say so now, not at the next heartbeat.
    if (players == 0) publish_now.store(true, .release);
    note("d2gs-redivivus: game {d} - \"{s}\", {d} left in it\n", .{ i.game_id, char, players });
    emitGameInfo(p.GAMEINFO_LEAVE, i.game_id, players, i.char_level, i.char_class, char, acct);
}

fn onPlayerUpdate(_: ?*anyopaque, info: [*c]const rd.rd_player_info) callconv(.c) void {
    const i = info.*;
    const char = span(i.char_name);
    const acct = span(i.account_name);
    const players = blk: {
        lock.acquire();
        defer lock.release();
        presence.enter(i.game_id, acct, char, i.char_level, i.char_class);
        break :blk presence.countIn(i.game_id);
    };
    // PRESENT, not ENTER: the player is already seated, and the realm takes the level from it.
    emitGameInfo(p.GAMEINFO_PRESENT, i.game_id, players, i.char_level, i.char_class, char, acct);
}

fn onGameClose(_: ?*anyopaque, closed: [*c]const rd.rd_game_closed) callconv(.c) void {
    const gid = closed.*.game_id;
    const left = blk: {
        lock.acquire();
        defer lock.release();
        _ = games.remove(gid);
        presence.dropGame(gid);
        break :blk games.count();
    };
    live_games.store(left, .release);
    publish_now.store(true, .release);
    note("d2gs-redivivus: game {d} closed after {d}s, {d} player(s) over its life; {d} game(s) left\n", .{ gid, closed.*.seconds, closed.*.players_spawned, left });
    emitCloseGame(gid);
}

var last_sweep_ms: i64 = 0;

fn onTick(_: ?*anyopaque) callconv(.c) i32 {
    health.tick();
    const now = nowMs();
    if (now - last_sweep_ms < 50) return 0;
    last_sweep_ms = now;
    var ids: [tables.Games.capacity]u32 = undefined;
    const n = blk: {
        lock.acquire();
        defer lock.release();
        break :blk games.due(now, cfg.empty_close_ms, cfg.unjoined_close_ms, &joins, &ids);
    };
    // Outside the lock: closing calls straight back into on_player_leave and on_game_close.
    for (ids[0..n]) |gid| {
        const rc = rd.rd_game_close(server, gid);
        note("d2gs-redivivus: closing game {d} ({s})\n", .{ gid, if (rc == rd.RD_OK) "empty" else rs(rc) });
        if (rc == rd.RD_ERR_NOT_FOUND) {
            // Gone already without telling us; make the record agree.
            lock.acquire();
            _ = games.remove(gid);
            const left = games.count();
            lock.release();
            live_games.store(left, .release);
            emitCloseGame(gid);
        }
    }
    return 0;
}

fn onLog(_: ?*anyopaque, level: i32, message: [*c]const u8) callconv(.c) void {
    if (level > cfg.log_level) return;
    const tag = switch (level) {
        rd.RD_LOG_ERROR => "error",
        rd.RD_LOG_WARN => "warn",
        rd.RD_LOG_INFO => "info",
        else => "debug",
    };
    note("rd[{s}]: {s}\n", .{ tag, span(message) });
}

// creating a game: the realm thread asks, the server thread does it

const Create = struct {
    const idle = 0;
    const posted = 1;
    const running = 2;
    const done = 3;
    const abandoned = 4;

    state: std.atomic.Value(u8) = .init(idle),
    name: [rd.RD_GAME_NAME_MAX]u8 = @splat(0),
    password: [rd.RD_GAME_PASSWORD_MAX]u8 = @splat(0),
    description: [rd.RD_GAME_DESC_MAX]u8 = @splat(0),
    difficulty: u32 = 0,
    expansion: u32 = 0,
    hardcore: u32 = 0,
    ladder: u32 = 0,
    result: rd.rd_result = rd.RD_ERR_ENGINE,
    game_id: u32 = 0,
};

var create: Create = .{};

fn createOnServer(_: ?*anyopaque) callconv(.c) void {
    // Given up on by the realm thread before this ran: nobody is waiting for the game.
    if (create.state.cmpxchgStrong(Create.posted, Create.running, .acq_rel, .acquire) != null) {
        create.state.store(Create.idle, .release);
        return;
    }
    var gp = std.mem.zeroes(rd.rd_game_params);
    gp.name = &create.name;
    gp.password = &create.password;
    gp.description = &create.description;
    gp.difficulty = create.difficulty;
    gp.expansion = create.expansion;
    gp.hardcore = create.hardcore;
    gp.ladder = create.ladder;
    var id: rd.rd_game_id = 0;
    const rc = rd.rd_game_create(server, &gp, &id);
    if (rc == rd.RD_OK) {
        lock.acquire();
        _ = games.add(id, cstr(&create.name), nowMs());
        live_games.store(games.count(), .release);
        lock.release();
        publish_now.store(true, .release);
    }
    create.result = rc;
    create.game_id = id;
    create.state.store(Create.done, .release);
}

fn cstr(buf: []const u8) []const u8 {
    return buf[0 .. std.mem.indexOfScalar(u8, buf, 0) orelse buf.len];
}

fn copyz(dst: []u8, src: []const u8) void {
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
    @memset(dst[n..], 0);
}

// the realm thread

const reply_ttl_s: u32 = 30;
const heartbeat_ttl_s: u32 = 90;
const heartbeat_every_ms: i64 = 3000;
const event_cap: u32 = 4096;
const event_ttl_s: u32 = 3600;

var versions: tables.Versions = .{};
var last_heartbeat_ms: i64 = 0;

fn publish() void {
    const live = live_games.load(.acquire);
    // A game on its way out (empty, or asked to close) is a slot the realm may already hand out:
    // a create that lands on it waits for the close (`create_wait_ms`). Counting it as taken made
    // a seven-game server refuse every second round, because the realm stops sending creates to a
    // server whose load reaches its capacity.
    const leaving = closingGames();
    const load = live -| leaving;
    health.published = store.putHeartbeat(cfg.gsid, cfg.public_ip, cfg.public_port, cfg.max_games, load, load >= cfg.max_games, heartbeat_ttl_s, "v=1.14d");
    health.games_live = live;
    last_heartbeat_ms = nowMs();
}

/// A server that just started hosts nothing, so the realm drops whatever still names it.
fn announceBoot() void {
    var ai = std.mem.zeroes(p.AddrInfo);
    ai.h = header(.addrinfo, @sizeOf(p.AddrInfo));
    ai.maxgame = cfg.max_games;
    ai.gsid = cfg.gsid;
    ai.ip = cfg.public_ip;
    ai.port = cfg.public_port;
    _ = store.pushEvent(std.mem.asBytes(&ai), event_cap, event_ttl_s);
}

fn realmThread() void {
    var announced = false;
    var complained = false;
    var stop_deadline: i64 = 0;
    while (true) {
        if (stopping.load(.acquire)) {
            if (stop_deadline == 0) stop_deadline = nowMs() + 15_000;
            if (ring.len() == 0 or nowMs() > stop_deadline) break;
        }
        if (!store.ping()) {
            if (!complained) {
                complained = true;
                note("d2gs-redivivus: cannot reach the realm store - retrying\n", .{});
            }
            _ = usleep(1_000_000);
            continue;
        }
        if (complained) note("d2gs-redivivus: realm store reachable again\n", .{});
        complained = false;
        if (!announced) {
            announceBoot();
            announced = true;
            publish();
            note("d2gs-redivivus: published to the realm store gsid=0x{x} {d}.{d}.{d}.{d}:{d} maxgame={d}\n", .{
                cfg.gsid, cfg.public_ip[0], cfg.public_ip[1], cfg.public_ip[2], cfg.public_ip[3], cfg.public_port, cfg.max_games,
            });
        }
        if (publish_now.swap(false, .acq_rel) or nowMs() - last_heartbeat_ms >= heartbeat_every_ms) publish();

        if (!stopping.load(.acquire)) {
            var drained: usize = 0;
            while (drained < 8) : (drained += 1) {
                var buf: [1024]u8 = undefined;
                const n = store.popRequest(cfg.gsid, &buf);
                if (n < p.HEADER_LEN) break;
                const size = std.mem.readInt(u16, buf[0..2], .little);
                const typ = std.mem.readInt(u16, buf[2..4], .little);
                const seq = std.mem.readInt(u32, buf[4..8], .little);
                if (size > n or size < p.HEADER_LEN) continue;
                switch (typ) {
                    @intFromEnum(p.Type.creategame) => onCreateGame(seq, buf[p.HEADER_LEN..size]),
                    @intFromEnum(p.Type.joingame) => onJoinGame(seq, buf[p.HEADER_LEN..size]),
                    else => {},
                }
            }
        }

        drainRing();
        repeatPresence();
        _ = usleep(20_000);
    }
}

/// Carry what the engine produced to the store, in order. An item the store did not take stays at
/// the head and is retried on the next pass, so nothing behind it overtakes it.
fn drainRing() void {
    while (ring.peek()) |w| {
        const ok = switch (w.kind) {
            .event => store.pushEvent(w.bytes(), event_cap, event_ttl_s),
            .load => loadOne(w),
            .loaded => blk: {
                versions.set(w.account.slice(), w.char.slice(), w.request_id);
                break :blk true;
            },
            .save => saveOne(w),
        };
        if (!ok) return;
        ring.pop();
    }
}

fn loadOne(w: *tables.Work) bool {
    var buf: [tables.save_max]u8 = undefined;
    const acct = w.account.slice();
    const char = w.char.slice();
    const got = store.getCharVersioned(acct, char, &buf);
    if (got.len == 0) {
        // Absent and unreachable read the same from here; only a store that still answers makes
        // it "no such character".
        if (!store.ping()) return false;
        note("d2gs-redivivus: no character {s}/{s} in the store - refused\n", .{ acct, char });
        _ = rd.rd_character_refuse(server, w.request_id);
        return true;
    }
    versions.set(acct, char, got.ver);
    const rc = rd.rd_character_deliver(server, w.request_id, &buf, @intCast(got.len));
    note("d2gs-redivivus: loaded {s}/{s} ({d} bytes, v{d}) -> {s}\n", .{ acct, char, got.len, got.ver, rs(rc) });
    return true;
}

fn saveOne(w: *tables.Work) bool {
    const acct = w.account.slice();
    const char = w.char.slice();
    const expect = versions.get(acct, char);
    // Fenced against the version these bytes' session was loaded at: the store takes them only if
    // nothing has written the character since, so a session that outlived a newer save made
    // somewhere else cannot roll that save back.
    switch (store.putCharFenced(acct, char, w.bytes(), expect)) {
        .stored => |ver| {
            versions.set(acct, char, ver);
            note("d2gs-redivivus: saved {s}/{s} ({d} bytes, v{d})\n", .{ acct, char, w.len, ver });
        },
        .stale => |cur| note("d2gs-redivivus: save REFUSED as stale for {s}/{s} - store at v{d}, ours v{d}\n", .{ acct, char, cur, expect }),
        .unavailable => {
            note("d2gs-redivivus: save DEFERRED for {s}/{s} - the store did not answer, will retry\n", .{ acct, char });
            return false;
        },
    }
    return true;
}

/// Say again who is in the games, so the realm keeps their seats and lets go of the ones this
/// server stopped naming. Same cadence and shape as the wine server.
fn repeatPresence() void {
    var items: [presence_mod.capacity]presence_mod.Entry = undefined;
    var counts: [presence_mod.capacity]u32 = undefined;
    var n: usize = 0;
    {
        lock.acquire();
        defer lock.release();
        if (!presence.due(@intCast(nowMs()))) return;
        for (&presence.items) |*e| {
            if (!e.used) continue;
            items[n] = e.*;
            counts[n] = presence.countIn(e.gameid);
            n += 1;
        }
    }
    // Straight to the store: this thread is the ring's consumer and would only be queueing to
    // itself.
    var buf: [info_max]u8 = undefined;
    for (items[0..n], counts[0..n]) |*e, c| {
        _ = store.pushEvent(gameInfo(&buf, p.GAMEINFO_PRESENT, e.gameid, c, e.level, e.class, e.charName(), e.accountName()), event_cap, event_ttl_s);
    }
}

/// One `rd_game_create` on the server thread, waited for. Null when the server thread did not take
/// it in time - a pass of its loop is 10-40 ms, so five seconds is a server that is not running.
fn createOnce() ?rd.rd_result {
    // Still abandoned from a create the server thread never got to: it is stalled, not slow.
    if (create.state.load(.acquire) != Create.idle) return null;
    create.result = rd.RD_ERR_ENGINE;
    create.game_id = 0;
    create.state.store(Create.posted, .release);
    if (rd.rd_server_post(server, createOnServer, null) != rd.RD_OK) {
        create.state.store(Create.idle, .release);
        return null;
    }
    const t0 = nowMs();
    while (nowMs() - t0 < 5000 and create.state.load(.acquire) != Create.done) _ = usleep(2000);
    if (create.state.cmpxchgStrong(Create.posted, Create.abandoned, .acq_rel, .acquire) == null) return null;
    // Running or done: a create in progress is waited for, never left half-answered.
    while (create.state.load(.acquire) == Create.running) _ = usleep(1000);
    const rc = create.result;
    create.state.store(Create.idle, .release);
    return rc;
}

/// How long a create waits for a slot that a finished game is about to give back, rather than
/// refuse a realm that was just told this server had room. Covers the empty-game close and one
/// sweep of it.
const create_wait_ms: i64 = 4000;

/// CREATEGAMEREQ: ladder, expansion, difficulty, hardcore bytes, then name, password and
/// description cstrs.
fn onCreateGame(seq: u32, body: []const u8) void {
    var result: u32 = p.CREATE_FAILED;
    var gid: u32 = 0;
    var name: []const u8 = "";
    const t0 = nowMs();
    if (body.len >= 5) {
        var off: usize = 4;
        name = p.readCStr(body, &off);
        const pass = p.readCStr(body, &off);
        const desc = p.readCStr(body, &off);
        copyz(&create.name, name);
        copyz(&create.password, pass);
        copyz(&create.description, desc);
        create.ladder = @intFromBool(body[0] != 0);
        create.expansion = @intFromBool(body[1] != 0);
        create.difficulty = @min(body[2], 2);
        create.hardcore = @intFromBool(body[3] != 0);
        while (true) {
            const rc = createOnce() orelse {
                note("d2gs-redivivus: CREATEGAME \"{s}\" - the server thread never took it\n", .{name});
                break;
            };
            if (rc == rd.RD_ERR_FULL and nowMs() - t0 < create_wait_ms and closingGames() > 0) {
                _ = usleep(50_000);
                // This thread is the only one that publishes; while it waits here the realm must
                // still learn about slots that came free, or the creates behind this one are
                // turned away as "fleet is full".
                if (publish_now.swap(false, .acq_rel)) publish();
                continue;
            }
            result = switch (rc) {
                rd.RD_OK => p.CREATE_OK,
                rd.RD_ERR_NAME_TAKEN => p.CREATE_NAME_TAKEN,
                rd.RD_ERR_FULL => p.CREATE_SERVER_FULL,
                else => p.CREATE_FAILED,
            };
            if (rc == rd.RD_OK) gid = create.game_id else note("d2gs-redivivus: CREATEGAME \"{s}\" refused by the engine: {s}\n", .{ name, rs(rc) });
            break;
        }
    }
    var r = std.mem.zeroes(p.CreateGameReply);
    r.h = p.header(.creategame, @sizeOf(p.CreateGameReply), seq); // keyed by the request's seq
    r.result = result;
    r.gameid = gid;
    _ = store.putReply(seq, std.mem.asBytes(&r), reply_ttl_s);
    if (result == p.CREATE_OK) publish();
    note("d2gs-redivivus: CREATEGAME \"{s}\" -> result={d} gameid={d} ({d}ms)\n", .{ name, result, gid, nowMs() - t0 });
}

/// Games on their way out: empty, or already asked to close. A full server with one of these is
/// a server about to have room.
fn closingGames() u32 {
    lock.acquire();
    defer lock.release();
    var n: u32 = 0;
    for (&games.items) |*g| {
        if (g.id != 0 and (g.closing or (g.players == 0 and g.incoming == 0 and g.ever_entered))) n += 1;
    }
    return n;
}

/// The game each character last entered here. A character's old game outlives its leave by up to
/// `empty_close_ms` plus a sweep, and a game logon for the same character that lands inside that
/// window is dropped by the engine before it reaches `validate_join` - the client sees a closed
/// socket and the realm a join that never arrived. Guarded by `lock`.
const Home = struct { char: tables.CharName = .{}, game: u32 = 0 };
var homes: [64]Home = @splat(.{});
var next_home: usize = 0;

fn rememberHome(char: []const u8, gid: u32) void {
    for (&homes) |*h| if (std.ascii.eqlIgnoreCase(h.char.slice(), char)) {
        h.game = gid;
        return;
    };
    const h = &homes[next_home % homes.len];
    next_home += 1;
    h.* = .{ .game = gid };
    _ = h.char.set(char);
}

fn homeOf(char: []const u8) u32 {
    for (&homes) |*h| if (h.game != 0 and std.ascii.eqlIgnoreCase(h.char.slice(), char)) return h.game;
    return 0;
}

var close_req = std.atomic.Value(u32).init(0);

fn closeOnServer(_: ?*anyopaque) callconv(.c) void {
    const gid = close_req.swap(0, .acq_rel);
    if (gid == 0) return;
    const empty = blk: {
        lock.acquire();
        defer lock.release();
        const g = games.get(gid) orelse break :blk false;
        if (g.players != 0 or g.incoming != 0 or g.closing) break :blk false;
        g.closing = true;
        break :blk true;
    };
    if (empty) note("d2gs-redivivus: closing game {d} ({s}) for its last player's next join\n", .{ gid, rs(rd.rd_game_close(server, gid)) });
}

/// Before the realm is told a character may join `gid`, make sure the empty game it just left here
/// is gone. Waits at most two seconds; a game somebody else is still in is left alone.
fn clearHome(char: []const u8, gid: u32) void {
    const home = blk: {
        lock.acquire();
        defer lock.release();
        const h = homeOf(char);
        const g = games.get(h) orelse break :blk 0;
        if (h == gid or g.players != 0 or g.incoming != 0) break :blk 0;
        break :blk h;
    };
    if (home == 0) return;
    close_req.store(home, .release);
    if (rd.rd_server_post(server, closeOnServer, null) != rd.RD_OK) return;
    const t0 = nowMs();
    while (nowMs() - t0 < 2000) : (_ = usleep(10_000)) {
        lock.acquire();
        const gone = games.get(home) == null;
        lock.release();
        if (gone) return;
    }
}

/// JOINGAMEREQ: gameid, token, charname, account, guild. The only place this server is told which
/// account a character belongs to; `validate_join` admits the client's game logon against it.
fn onJoinGame(seq: u32, body: []const u8) void {
    const gid = if (body.len >= 4) std.mem.readInt(u32, body[0..4], .little) else 0;
    var off: usize = 8;
    const char = if (body.len >= 8) p.readCStr(body, &off) else "";
    const acct = if (body.len >= 8) p.readCStr(body, &off) else "";

    const known = blk: {
        lock.acquire();
        defer lock.release();
        break :blk games.get(gid) != null;
    };
    // Refused here rather than at the load: a join admitted for a character the store does not have
    // ends at the loading screen, which the player reads as a broken server.
    var probe: [tables.save_max]u8 = undefined;
    const got: store.Loaded = if (known and char.len > 0 and acct.len > 0) store.getCharVersioned(acct, char, &probe) else .{ .len = 0, .ver = 0 };
    const exists = got.len > 0;
    if (exists) clearHome(char, gid);
    const authorised = exists and blk: {
        lock.acquire();
        defer lock.release();
        if (!joins.add(gid, char, acct, nowMs())) break :blk false;
        keepPrefetch(char, acct, probe[0..got.len], got.ver);
        break :blk true;
    };
    var r = std.mem.zeroes(p.JoinGameReply);
    r.h = p.header(.joingame, @sizeOf(p.JoinGameReply), seq);
    r.result = if (authorised) 0 else 1;
    r.gameid = gid;
    _ = store.putReply(seq, std.mem.asBytes(&r), reply_ttl_s);
    note("d2gs-redivivus: JOINGAMEREQ gameid={d} {s}/{s} known={} stored={} -> {s}\n", .{
        gid, acct, char, known, exists, if (authorised) "ok" else "refused",
    });
}

// lifecycle

fn onSignal(_: c_int) callconv(.c) void {
    if (server) |s| rd.rd_server_request_stop(s);
}

pub fn main() u8 {
    if (!configure()) return 2;
    // A library older than the header ignores the fields it does not know, and without the raw
    // stream and the per-address limit no client of the realm gets in. Refuse it at boot.
    const needed = @offsetOf(rd.rd_server_config, "raw_stream") + @sizeOf(u32);
    if (rd.rd_server_config_size() < needed) {
        note("d2gs-redivivus: libredivivus_server is too old (config {d} bytes, needs {d}: listen_port, connections_per_ip, raw_stream)\n", .{ rd.rd_server_config_size(), needed });
        return 2;
    }
    if (rd.rd_server_api_version() != rd.RD_SERVER_API_VERSION) {
        note("d2gs-redivivus: libredivivus_server speaks API {d}, this program {d}\n", .{ rd.rd_server_api_version(), rd.RD_SERVER_API_VERSION });
        return 2;
    }

    var config: rd.rd_server_config = undefined;
    rd.rd_server_config_init(&config);
    config.data_dir = if (cfg.data_dir) |d| d.ptr else null;
    config.engine_args = if (cfg.engine_args) |a| a.ptr else null;
    config.max_games = cfg.max_games;
    config.log = onLog;
    config.listen_port = cfg.port;
    config.connections_per_ip = cfg.connections_per_ip;
    // The realm's edge greets the client with 0xAF00 itself and splices the stream through
    // unframed, as every server in this fleet sends it.
    config.raw_stream = 1;

    var realm = std.mem.zeroes(rd.rd_realm_callbacks);
    realm.validate_join = validateJoin;
    realm.load_character = loadCharacter;
    realm.save_character = saveCharacter;
    realm.release_character = releaseCharacter;
    realm.on_player_enter = onPlayerEnter;
    realm.on_player_leave = onPlayerLeave;
    realm.on_player_update = onPlayerUpdate;
    realm.on_game_close = onGameClose;
    realm.on_tick = onTick;

    var s: ?*rd.rd_server = null;
    const rc = rd.rd_server_create(&config, &realm, &s);
    if (rc != rd.RD_OK) {
        note("d2gs-redivivus: rd_server_create: {s}\n", .{rs(rc)});
        return 1;
    }
    server = s;
    defer rd.rd_server_destroy(s);
    _ = signal(2, onSignal); // SIGINT
    _ = signal(15, onSignal); // SIGTERM

    health.gsid = cfg.gsid;
    health.games_max = cfg.max_games;
    health.start();

    var realm_thread: ?std.Thread = null;
    if (cfg.realm) {
        store.configure(cfg.redis_ip, cfg.redis_port);
        realm_thread = std.Thread.spawn(.{}, realmThread, .{}) catch |e| {
            note("d2gs-redivivus: realm thread: {s}\n", .{@errorName(e)});
            return 1;
        };
    } else {
        note("d2gs-redivivus: no realm (set D2GS_REDIS_ADDR=host:port to join one) - every join is refused\n", .{});
    }
    note("d2gs-redivivus: engine 1.14d (libredivivus_server API {d}), {d} game(s) max, data {s}\n", .{
        rd.rd_server_api_version(), cfg.max_games, if (cfg.data_dir) |d| d else "(the library's own search)",
    });

    const run = rd.rd_server_run(s);
    note("d2gs-redivivus: server stopped: {s}\n", .{rs(run)});

    // The library saved every player on its way out; those saves are in the ring. Hand them to the
    // store before the record goes, and say we are gone rather than wait out the record's TTL.
    stopping.store(true, .release);
    if (realm_thread) |t| {
        t.join();
        var kb: [64]u8 = undefined;
        var ib: [16]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "realmd:gs:{x}", .{cfg.gsid}) catch "";
        const id = std.fmt.bufPrint(&ib, "{x}", .{cfg.gsid}) catch "";
        _ = store.cmd(&.{ "DEL", key });
        _ = store.cmd(&.{ "SREM", "realmd:gs", id });
        if (ring.len() != 0) note("d2gs-redivivus: {d} item(s) never reached the store\n", .{ring.len()});
    }
    return if (run == rd.RD_OK) 0 else 1;
}

test {
    _ = tables;
    _ = netaddr;
}
