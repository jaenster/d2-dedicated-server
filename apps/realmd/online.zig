//! Who is logged on, realm-wide: the list an operator reads and the handle a kick reaches for.
//!
//! Chat already knows the people in a channel or a game, but that is not everyone: a player on the
//! character screen holds a realm connection (and an MCP one) and is in no room at all. Kicking
//! someone means closing every connection they hold, wherever it landed, so this keeps its own
//! table of logged-on connections (BNCS once the logon is accepted, MCP once its session resolves)
//! and publishes it into the shared store, one list per instance, so any instance can answer
//! "who is on" and find which instances hold a given account.
//!
//! Each instance owns its sockets, and only the owner can close one. A kick for a player held
//! elsewhere therefore travels to that instance's chat inbox (chat.kickRemote), which is drained by
//! the same loop that refreshes this list.
const std = @import("std");
const net = @import("realm_infra").net;
const Lock = @import("realm_infra").lock.Lock;
const store = @import("store.zig");
const state = @import("state.zig");
const chat = @import("chat.zig");

extern "c" fn time(t: ?*c_long) c_long;

pub const Kind = enum(u8) { bncs = 0, mcp = 1 };

const Entry = struct {
    fd: net.Socket = -1,
    in_use: bool = false,
    kind: Kind = .bncs,
    since: i64 = 0,
    account: [state.max_name + 1]u8 = @splat(0),
    account_len: u8 = 0,
    version: [state.max_version]u8 = @splat(0),
    version_len: u8 = 0,

    fn accountSlice(e: *const Entry) []const u8 {
        return e.account[0..e.account_len];
    }
    fn versionSlice(e: *const Entry) []const u8 {
        return e.version[0..e.version_len];
    }
};

const max_entries = 1024;

var lock: Lock = .{};
var entries: [max_entries]Entry = @splat(.{});

/// One logged-on connection, as any instance reads it back. Slices point into the record handed to
/// the callback and are only valid for that call.
pub const Conn = struct {
    instance: u32,
    kind: Kind,
    since: i64,
    account: []const u8,
    version: []const u8,
};

const rec_max = 4 + 8 + 1 + 1 + state.max_name + 1 + state.max_version;

fn encode(buf: []u8, instance: u32, e: *const Entry) ?[]const u8 {
    const acct = e.accountSlice();
    const ver = e.versionSlice();
    const need = 4 + 8 + 1 + 1 + acct.len + 1 + ver.len;
    if (need > buf.len or acct.len > 255 or ver.len > 255) return null;
    std.mem.writeInt(u32, buf[0..4], instance, .little);
    std.mem.writeInt(i64, buf[4..12], e.since, .little);
    buf[12] = @backingInt(e.kind);
    var pos: usize = 13;
    buf[pos] = @intCast(acct.len);
    @memcpy(buf[pos + 1 ..][0..acct.len], acct);
    pos += 1 + acct.len;
    buf[pos] = @intCast(ver.len);
    @memcpy(buf[pos + 1 ..][0..ver.len], ver);
    pos += 1 + ver.len;
    return buf[0..pos];
}

pub fn decode(rec: []const u8) ?Conn {
    if (rec.len < 14) return null;
    const kind: Kind = switch (rec[12]) {
        0 => .bncs,
        1 => .mcp,
        else => return null,
    };
    var pos: usize = 13;
    const al = rec[pos];
    if (pos + 1 + al > rec.len) return null;
    const acct = rec[pos + 1 ..][0..al];
    pos += 1 + al;
    if (pos >= rec.len) return null;
    const vl = rec[pos];
    if (pos + 1 + vl > rec.len) return null;
    return .{
        .instance = std.mem.readInt(u32, rec[0..4], .little),
        .since = std.mem.readInt(i64, rec[4..12], .little),
        .kind = kind,
        .account = acct,
        .version = rec[pos + 1 ..][0..vl],
    };
}

