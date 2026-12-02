//! Redis backend: RESP straight over a raw TCP socket, no hiredis, just the libc net helpers.
//! Bulk strings are read BINARY-SAFE (exactly <len> bytes, never newline-scanned) because d2s
//! saves contain NULs and stray \n.
//!
//! A connection is held for a whole command/reply cycle, so one shared connection bought
//! thread-per-peer no concurrency at all — hence a small POOL, whose slot lock must sleep rather
//! than spin (infra lock.zig) since it is held across a round trip. Anything needing N round trips
//! is pipelined into one instead of looping `command`.
//!
//! Lock order: game_index_lock before a pool slot, never the reverse.
//! Keys live under a "realmd:" prefix; chars durable, sessions/games ephemeral with PX TTL and
//! reverse indexes by gameid and by gs.
const std = @import("std");
const net = @import("realm_infra").net;
const Lock = @import("realm_infra").lock.Lock;
const types = @import("realm_infra").types;
const resp = @import("resp");
const log = @import("realm_infra").log;

const Name = types.Name;
const GameRec = types.GameRec;
const Route = types.Route;
const TokenRoute = types.TokenRoute;

const prefix = "realmd:";

// accounts, profiles and guilds (durable)
//
// One 22-byte record per account, the same layout the filesystem backend writes: [0] whether a
// password is set, [1..21] its hash, [21] the admin flag. Sharing the shape means a realm can be
// moved between backends by copying values, and means there is one thing to reason about rather
// than two.
//
// These used to route to the filesystem backend on the argument that they are low-volume and
// simple. That holds until there is more than one instance, at which point "the file on this pod"
// is a different answer per pod.

const account_rec_len = 22;

fn accountKey(buf: []u8, name: []const u8) ?[]const u8 {
    var nb: [64]u8 = undefined;
    const a = sanitize(name, &nb) orelse return null;
    return std.mem.print(buf, prefix ++ "account:{s}", .{a}) catch null;
}

fn readAccount(name: []const u8, out: *[account_rec_len]u8) bool {
    var kb: [128]u8 = undefined;
    const key = accountKey(&kb, name) orelse return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return false;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk false;
            if (v.len < account_rec_len) break :blk false;
            @memcpy(out, v[0..account_rec_len]);
            break :blk true;
        },
        else => false,
    };
}

fn writeAccount(name: []const u8, rec: *const [account_rec_len]u8, only_if_absent: bool) bool {
    var kb: [128]u8 = undefined;
    const key = accountKey(&kb, name) orelse return false;
    var nb: [64]u8 = undefined;
    const a = sanitize(name, &nb) orelse return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    if (only_if_absent) {
        // SET NX decides the winner, so two instances creating the same account cannot both
        // believe they did — which is the whole answer the caller wants.
        const rep = command(s, &r, &.{ "SET", key, rec, "NX" }) orelse return false;
        const won = switch (rep) {
            .status => true,
            .bulk => |b| b != null,
            else => false,
        };
        if (!won) return false;
    } else {
        _ = command(s, &r, &.{ "SET", key, rec }) orelse return false;
    }
    var r2: Reader = undefined;
    _ = command(s, &r2, &.{ "SADD", prefix ++ "accounts", a });
    return true;
}

pub fn createAccount(name: []const u8, pwhash: ?[20]u8) bool {
    var rec: [account_rec_len]u8 = @splat(0);
    if (pwhash) |h| {
        rec[0] = 1;
        @memcpy(rec[1..21], &h);
    }
    return writeAccount(name, &rec, true);
}

pub fn accountExists(name: []const u8) bool {
    var rec: [account_rec_len]u8 = undefined;
    return readAccount(name, &rec);
}

/// Null if there is no such account; false if it exists without a password.
pub fn accountPwHash(name: []const u8, out: *[20]u8) ?bool {
    var rec: [account_rec_len]u8 = undefined;
    if (!readAccount(name, &rec)) return null;
    if (rec[0] == 0) return false;
    @memcpy(out, rec[1..21]);
    return true;
}

pub fn setAccountPassword(name: []const u8, hash: [20]u8) bool {
    var rec: [account_rec_len]u8 = undefined;
    if (!readAccount(name, &rec)) return false;
    rec[0] = 1;
    @memcpy(rec[1..21], &hash);
    return writeAccount(name, &rec, false);
}

pub fn setAdmin(name: []const u8, admin: bool) bool {
    var rec: [account_rec_len]u8 = undefined;
    if (!readAccount(name, &rec)) return false;
    rec[21] = if (admin) 1 else 0;
    return writeAccount(name, &rec, false);
}

pub fn accountIsAdmin(name: []const u8) bool {
    var rec: [account_rec_len]u8 = undefined;
    if (!readAccount(name, &rec)) return false;
    return rec[21] == 1;
}

/// Remove an account. Idempotent — true even if it was already gone.
pub fn deleteAccount(name: []const u8) bool {
    var kb: [128]u8 = undefined;
    const key = accountKey(&kb, name) orelse return false;
    var nb: [64]u8 = undefined;
    const a = sanitize(name, &nb) orelse return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = pipeline(s, &r, &.{
        &.{ "DEL", key },
        &.{ "SREM", prefix ++ "accounts", a },
    });
    return true;
}

pub fn listAccounts(names: [][32]u8) usize {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SMEMBERS", prefix ++ "accounts" }) orelse return 0;
    const count = switch (rep) {
        .array_len => |n| if (n <= 0) return 0 else @as(usize, @intCast(n)),
        else => return 0,
    };
    var filled: usize = 0;
    for (0..count) |_| {
        const er = readReply(&r) orelse break;
        const member = switch (er) {
            .bulk => |b| b orelse continue,
            else => break,
        };
        if (filled >= names.len) continue; // drain the rest
        if (member.len == 0 or member.len >= names[filled].len) continue;
        @memset(&names[filled], 0);
        @memcpy(names[filled][0..member.len], member);
        filled += 1;
    }
    return filled;
}

fn userDataKey(buf: []u8, account: []const u8, key_: []const u8) ?[]const u8 {
    var nb: [64]u8 = undefined;
    const a = sanitize(account, &nb) orelse return null;
    // The key path is the client's ("profile\\sex"), so it is hashed into the field rather than
    // pasted into the key: it carries backslashes, and a key name is not the place for them.
    var h: u64 = 1469598103934665603;
    for (key_) |c| {
        h ^= c;
        h *%= 1099511628211;
    }
    return std.mem.print(buf, prefix ++ "userdata:{s}:{x}", .{ a, h }) catch null;
}

pub fn getUserData(account: []const u8, key_: []const u8, out: []u8) usize {
    var kb: [128]u8 = undefined;
    const key = userDataKey(&kb, account, key_) orelse return 0;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return 0;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk 0;
            const n = @min(v.len, out.len);
            @memcpy(out[0..n], v[0..n]);
            break :blk n;
        },
        else => 0,
    };
}

pub fn setUserData(account: []const u8, key_: []const u8, value: []const u8) bool {
    var kb: [128]u8 = undefined;
    const key = userDataKey(&kb, account, key_) orelse return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    return command(s, &r, &.{ "SET", key, value }) != null;
}

fn guildKey(buf: []u8, name: []const u8) ?[]const u8 {
    var nb: [64]u8 = undefined;
    const g = sanitize(name, &nb) orelse return null;
    return std.mem.print(buf, prefix ++ "guild:{s}", .{g}) catch null;
}

pub fn saveGuild(name: []const u8, bytes: []const u8) bool {
    var kb: [128]u8 = undefined;
    const key = guildKey(&kb, name) orelse return false;
    var nb: [64]u8 = undefined;
    const g = sanitize(name, &nb) orelse return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    return pipeline(s, &r, &.{
        &.{ "SET", key, bytes },
        &.{ "SADD", prefix ++ "guilds", g },
    });
}

pub fn getGuild(name: []const u8, out: []u8) usize {
    var kb: [128]u8 = undefined;
    const key = guildKey(&kb, name) orelse return 0;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return 0;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk 0;
            const n = @min(v.len, out.len);
            @memcpy(out[0..n], v[0..n]);
            break :blk n;
        },
        else => 0,
    };
}

/// Idempotent — true even if it was already gone, so a repeated delete is not an error.
pub fn deleteGuild(name: []const u8) bool {
    var kb: [128]u8 = undefined;
    const key = guildKey(&kb, name) orelse return false;
    var nb: [64]u8 = undefined;
    const g = sanitize(name, &nb) orelse return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = pipeline(s, &r, &.{
        &.{ "DEL", key },
        &.{ "SREM", prefix ++ "guilds", g },
    });
    return true;
}

pub fn listGuilds(names: []Name) usize {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SMEMBERS", prefix ++ "guilds" }) orelse return 0;
    const count = switch (rep) {
        .array_len => |n| if (n <= 0) return 0 else @as(usize, @intCast(n)),
        else => return 0,
    };
    var filled: usize = 0;
    for (0..count) |_| {
        const er = readReply(&r) orelse break;
        const member = switch (er) {
            .bulk => |b| b orelse continue,
            else => break,
        };
        if (filled >= names.len) continue; // drain the rest
        if (member.len == 0 or member.len > names[filled].buf.len) continue;
        @memset(&names[filled].buf, 0);
        @memcpy(names[filled].buf[0..member.len], member);
        names[filled].len = @intCast(member.len);
        filled += 1;
    }
    return filled;
}

// connection state

var host_buf: [256]u8 = undefined;
var host_z: [:0]const u8 = "127.0.0.1"; // sentinel-terminated host for net.connectTcp
var port: u16 = 6379;

// A thread-local connection would be simpler, but realmd's threads are per-CLIENT and
// detached: redis would see connection churn proportional to player turnover and our fd count
// would track concurrent players. A fixed pool is bounded on both counts.
//
// Each slot carries its own lock, and holding that lock IS the checkout.
const POOL_N = 8;

const Slot = struct {
    lock: Lock = .{},
    fd: ?net.Socket = null,
};

var slots: [POOL_N]Slot = @splat(.{});
var rotor = std.atomic.Value(u32).init(0);

/// Set by `readReply` when the node answered READONLY or MASTERDOWN: the connection is to a node
/// that is not the master (HAProxy does not close sessions of a server it marks down, so a
/// connection opened while a replica was routed to stays on it). Per thread, because a thread
/// holds one slot at a time. `acquire` clears it; `command`/`pipeline` retry on a fresh
/// connection, and `release` drops the connection of any caller that did not.
threadlocal var wrong_node: bool = false;

/// One log line about a wrong-node connection. Silent under `zig test`, whose runner treats any
/// stderr output as a failure.
fn note(comptime fmt: []const u8, args: anytype) void {
    if (@import("builtin").is_test) return;
    log.line("redis", fmt, args);
}

/// Check out a connection. Always succeeds; the caller must release it.
fn acquire() *Slot {
    const s = acquireSlot();
    wrong_node = false;
    return s;
}

fn acquireSlot() *Slot {
    for (&slots) |*s| {
        if (s.lock.tryLock()) return s;
    }
    // All busy: queue on one slot rather than spinning over all of them, rotating the choice
    // so concurrent waiters spread out instead of piling onto slot zero.
    const i = rotor.fetchAdd(1, .monotonic) % POOL_N;
    slots[i].lock.lock();
    return &slots[i];
}

fn release(s: *Slot) void {
    if (wrong_node) {
        wrong_node = false;
        note("dropped a pooled connection to a node that is not the master", .{});
        dropConn(s);
    }
    s.lock.unlock();
}

/// Serialises every mutation of the GAME INDEX (record + by-id/by-gs reverse keys). Reads and
/// other keys stay concurrent.
///
/// Needed because the engine recycles game ids from a 1024-slot ring: a close interleaved with
/// a create that reused the id would resolve the NEW game's name via `byid:<id>` and delete the
/// record just written.
///
/// Held across IO (sleeping lock), always taken BEFORE a slot. Within-process only — two realmd
/// instances on one redis still race; the real cure is CLOSEGAME carrying the game NAME.
var game_index_lock: Lock = .{};

/// `addr` is "host:port" (DNS name ok), e.g. "realmd-redis:6379"; port defaults
/// to 6379 when absent. We copy the host into a process-global NUL-terminated
/// buffer so connectTcp (which needs a [:0]const u8) can reuse it on reconnect.
pub fn init(addr: []const u8) void {
    var host = addr;
    if (std.mem.lastIndexOfScalar(u8, addr, ':')) |i| {
        host = addr[0..i];
        port = std.fmt.parseInt(u16, addr[i + 1 ..], 10) catch 6379;
    }
    if (host.len == 0 or host.len >= host_buf.len) host = "127.0.0.1";
    @memcpy(host_buf[0..host.len], host);
    host_buf[host.len] = 0;
    host_z = host_buf[0..host.len :0];
}

/// Ensure this slot has a live connection, opening one if needed. Caller holds the slot.
fn ensureConn(s: *Slot) ?net.Socket {
    if (s.fd) |fd| return fd;
    const fd = net.connectTcp(host_z, port) catch return null;
    s.fd = fd;
    return fd;
}

/// Drop this slot's connection after an IO error so its next op reconnects. Only this slot is
/// affected.
fn dropConn(s: *Slot) void {
    if (s.fd) |fd| net.closeSocket(fd);
    s.fd = null;
}

// RESP encode + reply read

/// Per-command read buffer + cursor. Bulk-string reads append straight into
/// `buf`; `pos`/`fill` track the consumed/available window of socket bytes.
const Reader = struct {
    fd: net.Socket,
    buf: [9216]u8 = undefined, // ≥8KB for char bytes plus RESP framing slack
    pos: usize = 0,
    fill: usize = 0,

    /// Pull at least one more byte from the socket into the buffer. False on EOF/error.
    ///
    /// Consumed bytes are compacted away first: without it a PIPELINE wedges once its replies
    /// total more than the buffer, even though no single one comes close. The cost is that
    /// slices handed out by `bytes` are only valid until the next read — copy before reading on.
    fn fillMore(r: *Reader) bool {
        if (r.pos > 0) {
            const keep = r.fill - r.pos;
            if (keep > 0) std.mem.copyForwards(u8, r.buf[0..keep], r.buf[r.pos..r.fill]);
            r.pos = 0;
            r.fill = keep;
        }
        if (r.fill == r.buf.len) return false; // a single line/value longer than our buffer
        const n = net.readSome(r.fd, r.buf[r.fill..]);
        if (n == 0) return false;
        r.fill += n;
        return true;
    }

    /// Read one CRLF-terminated line, returning it WITHOUT the trailing \r\n.
    /// Lines here are always short (type bytes, lengths, simple strings).
    fn line(r: *Reader) ?[]const u8 {
        while (true) {
            if (std.mem.indexOfScalarPos(u8, r.buf[0..r.fill], r.pos, '\n')) |nl| {
                const end = if (nl > r.pos and r.buf[nl - 1] == '\r') nl - 1 else nl;
                const out = r.buf[r.pos..end];
                r.pos = nl + 1;
                return out;
            }
            if (!r.fillMore()) return null;
        }
    }

    /// Read exactly `n` payload bytes followed by the bulk-string CRLF. Binary-safe:
    /// we never stop on a newline inside the payload. Returns a slice into `buf`.
    fn bytes(r: *Reader, n: usize) ?[]const u8 {
        const need = n + 2; // payload + trailing \r\n
        while (r.fill - r.pos < need) {
            if (!r.fillMore()) return null;
        }
        const out = r.buf[r.pos .. r.pos + n];
        r.pos += need;
        return out;
    }
};

const Reply = union(enum) {
    status: []const u8, // +OK style (slice into reader buf)
    int: i64,
    bulk: ?[]const u8, // $-1 → null
    array_len: i64, // header only; caller reads elements
    err,
};

/// Read and classify one RESP reply. Bulk/array payloads stay in `r.buf`.
///
/// Framing lives in the `resp` module, not here: the game server (x86-windows, no libc sockets)
/// needs the same parser and can't use this file. One parser for both keeps a framing bug from
/// hiding in the DLL, the hardest place to see one.
fn readReply(r: *Reader) ?Reply {
    while (true) {
        switch (resp.parse(r.buf[r.pos..r.fill])) {
            .ok => |o| {
                r.pos += o.consumed;
                if (o.reply == .err and resp.isWrongNode(o.reply.err)) wrong_node = true;
                return switch (o.reply) {
                    .status => |s| .{ .status = s },
                    .int => |v| .{ .int = v },
                    .bulk => |b| .{ .bulk = b },
                    .array_len => |n| .{ .array_len = n },
                    .err => .err,
                };
            },
            // A reply can straddle reads — a d2s save is many times an MTU.
            .need_more => if (!r.fillMore()) return null,
            // Framing is lost; there is no way to find the next reply's start.
            .invalid => return null,
        }
    }
}

/// Accumulates one command — or a whole pipeline of them — and writes in whole-buffer chunks.
/// Encoding straight to the socket cost a write() per RESP token (seven for a two-argument GET).
const CmdBuf = struct {
    fd: net.Socket,
    buf: [8192]u8 = undefined,
    len: usize = 0,
    ok: bool = true,

    fn put(c: *CmdBuf, s: []const u8) void {
        if (!c.ok) return;
        // An argument bigger than the buffer (a d2s save) goes out on its own, so this buffer
        // need not be sized for the largest thing we store.
        if (s.len >= c.buf.len) {
            c.flush();
            if (c.ok and !net.writeAll(c.fd, s)) c.ok = false;
            return;
        }
        if (c.len + s.len > c.buf.len) c.flush();
        if (!c.ok) return;
        @memcpy(c.buf[c.len..][0..s.len], s);
        c.len += s.len;
    }

    fn print(c: *CmdBuf, comptime fmt: []const u8, args: anytype) void {
        var tmp: [24]u8 = undefined;
        const s = std.mem.print(&tmp, fmt, args) catch {
            c.ok = false;
            return;
        };
        c.put(s);
    }

    /// Append one command as a RESP array of bulk strings.
    fn add(c: *CmdBuf, args: []const []const u8) void {
        c.print("*{d}\r\n", .{args.len});
        for (args) |a| {
            c.print("${d}\r\n", .{a.len});
            c.put(a);
            c.put("\r\n");
        }
    }

    fn flush(c: *CmdBuf) void {
        if (!c.ok or c.len == 0) return;
        if (!net.writeAll(c.fd, c.buf[0..c.len])) c.ok = false;
        c.len = 0;
    }
};

/// Encode `args` as a RESP array of bulk strings and write it to the socket.
/// Caller holds conn_lock and passes a live fd. False on write error.
fn sendCommand(fd: net.Socket, args: []const []const u8) bool {
    var c = CmdBuf{ .fd = fd };
    c.add(args);
    c.flush();
    return c.ok;
}

