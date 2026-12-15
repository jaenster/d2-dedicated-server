//! The per-game records d2host hands D2Game through the game-data table (`main.zig`, `gdt`).
//!
//! A fixed pool, because the engine only ever runs a handful of games at once. What matters is
//! that a record comes back when its game ends: the engine returns it through vtable +0x00 as
//! `(table, record)` once the game is torn down (1.08 D2Game @0x6fc691a6, after it has unlinked
//! the record from its own lists at +0x04/+0x0C). Without that the pool ran dry after 64 games
//! and the next game creation crashed the server.
//!
//! The hash bucket is ours to maintain both ways: allocation puts the record at the head of the
//! bucket the engine names, so releasing has to take it out again — a reused record left behind
//! in its old bucket would chain that bucket into whatever bucket it lands in next.

const std = @import("std");

/// One per-game record — and it is the engine's **game object**, not a handle to one. That is easy
/// to under-size: the engine writes `[rec]`, `[rec+4]` and `[rec+0x14]` early, then treats the same
/// allocation as a full game, with its CRITICAL_SECTION at +0x18, its client list at +0x88 and
/// flags at +0xA8 (`D2GAME_UpdateAllClients` @0x6fc389c0). A 0x40-byte record let all of that land
/// in the next record and halted the engine with "This should never happen! [sUpdateClients]".
///
/// The vtable is not told the size — it arrives as `(slot, 0, 0)`, because in Blizzard's host this
/// is a template that knows its element type — so this is deliberately generous rather than
/// measured. Pinning the true size is worth doing; guessing it small is not.
pub const GameRecord = extern struct { bytes: [0x8000 + 0x10]u8 align(16) = @splat(0) };

/// Byte offset within a record of the chain link this host maintains. The record is the engine's
/// game object, so the link must sit outside everything the engine writes — and it can, because the
/// *engine reads the offset out of the slot* rather than assuming one. It used to be 0x20, but game
/// creation writes `[game+0x24] = 1` (1.08 D2Game @0x6fc65950), which is exactly the next-pointer:
/// the first lookup that walked past such a record followed "1" and crashed. Every game creation
/// looks up the key -1, whose bucket is 511, so the server died creating game 511 (12.–14.12.2026).
/// Now the link lives in 16 bytes appended past the 0x8000 the game object is given.
pub const record_link_offset = 0x8000;

pub fn Pool(comptime n: usize) type {
    return struct {
        records: [n]GameRecord = @splat(.{}),
        /// The bucket each record was linked into; 0 = free.
        slot_of: [n]usize = @splat(0),
        in_use: [n]bool = @splat(false),

        const Self = @This();

        /// A fresh record, linked at the head of `slot`'s bucket (if any), or null when every
        /// record belongs to a running game.
        pub fn alloc(self: *Self, slot: usize) ?*GameRecord {
            const i = std.mem.indexOfScalar(bool, &self.in_use, false) orelse return null;
            self.in_use[i] = true;
            self.slot_of[i] = slot;
            const rec = &self.records[i];
            rec.* = .{};

            // Chain onto whatever this bucket already held, so two games that hash together both
            // stay findable. The link offset is ours to choose because the engine reads it back
            // from the slot.
            if (slot != 0) {
                const bucket: [*]usize = @ptrFromInt(slot);
                linkOf(rec).* = bucket[2];
                bucket[0] = record_link_offset;
                bucket[2] = @intFromPtr(rec);
            }
            return rec;
        }

        /// Take a record back: unlink it from its bucket and make it allocatable again. False if
        /// `addr` is not a record of this pool that is in use, so a call meaning something else
        /// (or a second release) changes nothing.
        pub fn release(self: *Self, addr: usize) bool {
            const base = @intFromPtr(&self.records[0]);
            if (addr < base or (addr - base) % @sizeOf(GameRecord) != 0) return false;
            const i = (addr - base) / @sizeOf(GameRecord);
            if (i >= n or !self.in_use[i]) return false;

            const rec = &self.records[i];
            if (self.slot_of[i] != 0) {
                const bucket: [*]usize = @ptrFromInt(self.slot_of[i]);
                const next = linkOf(rec).*;
                if (bucket[2] == addr) {
                    bucket[2] = next;
                } else {
                    // Same walk as the engine's lookup: a chain ends at a value that is not > 0.
                    var cur = bucket[2];
                    while (@as(isize, @bitCast(cur)) > 0) {
                        const link = linkOf(@ptrFromInt(cur));
                        if (link.* == addr) {
                            link.* = next;
                            break;
                        }
                        cur = link.*;
                    }
                }
            }
            self.in_use[i] = false;
            self.slot_of[i] = 0;
            return true;
        }

        pub fn used(self: *const Self) usize {
            return std.mem.count(bool, &self.in_use, &.{true});
        }

        /// `align(4)`: the engine is 32-bit and the link sits at +0x8004; a 64-bit test host needs telling.
        fn linkOf(rec: *GameRecord) *align(4) usize {
            return @ptrFromInt(@intFromPtr(rec) + record_link_offset + 4);
        }
    };
}

