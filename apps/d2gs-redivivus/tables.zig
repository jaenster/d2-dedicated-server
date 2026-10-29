//! The bookkeeping between the realm thread and the server thread, with no engine and no store in
//! it, so every rule here is tested on its own.
//!
//! - `Joins`: the joins the realm authorised (JOINGAMEREQ), which `validate_join` checks a client's
//!   game logon against. The realm's word is the only authority a join has: the engine knows the
//!   game and the character name, never the account.
//! - `Games`: the games this server runs, with the counts the close rules need.
//! - `Ring`: one ordered queue from the server thread to the realm thread. Loads, saves and events
//!   go through the same queue so they reach the store in the order the engine produced them.
//! - `Versions`: the store version each character was loaded at, which fences its saves.
const std = @import("std");

pub const char_max = 16;
pub const account_max = 48;
pub const game_name_max = 16;
pub const save_max = 8192;

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    return true;
}

/// A NUL-padded name field. Writes refuse what does not fit rather than truncate: a truncated
/// account is a save written where no login path reads.
pub fn Name(comptime cap: usize) type {
    return struct {
        bytes: [cap]u8 = @splat(0),
        len: u8 = 0,

        const Self = @This();

        pub fn set(self: *Self, s: []const u8) bool {
            if (s.len >= cap) return false;
            self.* = .{};
            @memcpy(self.bytes[0..s.len], s);
            self.len = @intCast(s.len);
            return true;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn z(self: *const Self) [*:0]const u8 {
            return @ptrCast(&self.bytes);
        }
    };
}

pub const CharName = Name(char_max);
pub const AccountName = Name(account_max);
pub const GameName = Name(game_name_max);

// joins

/// How long an authorised join waits for its client. It only has to cover the walk from the realm's
/// JOINGAMEREQ to the game logon that follows it, which is well under a second on a healthy path.
/// It also holds the game open (`Games.due`), so a logon the engine dropped before asking us keeps
/// a slot for no longer than this.
pub const join_ttl_ms: i64 = 15_000;

pub const Joins = struct {
    pub const capacity = 64;

    const Entry = struct {
        used: bool = false,
        game: u32 = 0,
        char: CharName = .{},
        account: AccountName = .{},
        at_ms: i64 = 0,
    };

    items: [capacity]Entry = @splat(.{}),

    /// The realm placed `char` of `account` in `game`. A newer authorisation for the same character
    /// replaces an older one: the realm has moved the character on, and the older one must not
    /// still open a door.
    pub fn add(j: *Joins, game: u32, char: []const u8, account: []const u8, now: i64) bool {
        var n = Entry{ .used = true, .game = game, .at_ms = now };
        if (!n.char.set(char) or !n.account.set(account)) return false;
        var same: ?*Entry = null;
        var free: ?*Entry = null;
        var oldest: *Entry = &j.items[0];
        for (&j.items) |*e| {
            if (e.used and eqlIgnoreCase(e.char.slice(), char)) {
                same = e;
                break;
            }
            if (!e.used or now - e.at_ms > join_ttl_ms) {
                if (free == null) free = e;
            } else if (e.at_ms < oldest.at_ms) oldest = e;
        }
        (same orelse free orelse oldest).* = n;
        return true;
    }

    /// The client presenting `char` for `game`: the account the realm authorised it under, or
    /// false. Single use: a game logon consumes its authorisation, so it cannot be replayed into a
    /// second seat.
    pub fn take(j: *Joins, game: u32, char: []const u8, now: i64, out: *AccountName) bool {
        for (&j.items) |*e| {
            if (!e.used or !eqlIgnoreCase(e.char.slice(), char)) continue;
            if (now - e.at_ms > join_ttl_ms) {
                e.used = false;
                continue;
            }
            if (e.game != game) continue;
            out.* = e.account;
            e.used = false;
            return true;
        }
        return false;
    }

    /// Whether the realm has sent a client to `game` that has not arrived yet.
    pub fn pending(j: *const Joins, game: u32, now: i64) bool {
        for (&j.items) |*e| {
            if (e.used and e.game == game and now - e.at_ms <= join_ttl_ms) return true;
        }
        return false;
    }
};

// games

pub const Games = struct {
    pub const capacity = 8;

    pub const Game = struct {
        id: u32 = 0,
        name: GameName = .{},
        /// Players in the world, by the engine's enter/leave.
        players: u32 = 0,
        /// Clients admitted by `validate_join` that have not entered yet (loading) or failed.
        incoming: u32 = 0,
        ever_entered: bool = false,
        created_ms: i64 = 0,
        empty_since_ms: i64 = 0,
        /// Asked to close, not yet confirmed by the engine's on_game_close.
        closing: bool = false,
    };

    items: [capacity]Game = @splat(.{}),

    pub fn add(g: *Games, id: u32, name: []const u8, now: i64) bool {
        for (&g.items) |*e| if (e.id == 0) {
            e.* = .{ .id = id, .created_ms = now };
            _ = e.name.set(name);
            return true;
        };
        return false;
    }

    pub fn get(g: *Games, id: u32) ?*Game {
        if (id == 0) return null;
        for (&g.items) |*e| if (e.id == id) return e;
        return null;
    }

    pub fn remove(g: *Games, id: u32) bool {
        const e = g.get(id) orelse return false;
        e.* = .{};
        return true;
    }

    pub fn count(g: *const Games) u32 {
        var n: u32 = 0;
        for (&g.items) |*e| {
            if (e.id != 0) n += 1;
        }
        return n;
    }

    pub fn admitted(g: *Games, id: u32) void {
        if (g.get(id)) |e| e.incoming += 1;
    }

    /// An admitted client never made it in.
    pub fn abandoned(g: *Games, id: u32, now: i64) void {
        const e = g.get(id) orelse return;
        if (e.incoming > 0) e.incoming -= 1;
        if (e.players == 0 and e.incoming == 0) e.empty_since_ms = now;
    }

    pub fn entered(g: *Games, id: u32) u32 {
        const e = g.get(id) orelse return 0;
        if (e.incoming > 0) e.incoming -= 1;
        e.players += 1;
        e.ever_entered = true;
        return e.players;
    }

    pub fn left(g: *Games, id: u32, now: i64) u32 {
        const e = g.get(id) orelse return 0;
        if (e.players > 0) e.players -= 1;
        if (e.players == 0 and e.incoming == 0) e.empty_since_ms = now;
        return e.players;
    }

    /// The games that should close now: emptied out after being played for longer than
    /// `empty_ms`, or never entered within `unjoined_ms` of being made. A game with a client on its
    /// way in - admitted and loading, or only authorised by the realm so far - is never one of them.
    ///
    /// Closing an emptied game at once is what keeps a seven-game server a seven-game server: the
    /// engine otherwise holds a finished game's slot (and its Fog pool) for minutes, and the realm
    /// has already forgotten the game the moment its last player left.
    pub fn due(g: *Games, now: i64, empty_ms: i64, unjoined_ms: i64, joins: *const Joins, out: []u32) usize {
        var n: usize = 0;
        for (&g.items) |*e| {
            if (e.id == 0 or e.closing or e.players != 0 or e.incoming != 0) continue;
            if (joins.pending(e.id, now)) continue;
            const ripe = if (e.ever_entered)
                now - e.empty_since_ms >= empty_ms
            else
                now - e.created_ms >= unjoined_ms;
            if (!ripe or n == out.len) continue;
            e.closing = true;
            out[n] = e.id;
            n += 1;
        }
        return n;
    }
};

// versions

/// The store version a character's bytes were loaded at, so its saves can be fenced against a
/// newer copy made somewhere else. Realm-thread only.
pub const Versions = struct {
    pub const capacity = 128;

    const Entry = struct {
        used: bool = false,
        char: CharName = .{},
        account: AccountName = .{},
        ver: u64 = 0,
        touched: u64 = 0,
    };

    items: [capacity]Entry = @splat(.{}),
    clock: u64 = 0,

    fn find(v: *Versions, account: []const u8, char: []const u8) ?*Entry {
        for (&v.items) |*e| {
            if (e.used and eqlIgnoreCase(e.char.slice(), char) and std.mem.eql(u8, e.account.slice(), account)) return e;
        }
        return null;
    }

    pub fn set(v: *Versions, account: []const u8, char: []const u8, ver: u64) void {
        v.clock += 1;
        var n = Entry{ .used = true, .ver = ver, .touched = v.clock };
        if (!n.char.set(char) or !n.account.set(account)) return;
        const e = v.find(account, char) orelse blk: {
            var lru = &v.items[0];
            for (&v.items) |*e| {
                if (!e.used) break :blk e;
                if (e.touched < lru.touched) lru = e;
            }
            break :blk lru;
        };
        e.* = n;
    }

    /// 0 for a character this server never loaded, which the store's fence reads as "no claim".
    pub fn get(v: *Versions, account: []const u8, char: []const u8) u64 {
        const e = v.find(account, char) orelse return 0;
        return e.ver;
    }
};

// the queue from the server thread to the realm thread

pub const Work = struct {
    /// `loaded`: a load answered on the server thread from a prefetched save; `request_id` carries
    /// the store version it was read at, for the realm thread's `Versions`.
    pub const Kind = enum(u8) { load, loaded, save, event };

    kind: Kind = .event,
    request_id: u64 = 0,
    game: u32 = 0,
    char: CharName = .{},
    account: AccountName = .{},
    len: u32 = 0,
    /// A save's .d2s, or an event's packet.
    data: [save_max]u8 = undefined,

    pub fn bytes(w: *const Work) []const u8 {
        return w.data[0..w.len];
    }
};

/// Single producer (the server thread), single consumer (the realm thread). Nothing is dropped: a
/// save is the one thing this server may not lose, so a full ring makes the producer wait for the
/// consumer, which empties it into its own tables without touching the network.
pub fn Ring(comptime n: usize) type {
    return struct {
        items: [n]Work = undefined,
        head: std.atomic.Value(usize) = .init(0),
        tail: std.atomic.Value(usize) = .init(0),

        const Self = @This();

        /// A slot to fill, or null when the ring is full. Publish it with `commit`.
        pub fn reserve(r: *Self) ?*Work {
            const t = r.tail.load(.monotonic);
            if (t -% r.head.load(.acquire) >= n) return null;
            return &r.items[t % n];
        }

        pub fn commit(r: *Self) void {
            _ = r.tail.fetchAdd(1, .release);
        }

        pub fn peek(r: *Self) ?*Work {
            const h = r.head.load(.monotonic);
            if (h == r.tail.load(.acquire)) return null;
            return &r.items[h % n];
        }

        pub fn pop(r: *Self) void {
            _ = r.head.fetchAdd(1, .release);
        }

        pub fn len(r: *Self) usize {
            return r.tail.load(.acquire) -% r.head.load(.acquire);
        }
    };
}

// tests

const testing = std.testing;

test "a join is admitted once, for the game the realm named, under the realm's account" {
    var j = Joins{};
    try testing.expect(j.add(3, "Hero", "acct", 1000));
    var a = AccountName{};
    try testing.expect(!j.take(4, "Hero", 1100, &a)); // another game
    try testing.expect(j.take(3, "hero", 1100, &a)); // names match whatever the case
    try testing.expectEqualStrings("acct", a.slice());
    try testing.expect(!j.take(3, "Hero", 1200, &a)); // consumed
}

test "a stale join opens nothing" {
    var j = Joins{};
    try testing.expect(j.add(3, "Hero", "acct", 0));
    var a = AccountName{};
    try testing.expect(!j.take(3, "Hero", join_ttl_ms + 1, &a));
}

test "the realm moving a character on replaces its older join" {
    var j = Joins{};
    try testing.expect(j.add(3, "Hero", "acct", 0));
    try testing.expect(j.add(5, "Hero", "acct", 10));
    var a = AccountName{};
    try testing.expect(!j.take(3, "Hero", 20, &a));
    try testing.expect(j.take(5, "Hero", 20, &a));
}

test "a name that does not fit is refused, not truncated" {
    var j = Joins{};
    try testing.expect(!j.add(1, &@as([char_max]u8, @splat('x')), "acct", 0));
    try testing.expect(!j.add(1, "Hero", &@as([account_max]u8, @splat('a')), 0));
}

test "a full join table gives up the oldest live entry" {
    var j = Joins{};
    var nb: [8]u8 = undefined;
    for (0..Joins.capacity) |i| {
        const name = try std.mem.print(&nb, "c{d}", .{i});
        try testing.expect(j.add(1, name, "acct", @intCast(i)));
    }
    try testing.expect(j.add(1, "late", "acct", 100));
    var a = AccountName{};
    try testing.expect(!j.take(1, "c0", 100, &a));
    try testing.expect(j.take(1, "late", 100, &a));
    try testing.expect(j.take(1, "c1", 100, &a));
}

test "an emptied game closes after the grace, an unjoined one after its own" {
    const none = Joins{};
    var g = Games{};
    try testing.expect(g.add(1, "a", 0));
    try testing.expect(g.add(2, "b", 0));
    g.admitted(1);
    try testing.expectEqual(@as(u32, 1), g.entered(1));
    var out: [8]u32 = undefined;
    try testing.expectEqual(@as(usize, 0), g.due(500, 1000, 30_000, &none, &out));
    try testing.expectEqual(@as(u32, 0), g.left(1, 1000));
    try testing.expectEqual(@as(usize, 0), g.due(1500, 1000, 30_000, &none, &out));
    try testing.expectEqual(@as(usize, 1), g.due(2000, 1000, 30_000, &none, &out));
    try testing.expectEqual(@as(u32, 1), out[0]);
    // Asked once: a close in flight is not asked for again.
    try testing.expectEqual(@as(usize, 0), g.due(2500, 1000, 30_000, &none, &out));
    try testing.expectEqual(@as(usize, 1), g.due(30_000, 1000, 30_000, &none, &out));
    try testing.expectEqual(@as(u32, 2), out[0]);
}

test "a game with a client on its way in is not closed under it" {
    const none = Joins{};
    var g = Games{};
    try testing.expect(g.add(1, "a", 0));
    g.admitted(1);
    _ = g.entered(1);
    g.admitted(1); // a second client is loading
    _ = g.left(1, 100); // the first one leaves
    var out: [8]u32 = undefined;
    try testing.expectEqual(@as(usize, 0), g.due(10_000, 1000, 30_000, &none, &out));
    g.abandoned(1, 10_000); // and the second never arrives
    try testing.expectEqual(@as(usize, 1), g.due(11_000, 1000, 30_000, &none, &out));
}

test "a game the realm just sent someone to stays open for them" {
    var j = Joins{};
    var g = Games{};
    try testing.expect(g.add(1, "a", 0));
    g.admitted(1);
    _ = g.entered(1);
    _ = g.left(1, 100);
    try testing.expect(j.add(1, "Next", "acct", 150));
    var out: [8]u32 = undefined;
    try testing.expectEqual(@as(usize, 0), g.due(5000, 1000, 30_000, &j, &out));
    var a = AccountName{};
    try testing.expect(j.take(1, "Next", 200, &a));
    g.admitted(1);
    g.abandoned(1, 5000);
    try testing.expectEqual(@as(usize, 1), g.due(6000, 1000, 30_000, &j, &out));
}

test "the game table holds what the engine can run and no more" {
    var g = Games{};
    for (1..Games.capacity + 1) |i| try testing.expect(g.add(@intCast(i), "g", 0));
    try testing.expect(!g.add(99, "g", 0));
    try testing.expect(g.remove(3));
    try testing.expectEqual(@as(u32, Games.capacity - 1), g.count());
    try testing.expect(g.add(99, "g", 0));
}

test "versions are per account and character, and a new load replaces the old one" {
    var v = Versions{};
    v.set("a", "Hero", 4);
    v.set("b", "Hero", 9);
    try testing.expectEqual(@as(u64, 4), v.get("a", "hero"));
    try testing.expectEqual(@as(u64, 9), v.get("b", "Hero"));
    v.set("a", "Hero", 5);
    try testing.expectEqual(@as(u64, 5), v.get("a", "Hero"));
    try testing.expectEqual(@as(u64, 0), v.get("c", "Hero"));
}

test "the ring hands items over in order and reports full" {
    var r: Ring(2) = .{};
    (r.reserve() orelse return error.Full).game = 1;
    r.commit();
    (r.reserve() orelse return error.Full).game = 2;
    r.commit();
    try testing.expect(r.reserve() == null);
    try testing.expectEqual(@as(u32, 1), r.peek().?.game);
    r.pop();
    (r.reserve() orelse return error.Full).game = 3;
    r.commit();
    try testing.expectEqual(@as(u32, 2), r.peek().?.game);
    r.pop();
    try testing.expectEqual(@as(u32, 3), r.peek().?.game);
    r.pop();
    try testing.expect(r.peek() == null);
}