/// Run `args` and return the (lazy) reader positioned right after the reply
/// header, with the parsed Reply. On any IO error the connection is dropped and
/// null returned; caller re-locks and may retry on the fresh connection if it
/// wants, but our ops simply treat a null as failure. Caller holds the slot.
///
/// A READONLY/MASTERDOWN reply means the pooled connection is to a node that is not the master:
/// it is dropped and the command is sent once more on a fresh connection (the node refused it, so
/// it did not run).
fn command(s: *Slot, r: *Reader, args: []const []const u8) ?Reply {
    const first = commandOnce(s, r, args);
    if (!wrong_node) return first;
    wrong_node = false;
    note("{s}: node is not the master, retrying on a fresh connection", .{args[0]});
    dropConn(s);
    return commandOnce(s, r, args);
}

fn commandOnce(s: *Slot, r: *Reader, args: []const []const u8) ?Reply {
    const fd = ensureConn(s) orelse return null;
    r.* = .{ .fd = fd };
    if (!sendCommand(fd, args)) {
        dropConn(s);
        return null;
    }
    const rep = readReply(r) orelse {
        dropConn(s);
        return null;
    };
    return rep;
}

/// Send several commands as ONE round trip and drain their replies in order, for writes that
/// all have to land but whose replies carry no value (callers needing a value use `command`).
/// Every reply is consumed even on error, or the leftovers would desync the next caller.
fn pipeline(s: *Slot, r: *Reader, cmds: []const []const []const u8) bool {
    const first = pipelineOnce(s, r, cmds);
    if (!wrong_node) return first;
    wrong_node = false;
    note("pipeline: node is not the master, retrying on a fresh connection", .{});
    dropConn(s);
    return pipelineOnce(s, r, cmds);
}

fn pipelineOnce(s: *Slot, r: *Reader, cmds: []const []const []const u8) bool {
    const fd = ensureConn(s) orelse return false;
    var c = CmdBuf{ .fd = fd };
    for (cmds) |args| c.add(args);
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return false;
    }
    r.* = .{ .fd = fd };
    var ok = true;
    for (cmds) |_| {
        const rep = readReply(r) orelse {
            dropConn(s);
            return false;
        };
        if (rep == .err) ok = false; // keep draining: the rest of the replies are still coming
    }
    return ok;
}

// name sanitising

fn sanitize(name: []const u8, out: []u8) ?[]const u8 {
    if (name.len == 0 or name.len >= out.len) return null;
    for (name, 0..) |c, i| {
        const okc = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!okc) return null;
        out[i] = c;
    }
    return out[0..name.len];
}

/// A game name reduced to the key it is stored under. LOWERCASED: Battle.net treats game names
/// case-insensitively ("Jan" == "jan"), so a case-preserving key would split CREATEGAME and
/// JOINGAME onto two different records for what the player sees as one game.
///
/// Spaces and punctuation are kept: Battle.net game names have them ("D09 Over Up"), and a redis
/// key is binary safe. Only what cannot be typed is refused: control bytes and anything outside
/// printable ASCII.
fn gameKey(name: []const u8, out: []u8) ?[]const u8 {
    if (name.len == 0 or name.len >= out.len) return null;
    for (name, 0..) |c, i| {
        if (c < 0x20 or c > 0x7e) return null;
        out[i] = std.ascii.toLower(c);
    }
    return out[0..name.len];
}

/// Why the last `registerGame` on this thread returned false, for the caller's log line.
pub threadlocal var game_register_error: []const u8 = "";

// characters (durable)

pub fn saveCharD2s(account: []const u8, charname: []const u8, bytes: []const u8) bool {
    var ab: [64]u8 = undefined;
    var cb: [64]u8 = undefined;
    const a = sanitize(account, &ab) orelse return false;
    const c = sanitize(charname, &cb) orelse return false;
    var kb: [192]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "char:{s}:{s}", .{ a, c }) catch return false;
    var sb: [192]u8 = undefined;
    const setkey = std.mem.print(&sb, prefix ++ "chars:{s}", .{a}) catch return false;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    // The save blob and the account's char-set membership in one round trip; listChars reads
    // that set, so neither write is optional.
    return pipeline(s, &r, &.{
        &.{ "SET", key, bytes },
        &.{ "SADD", setkey, c },
    });
}

pub fn getCharD2s(account: []const u8, charname: []const u8, out: []u8) usize {
    var ab: [64]u8 = undefined;
    var cb: [64]u8 = undefined;
    const a = sanitize(account, &ab) orelse return 0;
    const c = sanitize(charname, &cb) orelse return 0;
    var kb: [192]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "char:{s}:{s}", .{ a, c }) catch return 0;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return 0;
    const bulk = switch (rep) {
        .bulk => |b| b orelse return 0,
        else => return 0,
    };
    const n = @min(bulk.len, out.len);
    @memcpy(out[0..n], bulk[0..n]);
    return n;
}

pub fn deleteCharD2s(account: []const u8, charname: []const u8) bool {
    var ab: [64]u8 = undefined;
    var cb: [64]u8 = undefined;
    const a = sanitize(account, &ab) orelse return false;
    const c = sanitize(charname, &cb) orelse return false;
    var kb: [192]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "char:{s}:{s}", .{ a, c }) catch return false;
    var sb: [192]u8 = undefined;
    const setkey = std.mem.print(&sb, prefix ++ "chars:{s}", .{a}) catch return false;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    var mb: [192]u8 = undefined;
    const member = std.mem.print(&mb, "{s}/{s}", .{ a, c }) catch return false;
    var vb: [192]u8 = undefined;
    const verkey = std.mem.print(&vb, prefix ++ "charver:{s}/{s}", .{ a, c }) catch return false;

    // Drop the save blob and remove the name from the account's char set. Mirror of
    // saveCharD2s (SET + SADD); idempotent — a missing key is fine.
    //
    // The dirty mark goes with it. A deleted character left in that set is work the flush worker
    // retries forever and can never finish, because the bytes it would move are gone.
    _ = pipeline(s, &r, &.{
        &.{ "DEL", key },
        &.{ "SREM", setkey, c },
        &.{ "SREM", prefix ++ "dirty", member },
        &.{ "DEL", verkey },
    });
    return true;
}

pub fn listChars(account: []const u8, names: []Name) usize {
    var ab: [64]u8 = undefined;
    const a = sanitize(account, &ab) orelse return 0;
    var sb: [192]u8 = undefined;
    const setkey = std.mem.print(&sb, prefix ++ "chars:{s}", .{a}) catch return 0;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SMEMBERS", setkey }) orelse return 0;
    const count = switch (rep) {
        .array_len => |n| if (n <= 0) return 0 else @as(usize, @intCast(n)),
        else => return 0,
    };
    var filled: usize = 0;
    for (0..count) |_| {
        const er = readReply(&r) orelse break;
        const member = switch (er) {
            .bulk => |b| b orelse continue,
            else => break,
        };
        if (filled >= names.len) continue; // still drain the rest of the reply
        if (member.len == 0 or member.len > names[filled].buf.len) continue;
        @memcpy(names[filled].buf[0..member.len], member);
        names[filled].len = @intCast(member.len);
        filled += 1;
    }
    return filled;
}

// sessions (ephemeral, PX TTL)

// extension cache
//
// The in-flight half of an extension's namespace, keyed `realmd:ext:<name>:<key>` so it sits
// beside the realm's own keys without ever being one of them. Durable extension state belongs in
// pg's ext_kv; this is for what an extension is willing to lose — rate limits, a cached leaderboard,
// a per-session scratch value.

/// Longest `realmd:ext:<name>:<key>` we will build. Bounded by ExtKey (96) plus the name and the
/// fixed prefix, rounded up.
const ext_key_buf = 192;

fn extKey(buf: []u8, ext: []const u8, key: []const u8) ?[]const u8 {
    return std.mem.print(buf, prefix ++ "ext:{s}:{s}", .{ ext, key }) catch null;
}

pub fn getExtCache(ext: []const u8, key: []const u8, out: []u8) usize {
    var kb: [ext_key_buf]u8 = undefined;
    const k = extKey(&kb, ext, key) orelse return 0;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", k }) orelse return 0;
    const bulk = switch (rep) {
        .bulk => |b| b orelse return 0, // nil → missing or expired
        else => return 0,
    };
    const n = @min(bulk.len, out.len);
    @memcpy(out[0..n], bulk[0..n]);
    return n;
}

/// `ttl_s` 0 means no expiry — an extension that wants a value to outlive its own uptime should
/// still be writing it durably, not leaning on this.
pub fn setExtCache(ext: []const u8, key: []const u8, value: []const u8, ttl_s: u32) bool {
    var kb: [ext_key_buf]u8 = undefined;
    const k = extKey(&kb, ext, key) orelse return false;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = if (ttl_s > 0) blk: {
        var pb: [16]u8 = undefined;
        const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
        break :blk command(s, &r, &.{ "SET", k, value, "PX", px });
    } else command(s, &r, &.{ "SET", k, value });
    return switch (rep orelse return false) {
        .status, .bulk, .int => true,
        .array_len, .err => false,
    };
}

pub fn delExtCache(ext: []const u8, key: []const u8) void {
    var kb: [ext_key_buf]u8 = undefined;
    const k = extKey(&kb, ext, key) orelse return;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = command(s, &r, &.{ "DEL", k });
}

/// Append to a list in the extension's namespace, keeping only the newest `cap` entries. The
/// queue half of the extension keyspace: something outside the realm drains it with LPOP, and a
/// realm with nothing draining it holds at most `cap` entries rather than growing without bound.
pub fn pushExtList(ext: []const u8, key: []const u8, value: []const u8, cap: u32) bool {
    var kb: [ext_key_buf]u8 = undefined;
    const k = extKey(&kb, ext, key) orelse return false;
    var cb: [16]u8 = undefined;
    const keep = std.fmt.bufPrint(&cb, "-{d}", .{@max(cap, 1)}) catch return false;

    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return false;
    var c = CmdBuf{ .fd = fd };
    c.add(&.{ "RPUSH", k, value });
    c.add(&.{ "LTRIM", k, keep, "-1" });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return false;
    }
    var r: Reader = .{ .fd = fd };
    for (0..2) |_| {
        if (readReply(&r) == null) {
            dropConn(s);
            return false;
        }
    }
    return true;
}

/// Add to a counter in the extension's namespace and return the new value, setting the TTL only
/// when the key is created. The one operation a rate limit or a "kills this season" counter needs
/// and cannot build out of get+set without losing increments between instances.
pub fn incrExtCache(ext: []const u8, key: []const u8, by: i64, ttl_s: u32) ?i64 {
    var kb: [ext_key_buf]u8 = undefined;
    const k = extKey(&kb, ext, key) orelse return null;
    var bb: [24]u8 = undefined;
    const byv = std.mem.print(&bb, "{d}", .{by}) catch return null;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "INCRBY", k, byv }) orelse return null;
    const v = switch (rep) {
        .int => |i| i,
        else => return null,
    };
    // Only a first increment gets the expiry: re-arming it on every hit would make a one-minute
    // rate-limit window slide forever for anyone who keeps hitting it.
    if (ttl_s > 0 and v == by) {
        var pb: [16]u8 = undefined;
        const secs = std.mem.print(&pb, "{d}", .{ttl_s}) catch return v;
        var r2: Reader = undefined;
        _ = command(s, &r2, &.{ "EXPIRE", k, secs });
    }
    return v;
}

/// The record is `<account>` or `<account>\n<engine>`. One key rather than two because both halves
/// are established at the same moment and expire together; a reader that predates the engine half
/// stops at the newline and is unaffected.
pub fn saveSession(id: u64, account: []const u8, version: []const u8, ttl_s: u32) bool {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "session:{x}", .{id}) catch return false;
    var vb: [96]u8 = undefined;
    const val = if (version.len == 0)
        account
    else
        std.mem.print(&vb, "{s}\n{s}", .{ account, version }) catch account;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = if (ttl_s > 0) blk: {
        var pb: [16]u8 = undefined;
        const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
        break :blk command(s, &r, &.{ "SET", key, val, "PX", px });
    } else command(s, &r, &.{ "SET", key, val });
    return switch (rep orelse return false) {
        .status, .bulk, .int => true,
        .array_len, .err => false,
    };
}

/// The engine half of a session record, empty when it has none.
pub fn versionForSession(id: u64, out: []u8) []const u8 {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "session:{x}", .{id}) catch return out[0..0];

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return out[0..0];
    const bulk = switch (rep) {
        .bulk => |b| b orelse return out[0..0],
        else => return out[0..0],
    };
    const nl = std.mem.indexOfScalar(u8, bulk, '\n') orelse return out[0..0];
    const v = bulk[nl + 1 ..];
    const n = @min(v.len, out.len);
    @memcpy(out[0..n], v[0..n]);
    return out[0..n];
}

pub fn accountForSession(id: u64, out: []u8) ?[]const u8 {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "session:{x}", .{id}) catch return null;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return null;
    const bulk = switch (rep) {
        .bulk => |b| b orelse return null, // nil → missing or expired
        else => return null,
    };
    const acct = bulk[0 .. std.mem.indexOfScalar(u8, bulk, '\n') orelse bulk.len];
    const n = @min(acct.len, out.len);
    @memcpy(out[0..n], acct[0..n]);
    return out[0..n];
}

// login tickets
//
// A one-shot, short-lived password issued out of band — by a launcher, a website, or anything else
// that has already decided who the player is. In flight by nature: a ticket that outlives a
// restart is a ticket that outlived its reason, so this is redis and not the store of record.

fn ticketKey(buf: []u8, account: []const u8) ?[]const u8 {
    return std.mem.print(buf, prefix ++ "ticket:{s}", .{account}) catch null;
}

/// The outstanding tickets of an account are a list, newest last: several clients of one player start
/// together, each with a ticket of its own, and none may overwrite another's before it is redeemed.
/// The list is capped, and its expiry follows the newest ticket. A key left by the single-ticket format
/// (a string) is replaced.
pub fn putLoginTicket(account: []const u8, ticket: []const u8, ttl_s: u32) bool {
    var kb: [128]u8 = undefined;
    const key = ticketKey(&kb, account) orelse return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    var pb: [16]u8 = undefined;
    const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
    const script =
        \\if redis.call('TYPE', KEYS[1]).ok ~= 'list' then redis.call('DEL', KEYS[1]) end
        \\redis.call('RPUSH', KEYS[1], ARGV[1])
        \\redis.call('LTRIM', KEYS[1], -32, -1)
        \\if tonumber(ARGV[2]) > 0 then redis.call('PEXPIRE', KEYS[1], ARGV[2]) end
        \\return 1
    ;
    const rep = command(s, &r, &.{ "EVAL", script, "1", key, ticket, px });
    return switch (rep orelse return false) {
        .status, .bulk, .int => true,
        .array_len, .err => false,
    };
}

/// Read and consume the oldest outstanding ticket in one round trip. One-shot on purpose: a ticket
/// that can be redeemed twice is a password with a short expiry, and the point of it is that it is not one.
pub fn takeLoginTicket(account: []const u8, out: []u8) usize {
    var kb: [128]u8 = undefined;
    const key = ticketKey(&kb, account) orelse return 0;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "LPOP", key }) orelse return 0;
    const bulk = switch (rep) {
        .bulk => |b| b orelse return 0,
        else => return 0,
    };
    const n = @min(bulk.len, out.len);
    @memcpy(out[0..n], bulk[0..n]);
    return n;
}

/// The account's outstanding tickets, oldest first, each in a slot of `out`. Nothing is consumed.
pub fn listLoginTickets(account: []const u8, out: [][32]u8, lens: []u8) usize {
    var kb: [128]u8 = undefined;
    const key = ticketKey(&kb, account) orelse return 0;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "LRANGE", key, "0", "-1" }) orelse return 0;
    const count = switch (rep) {
        .array_len => |n| if (n <= 0) return 0 else @as(usize, @intCast(n)),
        else => return 0,
    };
    var filled: usize = 0;
    for (0..count) |_| {
        const er = readReply(&r) orelse break;
        const t = switch (er) {
            .bulk => |b| b orelse continue,
            else => break,
        };
        if (filled >= out.len or filled >= lens.len or t.len > out[filled].len) continue;
        @memcpy(out[filled][0..t.len], t);
        lens[filled] = @intCast(t.len);
        filled += 1;
    }
    return filled;
}

/// Consume this very ticket if it is outstanding for the account. Only the one presented is spent, so
/// a wrong guess costs nobody else's login.
pub fn redeemLoginTicket(account: []const u8, ticket: []const u8) bool {
    var kb: [128]u8 = undefined;
    const key = ticketKey(&kb, account) orelse return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "LREM", key, "1", ticket }) orelse return false;
    return switch (rep) {
        .int => |n| n > 0,
        else => false,
    };
}

pub fn expireSession(id: u64) void {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "session:{x}", .{id}) catch return;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = command(s, &r, &.{ "DEL", key });
}

// games (ephemeral, PX TTL, reverse indexed by id and by gs)

pub fn registerGame(name: []const u8, gameid: u32, gs_ip: [4]u8, gs_port: u16, gsid: u32, players: u16, status: u8, difficulty: u8, password: []const u8, description: []const u8, max_players: u8, ttl_s: u32) bool {
    var nb: [64]u8 = undefined;
    game_register_error = "";
    const safe = gameKey(name, &nb) orelse return regFail("name is empty, too long, or has characters outside printable ASCII");

    var gk: [128]u8 = undefined;
    const gamekey = std.mem.print(&gk, prefix ++ "game:{s}", .{safe}) catch return false;
    var vb: [game_rec_max]u8 = undefined;
    const body = formatGame(&vb, .{ .gameid = gameid, .gs_ip = gs_ip, .gs_port = gs_port, .gsid = gsid, .players = players, .status = status, .difficulty = difficulty, .max_players = max_players }, password, description) orelse return regFail("record does not fit");
    var ik: [64]u8 = undefined;
    const idkey = std.mem.print(&ik, prefix ++ "game:byid:{x}", .{gameid}) catch return false;
    var gb: [64]u8 = undefined;
    const gskey = std.mem.print(&gb, prefix ++ "game:bygs:{x}", .{gsid}) catch return false;

    var pb: [16]u8 = undefined;
    const has_ttl = ttl_s > 0;
    const px = if (has_ttl) (std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false) else "";

    // Writes the record + both reverse indexes; ordered against close/expire (see game_index_lock).
    game_index_lock.lock();
    defer game_index_lock.unlock();
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    // The record, both reverse indexes (by id, by gs) and the global name set snapshotGames
    // enumerates — four writes that all have to land for a game to be findable, in one trip.
    const ok = if (has_ttl) pipeline(s, &r, &.{
        &.{ "SET", gamekey, body, "PX", px },
        &.{ "SET", idkey, safe, "PX", px },
        &.{ "SADD", gskey, safe },
        &.{ "SADD", prefix ++ "games", safe },
    }) else pipeline(s, &r, &.{
        &.{ "SET", gamekey, body },
        &.{ "SET", idkey, safe },
        &.{ "SADD", gskey, safe },
        &.{ "SADD", prefix ++ "games", safe },
    });
    if (!ok) game_register_error = "redis connection failed or a write was answered with an error";
    return ok;
}

fn regFail(why: []const u8) bool {
    game_register_error = why;
    return false;
}

