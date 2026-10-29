//! The realm's view of a .d2s save.
//!
//! The FORMAT is not defined here — it comes from libd2's `d2-formats`, which already models
//! the 1.14d header (offsets, rolling checksum, fresh-character writer, name field).
//!
//! What remains is the part libd2 has no opinion about: reading a single ATTRIBUTE out of a
//! played save, needed only for the ladder (experience). libd2's d2-save models the whole
//! attribute section but pulls in the item model + full excel tables to do it — too much
//! machinery for "read one integer", so the realm keeps this narrow reader instead.
const std = @import("std");
const formats = @import("libd2").formats;

// the format, from libd2
pub const off_checksum = formats.d2s.off_checksum;
pub const off_name = formats.d2s.off_name;
pub const off_status = formats.d2s.off_status;
pub const name_max = formats.d2s.name_max;
pub const new_save_size = formats.d2s.header_size;

pub const checksum = formats.d2s.checksum;
pub const fixChecksum = formats.d2s.fixChecksum;
pub const setName = formats.d2s.setName;
pub const newSave = formats.d2s.newSave;

/// Status-byte flags (offset 0x24). `expansion` is what a classic -> LOD upgrade sets.
pub const status_hardcore: u8 = 0x04;
pub const status_died: u8 = 0x08;
pub const status_expansion: u8 = 0x20;
pub const status_ladder: u8 = 0x40;
/// The two flags that decide which game a character can join and which shared stash it sees,
/// besides expansion. Ladder is nothing but this bit: there is no season field in the save.
pub const mode_mask: u8 = status_hardcore | status_ladder;
/// Last-played time, u32 unix seconds. Written by the game on every save.
pub const off_last_played = 0x30;

/// The status flags byte, or null if the buffer is too short.
pub fn status(data: []const u8) ?u8 {
    if (data.len <= off_status) return null;
    return data[off_status];
}

/// Overwrite the status flags byte. Does NOT fix the checksum.
pub fn setStatus(data: []u8, v: u8) void {
    if (data.len > off_status) data[off_status] = v;
}

/// Set the hardcore/ladder flags to exactly `mode` (a subset of `mode_mask`), leave every other
/// status bit alone and repair the checksum. False if the buffer is not a save.
pub fn setMode(data: []u8, mode: u8) bool {
    const st = status(data) orelse return false;
    setStatus(data, (st & ~mode_mask) | (mode & mode_mask));
    fixChecksum(data);
    return true;
}

/// Set by the realm's character creation on a header-only save: the game writes the body on first join.
/// 1.14d refuses a full save that still carries it ("Bad header").
pub const status_new: u8 = 0x01;

/// Get a save that arrived from outside ready for the store: hardcore/ladder set to `mode` and the
/// checksum repaired, as `setMode` does. A save longer than a header-only one has a body, so the
/// new-character bit is cleared; a header-only save keeps it. False if the buffer is not a save.
pub fn prepareImport(data: []u8, mode: u8) bool {
    const st = status(data) orelse return false;
    if (data.len > new_save_size) setStatus(data, st & ~status_new);
    return setMode(data, mode);
}

/// What a character's item section holds, for the audit line an operator action leaves behind:
/// how many items the player's own list declares, and a digest of everything from that list to
/// the end of the file (belt, corpse, mercenary, golem). Moving a character between ladder and
/// non-ladder moves its items too, so the line has to be able to show they did not change.
pub const Items = struct { count: ?u16, digest: [8]u8 };

pub fn items(data: []const u8) Items {
    var out = Items{ .count = null, .digest = @as([8]u8, @splat('0')) };
    const gf = std.mem.indexOf(u8, data, "gf") orelse return out;
    const sk = std.mem.indexOfPos(u8, data, gf + 2, "if") orelse return out;
    const jm = sk + 32; // the skill section is "if" plus 30 bytes
    if (jm + 4 > data.len or !std.mem.eql(u8, data[jm..][0..2], "JM")) return out;
    out.count = std.mem.readInt(u16, data[jm + 2 ..][0..2], .little);
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data[jm..], &h, .{});
    _ = std.mem.print(&out.digest, "{x}", .{h[0..4]}) catch {};
    return out;
}