fn fieldOf(buf: []u8, fd: net.Socket) []const u8 {
    return std.mem.print(buf, "{d}", .{fd}) catch "";
}

/// Record a connection that has just logged on, and publish it. A connection that logs on twice
/// (a second SID_LOGONRESPONSE2 on the same socket) keeps one row, under the newer account.
pub fn add(fd: net.Socket, kind: Kind, account: []const u8, version: []const u8) void {
    var buf: [rec_max]u8 = undefined;
    const rec = addLocal(&buf, fd, kind, account, version) orelse return;
    // Outside the lock: a store round trip must not hold up every other logon on the instance.
    var fb: [16]u8 = undefined;
    _ = store.onlinePut(chat.instance, fieldOf(&fb, fd), rec);
}

/// The table half of `add`, returning the record to publish. Split out so the table can be tested
/// without a store to publish into.
fn addLocal(buf: []u8, fd: net.Socket, kind: Kind, account: []const u8, version: []const u8) ?[]const u8 {
    {
        lock.lock();
        defer lock.unlock();
        var slot: ?*Entry = null;
        for (&entries) |*e| {
            if (e.in_use and e.fd == fd) {
                slot = e;
                break;
            }
        }
        if (slot == null) {
            for (&entries) |*e| {
                if (!e.in_use) {
                    slot = e;
                    break;
                }
            }
        }
        const e = slot orelse return null; // full: the player is still served, just not listed
        e.* = .{ .fd = fd, .in_use = true, .kind = kind, .since = time(null) };
        const an: u8 = @intCast(@min(account.len, state.max_name));
        @memcpy(e.account[0..an], account[0..an]);
        e.account_len = an;
        const vn: u8 = @intCast(@min(version.len, state.max_version));
        @memcpy(e.version[0..vn], version[0..vn]);
        e.version_len = vn;
        return encode(buf, chat.instance, e);
    }
}

/// Forget a connection. Safe to call for one that never logged on, and more than once: every exit
/// from a connection handler calls it.
pub fn remove(fd: net.Socket) void {
    var fb: [16]u8 = undefined;
    if (removeLocal(fd)) store.onlineDel(chat.instance, fieldOf(&fb, fd));
}

fn removeLocal(fd: net.Socket) bool {
    lock.lock();
    defer lock.unlock();
    for (&entries) |*e| {
        if (e.in_use and e.fd == fd) {
            e.in_use = false;
            e.fd = -1;
            return true;
        }
    }
    return false;
}

/// Close every connection THIS instance holds for `account`, and say how many there were. Shutting
/// the socket down rather than closing it: the handler thread blocked in its read wakes up, runs its
/// own teardown (chat leave, the departure broadcast, this table) and closes the descriptor itself,
/// so nothing is freed under a thread still using it.
pub fn kickLocal(account: []const u8) usize {
    var fds: [16]net.Socket = undefined;
    var n: usize = 0;
    {
        lock.lock();
        defer lock.unlock();
        for (&entries) |*e| {
            if (!e.in_use or !std.ascii.eqlIgnoreCase(e.accountSlice(), account)) continue;
            if (n >= fds.len) break;
            fds[n] = e.fd;
            n += 1;
        }
    }
    for (fds[0..n]) |fd| net.shutdownSocket(fd);
    return n;
}

/// Re-publish this instance's whole list. Called on the chat refresh cadence, a third of the
/// record's lifetime, so a live instance never drops off and a dead one does within the TTL.
pub fn refresh() void {
    const S = struct {
        var recs_buf: [max_entries][rec_max]u8 = undefined;
        var fields_buf: [max_entries][16]u8 = undefined;
        var recs: [max_entries][]const u8 = undefined;
        var fields: [max_entries][]const u8 = undefined;
    };
    // Static scratch: only the refresh loop calls this, and the arrays are too big for comfort on
    // a worker stack.
    var n: usize = 0;
    {
        lock.lock();
        defer lock.unlock();
        for (&entries) |*e| {
            if (!e.in_use) continue;
            const r = encode(&S.recs_buf[n], chat.instance, e) orelse continue;
            S.recs[n] = r;
            S.fields[n] = fieldOf(&S.fields_buf[n], e.fd);
            n += 1;
        }
    }
    _ = store.onlineReplace(chat.instance, S.fields[0..n], S.recs[0..n]);
}