/// Enumerate active games for /admin/games: read the global name set, fetch each record.
/// Members whose record has TTL-expired are lazily SREM'd from the index.
pub fn snapshotGames(out: []types.NamedGame) usize {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SMEMBERS", prefix ++ "games" }) orelse return 0;
    const count = switch (rep) {
        .array_len => |nn| if (nn <= 0) return 0 else @as(usize, @intCast(nn)),
        else => return 0,
    };
    // Drain the member names first (can't issue GETs mid-reply), then resolve each.
    var names: [256][48]u8 = undefined;
    var nlen: [256]u8 = undefined;
    var got: usize = 0;
    for (0..count) |_| {
        // Same rule as expireGamesByGs: never leave part of an array on the socket.
        const er = readReply(&r) orelse {
            dropConn(s);
            return 0;
        };
        const member = switch (er) {
            .bulk => |b| b orelse continue,
            else => {
                dropConn(s);
                return 0;
            },
        };
        if (got >= names.len) continue;
        const ln: u8 = @intCast(@min(member.len, 48));
        @memcpy(names[got][0..ln], member[0..ln]);
        nlen[got] = ln;
        got += 1;
    }
    if (got == 0) return 0;

    // Resolve every member in ONE round trip: a GET per game made opening the join screen cost
    // a redis wait per live game, with the connection held for all of them.
    const fd = s.fd orelse return 0;
    var c = CmdBuf{ .fd = fd };
    for (0..got) |i| {
        var gk: [128]u8 = undefined;
        const gamekey = std.mem.print(&gk, prefix ++ "game:{s}", .{names[i][0..nlen[i]]}) catch {
            c.ok = false;
            break;
        };
        c.add(&.{ "GET", gamekey });
    }
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return 0;
    }

    // Every reply must be consumed even once `out` is full, or the connection desyncs.
    var expired: [names.len]bool = @splat(false);
    var any_expired = false;
    var synced = true;
    var n: usize = 0;
    for (0..got) |i| {
        const grep = readReply(&r) orelse {
            dropConn(s);
            synced = false;
            break;
        };
        const val = switch (grep) {
            .bulk => |b| b orelse {
                expired[i] = true; // the record TTL'd out; its index entry is stale
                any_expired = true;
                continue;
            },
            else => continue,
        };
        if (n >= out.len) continue;
        const rec = parseGame(val) orelse continue;
        var ng = types.NamedGame{ .gameid = rec.gameid, .gs_ip = rec.gs_ip, .gs_port = rec.gs_port, .gsid = rec.gsid, .players = rec.players, .status = rec.status, .difficulty = rec.difficulty };
        ng.setDesc(rec.desc());
        ng.password = rec.password;
        ng.pw_len = rec.pw_len;
        const gname = names[i][0..nlen[i]];
        const cl: u8 = @intCast(@min(gname.len, ng.name.len));
        @memcpy(ng.name[0..cl], gname[0..cl]);
        ng.name_len = cl;
        out[n] = ng;
        n += 1;
    }

    // One variadic SREM for every stale member. Skipped on a desynced connection — we no
    // longer know what we read.
    if (any_expired and synced) {
        var args: [names.len + 2][]const u8 = undefined;
        args[0] = "SREM";
        args[1] = prefix ++ "games";
        var na: usize = 2;
        for (0..got) |i| {
            if (!expired[i]) continue;
            args[na] = names[i][0..nlen[i]];
            na += 1;
        }
        var rr: Reader = undefined;
        _ = command(s, &rr, args[0..na]);
    }
    return n;
}

pub fn findGame(name: []const u8) ?GameRec {
    var nb: [64]u8 = undefined;
    const safe = gameKey(name, &nb) orelse return null;
    var gk: [128]u8 = undefined;
    const gamekey = std.mem.print(&gk, prefix ++ "game:{s}", .{safe}) catch return null;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", gamekey }) orelse return null;
    const val = switch (rep) {
        .bulk => |b| b orelse return null,
        else => return null,
    };
    return parseGame(val);
}

const game_rec_max = 256;

/// Encode a game record. Fields: gameid ip port gsid players status difficulty <password>
/// <description>, space separated. The password is a single token (may be empty); the description
/// absorbs the rest, since it may contain spaces. A game that takes fewer than eight players adds
/// `\n#<max>` after the description; a record without it is byte for byte what it was before the
/// cap was kept.
fn formatGame(buf: []u8, rec: GameRec, password: []const u8, description: []const u8) ?[]const u8 {
    // A newline in the description would read back as the start of the cap.
    var db: [64]u8 = undefined;
    const dn = @min(description.len, db.len);
    for (description[0..dn], db[0..dn]) |c, *o| o.* = if (c == '\n') ' ' else c;
    const ip = rec.gs_ip;
    var head = std.mem.print(buf, "{d} {d}.{d}.{d}.{d} {d} {d} {d} {d} {d} {s} {s}", .{ rec.gameid, ip[0], ip[1], ip[2], ip[3], rec.gs_port, rec.gsid, rec.players, rec.status, rec.difficulty, password, db[0..dn] }) catch return null;
    if (rec.max_players != 8) {
        const cap = std.mem.print(buf[head.len..], "\n#{d}", .{rec.max_players}) catch return null;
        head = buf[0 .. head.len + cap.len];
    }
    return head;
}

/// Decode the game record text.
fn parseGame(record: []const u8) ?GameRec {
    var val = record;
    var max_players: u8 = 8;
    if (std.mem.lastIndexOfScalar(u8, val, '\n')) |nl| {
        const line = val[nl + 1 ..];
        if (line.len > 1 and line[0] == '#') {
            if (std.fmt.parseInt(u8, line[1..], 10)) |m| {
                if (m >= 1 and m <= 8) max_players = m;
                val = val[0..nl];
            } else |_| {}
        }
    }
    var it = std.mem.splitScalar(u8, val, ' ');
    const idtxt = it.next() orelse return null;
    const iptxt = it.next() orelse return null;
    const gameid = std.fmt.parseInt(u32, idtxt, 10) catch return null;
    var ip: [4]u8 = undefined;
    var ipit = std.mem.splitScalar(u8, iptxt, '.');
    var i: usize = 0;
    while (ipit.next()) |o| : (i += 1) {
        if (i >= 4) return null;
        ip[i] = std.fmt.parseInt(u8, o, 10) catch return null;
    }
    if (i != 4) return null;
    const gs_port: u16 = if (it.next()) |t| (std.fmt.parseInt(u16, t, 10) catch 4000) else 4000;
    const gsid: u32 = if (it.next()) |t| (std.fmt.parseInt(u32, t, 10) catch 0) else 0;
    var rec = GameRec{ .gameid = gameid, .gs_ip = ip, .gs_port = gs_port, .gsid = gsid, .max_players = max_players };
    rec.players = if (it.next()) |t| (std.fmt.parseInt(u16, t, 10) catch 0) else 0; // 5th
    rec.status = if (it.next()) |t| (std.fmt.parseInt(u8, t, 10) catch 0) else 0; // 6th
    rec.difficulty = if (it.next()) |t| (std.fmt.parseInt(u8, t, 10) catch 0) else 0; // 7th
    if (it.next()) |p| rec.setPw(p); // 8th token = join password (may be empty)
    rec.setDesc(it.rest()); // remainder = description (may contain spaces)
    return rec;
}

/// Overwrite a game's player count, found via the byid index. Rewrites the record with
/// `SET ... KEEPTTL` so the game keeps the lease it already had — a join or a leave says
/// nothing about how much longer the game should stay listed.
pub fn setGamePlayers(gameid: u32, players: u16) bool {
    if (!updateGamePlayers(gameid, players, 0, 0)) return false;
    // When the server last said what the count is. A join the realm counted ahead of the server
    // (see `sweepGameSeats`) is only still in the count if it happened after this.
    var ck: [64]u8 = undefined;
    const counted = std.mem.print(&ck, prefix ++ "gamecount:{d}", .{gameid}) catch return true;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = command(s, &r, &.{ "EVAL", "local t = redis.call('TIME') redis.call('SET', KEYS[1], t[1] * 1000 + math.floor(t[2] / 1000), 'PX', 21600000)", "1", counted });
    return true;
}

/// Add `n` to a game's player count, for a join the realm counts ahead of the server. Only a game
/// that is still listed: a CLOSEGAME may have taken the record while the join was being seated, and
/// writing it back would list a game that no longer exists until its TTL ran out.
pub fn bumpGamePlayers(gameid: u32, n: u16) bool {
    return updateGamePlayers(gameid, null, 0, n);
}

/// Take `n` off a game's player count, never below zero. For a join the realm counted ahead of the
/// server and that the player never completed.
pub fn dropGamePlayers(gameid: u32, n: u16) bool {
    return updateGamePlayers(gameid, null, n, 0);
}

fn updateGamePlayers(gameid: u32, set: ?u16, drop: u16, add: u16) bool {
    var ik: [64]u8 = undefined;
    const idkey = std.mem.print(&ik, prefix ++ "game:byid:{x}", .{gameid}) catch return false;

    // A read-modify-write over the game index (GET the name, GET the record, SET it back).
    game_index_lock.lock();
    defer game_index_lock.unlock();
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const idrep = command(s, &r, &.{ "GET", idkey }) orelse return false;
    const name = switch (idrep) {
        .bulk => |b| b orelse return false,
        else => return false,
    };
    // Copy out of the reader buffer before issuing the next command overwrites it.
    var ncopy: [64]u8 = undefined;
    if (name.len == 0 or name.len > ncopy.len) return false;
    @memcpy(ncopy[0..name.len], name);
    var gk: [128]u8 = undefined;
    const gamekey = std.mem.print(&gk, prefix ++ "game:{s}", .{ncopy[0..name.len]}) catch return false;

    // The lock only covers this process. Another realmd may close the game, re-create one under the
    // same name or change its count between the GET and the write, so the write is a compare-and-set
    // against the record just read, in one script. 0: the game is gone (a plain SET would bring it
    // back without a TTL). -1: the record changed since the GET, read it again.
    const cas =
        \\local cur = redis.call('GET', KEYS[1])
        \\if not cur then return 0 end
        \\if cur ~= ARGV[1] then return -1 end
        \\redis.call('SET', KEYS[1], ARGV[2], 'KEEPTTL')
        \\return 1
    ;
    for (0..3) |_| {
        const rep = command(s, &r, &.{ "GET", gamekey }) orelse return false;
        const val = switch (rep) {
            .bulk => |b| b orelse return false,
            else => return false,
        };
        // Copy out of the reader buffer: the script call below sends it back as the expected value.
        var ob: [game_rec_max]u8 = undefined;
        if (val.len > ob.len) return false;
        @memcpy(ob[0..val.len], val);
        const old = ob[0..val.len];
        var rec = parseGame(old) orelse return false;
        // byid and the record are two keys: a game re-created under this name since the first GET
        // is not the one asked about.
        if (rec.gameid != gameid) return false;
        rec.players = if (set) |p| p else rec.players -| drop +| add;
        var vb: [game_rec_max]u8 = undefined;
        const body = formatGame(&vb, rec, rec.pw(), rec.desc()) orelse return false;
        switch (command(s, &r, &.{ "EVAL", cas, "1", gamekey, old, body }) orelse return false) {
            .int => |n| if (n >= 0) return n == 1,
            else => return false,
        }
    }
    return false;
}

/// Look up the game name for an engine gameid via the byid index, then delete the
/// game record and that index entry.
pub fn removeGameById(gameid: u32) void {
    var ik: [64]u8 = undefined;
    const idkey = std.mem.print(&ik, prefix ++ "game:byid:{x}", .{gameid}) catch return;

    // Resolves a name through byid, which a concurrent create may have just rebound.
    game_index_lock.lock();
    defer game_index_lock.unlock();
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", idkey }) orelse return;
    const name = switch (rep) {
        .bulk => |b| b orelse return,
        else => return,
    };
    // Copy the name out of the reader buffer before issuing further commands.
    var ncopy: [64]u8 = undefined;
    if (name.len == 0 or name.len > ncopy.len) return;
    @memcpy(ncopy[0..name.len], name);
    var gk: [128]u8 = undefined;
    const gamekey = std.mem.print(&gk, prefix ++ "game:{s}", .{ncopy[0..name.len]}) catch return;
    // Recover the gsid (record fields: "gameid ip port gsid players <pw>") so we can
    // also drop the name from the per-GS reverse index — otherwise dead names pile up
    // in bygs until the GS disconnects. Parse it to a value BEFORE the next command
    // reuses the reader buffer (val aliases it).
    var gsid: ?u32 = null;
    if (command(s, &r, &.{ "GET", gamekey })) |grep| switch (grep) {
        .bulk => |b| if (b) |val| {
            var it = std.mem.splitScalar(u8, val, ' ');
            _ = it.next(); // gameid
            _ = it.next(); // ip
            _ = it.next(); // port
            if (it.next()) |t| gsid = std.fmt.parseInt(u32, t, 10) catch null;
        },
        else => {},
    };
    _ = command(s, &r, &.{ "DEL", gamekey });
    _ = command(s, &r, &.{ "DEL", idkey });
    _ = command(s, &r, &.{ "SREM", prefix ++ "games", ncopy[0..name.len] });
    if (gsid) |gid| {
        var gb: [64]u8 = undefined;
        const gskey = std.mem.print(&gb, prefix ++ "game:bygs:{x}", .{gid}) catch return;
        _ = command(s, &r, &.{ "SREM", gskey, ncopy[0..name.len] });
    }
}

/// Remove one game by name (admin close). Unlike removeGameById this cannot hit a different game:
/// game ids restart at 1 when a game server restarts, so `byid` may already name a newer game, and
/// it is only dropped when it still points at this one. True if a record was there.
pub fn removeGameByName(name: []const u8) bool {
    var nb: [64]u8 = undefined;
    const safe = gameKey(name, &nb) orelse return false;
    const rec = findGame(safe);
    var gk: [128]u8 = undefined;
    const gamekey = std.mem.print(&gk, prefix ++ "game:{s}", .{safe}) catch return false;

    game_index_lock.lock();
    defer game_index_lock.unlock();
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = command(s, &r, &.{ "DEL", gamekey });
    const in_set = if (command(s, &r, &.{ "SREM", prefix ++ "games", safe })) |rep| switch (rep) {
        .int => |n| n > 0,
        else => false,
    } else false;
    if (rec) |g| {
        var ik: [64]u8 = undefined;
        if (std.mem.print(&ik, prefix ++ "game:byid:{x}", .{g.gameid})) |idkey| {
            const same = if (command(s, &r, &.{ "GET", idkey })) |rep| switch (rep) {
                .bulk => |b| if (b) |v| std.mem.eql(u8, v, safe) else false,
                else => false,
            } else false;
            if (same) _ = command(s, &r, &.{ "DEL", idkey });
        } else |_| {}
        var gb: [64]u8 = undefined;
        if (std.mem.print(&gb, prefix ++ "game:bygs:{x}", .{g.gsid})) |gskey| {
            _ = command(s, &r, &.{ "SREM", gskey, safe });
        } else |_| {}
    }
    return rec != null or in_set;
}

/// Expire every game hosted by a GS that disconnected, via its bygs set.
pub fn expireGamesByGs(gsid: u32) void {
    var gb: [64]u8 = undefined;
    const gskey = std.mem.print(&gb, prefix ++ "game:bygs:{x}", .{gsid}) catch return;

    // Bulk removal over the same index keys as create and close.
    game_index_lock.lock();
    defer game_index_lock.unlock();
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SMEMBERS", gskey }) orelse return;
    const count = switch (rep) {
        .array_len => |n| if (n <= 0) {
            _ = command(s, &r, &.{ "DEL", gskey });
            return;
        } else @as(usize, @intCast(n)),
        else => return,
    };
    // Drain the set members into a local buffer (can't issue DELs mid-reply).
    var pending: [64][48]u8 = undefined;
    var plen: [64]u8 = undefined;
    var got: usize = 0;
    for (0..count) |_| {
        // Abandoning replies mid-array desyncs a pooled connection: the next `command` resets
        // the Reader, dropping BUFFERED bytes but not the ones still on the socket, so it
        // reads this array's leftovers as its own reply. Dropping the connection costs one
        // reconnect and cannot silently corrupt the next caller.
        const er = readReply(&r) orelse {
            dropConn(s);
            return;
        };
        const member = switch (er) {
            .bulk => |b| b orelse continue,
            else => {
                dropConn(s);
                return;
            },
        };
        if (got >= pending.len) continue;
        const ln: u8 = @intCast(@min(member.len, 48));
        @memcpy(pending[got][0..ln], member[0..ln]);
        plen[got] = ln;
        got += 1;
    }
    for (0..got) |i| {
        const gname = pending[i][0..plen[i]];
        var gk: [128]u8 = undefined;
        const gamekey = std.mem.print(&gk, prefix ++ "game:{s}", .{gname}) catch continue;
        // Look up the game record to recover its gameid so we can also drop the
        // byid reverse-index key. If the record is already gone, skip the byid del.
        const grep = command(s, &r, &.{ "GET", gamekey }) orelse continue;
        if (switch (grep) {
            .bulk => |b| b,
            else => null,
        }) |val| {
            if (parseGame(val)) |rec| {
                var ik: [64]u8 = undefined;
                const idkey = std.mem.print(&ik, prefix ++ "game:byid:{x}", .{rec.gameid}) catch null;
                if (idkey) |k| _ = command(s, &r, &.{ "DEL", k });
            }
        }
        _ = command(s, &r, &.{ "DEL", gamekey });
    }
    _ = command(s, &r, &.{ "DEL", gskey });
}

// routes (ephemeral, PX TTL) — keyed by client source IP

fn routeKey(buf: []u8, client_ip: [4]u8) []const u8 {
    return std.mem.print(buf, prefix ++ "route:{d}.{d}.{d}.{d}", .{ client_ip[0], client_ip[1], client_ip[2], client_ip[3] }) catch unreachable;
}

pub fn recordRoute(client_ip: [4]u8, gs_ip: [4]u8, gs_port: u16, ttl_s: u32) bool {
    var kb: [64]u8 = undefined;
    const key = routeKey(&kb, client_ip);
    var vb: [64]u8 = undefined;
    const body = std.mem.print(&vb, "{d}.{d}.{d}.{d} {d}", .{ gs_ip[0], gs_ip[1], gs_ip[2], gs_ip[3], gs_port }) catch return false;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = if (ttl_s > 0) blk: {
        var pb: [16]u8 = undefined;
        const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
        break :blk command(s, &r, &.{ "SET", key, body, "PX", px });
    } else command(s, &r, &.{ "SET", key, body });
    return switch (rep orelse return false) {
        .status, .bulk, .int => true,
        .array_len, .err => false,
    };
}