test "records come back, so more games than the pool holds can run one after another" {
    const P = Pool(4);
    const pool = try std.testing.allocator.create(P);
    defer std.testing.allocator.destroy(pool);
    pool.* = .{};
    var bucket: [3]usize = .{ 0, 0, 0 };
    for (0..200) |_| {
        const rec = pool.alloc(@intFromPtr(&bucket)) orelse return error.PoolExhausted;
        try std.testing.expectEqual(@intFromPtr(rec), bucket[2]);
        try std.testing.expect(pool.release(@intFromPtr(rec)));
        try std.testing.expectEqual(@as(usize, 0), bucket[2]);
    }
    try std.testing.expectEqual(@as(usize, 0), pool.used());
}

test "a full pool refuses, and frees up again after a release" {
    const P = Pool(4);
    const pool = try std.testing.allocator.create(P);
    defer std.testing.allocator.destroy(pool);
    pool.* = .{};
    var recs: [4]*GameRecord = undefined;
    for (&recs) |*r| r.* = pool.alloc(0) orelse return error.PoolExhausted;
    try std.testing.expect(pool.alloc(0) == null);
    try std.testing.expect(pool.release(@intFromPtr(recs[2])));
    try std.testing.expect(pool.alloc(0) == recs[2]);
}

test "releasing takes the record out of a shared bucket and leaves the others findable" {
    const P = Pool(4);
    const pool = try std.testing.allocator.create(P);
    defer std.testing.allocator.destroy(pool);
    pool.* = .{};
    var bucket: [3]usize = .{ 0, 0, 0 };
    const slot = @intFromPtr(&bucket);
    const a = pool.alloc(slot).?;
    const b = pool.alloc(slot).?;
    const c = pool.alloc(slot).?; // chain: c -> b -> a
    try std.testing.expect(pool.release(@intFromPtr(b))); // middle
    try std.testing.expectEqual(@intFromPtr(c), bucket[2]);
    try std.testing.expectEqual(@intFromPtr(a), P.linkOf(c).*);
    try std.testing.expect(pool.release(@intFromPtr(a))); // tail
    try std.testing.expectEqual(@as(usize, 0), P.linkOf(c).*);
    // A reused record goes back into the same bucket without looping onto itself.
    const d = pool.alloc(slot).?;
    try std.testing.expectEqual(@intFromPtr(d), bucket[2]);
    try std.testing.expectEqual(@intFromPtr(c), P.linkOf(d).*);
    try std.testing.expect(d != c);
}

test "an address that is not a live record changes nothing" {
    const P = Pool(4);
    const pool = try std.testing.allocator.create(P);
    defer std.testing.allocator.destroy(pool);
    pool.* = .{};
    const a = pool.alloc(0).?;
    try std.testing.expect(!pool.release(0));
    try std.testing.expect(!pool.release(@intFromPtr(a) + 8));
    try std.testing.expect(!pool.release(@intFromPtr(&pool.records[3]))); // never handed out
    try std.testing.expect(pool.release(@intFromPtr(a)));
    try std.testing.expect(!pool.release(@intFromPtr(a))); // twice
    try std.testing.expectEqual(@as(usize, 0), pool.used());
}

test "the engine writing its game fields does not touch the chain link" {
    const P = Pool(4);
    const pool = try std.testing.allocator.create(P);
    defer std.testing.allocator.destroy(pool);
    pool.* = .{};
    var bucket: [3]usize = .{ 0, 0, 0 };
    const slot = @intFromPtr(&bucket);
    const a = pool.alloc(slot).?;
    const b = pool.alloc(slot).?; // chain: b -> a
    // What game creation does to its own object (1.08 D2Game @0x6fc65950 and around).
    for ([_]*GameRecord{ a, b }) |r| {
        std.mem.writeInt(u32, r.bytes[0x24..0x28], 1, .little);
        std.mem.writeInt(u32, r.bytes[0x1c..0x20], 1, .little);
    }
    try std.testing.expectEqual(@intFromPtr(a), P.linkOf(b).*);
    try std.testing.expectEqual(@as(usize, 0), P.linkOf(a).*);
}