/// Every logged-on connection on every instance. `cb` sees one at a time.
pub fn forEach(ctx: anytype, cb: *const fn (@TypeOf(ctx), Conn) void) void {
    const Ctx = @TypeOf(ctx);
    const Pair = struct { ctx: Ctx, cb: *const fn (Ctx, Conn) void };
    var pair = Pair{ .ctx = ctx, .cb = cb };
    const Shim = struct {
        fn each(p: *Pair, rec: []const u8) void {
            const c = decode(rec) orelse return;
            p.cb(p.ctx, c);
        }
    };
    _ = store.onlineAll(&pair, Shim.each);
}

/// The other instances that currently hold anyone (`account` alone when it is non-empty) into
/// `out`. What a kick or an announcement fans out to.
pub fn otherInstances(account: []const u8, out: []u32) usize {
    const Collect = struct {
        out: []u32,
        n: usize = 0,
        account: []const u8,
        fn each(self: *@This(), c: Conn) void {
            if (c.instance == chat.instance) return;
            if (self.account.len > 0 and !std.ascii.eqlIgnoreCase(c.account, self.account)) return;
            for (self.out[0..self.n]) |id| {
                if (id == c.instance) return;
            }
            if (self.n >= self.out.len) return;
            self.out[self.n] = c.instance;
            self.n += 1;
        }
    };
    var col = Collect{ .out = out, .account = account };
    forEach(&col, Collect.each);
    return col.n;
}

test "a logged-on record round-trips and refuses what it cannot read" {
    var e = Entry{ .fd = 7, .in_use = true, .kind = .mcp, .since = 1_700_000_000 };
    @memcpy(e.account[0..5], "Alice");
    e.account_len = 5;
    @memcpy(e.version[0..5], "1.14d");
    e.version_len = 5;
    var buf: [rec_max]u8 = undefined;
    const rec = encode(&buf, 0xabcd, &e).?;
    const c = decode(rec).?;
    try std.testing.expectEqual(@as(u32, 0xabcd), c.instance);
    try std.testing.expectEqual(Kind.mcp, c.kind);
    try std.testing.expectEqual(@as(i64, 1_700_000_000), c.since);
    try std.testing.expectEqualStrings("Alice", c.account);
    try std.testing.expectEqualStrings("1.14d", c.version);
    try std.testing.expect(decode(rec[0 .. rec.len - 1]) == null);
    try std.testing.expect(decode("short") == null);
}

test "a kick finds every local connection of the account, whatever its case" {
    // The table alone: nothing here may publish, since a unit test has no store of its own to
    // publish into. The fds are not sockets, so the shutdown a kick issues is a harmless EBADF.
    var b: [rec_max]u8 = undefined;
    _ = addLocal(&b, 9101, .bncs, "KickMe", "");
    _ = addLocal(&b, 9102, .mcp, "kickme", "");
    _ = addLocal(&b, 9103, .bncs, "Other", "");
    defer {
        _ = removeLocal(9101);
        _ = removeLocal(9102);
        _ = removeLocal(9103);
    }
    try std.testing.expectEqual(@as(usize, 2), kickLocal("KICKME"));
    try std.testing.expectEqual(@as(usize, 0), kickLocal("nobody"));
    try std.testing.expect(removeLocal(9101));
    try std.testing.expect(!removeLocal(9101));
    try std.testing.expectEqual(@as(usize, 1), kickLocal("kickme"));
}