pub fn lookupRoute(client_ip: [4]u8) ?Route {
    var kb: [64]u8 = undefined;
    const key = routeKey(&kb, client_ip);

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return null;
    const val = switch (rep) {
        .bulk => |b| b orelse return null,
        else => return null,
    };
    var it = std.mem.splitScalar(u8, val, ' ');
    const iptxt = it.next() orelse return null;
    var ip: [4]u8 = undefined;
    var ipit = std.mem.splitScalar(u8, iptxt, '.');
    var i: usize = 0;
    while (ipit.next()) |o| : (i += 1) {
        if (i >= 4) return null;
        ip[i] = std.fmt.parseInt(u8, o, 10) catch return null;
    }
    if (i != 4) return null;
    const gs_port: u16 = if (it.next()) |t| (std.fmt.parseInt(u16, t, 10) catch 4000) else 4000;
    return .{ .gs_ip = ip, .gs_port = gs_port };
}

// token routes (ephemeral, PX TTL) — keyed by realm-global token

fn tokenRouteKey(buf: []u8, token: u16) []const u8 {
    return std.mem.print(buf, prefix ++ "troute:{x}", .{token}) catch unreachable;
}

// save durability: Redis holds the live character, Postgres is the store of record. The window
// between a save landing here and reaching Postgres is the one failure that can't be repaired.
// The dirty set is a set of NAMES, not a queue: a flusher reads whatever bytes are current, so
// duplicated/out-of-order work is harmless. Deliberately NOT the character lock — that's gameplay
// ownership; this is durability, and a lock can't do the job since the writer never contends for
// it. TWO RULES: a dirty blob must NEVER carry a TTL, and redis must not evict these keys
// (noeviction, or a dedicated instance).

fn charVerKey(buf: []u8, account: []const u8, charname: []const u8) []const u8 {
    return std.mem.print(buf, prefix ++ "charver:{s}/{s}", .{ account, charname }) catch buf[0..0];
}

/// Record that the stored character is newer than Postgres, and return the version stamped on it.
/// Callers keep that version so the flusher can tell whether it flushed THIS save or an older one.
pub fn markCharDirty(account: []const u8, charname: []const u8) ?u64 {
    var vb: [128]u8 = undefined;
    const verkey = charVerKey(&vb, account, charname);
    if (verkey.len == 0) return null;
    var mb: [96]u8 = undefined;
    const member = std.mem.print(&mb, "{s}/{s}", .{ account, charname }) catch return null;

    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return null;
    // One round trip: this runs on every save.
    var c = CmdBuf{ .fd = fd };
    c.add(&.{ "INCR", verkey });
    c.add(&.{ "SADD", prefix ++ "dirty", member });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return null;
    }
    var r: Reader = .{ .fd = fd };
    const rep = readReply(&r) orelse {
        dropConn(s);
        return null;
    };
    const ver: u64 = switch (rep) {
        .int => |v| @intCast(@max(v, 0)),
        else => {
            dropConn(s);
            return null;
        },
    };
    if (readReply(&r) == null) dropConn(s); // drain SADD, or the connection desyncs
    return ver;
}

/// Up to `out.len` characters whose stored copy is newer than Postgres. Not a claim: several
/// flushers may take the same name and each will write the same current bytes.
pub fn dirtyChars(out: [][]u8, lens: []usize) usize {
    var cb: [16]u8 = undefined;
    const cnt = std.mem.print(&cb, "{d}", .{out.len}) catch return 0;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SRANDMEMBER", prefix ++ "dirty", cnt }) orelse return 0;
    const count = switch (rep) {
        .array_len => |n| if (n <= 0) return 0 else @as(usize, @intCast(n)),
        else => return 0,
    };
    var n: usize = 0;
    for (0..count) |_| {
        const er = readReply(&r) orelse {
            dropConn(s);
            return n;
        };
        const member = switch (er) {
            .bulk => |b| b orelse continue,
            else => {
                dropConn(s);
                return n;
            },
        };
        if (n >= out.len) continue;
        const ln = @min(member.len, out[n].len);
        @memcpy(out[n][0..ln], member[0..ln]);
        lens[n] = ln;
        n += 1;
    }
    return n;
}

/// Current version of a character's stored copy, 0 if it has never been saved.
pub fn charVersion(account: []const u8, charname: []const u8) u64 {
    var vb: [128]u8 = undefined;
    const verkey = charVerKey(&vb, account, charname);
    if (verkey.len == 0) return 0;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", verkey }) orelse return 0;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk 0;
            break :blk std.fmt.parseInt(u64, v, 10) catch 0;
        },
        else => 0,
    };
}

/// Clear the dirty flag, but ONLY if no newer save landed while we were flushing.
///
/// This is the whole correctness argument for the flusher. Clearing unconditionally would drop
/// the flag for a save that reached redis mid-flush and never reached Postgres. Compare and clear
/// in one script so nothing can land between the two.
pub fn clearDirtyIfUnchanged(account: []const u8, charname: []const u8, ver: u64) bool {
    var vb: [128]u8 = undefined;
    const verkey = charVerKey(&vb, account, charname);
    if (verkey.len == 0) return false;
    var mb: [96]u8 = undefined;
    const member = std.mem.print(&mb, "{s}/{s}", .{ account, charname }) catch return false;
    var nb: [24]u8 = undefined;
    const vstr = std.mem.print(&nb, "{d}", .{ver}) catch return false;

    const script =
        \\if redis.call('GET', KEYS[1]) == ARGV[1] then
        \\  return redis.call('SREM', KEYS[2], ARGV[2])
        \\end
        \\return 0
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "2", verkey, prefix ++ "dirty", vstr, member }) orelse return false;
    return switch (rep) {
        .int => |v| v == 1,
        else => false,
    };
}

// character ownership
//
// A character may be in exactly one game. The holder writes its own id into the lock, so it says
// WHO holds it, letting a join be refused with a reason and releasing be safe.
//
// Every mutation is compare-and-swap against that owner id — a release that just DELs is the
// classic distributed-lock bug: a lapsed TTL mid-session lets another game take the character,
// then a blind DEL frees somebody else's lock and two games hold one character.
//
// TTL is a backstop for a holder that dies without releasing; refreshed while the game lives.

fn charLockKey(buf: []u8, account: []const u8, charname: []const u8) []const u8 {
    return std.mem.print(buf, prefix ++ "charlock:{s}/{s}", .{ account, charname }) catch buf[0..0];
}

/// Take the character for `owner`. False if it is held at all — including by the same game.
///
/// A seat, not a game: the engine itself refuses a second client presenting the same character
/// to the same game, so making the claim re-takeable by its own owner would have let the realm
/// say yes to a join the engine then silently drops. The claim is strict.
///
/// Released when the player leaves, the game ends, or (a dead server) the lease expires.
pub fn lockChar(account: []const u8, charname: []const u8, owner: []const u8, ttl_s: u32) bool {
    var kb: [96]u8 = undefined;
    const key = charLockKey(&kb, account, charname);
    if (key.len == 0) return false;
    var pb: [16]u8 = undefined;
    const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    // SET NX first; if it loses, take it anyway when the holder is already us.
    const rep = command(s, &r, &.{ "SET", key, owner, "NX", "PX", px }) orelse return false;
    return switch (rep) {
        .status => true,
        // A nil bulk is SET NX declining: somebody holds it, and that somebody may be the same
        // game. Still a refusal — see above.
        .bulk => |b| b != null,
        else => false,
    };
}

/// Keep the lease alive while the game runs. False if we no longer hold it — which means the
/// lease lapsed and somebody else took the character, and the caller must stop treating it as
/// theirs rather than carry on regardless.
pub fn refreshCharLock(account: []const u8, charname: []const u8, owner: []const u8, ttl_s: u32) bool {
    var kb: [96]u8 = undefined;
    const key = charLockKey(&kb, account, charname);
    if (key.len == 0) return false;
    var pb: [16]u8 = undefined;
    const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
    const script =
        \\if redis.call('GET', KEYS[1]) == ARGV[1] then
        \\  return redis.call('PEXPIRE', KEYS[1], ARGV[2])
        \\end
        \\return 0
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "1", key, owner, px }) orelse return false;
    return switch (rep) {
        .int => |v| v == 1,
        else => false,
    };
}

/// Release, but only if we still hold it. Compare-and-delete in one step, so a lapsed lease
/// cannot make us free the game that took the character after us.
pub fn unlockChar(account: []const u8, charname: []const u8, owner: []const u8) bool {
    var kb: [96]u8 = undefined;
    const key = charLockKey(&kb, account, charname);
    if (key.len == 0) return false;
    const script =
        \\if redis.call('GET', KEYS[1]) == ARGV[1] then
        \\  return redis.call('DEL', KEYS[1])
        \\end
        \\return 0
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "1", key, owner }) orelse return false;
    return switch (rep) {
        .int => |v| v == 1,
        else => false,
    };
}

/// Claim a game name before the game exists. Without this, a second client could be told the
/// name is free, lose the create race at the server, and fail to join what it was just told
/// already exists. TTL is a backstop for a create that dies mid-flight; a successful create
/// replaces this with the game record.
pub fn reserveGameName(name: []const u8, ttl_s: u32) bool {
    var kb: [96]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamename:{s}", .{name}) catch return false;
    var pb: [16]u8 = undefined;
    const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SET", key, "1", "NX", "PX", px }) orelse return false;
    return switch (rep) {
        .status => true,
        .bulk => |b| b != null,
        else => false,
    };
}

/// Whether a create is currently holding this name. Lets a joiner tell "no such game" apart from
/// "the game is being made right now", which are the same thing to a client and very different to
/// the player.
pub fn gameNameReserved(name: []const u8) bool {
    var kb: [96]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamename:{s}", .{name}) catch return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EXISTS", key }) orelse return false;
    return switch (rep) {
        .int => |v| v == 1,
        else => false,
    };
}

/// Give the name back — the create failed, or the game it named has ended.
pub fn releaseGameName(name: []const u8) void {
    var kb: [96]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamename:{s}", .{name}) catch return;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = command(s, &r, &.{ "DEL", key });
}

/// Populate the cache from the store of record, but ONLY if nothing is cached yet. An
/// unconditional write could put OLDER bytes over a newer save that lands mid-miss. SET NX also
/// avoids locking the load: instances that miss together all read, one wins the write, the rest
/// discard what they read.
pub fn cacheCharIfAbsent(account: []const u8, charname: []const u8, bytes: []const u8) bool {
    var ab: [64]u8 = undefined;
    var cb: [64]u8 = undefined;
    const a = sanitize(account, &ab) orelse return false;
    const c = sanitize(charname, &cb) orelse return false;
    var kb: [192]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "char:{s}:{s}", .{ a, c }) catch return false;
    var sb: [192]u8 = undefined;
    const setkey = std.mem.print(&sb, prefix ++ "chars:{s}", .{a}) catch return false;

    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return false;
    var cmd = CmdBuf{ .fd = fd };
    cmd.add(&.{ "SET", key, bytes, "NX" });
    // The account's char-set membership is what listChars reads, so it is not optional — and
    // SADD is idempotent, so re-adding an existing member costs nothing.
    cmd.add(&.{ "SADD", setkey, c });
    cmd.flush();
    if (!cmd.ok) {
        dropConn(s);
        return false;
    }
    var r: Reader = .{ .fd = fd };
    const rep = readReply(&r) orelse {
        dropConn(s);
        return false;
    };
    // A nil reply means somebody else got there first, which is a success for our purposes:
    // the cache holds a copy at least as new as ours.
    const stored = switch (rep) {
        .status, .int => true,
        .bulk => |b| b != null,
        else => false,
    };
    if (readReply(&r) == null) dropConn(s); // drain SADD or the connection desyncs
    return stored;
}

/// Remember that this game holds this character, so its locks can be released when it ends.
///
/// The seat starts out PENDING: the realm has authorised the join, and nothing yet says the
/// player reached the game. A pending seat is not renewed, so if the client never arrives the seat
/// lapses on its own instead of being carried for as long as the game lives — see `sweepGameSeats`.
/// The game server's enter notice makes it a real seat (`confirmGameChar`).
///
/// The game server reports a departure by character name only — it does not carry the account —
/// so the realm has to keep the pairing itself. The set is keyed by game, which is also what
/// makes closing a game able to free everything it held in one step.
///
/// `max` is the game's seat limit and is checked inside the same script that adds the seat, against
/// every seat the game holds, so two joins racing for the last seat cannot both get it. A character
/// already holding a seat is not counted against itself.
pub const SeatResult = enum { taken, full, failed };

pub fn addGameChar(gameid: u32, account: []const u8, charname: []const u8, max: u32) SeatResult {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamechars:{d}", .{gameid}) catch return .failed;
    var pk: [64]u8 = undefined;
    const pend = std.mem.print(&pk, prefix ++ "gamepend:{d}", .{gameid}) catch return .failed;
    var sk: [64]u8 = undefined;
    const seen = std.mem.print(&sk, prefix ++ "gameseen:{d}", .{gameid}) catch return .failed;
    var mb: [96]u8 = undefined;
    const member = std.mem.print(&mb, "{s}/{s}", .{ account, charname }) catch return .failed;
    const script =
        \\if redis.call('SISMEMBER', KEYS[1], ARGV[1]) == 0 and redis.call('SCARD', KEYS[1]) >= tonumber(ARGV[2]) then return 0 end
        \\redis.call('SADD', KEYS[1], ARGV[1])
        \\local t = redis.call('TIME')
        \\redis.call('HSET', KEYS[2], ARGV[1], t[1] * 1000 + math.floor(t[2] / 1000))
        \\redis.call('HDEL', KEYS[3], ARGV[1])
        \\return 1
    ;
    var xb: [16]u8 = undefined;
    const mx = std.mem.print(&xb, "{d}", .{max}) catch return .failed;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    return switch (command(s, &r, &.{ "EVAL", script, "3", key, pend, seen, member, mx }) orelse return .failed) {
        .int => |v| if (v == 0) .full else .taken,
        .status, .bulk => .taken,
        else => .failed,
    };
}

/// A client asking again for the very game it already has a pending seat in takes that seat over
/// instead of being refused by it. Only the same game's own pending seat qualifies: the engine
/// seats one client per character per game, so the earlier attempt cannot also arrive, and the
/// player has already given up on it. A seat the game server confirmed is never taken over.
pub fn retakePendingChar(gameid: u32, account: []const u8, charname: []const u8, owner: []const u8, ttl_s: u32) bool {
    var pk: [64]u8 = undefined;
    const pend = std.mem.print(&pk, prefix ++ "gamepend:{d}", .{gameid}) catch return false;
    var mb: [96]u8 = undefined;
    const member = std.mem.print(&mb, "{s}/{s}", .{ account, charname }) catch return false;
    var kb: [128]u8 = undefined;
    const lockkey = charLockKey(&kb, account, charname);
    if (lockkey.len == 0) return false;
    var tb: [16]u8 = undefined;
    const px = std.mem.print(&tb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
    const script =
        \\if redis.call('HEXISTS', KEYS[1], ARGV[2]) == 0 then return 0 end
        \\if redis.call('GET', KEYS[2]) ~= ARGV[1] then return 0 end
        \\local t = redis.call('TIME')
        \\redis.call('HSET', KEYS[1], ARGV[2], t[1] * 1000 + math.floor(t[2] / 1000))
        \\redis.call('PEXPIRE', KEYS[2], ARGV[3])
        \\return 1
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "2", pend, lockkey, owner, member, px }) orelse return false;
    return switch (rep) {
        .int => |v| v == 1,
        else => false,
    };
}

/// The game server says this character is in the game: the seat is real from here on, and the
/// lease is renewed for as long as the server keeps saying so.
///
/// `account` empty means the server could not name it, and the seat is matched by character name
/// alone, touching every match — the safe direction, since confirming a seat only keeps a lock.
/// `present` marks the game as one whose server sends these notices, which is what lets
/// `sweepGameSeats` expire seats the server stopped reporting. A server that never sends them is
/// never judged by their absence. Returns how many seats were confirmed.
pub fn confirmGameChar(gameid: u32, account: []const u8, charname: []const u8, owner: []const u8, ttl_s: u32, present: bool) usize {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamechars:{d}", .{gameid}) catch return 0;
    var pk: [64]u8 = undefined;
    const pend = std.mem.print(&pk, prefix ++ "gamepend:{d}", .{gameid}) catch return 0;
    var sk: [64]u8 = undefined;
    const seen = std.mem.print(&sk, prefix ++ "gameseen:{d}", .{gameid}) catch return 0;
    var gk: [64]u8 = undefined;
    const guard = std.mem.print(&gk, prefix ++ "gamepresent:{d}", .{gameid}) catch return 0;
    var mb: [96]u8 = undefined;
    const member = if (account.len > 0) (std.mem.print(&mb, "{s}/{s}", .{ account, charname }) catch return 0) else "";
    var sb: [64]u8 = undefined;
    const suffix = std.mem.print(&sb, "/{s}", .{charname}) catch return 0;
    var tb: [16]u8 = undefined;
    const px = std.mem.print(&tb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return 0;
    const script =
        \\local t = redis.call('TIME')
        \\local now = t[1] * 1000 + math.floor(t[2] / 1000)
        \\local function touch(m)
        \\  redis.call('HDEL', KEYS[2], m)
        \\  local lk = ARGV[2] .. m
        \\  local o = redis.call('GET', lk)
        \\  if not o then
        \\    redis.call('SET', lk, ARGV[1], 'PX', ARGV[3])
        \\    o = ARGV[1]
        \\  end
        \\  if o == ARGV[1] then
        \\    redis.call('SADD', KEYS[1], m)
        \\    redis.call('PEXPIRE', lk, ARGV[3])
        \\    redis.call('HSET', KEYS[3], m, now)
        \\    return 1
        \\  end
        \\  return 0
        \\end
        \\if ARGV[6] == '1' then redis.call('SET', KEYS[4], '1', 'PX', ARGV[7]) end
        \\if ARGV[4] ~= '' then return touch(ARGV[4]) end
        \\local n = 0
        \\for _, m in ipairs(redis.call('SMEMBERS', KEYS[1])) do
        \\  if string.sub(m, -string.len(ARGV[5])) == ARGV[5] then n = n + touch(m) end
        \\end
        \\return n
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "4", key, pend, seen, guard, owner, prefix ++ "charlock:", px, member, suffix, if (present) "1" else "0", presence_marker_px }) orelse return 0;
    return switch (rep) {
        .int => |v| @intCast(@max(v, 0)),
        else => 0,
    };
}

/// How long the "this game's server reports presence" marker outlives its last notice.
const presence_marker_px = "21600000";

pub const SeatSweep = struct {
    /// Confirmed seats whose lease was extended.
    renewed: usize = 0,
    /// Pending seats given up on that the game's player count still included.
    unconfirmed: usize = 0,
    /// Confirmed seats the game's server stopped reporting.
    unreported: usize = 0,
};