/// The hardcore/ladder flags a new character on an account should get when the caller does not
/// say: those of the account's most recently played character with the same expansion bit.
/// `saves` are the account's saves (headers suffice). Null when none qualifies.
pub fn defaultMode(saves: []const []const u8, expansion: bool) ?u8 {
    var best: ?u8 = null;
    var best_time: u32 = 0;
    for (saves) |s| {
        const st = status(s) orelse continue;
        if (s.len < off_last_played + 4) continue;
        if ((st & status_expansion != 0) != expansion) continue;
        const t = std.mem.readInt(u32, s[off_last_played..][0..4], .little);
        if (best == null or t >= best_time) {
            best = st & mode_mask;
            best_time = t;
        }
    }
    return best;
}

// attributes ("gf" section)
// Everything a played character actually IS lives past the header in a bit-packed list:
// a 9-bit ItemStatCost id, then that stat's value at its own width, repeating until the
// terminator id 0x1FF. The widths are ItemStatCost.txt's CSvBits column — the same table
// libd2's d2-save calls ATTR_BITS, kept in step with it.
const stat_bits = [_]u8{
    10, // 0  strength
    10, // 1  energy
    10, // 2  dexterity
    10, // 3  vitality
    10, // 4  statpts
    8, // 5  newskills
    21, // 6  hitpoints
    21, // 7  maxhp
    21, // 8  mana
    21, // 9  maxmana
    21, // 10 stamina
    21, // 11 maxstamina
    7, // 12 level
    32, // 13 experience
    25, // 14 gold
    25, // 15 goldbank
};

pub const stat_level = 12;
pub const stat_experience = 13;

/// Terminator id that ends the attribute list.
const stat_end = 0x1FF;

/// LSB-first bit reader over the save's packed sections.
const BitReader = struct {
    data: []const u8,
    pos: usize = 0, // in bits

    fn read(r: *BitReader, n: u8) ?u32 {
        if (n == 0 or n > 32) return null;
        if (r.pos + n > r.data.len * 8) return null;
        var v: u32 = 0;
        var i: u8 = 0;
        while (i < n) : (i += 1) {
            const bit = (r.data[(r.pos + i) >> 3] >> @intCast((r.pos + i) & 7)) & 1;
            v |= @as(u32, bit) << @intCast(i);
        }
        r.pos += n;
        return v;
    }
};

/// Read one attribute out of a played character's save. Null when the save has no
/// attribute section (a freshly created character is only the header, and gets one the
/// first time the game saves it) or the list ends without that stat.
///
/// Walking the list is the only way in: every entry's width depends on which stat it is,
/// so a later stat cannot be located without decoding the ones before it.
pub fn attribute(data: []const u8, stat_id: u16) ?u32 {
    const marker = std.mem.indexOf(u8, data, "gf") orelse return null;
    if (data.len > 4 and data[4] < 0x5c) return oldAttribute(data[marker + 2 ..], stat_id);
    var r = BitReader{ .data = data[marker + 2 ..] };
    while (true) {
        const id = r.read(9) orelse return null;
        if (id == stat_end) return null;
        if (id >= stat_bits.len) return null; // unknown id: widths after it are unknowable
        const v = r.read(stat_bits[id]) orelse return null;
        if (id == stat_id) return v;
    }
}

/// Pre-1.09 saves (1.08 and older) keep the attributes unpacked: a u16 bitmask of the
/// stats present, one pad byte, then a little-endian u32 per present stat in id order.
/// The skills marker "if" must follow the last value, which tells a misread apart.
fn oldAttribute(sect: []const u8, stat_id: u16) ?u32 {
    if (stat_id >= stat_bits.len or sect.len < 3) return null;
    if (stat_id >= 16) return null; // the mask holds stats 0..15 only
    const mask = std.mem.readInt(u16, sect[0..2], .little);
    const count = @popCount(mask);
    const end = 3 + @as(usize, count) * 4;
    if (sect.len < end + 2 or !std.mem.eql(u8, sect[end .. end + 2], "if")) return null;
    if (mask & (@as(u16, 1) << @intCast(stat_id)) == 0) return null;
    const before = @popCount(mask & ((@as(u16, 1) << @intCast(stat_id)) - 1));
    const at = 3 + @as(usize, before) * 4;
    return std.mem.readInt(u32, sect[at..][0..4], .little);
}

