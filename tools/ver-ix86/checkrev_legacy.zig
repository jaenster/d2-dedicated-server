//! IX86ver1.dll — the CheckRevision module a pre-1.09 client downloads (inside IX86ver1.mpq, over
//! BNFTP) after SID_STARTVERSIONING. Classic ABI:
//!   BOOL __stdcall CheckRevision(exe, storm, battle, formula, *version, *checksum, exeInfo)
//! realmd accepts any SID_REPORTVERSION, so this only has to complete the call: it reports
//! version 0, checksum 0 and an empty-ish exe-info string, and says it succeeded.
const BOOL = i32;

fn checkRevision(
    exe: ?[*:0]const u8,
    storm: ?[*:0]const u8,
    battle: ?[*:0]const u8,
    formula: ?[*:0]const u8,
    version: ?*u32,
    checksum: ?*u32,
    exe_info: ?[*]u8,
) callconv(.winapi) BOOL {
    _ = exe;
    _ = storm;
    _ = battle;
    _ = formula;
    if (version) |v| v.* = 0;
    if (checksum) |c| c.* = 0;
    if (exe_info) |e| {
        const s = "Game.exe";
        for (s, 0..) |ch, i| e[i] = ch;
        e[s.len] = 0;
    }
    return 1;
}

comptime {
    @export(&checkRevision, .{ .name = "CheckRevision" });
}