/// One pass over a live game's seats. Returns what it did.
///
/// The claim is a LEASE, not a permanent lock: `lockChar` takes it with a TTL so a game server
/// that dies without releasing cannot strand a character forever. That only works if something
/// renews it while the game is genuinely alive — otherwise the opposite failure appears, and it is
/// worse than the one the TTL prevents: the lease lapses under a running game, another game takes
/// the character, and two games hold one character with neither able to release the other's.
///
/// But renewing everything a game ever authorised is the third failure: a join whose client never
/// arrived is renewed for as long as the game lives, and locks the player out of their own
/// character. So:
///   - a confirmed seat is renewed;
///   - a pending seat is not, and is dropped once it has been pending for `pending_ms`;
///   - when the game's server reports presence, a confirmed seat unreported for `unreported_ms`
///     is released, which bounds a lost leave notice;
///   - a seat whose lock is no longer this game's is forgotten.
/// Every release is owner-checked, in one script, so a character another game has since taken is
/// never freed by this one.
pub fn sweepGameSeats(gameid: u32, owner: []const u8, ttl_s: u32, pending_ms: u32, unreported_ms: u32) SeatSweep {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamechars:{d}", .{gameid}) catch return .{};
    var pk: [64]u8 = undefined;
    const pend = std.mem.print(&pk, prefix ++ "gamepend:{d}", .{gameid}) catch return .{};
    var sk: [64]u8 = undefined;
    const seen = std.mem.print(&sk, prefix ++ "gameseen:{d}", .{gameid}) catch return .{};
    var gk: [64]u8 = undefined;
    const guard = std.mem.print(&gk, prefix ++ "gamepresent:{d}", .{gameid}) catch return .{};
    var ck: [64]u8 = undefined;
    const counted = std.mem.print(&ck, prefix ++ "gamecount:{d}", .{gameid}) catch return .{};
    var tb: [16]u8 = undefined;
    const px = std.mem.print(&tb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return .{};
    var pb: [16]u8 = undefined;
    const pms = std.mem.print(&pb, "{d}", .{pending_ms}) catch return .{};
    var ub: [16]u8 = undefined;
    const ums = std.mem.print(&ub, "{d}", .{unreported_ms}) catch return .{};
    const script =
        \\local t = redis.call('TIME')
        \\local now = t[1] * 1000 + math.floor(t[2] / 1000)
        \\local watched = redis.call('EXISTS', KEYS[4]) == 1
        \\local lastcount = tonumber(redis.call('GET', KEYS[5])) or 0
        \\local renewed, unconfirmed, unreported = 0, 0, 0
        \\for _, m in ipairs(redis.call('SMEMBERS', KEYS[1])) do
        \\  local lk = ARGV[2] .. m
        \\  local since = tonumber(redis.call('HGET', KEYS[2], m))
        \\  if since then
        \\    if now - since > tonumber(ARGV[4]) then
        \\      if redis.call('GET', lk) == ARGV[1] then redis.call('DEL', lk) end
        \\      redis.call('SREM', KEYS[1], m)
        \\      redis.call('HDEL', KEYS[2], m)
        \\      redis.call('HDEL', KEYS[3], m)
        \\      if since > lastcount then unconfirmed = unconfirmed + 1 end
        \\    end
        \\  elseif redis.call('GET', lk) ~= ARGV[1] then
        \\    redis.call('SREM', KEYS[1], m)
        \\    redis.call('HDEL', KEYS[3], m)
        \\  else
        \\    local last = tonumber(redis.call('HGET', KEYS[3], m))
        \\    if watched and last and now - last > tonumber(ARGV[5]) then
        \\      redis.call('DEL', lk)
        \\      redis.call('SREM', KEYS[1], m)
        \\      redis.call('HDEL', KEYS[3], m)
        \\      unreported = unreported + 1
        \\    else
        \\      if watched and not last then redis.call('HSET', KEYS[3], m, now) end
        \\      redis.call('PEXPIRE', lk, ARGV[3])
        \\      renewed = renewed + 1
        \\    end
        \\  end
        \\end
        \\return {renewed, unconfirmed, unreported}
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "5", key, pend, seen, guard, counted, owner, prefix ++ "charlock:", px, pms, ums }) orelse return .{};
    const n = switch (rep) {
        .array_len => |nn| nn,
        else => return .{},
    };
    if (n != 3) {
        dropConn(s);
        return .{};
    }
    var out: [3]usize = .{ 0, 0, 0 };
    for (&out) |*o| {
        const er = readReply(&r) orelse {
            dropConn(s);
            return .{};
        };
        switch (er) {
            .int => |v| o.* = @intCast(@max(v, 0)),
            else => {
                dropConn(s);
                return .{};
            },
        }
    }
    return .{ .renewed = out[0], .unconfirmed = out[1], .unreported = out[2] };
}

/// Free every character this game holds, and forget the pairing. Returns how many were freed.
///
/// Each release is still owner-checked: a character whose lease lapsed and was taken by another
/// game must not be freed by this one closing. Done in a single script so a character cannot be
/// claimed between the check and the delete.
pub fn releaseGameChars(gameid: u32, owner: []const u8) usize {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamechars:{d}", .{gameid}) catch return 0;
    var pk: [64]u8 = undefined;
    const pend = std.mem.print(&pk, prefix ++ "gamepend:{d}", .{gameid}) catch return 0;
    var sk: [64]u8 = undefined;
    const seen = std.mem.print(&sk, prefix ++ "gameseen:{d}", .{gameid}) catch return 0;
    var gk: [64]u8 = undefined;
    const guard = std.mem.print(&gk, prefix ++ "gamepresent:{d}", .{gameid}) catch return 0;
    var ck: [64]u8 = undefined;
    const counted = std.mem.print(&ck, prefix ++ "gamecount:{d}", .{gameid}) catch return 0;
    const script =
        \\local n = 0
        \\for _, m in ipairs(redis.call('SMEMBERS', KEYS[1])) do
        \\  local lk = ARGV[2] .. m
        \\  if redis.call('GET', lk) == ARGV[1] then
        \\    redis.call('DEL', lk)
        \\    n = n + 1
        \\  end
        \\end
        \\redis.call('DEL', KEYS[1], KEYS[2], KEYS[3], KEYS[4], KEYS[5])
        \\return n
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "5", key, pend, seen, guard, counted, owner, prefix ++ "charlock:" }) orelse return 0;
    return switch (rep) {
        .int => |v| @intCast(@max(v, 0)),
        else => 0,
    };
}

/// Free every character lock held by a game the realm no longer lists.
///
/// A lock's owner is `game:<id>` and the game's record is what the realm lists, kept alive by the
/// game server's own heartbeat. A game server that restarted or was reaped takes its records with
/// it without a CLOSEGAME ever arriving, so what its games held would otherwise stay claimed until
/// the lease ran out. A game with a record is live and keeps its locks; only a lock whose game has
/// no record is freed, and a lock another game has since taken is left alone. The per-game member
/// set goes with it. Owners that are not `game:<id>` are never touched.
/// Returns how many locks were freed.
pub const orphan_charlock_script =
    \\local n = 0
    \\local cur = '0'
    \\repeat
    \\  local res = redis.call('SCAN', cur, 'MATCH', ARGV[1] .. 'charlock:*', 'COUNT', 500)
    \\  cur = res[1]
    \\  for _, k in ipairs(res[2]) do
    \\    local o = redis.call('GET', k)
    \\    if o and string.sub(o, 1, 5) == 'game:' then
    \\      local id = tonumber(string.sub(o, 6))
    \\      if id and redis.call('EXISTS', ARGV[1] .. 'game:byid:' .. string.format('%x', id)) == 0 then
    \\        redis.call('DEL', k)
    \\        local m = string.sub(k, #ARGV[1] + 10)
    \\        redis.call('SREM', ARGV[1] .. 'gamechars:' .. string.sub(o, 6), m)
    \\        redis.call('HDEL', ARGV[1] .. 'gamepend:' .. string.sub(o, 6), m)
    \\        redis.call('HDEL', ARGV[1] .. 'gameseen:' .. string.sub(o, 6), m)
    \\        n = n + 1
    \\      end
    \\    end
    \\  end
    \\until cur == '0'
    \\return n
;

pub fn releaseOrphanCharLocks() usize {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", orphan_charlock_script, "0", prefix }) orelse return 0;
    return switch (rep) {
        .int => |v| @intCast(@max(v, 0)),
        else => 0,
    };
}

/// Free one character this game holds, matched by name because that is all a departure carries.
/// Release the seat this game holds for exactly this character.
///
/// The unambiguous form of `releaseGameCharByName`, for a game server that told us which account
/// the departing player belongs to. Nothing is scanned and nothing is guessed: the member is
/// built, not matched, so a second character with the same name in the same game is untouched.
pub fn releaseGameCharExact(gameid: u32, account: []const u8, charname: []const u8, owner: []const u8) bool {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamechars:{d}", .{gameid}) catch return false;
    var mb: [96]u8 = undefined;
    const member = std.mem.print(&mb, "{s}/{s}", .{ account, charname }) catch return false;
    var lb: [128]u8 = undefined;
    const lockkey = std.mem.print(&lb, prefix ++ "charlock:{s}/{s}", .{ account, charname }) catch return false;
    // The lock is released only if this game still owns it — the same compare-and-swap every other
    // release does. A lapsed lease may already have been taken by somebody else, and a blind DEL
    // would free THEIR claim.
    var pk: [64]u8 = undefined;
    const pend = std.mem.print(&pk, prefix ++ "gamepend:{d}", .{gameid}) catch return false;
    var sk: [64]u8 = undefined;
    const seen = std.mem.print(&sk, prefix ++ "gameseen:{d}", .{gameid}) catch return false;
    const script =
        \\redis.call('HDEL', KEYS[3], ARGV[2])
        \\redis.call('HDEL', KEYS[4], ARGV[2])
        \\if redis.call('SREM', KEYS[1], ARGV[2]) == 0 then return 0 end
        \\if redis.call('GET', KEYS[2]) == ARGV[1] then redis.call('DEL', KEYS[2]) end
        \\return 1
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "4", key, lockkey, pend, seen, owner, member }) orelse return false;
    return switch (rep) {
        .int => |v| v == 1,
        else => false,
    };
}

pub fn releaseGameCharByName(gameid: u32, charname: []const u8, owner: []const u8) bool {
    var kb: [64]u8 = undefined;
    const key = std.mem.print(&kb, prefix ++ "gamechars:{d}", .{gameid}) catch return false;
    var sb: [64]u8 = undefined;
    const suffix = std.mem.print(&sb, "/{s}", .{charname}) catch return false;
    // Two passes, and the second only runs if the first found EXACTLY one match.
    //
    // Members are "account/charname" and the game server reports a departure by character name
    // alone — it never carries the account. Character names are only unique per account on this
    // realm, so a game can legitimately hold two members ending in "/Bob". Releasing the first the
    // set happens to yield (SMEMBERS is unordered) frees a lock belonging to a player who is still
    // in the world; another game then claims that character, both sessions write it, and whichever
    // finishes second silently discards the other. That is a rollback with no failure anywhere.
    //
    // Ambiguity therefore releases NOTHING. The lock lingers until the game ends, where
    // `releaseGameChars` frees everything the game held by gameid and needs no names at all — a
    // late release is a small delay, and the alternative is somebody else's character.
    const script =
        \\local hit, n = nil, 0
        \\for _, m in ipairs(redis.call('SMEMBERS', KEYS[1])) do
        \\  if string.sub(m, -string.len(ARGV[3])) == ARGV[3] then
        \\    hit = m
        \\    n = n + 1
        \\  end
        \\end
        \\if n ~= 1 then return 0 end
        \\local lk = ARGV[2] .. hit
        \\if redis.call('GET', lk) == ARGV[1] then redis.call('DEL', lk) end
        \\redis.call('SREM', KEYS[1], hit)
        \\redis.call('HDEL', KEYS[2], hit)
        \\redis.call('HDEL', KEYS[3], hit)
        \\return 1
    ;
    var pk: [64]u8 = undefined;
    const pend = std.mem.print(&pk, prefix ++ "gamepend:{d}", .{gameid}) catch return false;
    var sk2: [64]u8 = undefined;
    const seen = std.mem.print(&sk2, prefix ++ "gameseen:{d}", .{gameid}) catch return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "3", key, pend, seen, owner, prefix ++ "charlock:", suffix }) orelse return false;
    return switch (rep) {
        .int => |v| v == 1,
        else => false,
    };
}

/// Who holds this character, or null if nobody. The point of storing the owner rather than a
/// bare flag: a refused join can say which game has it instead of failing silently.
pub fn charLockOwner(account: []const u8, charname: []const u8, out: []u8) ?[]const u8 {
    var kb: [96]u8 = undefined;
    const key = charLockKey(&kb, account, charname);
    if (key.len == 0) return null;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return null;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk null;
            const n = @min(v.len, out.len);
            @memcpy(out[0..n], v[0..n]);
            break :blk out[0..n];
        },
        else => null,
    };
}

/// Does redis answer? Used once at startup so an unreachable store is reported as itself rather
/// than as every join mysteriously failing later.
pub fn ping() bool {
    const s2 = acquire();
    defer release(s2);
    var r: Reader = undefined;
    const rep = command(s2, &r, &.{"PING"}) orelse return false;
    return switch (rep) {
        .status => true,
        else => false,
    };
}

/// Next realm-global game token, or null if redis could not answer.
///
/// The token is what a client presents to the gateway, so it has to be unique across the whole
/// realm — a per-process counter hands two realmd instances the same number and the second client
/// is spliced to the first one's game. INCR is atomic across instances, which is the only reason
/// several realmds can mint at once.
///
/// The wire field is 16 bits, so the counter is folded into 1..65535: 0 is skipped because the
/// engine and the game list both read it as "no game". Wrapping is safe in practice — a route
/// lives `route_ttl_s` (60s default), so a collision needs 65535 games inside that window.
pub fn mintToken() ?u16 {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "INCR", prefix ++ "token:seq" }) orelse return null;
    const n = switch (rep) {
        .int => |v| v,
        else => return null,
    };
    // INCR is signed and unbounded; fold to the 16-bit wire field, avoiding 0.
    return @intCast(@as(u64, @bitCast(n)) % 65535 + 1);
}

// the game-server fleet, as every instance sees it
//
// One key per server plus a set to enumerate them. The record carries a TTL refreshed on the
// control link's liveness traffic, so a dead realmd's servers drop out of the shared view
// without anyone having to notice and clean up.

fn gsKey(buf: []u8, gsid: u32) []const u8 {
    return std.mem.print(buf, prefix ++ "gs:{x}", .{gsid}) catch buf[0..0];
}

/// Publish (or refresh) one game server. Called on registration and whenever its load changes.
pub fn registerGs(rec: types.GsRec, ttl_s: u32) bool {
    var kb: [64]u8 = undefined;
    const key = gsKey(&kb, rec.gsid);
    if (key.len == 0) return false;
    // ip[4] ++ port(u16) ++ maxgame(u32) ++ live(u32) ++ full(u8) = 15 bytes, then the server's
    // labels. The tail is append-only for a reason: a reader that predates it stops at 15 and is
    // unaffected, and the Lua that decrements the live count keeps everything from byte 15 on.
    var vb: [15 + types.labels_max]u8 = undefined;
    @memcpy(vb[0..4], &rec.gs_ip);
    std.mem.writeInt(u16, vb[4..6], rec.gs_port, .little);
    std.mem.writeInt(u32, vb[6..10], rec.maxgame, .little);
    std.mem.writeInt(u32, vb[10..14], rec.live_games, .little);
    vb[14] = @intFromBool(rec.full);
    @memcpy(vb[15..][0..rec.labels_len], rec.labels[0..rec.labels_len]);
    const val = vb[0 .. 15 + @as(usize, rec.labels_len)];

    var idb: [16]u8 = undefined;
    const idstr = std.mem.print(&idb, "{x}", .{rec.gsid}) catch return false;

    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return false;
    // SET + SADD in one round trip: this runs on every game create and close.
    var c = CmdBuf{ .fd = fd };
    if (ttl_s > 0) {
        var pb: [16]u8 = undefined;
        const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
        c.add(&.{ "SET", key, val, "PX", px });
    } else {
        c.add(&.{ "SET", key, val });
    }
    c.add(&.{ "SADD", prefix ++ "gs", idstr });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return false;
    }
    var r: Reader = undefined;
    r = .{ .fd = fd };
    var ok = true;
    for (0..2) |_| {
        if (readReply(&r) == null) {
            dropConn(s);
            ok = false;
            break;
        }
    }
    return ok;
}

/// Drop a game server from the shared view — its control connection is gone.
pub fn removeGs(gsid: u32) void {
    var kb: [64]u8 = undefined;
    const key = gsKey(&kb, gsid);
    if (key.len == 0) return;
    var idb: [16]u8 = undefined;
    const idstr = std.mem.print(&idb, "{x}", .{gsid}) catch return;

    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return;
    var c = CmdBuf{ .fd = fd };
    c.add(&.{ "DEL", key });
    c.add(&.{ "SREM", prefix ++ "gs", idstr });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return;
    }
    var r: Reader = .{ .fd = fd };
    for (0..2) |_| {
        if (readReply(&r) == null) {
            dropConn(s);
            return;
        }
    }
}

// dispatch
//
// Create and join travel the store rather than a socket, so the instance that serves a client
// need not be the one a game server happens to be connected to. The payload is the SAME control
// packet the link already carried — one wire format, not two — and the `seq` already in its
// header is the correlation id, so a reply can be matched to its request instead of assumed.
//
// Matching matters here in a way it did not over a socket. One connection with one request in
// flight made "the next reply is mine" true by construction; with several instances dispatching
// to one server it is simply false, and two realmds would take each other's answers.

fn gsQueueKey(buf: []u8, gsid: u32) []const u8 {
    return std.mem.print(buf, prefix ++ "gsq:{x}", .{gsid}) catch buf[0..0];
}

fn gsReplyKey(buf: []u8, seq: u32) []const u8 {
    return std.mem.print(buf, prefix ++ "gsreply:{x}", .{seq}) catch buf[0..0];
}

/// Hand a request to a game server. The TTL is a floor under a server that never reads its queue:
/// the request expires rather than being delivered to it minutes later, by which time the client
/// has long gone.
pub fn pushGsRequest(gsid: u32, packet: []const u8, ttl_s: u32) bool {
    var kb: [64]u8 = undefined;
    const key = gsQueueKey(&kb, gsid);
    if (key.len == 0) return false;
    var pb: [16]u8 = undefined;
    const secs = std.mem.print(&pb, "{d}", .{ttl_s}) catch return false;

    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return false;
    var c = CmdBuf{ .fd = fd };
    c.add(&.{ "RPUSH", key, packet });
    // Refreshed per push, so a queue nobody drains disappears instead of growing forever.
    c.add(&.{ "EXPIRE", key, secs });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return false;
    }
    var r: Reader = .{ .fd = fd };
    var ok = true;
    for (0..2) |_| {
        if (readReply(&r) == null) {
            dropConn(s);
            ok = false;
            break;
        }
    }
    return ok;
}

/// Collect the reply to `seq`, or null if it has not arrived. Consumed as it is read, so a reply
/// is delivered exactly once and a stale one cannot be mistaken for a fresh answer.
pub fn takeGsReply(seq: u32, out: []u8) ?usize {
    var kb: [64]u8 = undefined;
    const key = gsReplyKey(&kb, seq);
    if (key.len == 0) return null;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    // GETDEL: reading and removing must not be two steps, or a retry could take it twice.
    const rep = command(s, &r, &.{ "GETDEL", key }) orelse return null;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk null;
            const n = @min(v.len, out.len);
            @memcpy(out[0..n], v[0..n]);
            break :blk n;
        },
        else => null,
    };
}

