//! The character record a pre-1.10 engine expects, which is not the save the realm stores.
//!
//! The realm keeps one format — a v0x60 `.d2s` — and hands it to every engine. From 1.10f on that
//! is what the engine wants. Before that it is not: the older builds read a **130-byte record**
//! whose fields sit at different offsets, and they refuse the character rather than misread it.
//!
//! Every one of those refusals arrives as the same opaque number, so the shape below was read out
//! of each build's own writer and checked against its parser rather than guessed:
//!
//!     0x00  magic 0xaa55aa55
//!     0x04  version — exact per build (1.06b 0x47, 1.07 0x57)
//!     0x08  name[16], compared with the client's by strcmp
//!     0x18  status/flags dword (the modern save keeps this at 0x24)
//!     0x1c  u16 content revision — per build, and the engine bounds it by its own value
//!     0x1e  u16 0x10, bounded the same way
//!     0x20  u16 0x82 — the record's own size
//!
//! The trap worth naming: the modern save's **checksum at 0x0C falls inside `name[16]` here**.
//! Writing one leaves the name without its terminator, the strcmp fails, and the engine reports the
//! same number it uses for a bad version — which reads as "the format is wrong" when the format was
//! right and one field had been stamped over. Cost a long afternoon; hence the test below.
const std = @import("std");
const version = @import("version.zig");

pub const size: usize = 0x82;

/// The offsets the modern save keeps these at, for the fields that move.
const modern_name = 0x14;
const modern_status = 0x24;

/// Not every build that refuses the modern save wants the same thing.
///
/// 1.06b through 1.08 want the record above, fields moved. 1.09 does not: its writer stamps a
/// version and nothing else of this shape — no size at 0x20, no revision at 0x1c — so it reads the
/// modern layout and only disagrees about the number in the version field. Rewriting its header
/// the 1.08 way would break a save it would otherwise have taken.
pub const Shape = enum {
    /// Name at 0x08, status at 0x18, revision, size. No checksum — 0x0C is inside the name.
    record,
    /// The modern layout, with a different number in the version field. The checksum still applies
    /// and must be recomputed, because here 0x0C really is the checksum.
    version_only,
};

pub const Layout = struct {
    /// The engine compares this exactly; it is not a minimum.
    version: u32,
    /// Bounded by the engine against its own value, so it must not exceed it. Unused by
    /// `version_only`.
    revision: u16 = 0,
    shape: Shape = .record,
};

/// What `v` wants handed to it, or null when it takes the realm's save unchanged.
///
/// Every number here is out of that build's own writer, not its neighbour's: 1.08 writes 0x59 where
/// 1.07 writes 0x57, and 1.09 writes 0x5c in a different shape entirely.
pub fn layout(v: version.Version) ?Layout {
    return switch (v) {
        .v106b => .{ .version = 0x47, .revision = 0xdd },
        .v107 => .{ .version = 0x57, .revision = 0x13f },
        .v108 => .{ .version = 0x59, .revision = 0x13f },
        .v109b, .v109d => .{ .version = 0x5c, .shape = .version_only },
        // 1.10f and later read the modern save as it is stored.
        else => null,
    };
}

/// The save checksum, over the whole buffer with its own field zeroed. Only `version_only` needs
/// it: the `record` shape has no checksum field, because 0x0C is inside the name there.
fn checksum(buf: []u8) u32 {
    @memset(buf[0x0c..0x10], 0);
    var sum: u32 = 0;
    for (buf) |b| {
        const carry: u32 = @intFromBool(sum & 0x8000_0000 != 0);
        sum = @as(u32, b) +% carry +% (sum *% 2);
    }
    return sum;
}

/// Rewrite the realm's `.d2s` into `l`'s record, in place, returning the length to send.
///
/// The tail of the save rides along untouched: only the header moves, and the engine reads its
/// record out of the front.
pub fn fromModern(buf: []u8, l: Layout) usize {
    if (buf.len < size) return buf.len;
    // A save this build wrote itself already carries its version and its shape. Rewriting it as if
    // it were modern would read the name out of 0x14 — inside this record's name — and stamp the
    // header over a character the engine would have taken as it is.
    if (std.mem.readInt(u32, buf[4..8], .little) == l.version) return buf.len;
    if (l.shape == .version_only) {
        std.mem.writeInt(u32, buf[4..8], l.version, .little);
        const c = checksum(buf);
        std.mem.writeInt(u32, buf[0x0c..0x10], c, .little);
        return buf.len;
    }
    const status = buf[modern_status];
    var name: [16]u8 = undefined;
    @memcpy(&name, buf[modern_name..][0..16]);

    std.mem.writeInt(u32, buf[4..8], l.version, .little);
    @memcpy(buf[8..24], &name); // name[16] at 0x08 — and nothing else may be written into it
    std.mem.writeInt(u32, buf[0x18..0x1c], status, .little);
    std.mem.writeInt(u16, buf[0x1c..0x1e], l.revision, .little);
    std.mem.writeInt(u16, buf[0x1e..0x20], 0x10, .little);
    std.mem.writeInt(u16, buf[0x20..0x22], @intCast(size), .little);
    return buf.len;
}