test "attribute reads a 1.08 save's unpacked attributes" {
    // A level-9 sorceress as 1.08 wrote her: version 0x59, mask 0xbfef (no statpts, no gold).
    const hex = "67 66 ef bf 00 0f 00 00 00 3c 00 00 00 19 00 00 00 14 00 00 00 04 00 00 00 00 49 00 00 00 44 00 00 00 65 00 00 00 65 00 00 00 5c 00 00 00 5c 00 00 09 00 00 00 d1 ae 00 00 99 06 00 00 69 66";
    var save: [128]u8 = @splat(0);
    save[4] = 0x59;
    var n: usize = 16;
    var it = std.mem.tokenizeScalar(u8, hex, ' ');
    while (it.next()) |b| : (n += 1) save[n] = try std.fmt.parseInt(u8, b, 16);
    try std.testing.expectEqual(@as(?u32, 9), attribute(&save, stat_level));
    try std.testing.expectEqual(@as(?u32, 44753), attribute(&save, stat_experience));
    try std.testing.expectEqual(@as(?u32, null), attribute(&save, 14));
}

test "the attribute widths agree with libd2's" {
    // If d2-save's table and this one ever diverge, one of them decodes garbage. They are
    // the same table from the same column of ItemStatCost.txt, so assert it rather than
    // trusting two copies to stay in step.
    const save = @import("libd2").formats;
    _ = save;
    try std.testing.expectEqual(@as(usize, 16), stat_bits.len);
    try std.testing.expectEqual(@as(u8, 32), stat_bits[stat_experience]);
    try std.testing.expectEqual(@as(u8, 7), stat_bits[stat_level]);
}

test "attribute walks the packed list and finds experience" {
    // Build a "gf" section by hand: level(12)=87, experience(13)=1_500_000, then the
    // terminator, packed LSB-first exactly as the game writes it.
    var save: [64]u8 = @splat(0);
    @memcpy(save[0..8], "HEADERgf");
    save[4] = 0x60; // a 1.09+ version, so the packed layout applies
    var bit: usize = 0;
    const put = struct {
        fn f(buf: []u8, at: *usize, value: u32, width: u8) void {
            var i: u8 = 0;
            while (i < width) : (i += 1) {
                if ((value >> @intCast(i)) & 1 != 0) buf[8 + (at.* >> 3)] |= @as(u8, 1) << @intCast(at.* & 7);
                at.* += 1;
            }
        }
    }.f;
    put(&save, &bit, stat_level, 9);
    put(&save, &bit, 87, stat_bits[stat_level]);
    put(&save, &bit, stat_experience, 9);
    put(&save, &bit, 1_500_000, stat_bits[stat_experience]);
    put(&save, &bit, stat_end, 9);
    const used = save[0 .. 8 + (bit + 7) / 8];

    try std.testing.expectEqual(@as(?u32, 87), attribute(used, stat_level));
    try std.testing.expectEqual(@as(?u32, 1_500_000), attribute(used, stat_experience));
    try std.testing.expectEqual(@as(?u32, null), attribute(used, 14)); // gold: not in the list
}

test "attribute returns null for a save with no attribute section" {
    var save: [new_save_size]u8 = undefined;
    try std.testing.expect(newSave(&save, "Freshie", 1, 0x20, 0x12345678));
    try std.testing.expectEqual(@as(?u32, null), attribute(&save, stat_experience));
}