// events (game server -> realm)
//
// Create and join are requests with an answer, so they are a queue plus a reply key. A player
// joining or leaving, and a game ending, are neither: the server is telling the realm something
// already true, and nobody is waiting on it. They go onto one shared list that any instance
// drains, which is what lets the server report to "the realm" rather than to whichever realmd it
// happens to hold a socket to.
//
// Order is preserved per server because a list is a list, and that is the only ordering that
// matters: two events about the same game come from the same server.

const gs_event_key = prefix ++ "gsev";

/// Report something that happened on a game server. `cap` bounds the list so a realm with nothing
/// running does not accumulate events forever — the oldest go first, since a player who left an
/// hour ago is not news.
pub fn pushGsEvent(packet: []const u8, cap: u32, ttl_s: u32) bool {
    var cb: [16]u8 = undefined;
    const keep = std.mem.print(&cb, "-{d}", .{cap}) catch return false;
    var pb: [16]u8 = undefined;
    const secs = std.mem.print(&pb, "{d}", .{ttl_s}) catch return false;

    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return false;
    var c = CmdBuf{ .fd = fd };
    c.add(&.{ "RPUSH", gs_event_key, packet });
    c.add(&.{ "LTRIM", gs_event_key, keep, "-1" });
    c.add(&.{ "EXPIRE", gs_event_key, secs });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return false;
    }
    var r: Reader = .{ .fd = fd };
    for (0..3) |_| {
        if (readReply(&r) == null) {
            dropConn(s);
            return false;
        }
    }
    return true;
}

/// Take the next game-server event, oldest first. Null when there is nothing to apply.
///
/// Consumed as it is read, so exactly one instance applies each event. That is safe because every
/// event here is idempotent in effect but not in accounting — a close applied twice would decrement
/// a count that had already gone.
pub fn popGsEvent(out: []u8) ?usize {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "LPOP", gs_event_key }) orelse return null;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk null;
            if (v.len > out.len) break :blk null;
            @memcpy(out[0..v.len], v);
            break :blk v.len;
        },
        else => null,
    };
}

/// How many servers one placement can rule out.
pub const max_exclude = 64;

/// Hex ids, comma separated; the pick scripts wrap the list in commas so a whole id is matched.
fn excludeList(buf: *[max_exclude * 9]u8, exclude: []const u32) []const u8 {
    var n: usize = 0;
    for (exclude[0..@min(exclude.len, max_exclude)]) |g| {
        const part = std.mem.print(buf[n..], "{s}{x}", .{ if (n == 0) "" else ",", g }) catch break;
        n += part.len;
    }
    return buf[0..n];
}

/// Take back a request nobody has read yet. A server that did not answer in time may be down or
/// asleep, and the request would otherwise sit in its queue until it comes back and be served to a
/// client that has long gone (and then collide with the retry). True when it was still queued.
pub fn dropGsRequest(gsid: u32, packet: []const u8) bool {
    var kb: [64]u8 = undefined;
    const key = gsQueueKey(&kb, gsid);
    if (key.len == 0) return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "LREM", key, "0", packet }) orelse return false;
    return switch (rep) {
        .int => |n| n > 0,
        else => false,
    };
}

/// Choose a game server for a new game and reserve a slot on it, in one indivisible step.
///
/// Selecting and then reserving as two operations is a read-modify-write across instances: two
/// realmds both see the same least-loaded server, both pick it, and one of the two games has
/// nowhere to go. A script cannot interleave, so the decision and the claim happen together.
///
/// Deliberately NOT a distributed lock. A lock would need a lease, an owner to verify, and an
/// answer for a holder that dies mid-create; this needs none of those because it never spans two
/// round trips.
///
/// Returns the chosen server's id, or null when every server is full — which is a real answer, not
/// a failure, and the caller has a different thing to tell the player for each.
///
/// Servers in `exclude` never qualify: they are the ones that already failed this very request, and
/// without it a retry after a refusal would pick the same least-loaded server again.
pub fn pickAndReserveGs(exclude: []const u32) ?u32 {
    const script =
        \\local ex = ',' .. ARGV[1] .. ','
        \\local best, bestload
        \\for _, id in ipairs(redis.call('SMEMBERS', KEYS[1])) do
        \\  local rec = redis.call('GET', KEYS[2] .. id)
        \\  if rec and #rec >= 15 and not string.find(ex, ',' .. id .. ',', 1, true) then
        \\    local function u32(o)
        \\      return string.byte(rec,o) + string.byte(rec,o+1)*256
        \\           + string.byte(rec,o+2)*65536 + string.byte(rec,o+3)*16777216
        \\    end
        \\    local maxgame, live, full = u32(7), u32(11), string.byte(rec,15)
        \\    -- A server that said it is full knows something the count cannot see: a finished
        \\    -- game holds its engine slot through the reap window.
        \\    if full == 0 and (maxgame == 0 or live < maxgame) then
        \\      if not bestload or live < bestload then best, bestload = id, live end
        \\    end
        \\  end
        \\end
        \\if not best then return false end
        \\local key = KEYS[2] .. best
        \\local rec = redis.call('GET', key)
        \\local live = string.byte(rec,11) + string.byte(rec,12)*256
        \\          + string.byte(rec,13)*65536 + string.byte(rec,14)*16777216
        \\live = live + 1
        \\local b = string.char(live % 256, math.floor(live/256) % 256,
        \\                      math.floor(live/65536) % 256, math.floor(live/16777216) % 256)
        \\-- Rewrite only the load field, and KEEPTTL so reserving does not extend the server's
        \\-- own lease — that lease is how a dead server disappears, and it is not ours to renew.
        \\redis.call('SET', key, string.sub(rec,1,10) .. b .. string.sub(rec,15), 'KEEPTTL')
        \\return best
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    var exb: [max_exclude * 9]u8 = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "2", prefix ++ "gs", prefix ++ "gs:", excludeList(&exb, exclude) }) orelse return null;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk null;
            break :blk std.fmt.parseInt(u32, v, 16) catch null;
        },
        else => null,
    };
}

/// `pickAndReserveGs`, restricted to servers that publish `key=value` among their labels.
///
/// This is how a fleet running several engines stays usable: a 1.09d character's game has to land
/// on a 1.09d server or the client is handed a world it cannot parse, and "emptiest server" is the
/// wrong answer to that question. Null means no server both matches and has room — a different
/// thing from "the fleet is full", and the caller says so differently.
///
/// A server that does not publish the label at all does not match, deliberately: the alternative
/// is that one unlabelled server answers every request, which is exactly the mis-routing this
/// exists to prevent.
pub fn pickAndReserveGsMatching(key: []const u8, value: []const u8, exclude: []const u32) ?u32 {
    const script =
        \\local want = '\n' .. ARGV[1] .. '=' .. ARGV[2] .. '\n'
        \\local ex = ',' .. ARGV[3] .. ','
        \\local best, bestload
        \\for _, id in ipairs(redis.call('SMEMBERS', KEYS[1])) do
        \\  local rec = redis.call('GET', KEYS[2] .. id)
        \\  if rec and #rec >= 15 and not string.find(ex, ',' .. id .. ',', 1, true) then
        \\    local function u32(o)
        \\      return string.byte(rec,o) + string.byte(rec,o+1)*256
        \\           + string.byte(rec,o+2)*65536 + string.byte(rec,o+3)*16777216
        \\    end
        \\    local maxgame, live, full = u32(7), u32(11), string.byte(rec,15)
        \\    local labels = '\n' .. string.sub(rec,16) .. '\n'
        \\    if full == 0 and (maxgame == 0 or live < maxgame) and
        \\       string.find(labels, want, 1, true) then
        \\      if not bestload or live < bestload then best, bestload = id, live end
        \\    end
        \\  end
        \\end
        \\if not best then return false end
        \\local k = KEYS[2] .. best
        \\local rec = redis.call('GET', k)
        \\local live = string.byte(rec,11) + string.byte(rec,12)*256
        \\          + string.byte(rec,13)*65536 + string.byte(rec,14)*16777216
        \\live = live + 1
        \\local b = string.char(live % 256, math.floor(live/256) % 256,
        \\                      math.floor(live/65536) % 256, math.floor(live/16777216) % 256)
        \\redis.call('SET', k, string.sub(rec,1,10) .. b .. string.sub(rec,15), 'KEEPTTL')
        \\return best
    ;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    var exb: [max_exclude * 9]u8 = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "2", prefix ++ "gs", prefix ++ "gs:", key, value, excludeList(&exb, exclude) }) orelse return null;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk null;
            break :blk std.fmt.parseInt(u32, v, 16) catch null;
        },
        else => null,
    };
}

/// Reserve a slot on ONE named server, the way `pickAndReserveGs` reserves on the one it chose.
/// False when that server is gone, is flagged full, or has no room — which is the whole point: a
/// caller that picked its own server still has to lose the same races the stock pick loses, or the
/// choice would be a way to overfill a server rather than a way to place a game.
///
/// This exists so an extension can decide WHICH server hosts a game (fleet.pickGs) without giving
/// up the atomic reserve; returning a gsid from a snapshot and reserving it in a second round trip
/// would let two instances both place a game on the last free slot.
pub fn reserveGs(gsid: u32) bool {
    const script =
        \\local rec = redis.call('GET', KEYS[1])
        \\if not rec or #rec < 15 then return 0 end
        \\local function u32(o)
        \\  return string.byte(rec,o) + string.byte(rec,o+1)*256
        \\       + string.byte(rec,o+2)*65536 + string.byte(rec,o+3)*16777216
        \\end
        \\local maxgame, live, full = u32(7), u32(11), string.byte(rec,15)
        \\if full ~= 0 then return 0 end
        \\if maxgame ~= 0 and live >= maxgame then return 0 end
        \\live = live + 1
        \\local b = string.char(live % 256, math.floor(live/256) % 256,
        \\                      math.floor(live/65536) % 256, math.floor(live/16777216) % 256)
        \\redis.call('SET', KEYS[1], string.sub(rec,1,10) .. b .. string.sub(rec,15), 'KEEPTTL')
        \\return 1
    ;
    var kb: [64]u8 = undefined;
    const key = gsKey(&kb, gsid);
    if (key.len == 0) return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", script, "1", key }) orelse return false;
    return switch (rep) {
        .int => |i| i == 1,
        else => false,
    };
}

/// Give back a slot reserved by `pickAndReserveGs` when the create it was for did not happen.
///
/// Without this the reservation stands until the server's next heartbeat overwrites the count with
/// the truth, and in that window a server can be passed over for games it has room for. Floors at
/// zero and KEEPTTLs for the same reasons the reservation does.
pub fn releaseGsSlot(gsid: u32) void {
    const script =
        \\local rec = redis.call('GET', KEYS[1])
        \\if not rec or #rec < 15 then return 0 end
        \\local live = string.byte(rec,11) + string.byte(rec,12)*256
        \\          + string.byte(rec,13)*65536 + string.byte(rec,14)*16777216
        \\if live == 0 then return 0 end
        \\live = live - 1
        \\local b = string.char(live % 256, math.floor(live/256) % 256,
        \\                      math.floor(live/65536) % 256, math.floor(live/16777216) % 256)
        \\redis.call('SET', KEYS[1], string.sub(rec,1,10) .. b .. string.sub(rec,15), 'KEEPTTL')
        \\return 1
    ;
    var kb: [64]u8 = undefined;
    const key = gsKey(&kb, gsid);
    if (key.len == 0) return;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = command(s, &r, &.{ "EVAL", script, "1", key });
}

/// Every game server the realm can currently see, from any instance. Members whose record has
/// TTL'd out are pruned from the index as they are found, the same as `snapshotGames`.
pub fn snapshotGs(out: []types.GsRec) usize {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SMEMBERS", prefix ++ "gs" }) orelse return 0;
    const count = switch (rep) {
        .array_len => |nn| if (nn <= 0) return 0 else @as(usize, @intCast(nn)),
        else => return 0,
    };
    var ids: [max_gs_snapshot][16]u8 = undefined;
    var idlen: [max_gs_snapshot]u8 = undefined;
    var got: usize = 0;
    for (0..count) |_| {
        const er = readReply(&r) orelse {
            dropConn(s);
            return 0;
        };
        const member = switch (er) {
            .bulk => |b| b orelse continue,
            else => {
                dropConn(s);
                return 0;
            },
        };
        if (got >= ids.len) continue;
        const ln: u8 = @intCast(@min(member.len, 16));
        @memcpy(ids[got][0..ln], member[0..ln]);
        idlen[got] = ln;
        got += 1;
    }
    if (got == 0) return 0;

    const fd = s.fd orelse return 0;
    var c = CmdBuf{ .fd = fd };
    for (0..got) |i| {
        var gk: [64]u8 = undefined;
        const key = std.mem.print(&gk, prefix ++ "gs:{s}", .{ids[i][0..idlen[i]]}) catch {
            c.ok = false;
            break;
        };
        c.add(&.{ "GET", key });
    }
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return 0;
    }

    var expired: [max_gs_snapshot]bool = @splat(false);
    var any_expired = false;
    var synced = true;
    var n: usize = 0;
    for (0..got) |i| {
        const grep = readReply(&r) orelse {
            dropConn(s);
            synced = false;
            break;
        };
        const val = switch (grep) {
            .bulk => |b| b orelse {
                expired[i] = true;
                any_expired = true;
                continue;
            },
            else => continue,
        };
        if (val.len < 15 or n >= out.len) continue;
        out[n] = .{
            .gsid = std.fmt.parseInt(u32, ids[i][0..idlen[i]], 16) catch continue,
            .gs_ip = .{ val[0], val[1], val[2], val[3] },
            .gs_port = std.mem.readInt(u16, val[4..6], .little),
            .maxgame = std.mem.readInt(u32, val[6..10], .little),
            .live_games = std.mem.readInt(u32, val[10..14], .little),
            .full = val[14] != 0,
        };
        // Anything past the fixed part is what the server says it is. A record written before
        // labels existed simply has none, which reads as "matches no requirement".
        if (val.len > 15) out[n].setLabels(val[15..]);
        n += 1;
    }

    if (any_expired and synced) {
        var args: [max_gs_snapshot + 2][]const u8 = undefined;
        args[0] = "SREM";
        args[1] = prefix ++ "gs";
        var na: usize = 2;
        for (0..got) |i| {
            if (expired[i]) {
                args[na] = ids[i][0..idlen[i]];
                na += 1;
            }
        }
        if (na > 2) {
            var rr: Reader = undefined;
            _ = command(s, &rr, args[0..na]);
        }
    }
    return n;
}

/// Bound on one fleet snapshot.
const max_gs_snapshot = 64;

pub fn recordTokenRoute(token: u16, gs_ip: [4]u8, gs_port: u16, real_gameid: u32, ttl_s: u32) bool {
    var kb: [64]u8 = undefined;
    const key = tokenRouteKey(&kb, token);
    // Packed binary route: ip[4] ++ port(u16 LE) ++ gameid(u32 LE) = 10 bytes. Redis is
    // binary-safe, so the d2ingress reads these 10 bytes directly — no string parsing.
    var vb: [10]u8 = undefined;
    @memcpy(vb[0..4], &gs_ip);
    std.mem.writeInt(u16, vb[4..6], gs_port, .little);
    std.mem.writeInt(u32, vb[6..10], real_gameid, .little);
    const body: []const u8 = &vb;

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = if (ttl_s > 0) blk: {
        var pb: [16]u8 = undefined;
        const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
        break :blk command(s, &r, &.{ "SET", key, body, "PX", px });
    } else command(s, &r, &.{ "SET", key, body });
    return switch (rep orelse return false) {
        .status, .bulk, .int => true,
        .array_len, .err => false,
    };
}

pub fn lookupTokenRoute(token: u16) ?TokenRoute {
    var kb: [64]u8 = undefined;
    const key = tokenRouteKey(&kb, token);

    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", key }) orelse return null;
    const val = switch (rep) {
        .bulk => |b| b orelse return null,
        else => return null,
    };
    if (val.len < 10) return null; // packed: ip[4] ++ port(u16 LE) ++ gameid(u32 LE)
    return .{
        .gs_ip = val[0..4].*,
        .gs_port = std.mem.readInt(u16, val[4..6], .little),
        .gameid = std.mem.readInt(u32, val[6..10], .little),
    };
}

// housekeeping

pub fn healthy() bool {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{"PING"}) orelse return false;
    return switch (rep) {
        .status => |txt| std.mem.eql(u8, txt, "PONG"),
        else => false,
    };
}

test "a command encodes as one RESP array of bulk strings" {
    var c = CmdBuf{ .fd = undefined }; // small enough that nothing flushes to the socket
    c.add(&.{ "GET", prefix ++ "game:meph" });
    try std.testing.expect(c.ok);
    try std.testing.expectEqualStrings("*2\r\n$3\r\nGET\r\n$16\r\nrealmd:game:meph\r\n", c.buf[0..c.len]);
}

test "a pipeline is several commands in one buffer" {
    var c = CmdBuf{ .fd = undefined };
    c.add(&.{ "GET", "a" });
    c.add(&.{ "GET", "b" });
    try std.testing.expectEqualStrings(
        "*2\r\n$3\r\nGET\r\n$1\r\na\r\n" ++ "*2\r\n$3\r\nGET\r\n$1\r\nb\r\n",
        c.buf[0..c.len],
    );
}

test "pipelined replies parse back to back, nulls included" {
    var r = Reader{ .fd = undefined };
    const stream = "$2\r\nhi\r\n" ++ "$-1\r\n" ++ ":7\r\n" ++ "$4\r\na\r\nb\r\n";
    @memcpy(r.buf[0..stream.len], stream);
    r.fill = stream.len;
    try std.testing.expectEqualStrings("hi", readReply(&r).?.bulk.?);
    try std.testing.expect(readReply(&r).?.bulk == null); // an expired game
    try std.testing.expectEqual(@as(i64, 7), readReply(&r).?.int);
    // binary-safe: a CRLF inside the payload is payload, not a frame boundary
    try std.testing.expectEqualStrings("a\r\nb", readReply(&r).?.bulk.?);
}

test "the reader compacts consumed bytes so a long pipeline fits" {
    var r = Reader{ .fd = undefined };
    const one = "$2\r\nhi\r\n";
    @memcpy(r.buf[0..one.len], one);
    r.fill = one.len;
    _ = readReply(&r);
    try std.testing.expectEqual(r.fill, r.pos); // everything buffered has been consumed
    r.fd = -1; // a read on this fails, so fillMore returns false AFTER compacting
    _ = r.fillMore();
    try std.testing.expectEqual(@as(usize, 0), r.pos);
    try std.testing.expectEqual(@as(usize, 0), r.fill);
}