/// The version the realm stores, and how long its fresh character is: a create writes the header
/// and nothing after it (libd2's `d2s.header_size`), so anything longer has been played.
const modern_version: u32 = 0x60;
const fresh_size: usize = 0x14f;

/// Whether an engine that wants `l` may be handed `buf` at all.
///
/// Whatever it is handed it writes back in its own, older layout, over what the store had. So it
/// gets only its own save, or the realm's fresh character, which it is converted to. A character
/// played on a newer engine would lose everything that engine wrote, and another old build's record
/// would be read through the wrong offsets; both are refused rather than loaded.
pub fn accepts(buf: []const u8, l: Layout) bool {
    if (buf.len < 8) return false;
    const ver = std.mem.readInt(u32, buf[4..8], .little);
    if (ver == l.version) return true;
    return ver == modern_version and buf.len <= fresh_size;
}

fn sample(name: []const u8, status: u8) [200]u8 {
    var b: [200]u8 = @splat(0);
    std.mem.writeInt(u32, b[0..4], 0xaa55aa55, .little);
    std.mem.writeInt(u32, b[4..8], 0x60, .little);
    std.mem.writeInt(u32, b[8..12], 200, .little); // declared size
    std.mem.writeInt(u32, b[12..16], 0xdeadbeef, .little); // checksum — must not survive into the name
    @memcpy(b[modern_name..][0..name.len], name);
    b[modern_status] = status;
    return b;
}

test "the fields land where the engine reads them" {
    var b = sample("Zeta", 0x21);
    _ = fromModern(&b, layout(.v106b).?);
    try std.testing.expectEqual(@as(u32, 0x47), std.mem.readInt(u32, b[4..8], .little));
    try std.testing.expectEqualStrings("Zeta", std.mem.sliceTo(b[8..24], 0));
    try std.testing.expectEqual(@as(u32, 0x21), std.mem.readInt(u32, b[0x18..0x1c], .little));
    try std.testing.expectEqual(@as(u16, 0xdd), std.mem.readInt(u16, b[0x1c..0x1e], .little));
    try std.testing.expectEqual(@as(u16, 0x10), std.mem.readInt(u16, b[0x1e..0x20], .little));
    try std.testing.expectEqual(@as(u16, 0x82), std.mem.readInt(u16, b[0x20..0x22], .little));
}

test "no checksum survives inside the name, which is what broke this the first time" {
    // 0x0C is the modern save's checksum and this record's name[4..8]. If anything writes there the
    // name loses its terminator, the engine's strcmp fails, and it reports a bad-version number.
    var b = sample("Zeta", 0x21);
    _ = fromModern(&b, layout(.v106b).?);
    try std.testing.expectEqual(@as(u8, 0), b[0x0c]); // "Zeta" is 4 long, so this is its terminator
    try std.testing.expect(std.mem.readInt(u32, b[0x0c..0x10], .little) != 0xdeadbeef);
}

test "a full-length name still terminates inside the field" {
    var b = sample("Abcdefghijklmno", 0x21); // 15, the most the engine keeps
    _ = fromModern(&b, layout(.v107).?);
    try std.testing.expectEqualStrings("Abcdefghijklmno", std.mem.sliceTo(b[8..24], 0));
    try std.testing.expectEqual(@as(u32, 0x57), std.mem.readInt(u32, b[4..8], .little));
    try std.testing.expectEqual(@as(u16, 0x13f), std.mem.readInt(u16, b[0x1c..0x1e], .little));
}

test "1.10f and later are handed the save unchanged" {
    try std.testing.expect(layout(.v110f) == null);
    try std.testing.expect(layout(.v113c) == null);
    try std.testing.expect(layout(.v114d) == null);
}

test "1.08 is 1.07's shape with its own number, read from its own writer" {
    var b = sample("Zeta", 0x21);
    _ = fromModern(&b, layout(.v108).?);
    try std.testing.expectEqual(@as(u32, 0x59), std.mem.readInt(u32, b[4..8], .little));
    try std.testing.expectEqualStrings("Zeta", std.mem.sliceTo(b[8..24], 0));
}