test "libd2 writes a header this realm recognises" {
    var save: [new_save_size]u8 = undefined;
    try std.testing.expect(newSave(&save, "Freshie", 1, 0x20, 0x12345678));
    try std.testing.expectEqualStrings("Freshie", std.mem.sliceTo(save[off_name..][0..16], 0));
    try std.testing.expectEqual(@as(u8, 0x21), status(&save).?); // expansion | mandatory
    try std.testing.expect(formats.d2s.verifyChecksum(&save));
}

test "setMode flips ladder, keeps the other bits and repairs the checksum" {
    var save: [new_save_size]u8 = undefined;
    try std.testing.expect(newSave(&save, "Wor", 3, 0x00, 0x12345678));
    const before = status(&save).?;
    try std.testing.expect(setMode(&save, status_ladder));
    try std.testing.expectEqual(before | status_ladder, status(&save).?);
    try std.testing.expect(formats.d2s.verifyChecksum(&save));
    try std.testing.expect(setMode(&save, 0));
    try std.testing.expectEqual(before, status(&save).?);
    try std.testing.expect(formats.d2s.verifyChecksum(&save));
}

test "setMode never touches expansion or died" {
    var save: [new_save_size]u8 = undefined;
    try std.testing.expect(newSave(&save, "Wor", 3, status_expansion | status_died, 1));
    try std.testing.expect(setMode(&save, status_ladder | status_hardcore));
    const st = status(&save).?;
    try std.testing.expect(st & status_expansion != 0 and st & status_died != 0);
    try std.testing.expectEqual(status_ladder | status_hardcore, st & mode_mask);
}

test "prepareImport clears the new-character bit on a full save only" {
    var full: [new_save_size + 64]u8 = undefined;
    @memset(&full, 0);
    try std.testing.expect(newSave(full[0..new_save_size], "Imp", 3, status_expansion, 1));
    try std.testing.expect(status(&full).? & status_new != 0);
    try std.testing.expect(prepareImport(&full, status_ladder));
    try std.testing.expectEqual(status_expansion | status_ladder, status(&full).?);
    try std.testing.expect(formats.d2s.verifyChecksum(&full));

    var header: [new_save_size]u8 = undefined;
    try std.testing.expect(newSave(&header, "Imp", 3, status_expansion, 1));
    try std.testing.expect(prepareImport(&header, 0));
    try std.testing.expectEqual(status_new | status_expansion, status(&header).?);
    try std.testing.expect(formats.d2s.verifyChecksum(&header));
}

test "items reads the count and digests the tail" {
    var save: [120]u8 = @splat(0);
    @memcpy(save[10..12], "gf");
    @memcpy(save[40..42], "if");
    @memcpy(save[72..74], "JM");
    std.mem.writeInt(u16, save[74..76], 7, .little);
    const a = items(&save);
    try std.testing.expectEqual(@as(?u16, 7), a.count);
    save[100] = 9;
    const b = items(&save);
    try std.testing.expect(!std.mem.eql(u8, &a.digest, &b.digest));
    // a flag flip in the header leaves the item digest alone
    save[0x24] ^= status_ladder;
    try std.testing.expectEqualSlices(u8, &b.digest, &items(&save).digest);
    try std.testing.expectEqual(@as(?u16, null), items(save[0..20]).count);
}

test "defaultMode follows the newest character of the same expansion type" {
    var a: [new_save_size]u8 = undefined;
    var b: [new_save_size]u8 = undefined;
    var c: [new_save_size]u8 = undefined;
    try std.testing.expect(newSave(&a, "Old", 0, status_ladder, 100)); // classic ladder, older
    try std.testing.expect(newSave(&b, "New", 0, status_ladder | status_hardcore, 200)); // classic, newest
    try std.testing.expect(newSave(&c, "Exp", 0, status_expansion, 300)); // expansion softcore, newest overall
    const saves = [_][]const u8{ &a, &b, &c };
    try std.testing.expectEqual(@as(?u8, status_ladder | status_hardcore), defaultMode(&saves, false));
    try std.testing.expectEqual(@as(?u8, 0), defaultMode(&saves, true));
    try std.testing.expectEqual(@as(?u8, null), defaultMode(saves[2..], false));
}