test "the pool hands every concurrent caller its own connection slot" {
    const a = acquire();
    const b = acquire();
    try std.testing.expect(a != b);
    release(a);
    release(b);
    var seen: [POOL_N]bool = @splat(false);
    var held: [POOL_N]*Slot = undefined;
    for (&held) |*h| {
        h.* = acquire();
        const idx = (@intFromPtr(h.*) - @intFromPtr(&slots[0])) / @sizeOf(Slot);
        try std.testing.expect(!seen[idx]); // the whole pool, each slot exactly once
        seen[idx] = true;
    }
    for (held) |h| release(h);
}

test "a slot's connection is dropped independently of the rest of the pool" {
    const a = acquire();
    defer release(a);
    a.fd = 4242; // pretend it connected
    const b = acquire();
    defer release(b);
    b.fd = null;
    dropConn(b); // must not disturb a's connection
    try std.testing.expectEqual(@as(?net.Socket, 4242), a.fd);
    a.fd = null; // leave the pool as we found it
}

// chat (cross-instance)
//
// Chat used to be a process-global table keyed by socket, which made two realmd instances two
// disjoint channels wearing the same name: talk did not cross, a whisper could not find someone
// on the other instance, and the user list showed half the room. None of that degrades visibly —
// it just looks like the other players are not there.
//
// So the room lives here and the sockets stay local. Each instance keeps its own members (it owns
// their connections) and publishes them into a per-channel hash; anything that has to reach a
// member somewhere else is handed to that instance's inbox. Local delivery never makes a round
// trip, which keeps the common case — everyone in one channel on one instance — exactly as fast
// as it was.
//
// The records are opaque here on purpose: their shape is chat's business, and this module has no
// reason to know what a statstring is.

fn chanKey(buf: []u8, channel: []const u8) ?[]const u8 {
    return std.mem.print(buf, prefix ++ "chan:{s}", .{channel}) catch null;
}

fn chatUserKey(buf: []u8, name: []const u8) ?[]const u8 {
    return std.mem.print(buf, prefix ++ "chatuser:{s}", .{name}) catch null;
}

/// Publish a member: into the channel's roster, and into a by-name index so a whisper can find
/// which instance holds them without reading every channel.
///
/// The index carries a TTL and the caller refreshes it; that is what makes an instance which died
/// without tidying up disappear rather than haunting the roster forever.
pub fn chatPutMember(channel: []const u8, name: []const u8, rec: []const u8, ttl_s: u32) bool {
    var ck: [96]u8 = undefined;
    var uk: [96]u8 = undefined;
    const chan = chanKey(&ck, channel) orelse return false;
    const user = chatUserKey(&uk, name) orelse return false;
    var pb: [16]u8 = undefined;
    const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;

    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return false;
    var c = CmdBuf{ .fd = fd };
    c.add(&.{ "HSET", chan, name, rec });
    c.add(&.{ "SET", user, rec, "PX", px });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return false;
    }
    var r: Reader = .{ .fd = fd };
    for (0..2) |_| {
        if (readReply(&r) == null) {
            dropConn(s);
            return false;
        }
    }
    return true;
}

/// Refresh only the by-name index, without putting them in a channel roster. A player who went
/// off to a game, or left the channel, is still online and still whisperable — they are just not
/// in the room any more, so channel talk must stop reaching them while /whois keeps working.
pub fn chatPutIndex(name: []const u8, rec: []const u8, ttl_s: u32) bool {
    var uk: [96]u8 = undefined;
    const user = chatUserKey(&uk, name) orelse return false;
    var pb: [16]u8 = undefined;
    const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    return command(s, &r, &.{ "SET", user, rec, "PX", px }) != null;
}

/// Take a member out of a channel. Called on leave, on disconnect, and when someone goes off to
/// play — a player in a game is still connected but is not in the room.
pub fn chatDelMember(channel: []const u8, name: []const u8, drop_index: bool) void {
    var ck: [96]u8 = undefined;
    var uk: [96]u8 = undefined;
    const chan = chanKey(&ck, channel) orelse return;
    const user = chatUserKey(&uk, name) orelse return;
    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return;
    var c = CmdBuf{ .fd = fd };
    c.add(&.{ "HDEL", chan, name });
    if (drop_index) c.add(&.{ "DEL", user });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return;
    }
    var r: Reader = .{ .fd = fd };
    for (0..(if (drop_index) @as(usize, 2) else 1)) |_| {
        if (readReply(&r) == null) {
            dropConn(s);
            return;
        }
    }
}

/// Everyone in a channel, across every instance. `cb` is called per member with the name and its
/// record; both point into a shared buffer and are only valid for that call.
pub fn chatRoster(channel: []const u8, ctx: anytype, cb: *const fn (@TypeOf(ctx), []const u8, []const u8) void) usize {
    var ck: [96]u8 = undefined;
    const chan = chanKey(&ck, channel) orelse return 0;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "HGETALL", chan }) orelse return 0;
    const count = switch (rep) {
        .array_len => |n| if (n <= 0) return 0 else @as(usize, @intCast(n)),
        else => return 0,
    };
    // HGETALL returns a flat field,value,field,value stream.
    var namebuf: [64]u8 = undefined;
    var namelen: usize = 0;
    var n: usize = 0;
    for (0..count) |i| {
        const er = readReply(&r) orelse {
            dropConn(s);
            return n;
        };
        const v = switch (er) {
            .bulk => |b| b orelse continue,
            else => continue,
        };
        if (i % 2 == 0) {
            namelen = @min(v.len, namebuf.len);
            @memcpy(namebuf[0..namelen], v[0..namelen]);
        } else {
            cb(ctx, namebuf[0..namelen], v);
            n += 1;
        }
    }
    return n;
}

/// How many are in a channel, realm-wide. Its own call because deciding who gets channel-operator
/// needs a count and nothing else.
pub fn chatChannelSize(channel: []const u8) usize {
    var ck: [96]u8 = undefined;
    const chan = chanKey(&ck, channel) orelse return 0;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "HLEN", chan }) orelse return 0;
    return switch (rep) {
        .int => |v| if (v > 0) @intCast(v) else 0,
        else => 0,
    };
}

/// Find one member by name, wherever they are. Null when nobody by that name is online.
pub fn chatFindMember(name: []const u8, out: []u8) ?usize {
    var uk: [96]u8 = undefined;
    const user = chatUserKey(&uk, name) orelse return null;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", user }) orelse return null;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk null;
            if (v.len > out.len) break :blk null;
            @memcpy(out[0..v.len], v);
            break :blk v.len;
        },
        else => null,
    };
}

fn chatInboxKey(buf: []u8, instance: u32) ?[]const u8 {
    return std.mem.print(buf, prefix ++ "chatin:{x}", .{instance}) catch null;
}

/// Hand an event to another instance to deliver to its own members.
pub fn chatPush(instance: u32, packet: []const u8, ttl_s: u32) bool {
    var kb: [64]u8 = undefined;
    const key = chatInboxKey(&kb, instance) orelse return false;
    var pb: [16]u8 = undefined;
    const secs = std.mem.print(&pb, "{d}", .{ttl_s}) catch return false;
    const s = acquire();
    defer release(s);
    const fd = s.fd orelse ensureConn(s) orelse return false;
    var c = CmdBuf{ .fd = fd };
    c.add(&.{ "RPUSH", key, packet });
    // A chat line nobody drained is worthless in a minute's time, and an inbox for an instance
    // that has gone must not grow without bound.
    c.add(&.{ "EXPIRE", key, secs });
    c.flush();
    if (!c.ok) {
        dropConn(s);
        return false;
    }
    var r: Reader = .{ .fd = fd };
    for (0..2) |_| {
        if (readReply(&r) == null) {
            dropConn(s);
            return false;
        }
    }
    return true;
}

/// Take the next event addressed to this instance.
pub fn chatPop(instance: u32, out: []u8) ?usize {
    var kb: [64]u8 = undefined;
    const key = chatInboxKey(&kb, instance) orelse return null;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "LPOP", key }) orelse return null;
    return switch (rep) {
        .bulk => |b| blk: {
            const v = b orelse break :blk null;
            if (v.len > out.len) break :blk null;
            @memcpy(out[0..v.len], v);
            break :blk v.len;
        },
        else => null,
    };
}

// who is logged on (cross-instance)
//
// Chat publishes the people in a channel or a game. That is not everyone who is logged on: a player
// on the character screen holds a realm connection and is in no room at all, and an operator asking
// who is online — or reaching for a kick — means them too. So each instance also publishes its
// logged-on connections, one hash per instance, and the hash expires as a whole when the instance
// stops refreshing it: an instance that died takes its players off the list with it, instead of
// leaving ghosts nobody can kick.
//
// The records are opaque here, as chat's are.

fn onlineKey(buf: []u8, instance: u32) ?[]const u8 {
    return std.mem.print(buf, prefix ++ "online:{x}", .{instance}) catch null;
}

/// Publish one connection. `field` identifies it within the instance (the socket), so a second
/// connection of the same player is a second row rather than an overwrite.
pub fn onlinePut(instance: u32, field: []const u8, rec: []const u8, ttl_s: u32) bool {
    var kb: [64]u8 = undefined;
    const key = onlineKey(&kb, instance) orelse return false;
    var pb: [16]u8 = undefined;
    const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    return pipeline(s, &r, &.{
        &.{ "HSET", key, field, rec },
        &.{ "PEXPIRE", key, px },
    });
}

pub fn onlineDel(instance: u32, field: []const u8) void {
    var kb: [64]u8 = undefined;
    const key = onlineKey(&kb, instance) orelse return;
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    _ = command(s, &r, &.{ "HDEL", key, field });
}

/// Replace everything an instance has published with exactly `fields`/`recs`, and re-arm the
/// expiry. Whole rather than field by field because a removal that failed (redis briefly away
/// while a player logged off) would otherwise leave that row until the instance itself went.
pub const online_replace_script =
    \\redis.call('DEL', KEYS[1])
    \\for i = 2, #ARGV, 2 do redis.call('HSET', KEYS[1], ARGV[i], ARGV[i + 1]) end
    \\if #ARGV > 1 then redis.call('PEXPIRE', KEYS[1], ARGV[1]) end
    \\return 1
;

pub const online_max_rows = 2048;

pub fn onlineReplace(instance: u32, fields: []const []const u8, recs: []const []const u8, ttl_s: u32) bool {
    if (fields.len != recs.len or fields.len > online_max_rows) return false;
    var kb: [64]u8 = undefined;
    const key = onlineKey(&kb, instance) orelse return false;
    var pb: [16]u8 = undefined;
    const px = std.mem.print(&pb, "{d}", .{@as(u64, ttl_s) * 1000}) catch return false;
    var args: [5 + 2 * online_max_rows][]const u8 = undefined;
    args[0] = "EVAL";
    args[1] = online_replace_script;
    args[2] = "1";
    args[3] = key;
    args[4] = px;
    var n: usize = 5;
    for (fields, recs) |f, v| {
        args[n] = f;
        args[n + 1] = v;
        n += 2;
    }
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, args[0..n]) orelse return false;
    return rep != .err;
}

/// Every published connection on every instance, as one flat list of records. A script so the
/// scan and the reads are one round trip; the realm is small enough that the whole list fits one
/// reply, and an admin page is the only thing that asks.
pub const online_all_script =
    \\local out = {}
    \\local cur = '0'
    \\repeat
    \\  local res = redis.call('SCAN', cur, 'MATCH', ARGV[1] .. 'online:*', 'COUNT', 200)
    \\  cur = res[1]
    \\  for _, k in ipairs(res[2]) do
    \\    for _, v in ipairs(redis.call('HVALS', k)) do out[#out + 1] = v end
    \\  end
    \\until cur == '0'
    \\return out
;

/// `cb` sees each record once; the slice is only valid for that call.
pub fn onlineAll(ctx: anytype, cb: *const fn (@TypeOf(ctx), []const u8) void) usize {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "EVAL", online_all_script, "0", prefix }) orelse return 0;
    const count = switch (rep) {
        .array_len => |n| if (n <= 0) return 0 else @as(usize, @intCast(n)),
        else => return 0,
    };
    var n: usize = 0;
    for (0..count) |_| {
        const er = readReply(&r) orelse {
            dropConn(s);
            return n;
        };
        switch (er) {
            .bulk => |b| if (b) |v| {
                cb(ctx, v);
                n += 1;
            },
            else => {},
        }
    }
    return n;
}

// Tests that need a real redis run only when REALM_TEST_REDIS names one (host:port), and only against
// a server that carries the marker key below, so that a test never writes into a realm's own redis.
// Create the marker on a throwaway server with: SET realmd:test-instance 1

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

fn testRedis() !void {
    const addr = getenv("REALM_TEST_REDIS") orelse return error.SkipZigTest;
    init(std.mem.span(addr));
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "GET", prefix ++ "test-instance" }) orelse return error.SkipZigTest;
    switch (rep) {
        .bulk => |b| if (b == null) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
}

test "several tickets of one account live side by side and each is spent once" {
    try testRedis();
    const acct = "ticket-test-acc";
    var kb: [128]u8 = undefined;
    const key = ticketKey(&kb, acct).?;
    {
        const s = acquire();
        defer release(s);
        var r: Reader = undefined;
        _ = command(s, &r, &.{ "DEL", key });
    }
    defer {
        const s = acquire();
        defer release(s);
        var r: Reader = undefined;
        _ = command(s, &r, &.{ "DEL", key });
    }

    var tickets: [16][8]u8 = undefined;
    for (&tickets, 0..) |*t, i| {
        _ = std.mem.print(t, "tkt{d:0>5}", .{i}) catch unreachable;
        try std.testing.expect(putLoginTicket(acct, t, 300));
    }
    {
        const s = acquire();
        defer release(s);
        var r: Reader = undefined;
        const rep = command(s, &r, &.{ "PTTL", key }).?;
        try std.testing.expect(rep.int > 0 and rep.int <= 300_000);
    }
    // A wrong ticket fails and spends nobody else's.
    try std.testing.expect(!redeemLoginTicket(acct, "nope0000"));
    // In a scrambled order, every one succeeds, once.
    var prng = std.Random.DefaultPrng.init(0x7d2);
    var order: [16]usize = undefined;
    for (&order, 0..) |*o, i| o.* = i;
    prng.random().shuffle(usize, &order);
    for (order) |i| try std.testing.expect(redeemLoginTicket(acct, &tickets[i]));
    for (order) |i| try std.testing.expect(!redeemLoginTicket(acct, &tickets[i]));

    // The list holds 32: the oldest of 40 are dropped, and takeLoginTicket pops the oldest left.
    for (0..40) |i| {
        var t: [8]u8 = undefined;
        _ = std.mem.print(&t, "cap{d:0>5}", .{i}) catch unreachable;
        try std.testing.expect(putLoginTicket(acct, &t, 300));
    }
    try std.testing.expect(!redeemLoginTicket(acct, "cap00007"));
    var out: [32]u8 = undefined;
    const n = takeLoginTicket(acct, &out);
    try std.testing.expectEqualStrings("cap00008", out[0..n]);
    var left: usize = 0;
    while (takeLoginTicket(acct, &out) != 0) left += 1;
    try std.testing.expectEqual(@as(usize, 31), left);

    // A key left by the single-ticket format is replaced, not an error.
    {
        const s = acquire();
        defer release(s);
        var r: Reader = undefined;
        _ = command(s, &r, &.{ "SET", key, "oldformat" });
    }
    try std.testing.expect(putLoginTicket(acct, "fresh001", 300));
    try std.testing.expect(redeemLoginTicket(acct, "fresh001"));
    try std.testing.expect(!redeemLoginTicket(acct, "oldformat"));
}

/// A connected local pair standing in for the redis socket: the test writes the "server" side.
fn fakePair() ![2]net.Socket {
    var fds: [2]c_int = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPair;
    return fds;
}

extern "c" fn usleep(usec: c_uint) c_int;

fn sendThenClose(fd: net.Socket, parts: []const []const u8) void {
    for (parts) |p| {
        _ = std.c.write(fd, p.ptr, p.len);
        _ = usleep(20_000);
    }
    net.closeSocket(fd);
}

test "a reply cut off by a closed connection is an error, not a panic" {
    const p = try fakePair();
    defer net.closeSocket(p[0]);
    const t = try std.Thread.spawn(.{}, sendThenClose, .{ p[1], &[_][]const u8{"$10\r\nabc"} });
    var r = Reader{ .fd = p[0] };
    try std.testing.expect(readReply(&r) == null);
    t.join();
}

test "a closed connection with nothing sent is an error" {
    const p = try fakePair();
    defer net.closeSocket(p[0]);
    net.closeSocket(p[1]);
    var r = Reader{ .fd = p[0] };
    try std.testing.expect(readReply(&r) == null);
}

test "a lone CRLF where a reply should start is an error, not a panic" {
    const p = try fakePair();
    defer net.closeSocket(p[0]);
    const t = try std.Thread.spawn(.{}, sendThenClose, .{ p[1], &[_][]const u8{"\r\n"} });
    var r = Reader{ .fd = p[0] };
    try std.testing.expect(readReply(&r) == null);
    t.join();
}

test "a reply split across several reads is reassembled" {
    const p = try fakePair();
    defer net.closeSocket(p[0]);
    const t = try std.Thread.spawn(.{}, sendThenClose, .{ p[1], &[_][]const u8{ "$1", "0\r\nabc", "defghij", "\r", "\n" } });
    var r = Reader{ .fd = p[0] };
    try std.testing.expectEqualStrings("abcdefghij", readReply(&r).?.bulk.?);
    t.join();
}

test "a READONLY reply drops the pooled connection and the command is retried on a fresh one" {
    // Nothing listens on port 1, so the retry's dial fails: what the test sees is that the replica's
    // connection was dropped (not kept for the next caller) and that the retry was attempted.
    const saved_port = port;
    port = 1;
    defer port = saved_port;
    const p = try fakePair();
    defer net.closeSocket(p[1]);
    const ro = "-READONLY You can't write against a read only replica.\r\n";
    _ = std.c.write(p[1], ro, ro.len);
    var slot = Slot{ .fd = p[0] };
    const s = &slot;
    wrong_node = false;
    var r: Reader = undefined;
    const rep = command(s, &r, &.{ "SET", "k", "v" });
    try std.testing.expect(rep == null); // the retry could not connect, so there is no reply
    try std.testing.expect(s.fd == null); // and the replica's connection is gone
    try std.testing.expect(!wrong_node);
}

test "READONLY and MASTERDOWN mark the connection, other errors do not" {
    const p = try fakePair();
    defer net.closeSocket(p[0]);
    defer net.closeSocket(p[1]);
    wrong_node = false;
    var r = Reader{ .fd = p[0] };
    _ = std.c.write(p[1], "-ERR nope\r\n", 11);
    try std.testing.expect(readReply(&r).? == .err);
    try std.testing.expect(!wrong_node);
    const md = "-MASTERDOWN Link with MASTER is down\r\n";
    _ = std.c.write(p[1], md, md.len);
    try std.testing.expect(readReply(&r).? == .err);
    try std.testing.expect(wrong_node);
    // A caller that never looked still hands back a connection that is not reused.
    var slot = Slot{ .fd = null };
    slot.lock.lock();
    release(&slot);
    try std.testing.expect(!wrong_node);
}