test "1.09 keeps the modern layout and only its version differs" {
    var b = sample("Zeta", 0x21);
    const before_name = b[modern_name..][0..16].*;
    _ = fromModern(&b, layout(.v109d).?);
    try std.testing.expectEqual(@as(u32, 0x5c), std.mem.readInt(u32, b[4..8], .little));
    // The name stays where the modern save keeps it — moving it would break a save it would take.
    try std.testing.expectEqualSlices(u8, &before_name, b[modern_name..][0..16]);
    // And its checksum is real here, because 0x0C is the checksum in this shape.
    try std.testing.expect(std.mem.readInt(u32, b[0x0c..0x10], .little) != 0xdeadbeef);
}

test "a save the engine wrote itself comes back unchanged" {
    // What 1.07 hands to pfSaveDatabaseCharacter is already its record; the next join must get
    // those bytes, not a second conversion of them.
    var b: [200]u8 = @splat(0);
    std.mem.writeInt(u32, b[0..4], 0xaa55aa55, .little);
    std.mem.writeInt(u32, b[4..8], 0x57, .little);
    @memcpy(b[8..][0..7], "Persist");
    std.mem.writeInt(u32, b[0x18..0x1c], 0x20, .little);
    b[0x24] = 0x99; // modern status offset — must not be copied anywhere
    const before = b;
    try std.testing.expectEqual(b.len, fromModern(&b, layout(.v107).?));
    try std.testing.expectEqualSlices(u8, &before, &b);
}

test "a 1.09 save keeps its own checksum on the way back" {
    var b = sample("Zeta", 0x21);
    std.mem.writeInt(u32, b[4..8], 0x5c, .little);
    std.mem.writeInt(u32, b[0x0c..0x10], 0x1234_5678, .little);
    _ = fromModern(&b, layout(.v109d).?);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, b[0x0c..0x10], .little));
}

fn fixture(comptime name: []const u8) []const u8 {
    const hex = @embedFile(name);
    const out = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var b: [hex.len / 2]u8 = undefined;
        var n: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, hex, '\n');
        while (lines.next()) |line| {
            if (line[0] == '#') continue;
            const got = std.fmt.hexToBytes(b[n..], line) catch unreachable;
            n += got.len;
        }
        const final = b[0..n].*;
        break :blk final;
    };
    return &out;
}

test "each version's own save goes to its engine and comes back unchanged" {
    // test/fixtures/saves: what 1.08 and 1.09d each wrote for a played character.
    const cases = .{ .{ "save_108", version.Version.v108 }, .{ "save_109d", version.Version.v109d } };
    inline for (cases) |c| {
        const saved = fixture(c[0]);
        var buf: [1024]u8 = undefined;
        @memcpy(buf[0..saved.len], saved);
        const l = layout(c[1]).?;
        try std.testing.expect(accepts(saved, l));
        try std.testing.expectEqual(saved.len, fromModern(buf[0..saved.len], l));
        try std.testing.expectEqualSlices(u8, saved, buf[0..saved.len]);
        // And the save decodes under the name it carries, at its own offset.
        var blob: [1026]u8 = undefined;
        std.mem.writeInt(u16, blob[0..2], @intCast(saved.len + 2), .little);
        @memcpy(blob[2..][0..saved.len], saved);
        try std.testing.expectEqualStrings("Fixture", (try @import("charsave.zig").decode(blob[0 .. saved.len + 2])).charname);
    }
}

test "an old engine is never handed a save it would write back older" {
    const l108 = layout(.v108).?;
    const l109 = layout(.v109d).?;
    // A 1.09d character on a 1.08 server, and the other way round: each would come back in the
    // other's layout.
    try std.testing.expect(!accepts(fixture("save_109d"), l108));
    try std.testing.expect(!accepts(fixture("save_108"), l109));
    // A character played on 1.10+: longer than the fresh header, so it carries what that engine wrote.
    var played: [fresh_size + 64]u8 = @splat(0);
    std.mem.writeInt(u32, played[0..4], 0xaa55aa55, .little);
    std.mem.writeInt(u32, played[4..8], modern_version, .little);
    try std.testing.expect(!accepts(&played, l108));
    try std.testing.expect(!accepts(&played, l109));
    // The realm's fresh character is exactly what a new pre-1.10 character starts as.
    try std.testing.expect(accepts(played[0..fresh_size], l108));
    try std.testing.expect(accepts(played[0..fresh_size], l109));
}