test "a game name with spaces and capitals keys to a folded, storable key" {
    var nb: [64]u8 = undefined;
    try std.testing.expectEqualStrings("d09 over up", gameKey("D09 Over Up", &nb).?);
    try std.testing.expectEqualStrings("jan3", gameKey("Jan3", &nb).?);
    try std.testing.expect(gameKey("", &nb) == null);
    try std.testing.expect(gameKey("a\nb", &nb) == null);
}

test "a restarted server's games release their characters, a live game's are kept" {
    try testRedis();
    {
        const s = acquire();
        defer release(s);
        var r: Reader = undefined;
        // game 10 (hex a) is live and has a record; game 11 (hex b) lost its server and has none
        _ = command(s, &r, &.{ "SET", prefix ++ "game:byid:a", "live" });
        _ = command(s, &r, &.{ "DEL", prefix ++ "game:byid:b" });
    }
    defer {
        const s = acquire();
        defer release(s);
        var r: Reader = undefined;
        _ = command(s, &r, &.{ "DEL", prefix ++ "game:byid:a", prefix ++ "gamechars:10", prefix ++ "gamechars:11", prefix ++ "gamepend:10", prefix ++ "gamepend:11", prefix ++ "gameseen:10", prefix ++ "gameseen:11" });
        _ = command(s, &r, &.{ "DEL", prefix ++ "charlock:orphan/Alive", prefix ++ "charlock:orphan/Stuck", prefix ++ "charlock:orphan/Other" });
    }
    try std.testing.expect(lockChar("orphan", "Alive", "game:10", 300));
    try std.testing.expect(addGameChar(10, "orphan", "Alive", 8) == .taken);
    try std.testing.expect(lockChar("orphan", "Stuck", "game:11", 300));
    try std.testing.expect(addGameChar(11, "orphan", "Stuck", 8) == .taken);
    try std.testing.expect(lockChar("orphan", "Other", "someone-else", 300));

    // Other locks on the redis may belong to games that are gone too, so count only ours.
    try std.testing.expect(releaseOrphanCharLocks() >= 1);

    var ob: [64]u8 = undefined;
    try std.testing.expectEqualStrings("game:10", charLockOwner("orphan", "Alive", &ob).?);
    try std.testing.expect(charLockOwner("orphan", "Stuck", &ob) == null);
    try std.testing.expectEqualStrings("someone-else", charLockOwner("orphan", "Other", &ob).?);
    // the freed character can be taken by its next game
    try std.testing.expect(lockChar("orphan", "Stuck", "game:10", 300));
    // nothing of ours left to free on a second pass
    _ = releaseOrphanCharLocks();
    try std.testing.expect(charLockOwner("orphan", "Stuck", &ob) != null);
}

fn testForget(gameid: u32, chars: []const []const u8) void {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    var kb: [5][64]u8 = undefined;
    const names = [_][]const u8{ "gamechars", "gamepend", "gameseen", "gamepresent", "gamecount" };
    for (names, 0..) |n, i| {
        const k = std.mem.print(&kb[i], prefix ++ "{s}:{d}", .{ n, gameid }) catch continue;
        _ = command(s, &r, &.{ "DEL", k });
    }
    for (chars) |c| {
        var lb: [96]u8 = undefined;
        const k = std.mem.print(&lb, prefix ++ "charlock:acc/{s}", .{c}) catch continue;
        _ = command(s, &r, &.{ "DEL", k });
    }
}

fn testIsMember(gameid: u32, set: []const u8, member: []const u8) bool {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    var kb: [64]u8 = undefined;
    const k = std.mem.print(&kb, prefix ++ "{s}:{d}", .{ set, gameid }) catch return false;
    const cmd: []const u8 = if (std.mem.eql(u8, set, "gamechars")) "SISMEMBER" else "HEXISTS";
    const rep = command(s, &r, &.{ cmd, k, member }) orelse return false;
    return switch (rep) {
        .int => |v| v == 1,
        else => false,
    };
}

test "a join the server never confirmed is let go, and the character can be taken again" {
    try testRedis();
    const gid: u32 = 910001;
    testForget(gid, &.{"Ghost"});
    defer testForget(gid, &.{"Ghost"});
    try std.testing.expect(lockChar("acc", "Ghost", "game:910001", 60));
    try std.testing.expect(addGameChar(gid, "acc", "Ghost", 8) == .taken);
    // Not yet past its time: left alone, and not renewed either.
    var sw = sweepGameSeats(gid, "game:910001", 300, 60_000, 240_000);
    try std.testing.expectEqual(@as(usize, 0), sw.renewed);
    try std.testing.expectEqual(@as(usize, 0), sw.unconfirmed);
    try std.testing.expect(testIsMember(gid, "gamechars", "acc/Ghost"));
    _ = usleep(20_000);
    sw = sweepGameSeats(gid, "game:910001", 300, 10, 240_000);
    try std.testing.expectEqual(@as(usize, 1), sw.unconfirmed);
    var ob: [64]u8 = undefined;
    try std.testing.expect(charLockOwner("acc", "Ghost", &ob) == null);
    try std.testing.expect(!testIsMember(gid, "gamechars", "acc/Ghost"));
    try std.testing.expect(!testIsMember(gid, "gamepend", "acc/Ghost"));
    try std.testing.expect(lockChar("acc", "Ghost", "game:910002", 60));
    testForget(910002, &.{});
}

test "a confirmed seat is renewed and a leave clears the member set as well as the lock" {
    try testRedis();
    const gid: u32 = 910003;
    testForget(gid, &.{"Real"});
    defer testForget(gid, &.{"Real"});
    try std.testing.expect(lockChar("acc", "Real", "game:910003", 60));
    try std.testing.expect(addGameChar(gid, "acc", "Real", 8) == .taken);
    try std.testing.expectEqual(@as(usize, 1), confirmGameChar(gid, "acc", "Real", "game:910003", 300, false));
    try std.testing.expect(!testIsMember(gid, "gamepend", "acc/Real"));
    _ = usleep(20_000);
    // Long past any pending time, and still ours: a confirmed seat is never judged by that clock.
    var sw = sweepGameSeats(gid, "game:910003", 300, 10, 240_000);
    try std.testing.expectEqual(@as(usize, 1), sw.renewed);
    try std.testing.expectEqual(@as(usize, 0), sw.unconfirmed);
    try std.testing.expect(releaseGameCharExact(gid, "acc", "Real", "game:910003"));
    var ob: [64]u8 = undefined;
    try std.testing.expect(charLockOwner("acc", "Real", &ob) == null);
    try std.testing.expect(!testIsMember(gid, "gamechars", "acc/Real"));
    try std.testing.expect(!testIsMember(gid, "gameseen", "acc/Real"));
    sw = sweepGameSeats(gid, "game:910003", 300, 10, 240_000);
    try std.testing.expectEqual(@as(usize, 0), sw.renewed);
}

test "a seat whose lock another game took is forgotten, not renewed" {
    try testRedis();
    const gid: u32 = 910004;
    testForget(gid, &.{"Moved"});
    defer testForget(gid, &.{"Moved"});
    try std.testing.expect(lockChar("acc", "Moved", "game:910004", 60));
    try std.testing.expect(addGameChar(gid, "acc", "Moved", 8) == .taken);
    _ = confirmGameChar(gid, "acc", "Moved", "game:910004", 300, false);
    try std.testing.expect(unlockChar("acc", "Moved", "game:910004"));
    try std.testing.expect(lockChar("acc", "Moved", "game:910005", 60));
    const sw = sweepGameSeats(gid, "game:910004", 300, 60_000, 240_000);
    try std.testing.expectEqual(@as(usize, 0), sw.renewed);
    try std.testing.expect(!testIsMember(gid, "gamechars", "acc/Moved"));
    var ob: [64]u8 = undefined;
    try std.testing.expectEqualStrings("game:910005", charLockOwner("acc", "Moved", &ob).?);
}

test "a seat the server stopped reporting is released, but only for a server that reports" {
    try testRedis();
    const gid: u32 = 910006;
    testForget(gid, &.{ "Quiet", "Loud" });
    defer testForget(gid, &.{ "Quiet", "Loud" });
    try std.testing.expect(lockChar("acc", "Quiet", "game:910006", 60));
    try std.testing.expect(addGameChar(gid, "acc", "Quiet", 8) == .taken);
    // Confirmed by an enter notice: the server has never sent a presence notice for this game.
    _ = confirmGameChar(gid, "acc", "Quiet", "game:910006", 300, false);
    _ = usleep(20_000);
    var sw = sweepGameSeats(gid, "game:910006", 300, 60_000, 10);
    try std.testing.expectEqual(@as(usize, 1), sw.renewed);
    try std.testing.expectEqual(@as(usize, 0), sw.unreported);
    // Now it does report, for somebody else; Quiet is not among them.
    try std.testing.expect(lockChar("acc", "Loud", "game:910006", 60));
    try std.testing.expect(addGameChar(gid, "acc", "Loud", 8) == .taken);
    _ = confirmGameChar(gid, "acc", "Loud", "game:910006", 300, true);
    _ = usleep(20_000);
    _ = confirmGameChar(gid, "acc", "Loud", "game:910006", 300, true);
    sw = sweepGameSeats(gid, "game:910006", 300, 60_000, 10);
    try std.testing.expectEqual(@as(usize, 1), sw.unreported);
    try std.testing.expectEqual(@as(usize, 1), sw.renewed);
    var ob: [64]u8 = undefined;
    try std.testing.expect(charLockOwner("acc", "Quiet", &ob) == null);
    try std.testing.expect(charLockOwner("acc", "Loud", &ob) != null);
}

test "an unconfirmed join is taken back out of the count only if the server has not recounted since" {
    try testRedis();
    const gid: u32 = 910007;
    testForget(gid, &.{ "Late", "Early" });
    defer testForget(gid, &.{ "Late", "Early" });
    try std.testing.expect(registerGame("zz-seat-test", gid, .{ 127, 0, 0, 1 }, 4000, 1, 3, 0, 0, "", "", 8, 60));
    defer removeGameById(gid);
    try std.testing.expect(lockChar("acc", "Early", "game:910007", 60));
    try std.testing.expect(addGameChar(gid, "acc", "Early", 8) == .taken);
    _ = usleep(20_000);
    // The server recounts after Early's join, so the count already says what is true.
    try std.testing.expect(setGamePlayers(gid, 2));
    _ = usleep(20_000);
    try std.testing.expect(lockChar("acc", "Late", "game:910007", 60));
    try std.testing.expect(addGameChar(gid, "acc", "Late", 8) == .taken);
    _ = usleep(20_000);
    const sw = sweepGameSeats(gid, "game:910007", 300, 10, 240_000);
    try std.testing.expectEqual(@as(usize, 1), sw.unconfirmed);
    try std.testing.expect(dropGamePlayers(gid, 1));
    try std.testing.expectEqual(@as(u16, 1), findGame("zz-seat-test").?.players);
    try std.testing.expect(dropGamePlayers(gid, 5));
    try std.testing.expectEqual(@as(u16, 0), findGame("zz-seat-test").?.players);
}

test "the same game's unconfirmed seat can be taken back, a confirmed one cannot" {
    try testRedis();
    const gid: u32 = 910008;
    testForget(gid, &.{"Again"});
    defer testForget(gid, &.{"Again"});
    try std.testing.expect(lockChar("acc", "Again", "game:910008", 60));
    try std.testing.expect(addGameChar(gid, "acc", "Again", 8) == .taken);
    try std.testing.expect(retakePendingChar(gid, "acc", "Again", "game:910008", 60));
    // A different game does not get to take it.
    try std.testing.expect(!retakePendingChar(910009, "acc", "Again", "game:910009", 60));
    _ = confirmGameChar(gid, "acc", "Again", "game:910008", 300, false);
    try std.testing.expect(!retakePendingChar(gid, "acc", "Again", "game:910008", 60));
}

test "a game record carries its cap after the description, and a full game's record is unchanged" {
    var buf: [game_rec_max]u8 = undefined;
    const full = formatGame(&buf, .{ .gameid = 3, .gs_ip = .{ 10, 0, 0, 1 }, .gs_port = 4100, .gsid = 9, .players = 2 }, "pw", "a b").?;
    try std.testing.expectEqualStrings("3 10.0.0.1 4100 9 2 0 0 pw a b", full);
    try std.testing.expectEqual(@as(u8, 8), parseGame(full).?.max_players);

    var b4: [game_rec_max]u8 = undefined;
    const four = formatGame(&b4, .{ .gameid = 3, .gs_ip = .{ 10, 0, 0, 1 }, .gs_port = 4100, .gsid = 9, .players = 2, .max_players = 4 }, "pw", "a b").?;
    try std.testing.expectEqualStrings("3 10.0.0.1 4100 9 2 0 0 pw a b\n#4", four);
    const g = parseGame(four).?;
    try std.testing.expectEqual(@as(u8, 4), g.max_players);
    try std.testing.expectEqualStrings("a b", g.desc());
}

fn testIntReply(args: []const []const u8) i64 {
    const s = acquire();
    defer release(s);
    var r: Reader = undefined;
    const rep = command(s, &r, args) orelse return -1;
    return switch (rep) {
        .int => |n| n,
        else => -1,
    };
}

test "closing a game by name takes it off the list and out of its indexes" {
    try testRedis();
    defer removeGameById(0x7e58);
    try std.testing.expect(registerGame("Admin Close", 0x7e58, .{ 10, 0, 0, 1 }, 4000, 9, 1, 0, 0, "", "d", 8, 60));
    try std.testing.expect(findGame("admin close") != null);

    // An admin close names the game, folded the way it was listed.
    try std.testing.expect(removeGameByName("Admin Close"));
    try std.testing.expect(findGame("admin close") == null);
    try std.testing.expectEqual(@as(i64, 0), testIntReply(&.{ "SISMEMBER", prefix ++ "games", "admin close" }));
    try std.testing.expectEqual(@as(i64, 0), testIntReply(&.{ "EXISTS", prefix ++ "game:byid:7e58" }));
    try std.testing.expectEqual(@as(i64, 0), testIntReply(&.{ "SISMEMBER", prefix ++ "game:bygs:9", "admin close" }));
    // Nothing left to close the second time.
    try std.testing.expect(!removeGameByName("Admin Close"));
}

test "closing a game by name leaves an id index that a newer game took over" {
    try testRedis();
    defer removeGameById(0x7e59);
    try std.testing.expect(registerGame("Old Name", 0x7e59, .{ 10, 0, 0, 1 }, 4000, 9, 1, 0, 0, "", "d", 8, 60));
    try std.testing.expect(registerGame("New Name", 0x7e59, .{ 10, 0, 0, 1 }, 4000, 9, 1, 0, 0, "", "d", 8, 60));

    try std.testing.expect(removeGameByName("Old Name"));
    try std.testing.expect(findGame("new name") != null);
    try std.testing.expectEqual(@as(i64, 1), testIntReply(&.{ "EXISTS", prefix ++ "game:byid:7e59" }));
}

test "a join counted after the game closed does not list the game again" {
    try testRedis();
    defer removeGameById(0x7e57);
    try std.testing.expect(registerGame("Closed Race", 0x7e57, .{ 10, 0, 0, 1 }, 4000, 9, 1, 0, 0, "", "d", 8, 60));
    try std.testing.expect(bumpGamePlayers(0x7e57, 1));
    try std.testing.expectEqual(@as(u16, 2), findGame("closed race").?.players);

    removeGameById(0x7e57); // CLOSEGAME while a join waits for its seat
    try std.testing.expect(!bumpGamePlayers(0x7e57, 1));
    try std.testing.expect(findGame("closed race") == null);
}

test "a count meant for a closed game does not land on one re-created under its name" {
    try testRedis();
    defer removeGameById(0x7e59);
    defer removeGameById(0x7e58);
    try std.testing.expect(registerGame("Name Reuse", 0x7e58, .{ 10, 0, 0, 1 }, 4000, 9, 1, 0, 0, "", "d", 8, 60));
    removeGameById(0x7e58);
    try std.testing.expect(registerGame("Name Reuse", 0x7e59, .{ 10, 0, 0, 1 }, 4000, 9, 1, 0, 0, "", "d", 8, 60));
    {
        // The old game's index entry as another realmd's update read it, before the close.
        const s = acquire();
        defer release(s);
        var r: Reader = undefined;
        _ = command(s, &r, &.{ "SET", prefix ++ "game:byid:7e58", "name reuse" });
    }
    try std.testing.expect(!bumpGamePlayers(0x7e58, 1));
    try std.testing.expectEqual(@as(u16, 1), findGame("name reuse").?.players);
    try std.testing.expect(bumpGamePlayers(0x7e59, 1));
    try std.testing.expectEqual(@as(u16, 2), findGame("name reuse").?.players);
}

test "the last seat goes to one join only" {
    try testRedis();
    const gid: u32 = 90_210;
    testForget(gid, &.{});
    defer testForget(gid, &.{});
    try std.testing.expectEqual(SeatResult.taken, addGameChar(gid, "a", "One", 2));
    try std.testing.expectEqual(SeatResult.taken, addGameChar(gid, "b", "Two", 2));
    try std.testing.expectEqual(SeatResult.full, addGameChar(gid, "c", "Three", 2));
    // A character already seated is not counted against itself.
    try std.testing.expectEqual(SeatResult.taken, addGameChar(gid, "a", "One", 2));
}

test "an instance's logged-on list is replaced whole and read back across instances" {
    try testRedis();
    const a: u32 = 0x7e570001;
    const b: u32 = 0x7e570002;
    try std.testing.expect(onlineReplace(a, &.{ "1", "2" }, &.{ "a-one", "a-two" }, 30));
    try std.testing.expect(onlinePut(b, "9", "b-nine", 30));
    // A replace drops what is not in it: the row a failed removal would have left behind.
    try std.testing.expect(onlineReplace(a, &.{"2"}, &.{"a-two"}, 30));
    const Seen = struct {
        a_one: bool = false,
        a_two: bool = false,
        b_nine: bool = false,
        fn each(self: *@This(), rec: []const u8) void {
            if (std.mem.eql(u8, rec, "a-one")) self.a_one = true;
            if (std.mem.eql(u8, rec, "a-two")) self.a_two = true;
            if (std.mem.eql(u8, rec, "b-nine")) self.b_nine = true;
        }
    };
    var seen = Seen{};
    _ = onlineAll(&seen, Seen.each);
    try std.testing.expect(!seen.a_one);
    try std.testing.expect(seen.a_two);
    try std.testing.expect(seen.b_nine);

    onlineDel(b, "9");
    seen = .{};
    _ = onlineAll(&seen, Seen.each);
    try std.testing.expect(!seen.b_nine);
    // An instance with nobody left publishes an empty list, which removes it.
    try std.testing.expect(onlineReplace(a, &.{}, &.{}, 30));
    seen = .{};
    _ = onlineAll(&seen, Seen.each);
    try std.testing.expect(!seen.a_two);
}
