//! Host the pre-1.14 DLLs directly: load the module set, install a callback table, and see how far
//! D2Game gets before it complains. Runs as an x86-windows exe under wine.
//!
//! This is the other shape of game server. `apps/d2gs` injects into 1.14d's merged Game.exe and
//! detours it; here D2Game.dll is a library we drive, which is what it was built to be before 1.14
//! merged everything. The host contract is documented in `docs/dll-host.md` — notably it is the same
//! callback table `apps/d2gs/engine/realm.zig` already fills for 1.14d.
//!
//!   d2host <dir-with-the-dlls>
//!
//! It reports each step, so a failure names the module or call that broke rather than just dying.

const std = @import("std");
const fastcall = @import("fastcall");
const store = @import("gs_store");
const proto = @import("realm_proto").protocol;
const cb = @import("d2engine").callbacks;
const hostapi = @import("d2engine").hostapi;
const gameflags = @import("d2engine").gameflags;
const d2version = @import("d2engine").version;
const charrecord = @import("d2engine").charrecord;
const charsave = @import("d2engine").charsave;
const saveinterval = @import("d2engine").saveinterval;
const seats = @import("gs_seats");
const build_options = @import("build_options");
const health = @import("health.zig");
const game_records_mod = @import("game_records.zig");

const HMODULE = *anyopaque;
extern "kernel32" fn GetSystemTimeAsFileTime(lpSystemTimeAsFileTime: *[2]u32) callconv(.winapi) void;
extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?HMODULE;
extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;
extern "kernel32" fn InitializeCriticalSection(cs: *anyopaque) callconv(.winapi) void;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn GetEnvironmentVariableA(name: [*:0]const u8, buf: [*]u8, size: u32) callconv(.winapi) u32;
extern "kernel32" fn GetComputerNameA(buf: [*]u8, size: *u32) callconv(.winapi) i32;
extern "kernel32" fn GetProcAddress(m: HMODULE, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn SetCurrentDirectoryA(path: [*:0]const u8) callconv(.winapi) i32;
extern "kernel32" fn GetStdHandle(n: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn WriteFile(h: *anyopaque, buf: [*]const u8, n: u32, wrote: *u32, ov: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn AllocConsole() callconv(.winapi) i32;
extern "kernel32" fn AddVectoredExceptionHandler(first: u32, handler: *const fn (*ExceptionPointers) callconv(.winapi) i32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetCommandLineA() callconv(.winapi) [*:0]const u8;
extern "kernel32" fn VirtualProtect(addr: usize, size: usize, protect: u32, old: *u32) callconv(.winapi) i32;

var out_handle: ?*anyopaque = null;

fn say(msg: []const u8) void {
    const h = out_handle orelse return;
    var wrote: u32 = 0;
    _ = WriteFile(h, msg.ptr, @intCast(msg.len), &wrote, null);
    _ = WriteFile(h, "\r\n", 2, &wrote, null);
}

fn sayFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    say(std.mem.print(&buf, fmt, args) catch return);
}

fn sayHex(prefix: []const u8, v: usize) void {
    var buf: [128]u8 = undefined;
    const s = std.mem.print(&buf, "{s}0x{x}", .{ prefix, v }) catch return;
    say(s);
}

/// The port this server listens on — never 4000. d2ingress owns the client-facing 4000 (the port
/// the client hardcodes) and splices game traffic through to the port a GS advertises, so binding
/// it here would collide with the ingress and stop a fleet sharing a host. Same default and same
/// override as `apps/d2gs`: `--gs-addr ip:port`, or `D2GS_GS_ADDR` for k8s.
fn listenPort() u16 {
    var buf: [64]u8 = undefined;
    const n = GetEnvironmentVariableA("D2GS_GS_ADDR", &buf, buf.len);
    if (n == 0 or n >= buf.len) return 4100;
    const spec = buf[0..n];
    const colon = std.mem.lastIndexOfScalar(u8, spec, ':') orelse return 4100;
    return std.fmt.parseInt(u16, spec[colon + 1 ..], 10) catch 4100;
}

/// Read an environment variable into `buf`, or null when unset.
fn env(name: [*:0]const u8, buf: []u8) ?[]const u8 {
    const n = GetEnvironmentVariableA(name, buf.ptr, @intCast(buf.len));
    return if (n == 0 or n >= buf.len) null else buf[0..n];
}

/// This server's identity in the shared store. Same knobs as `apps/d2gs`, because a fleet that
/// mixes both has to be configured one way.
var gsid: u32 = 0;
var public_ip: [4]u8 = .{ 127, 0, 0, 1 };
var public_port: u16 = 4100;
/// Seven is the engine's own ceiling — Fog hands out eight memory-pool managers and the Global
/// Pool System permanently holds the first. `D2GS_MAX_GAMES` lowers it, which is what a realm
/// running several engines on one node wants; raising it only produces games the realm dispatches
/// and the engine cannot take.
var max_games: u32 = 7;
var live_games: u32 = 0;

/// What this server publishes about itself, so a realm can choose WHICH server rather than
/// whichever is free. `v` is the engine, and it is set from the version this instantiation of `run`
/// was generated for — so it cannot disagree with what the process actually drives.
///
/// A fleet stops being interchangeable the moment it hosts more than one engine: a 1.10f client
/// sent to a 1.13c server does not get a worse game, it gets no game.
var gs_labels: []const u8 = "";

/// The realm link is optional. Without a store address this stays a standalone spike that creates
/// one game and ticks — which is exactly what it was, and still the quickest way to prove a build.
fn realmConfigured() bool {
    return gsid != 0 and store.enabled();
}

/// Read the store address and this server's identity, the same env the DLL server takes so a
/// fleet mixing both is configured one way.
fn configureRealm() void {
    var buf: [128]u8 = undefined;
    if (env("D2GS_REDIS_ADDR", &buf)) |addr| store.configure(addr);
    var idbuf: [32]u8 = undefined;
    if (env("D2GS_GSID", &idbuf)) |v| gsid = std.fmt.parseInt(u32, v, 10) catch 0;
    var mgbuf: [32]u8 = undefined;
    if (env("D2GS_MAX_GAMES", &mgbuf)) |v| {
        const n = std.fmt.parseInt(u32, v, 10) catch 0;
        if (n != 0) max_games = n;
    }
    var abuf: [64]u8 = undefined;
    if (env("D2GS_GS_ADDR", &abuf)) |spec| {
        if (std.mem.lastIndexOfScalar(u8, spec, ':')) |c| {
            public_port = std.fmt.parseInt(u16, spec[c + 1 ..], 10) catch public_port;
            var it = std.mem.splitScalar(u8, spec[0..c], '.');
            var i: usize = 0;
            while (it.next()) |octet| : (i += 1) {
                if (i >= 4) break;
                public_ip[i] = std.fmt.parseInt(u8, octet, 10) catch break;
            }
        }
    }
    // Last, because the derivation is over the address just read. Without this a deployment that
    // sets only the store address gets a server with no id, and `realmConfigured` reads that as
    // "standalone" — it boots, it ticks, and it is invisible to the realm.
    if (gsid == 0) gsid = deriveGsid();
}

/// This server's id in the fleet, when the deployment does not name one. `gs_store.fleetId` is
/// shared with the 1.14d server so a realm running both cannot hand two servers the same id.
fn deriveGsid() u32 {
    var buf: [264]u8 = undefined;
    var sz: u32 = 256;
    const name: []const u8 = if (GetComputerNameA(&buf, &sz) != 0 and sz > 0) buf[0..sz] else &.{};
    return store.fleetId(name, public_ip, public_port);
}

// ── the character load ───────────────────────────────────────────────────────
//
// `fpGetDatabaseCharacter` is asynchronous: the call site at 0x6fc37413 discards the return value,
// so the answer goes back through a separate engine entry point. That is `D2Game @10007`, whose
// `RET 0x20` matches a published third-party host's `D2GSSendDatabaseCharacter` — eight stdcall
// args — and whose body calls `CLIENTS_AttachSaveFile`.
//
// Delivering from inside the callback would run the engine's join continuation halfway through its
// own join call, so the fetch queues here and the tick loop delivers it afterwards. That is the
// same shape `apps/d2gs/engine/realm.zig` needs on 1.14d, for the same reason.

/// Shape from d2engine; only the location is per version.
var send_character: ?*const hostapi.SendDatabaseCharacterFn = null;

/// Pre-1.10 takes one argument fewer, and we are the caller here, so the wrong shape drifts OUR
/// stack rather than the engine's. Selected at load time from the version's measured arity.
var send_character7: ?*const hostapi.SendDatabaseCharacterFn7 = null;

/// One in-flight character load. A join asks for exactly one save, so a small table is enough; a
/// full one refuses the join rather than dropping it silently, which would leave a client sitting
/// on a loading screen until it timed out.
const Pending = struct {
    used: bool = false,
    client_id: u32 = 0,
    len: u32 = 0,
    /// Read off the client at +0x60. The engine compares it and drops the client on a mismatch,
    /// so it is not optional and it cannot be zero.
    container: usize = 0,
    save: [8192]u8 = undefined,
};

/// The seventh argument of D2GSSendDatabaseCharacter, which does NOT mean the same thing on both
/// sides of 1.10.
///
/// From 1.10 on it is the {FILETIME*, unk0x194} pair: the engine copies both dwords into
/// pClient+0x190/+0x194 rather than reading them, so placeholders do — but the pointer has to be
/// valid.
///
/// Before that it is `LPPLAYERINFO`, `{ PLAYERMARK PlayerMark; DWORD dwReserved; }`, an opaque host
/// token the engine carries with the player and hands back in SaveDatabaseCharacter. pvpgn's real
/// 1.09 server sets it to these two constants, and matching a working host costs nothing where
/// guessing might cost an afternoon.
// The two dwords of a FILETIME, passed BY POINTER as the character save's timestamp. The engine
// copies both into pClient->pFileTime and CompareFileTime's them against what fpGetDatabaseFileTime
// reports, to refuse a ladder character whose save looks staler than the realm's copy. It is a
// timestamp, not a pointer to one — handing it an address made every ladder join fail. Filled with
// "now" per delivery: for a single-authority store the save we just handed over IS the newest.
var load_filetime: [2]u32 = .{ 0, 0 };

/// What pvpgn's d2gs109 puts in PLAYERINFO before every character it sends.
const player_info_pre110: [2]u32 = .{ 0xabcdef, 0xfedcba };

var pending: [8]Pending = @splat(.{});

/// Everything version-specific the callback table needs, generated once per `version`. This is
/// the actual mechanism behind "the version is a suggestion, not a rebuild": `run()` below is
/// itself generic over `comptime version`, and picking a different (measured) version at runtime
/// means the *same binary* instantiates a *different* `Binding`, with no source edit — the two
/// things that differ between engine builds (a callback's stack-arg count, and where the client
/// struct's fields sit relative to ECX) are exactly the two things this closes over.
///
/// Two guardrails, not one: `hostapi.clientFields` already refuses to build for a version with no
/// measured offsets (`orelse @compileError`). The `comptime` asserts below catch a narrower but
/// just as real mistake — a *future* version whose measured arity for one of these two slots
/// differs from what this specific template's function body was written for. Without them, adding
/// a version with (say) a 3-stack-arg `fpFindPlayerToken` would silently reuse this 5-arg
/// `findPlayerToken`, reading three real values and two words of engine stack garbage instead of
/// failing to compile. A version whose arity genuinely differs needs its own override here, the
/// same way `apps/d2gs/engine/realm.zig` has its own 1.14d-specific implementations.
fn Binding(comptime version: d2version.Version) type {
    const spec = d2version.spec(version);
    // A version can have every arity counted and still have an unknown client layout, because the
    // two are found different ways: arities come off the call sites, the layout only shows up in
    // memory. Rather than block on that, such a version builds a probe — it boots, and the first
    // fetch prints what is actually around ECX so the offsets can be measured rather than guessed.
    const name_source = hostapi.charNameSource(version);
    const probing = name_source == null;
    const client_fields = switch (name_source orelse hostapi.CharNameSource{ .edx_pointer = {} }) {
        .realm_relative => |f| f,
        .edx_pointer => hostapi.ClientFieldOffsets{ .name = 0, .account = 0 },
    };
    const name_in_edx = (name_source orelse hostapi.CharNameSource{ .edx_pointer = {} }) == .edx_pointer;

    // A handler may declare FEWER stack parameters than the engine pushes — the shim pushes all
    // `n_stack` of them and cleans up `n_stack`, so trailing arguments a handler never names are
    // simply never read. Declaring MORE is the bug: those read whatever the engine left on the
    // stack. So the invariant is a floor, not an equality, which is also what lets one handler
    // body serve 1.10f's five-argument fpFindPlayerToken and 1.09d's three.
    comptime {
        assertReads(version, .fpFindPlayerToken, 2, "findPlayerToken reads game_id and account");
        if (spec.reportsPresence() and cb.dispatches(spec.stack_args, .fpEnterGame))
            assertReads(version, .fpEnterGame, 2, "enterGame reads class and level");
        if (spec.leave_game_names)
            assertReads(version, .fpLeaveGame, 11, "leaveGame reads the name (6th) and account (11th)");
        // The probe names no stack parameters at all, so the floor only binds a real handler —
        // and the two shapes read a different number of them.
        if (!probing)
            assertReads(version, .fpGetDatabaseCharacter, if (name_in_edx) 1 else 2, if (name_in_edx)
                "getDatabaseCharacterEdx reads client_id"
            else
                "getDatabaseCharacter reads client_id and account");
    }

    return struct {
        /// Slot 0x08. `__fastcall`, ECX = &pClient->pRealm.
        ///
        /// The offsets from ECX to the name/account fields are per-version, not a fixed 1.14d
        /// constant: pRealm's own position in the client struct moves (1.10f +0x68, 1.09d +0x54),
        /// which shifts the ECX-relative distance even though both versions keep the fields
        /// themselves at the same +0x0D/+0x1D within the struct.
        /// Dump what surrounds ECX so the character name and account can be located by eye. The
        /// engine hands this callback `&pClient->pRealm`, and the fields sit at negative offsets
        /// from it whose distance is per-version — 1.10f's pRealm is at client+0x68, 1.09d's at
        /// +0x54, 1.07's at +0x20 — so the layout cannot be carried over from another build.
        pub fn probeClientFields(ecx: usize, edx: usize) callconv(.c) usize {
            sayFmt("d2host: PROBE fpGetDatabaseCharacter, ecx=0x{x}", .{ecx});
            // The realm already told us which character is joining, so the probe does not have to
            // be read by eye: search memory around ECX for that exact name and report the distance.
            // That is the measurement `hostapi.clientFields` wants, taken from the only place the
            // layout is actually visible.
            // EDX is the other candidate on builds where ECX turns out to be the game rather than
            // the client: 1.07 passes one stack arg where 1.10f passes two, so the arguments are
            // not merely shifted, they are different things.
            sayFmt("d2host: PROBE edx=0x{x}", .{edx});
            if (edx > 0x10000) {
                const p: [*]const u8 = @ptrFromInt(edx);
                var txt: [32]u8 = undefined;
                for (0..32) |i| txt[i] = if (p[i] >= 0x20 and p[i] < 0x7f) p[i] else '.';
                sayFmt("  [edx] = {s}", .{txt});
            }
            probe_found_any = false;
            probe_ecx = ecx;
            probe_edx = edx;
            seats.forEachRemembered({}, probeForNames);
            if (!probe_found_any) say("  neither name found within +/-0x600 of ecx — widen the search");
            say("d2host: probe only — refusing the join until the offsets are recorded");
            return 0;
        }

        /// 1.07's shape: EDX is the character name and there is one stack arg, not two. The
        /// account is not passed at all, so it comes from the realm's JOINGAME the same way the
        /// other shape's fallback does.
        pub fn getDatabaseCharacterEdx(ecx: usize, edx: usize, client_id: usize) callconv(.c) usize {
            _ = ecx;
            const char_name = std.mem.sliceTo(@as([*:0]const u8, @ptrFromInt(edx)), 0);
            var ab: [seats.max_account]u8 = undefined;
            const acct_name = accountFor(char_name, &ab) orelse "";
            if (acct_name.len == 0)
                sayFmt("d2host: no account known for '{s}' — the realm sent no JOINGAME for it", .{char_name});
            const slot = for (&pending) |*p| {
                if (!p.used) break p;
            } else {
                say("d2host: no free character slot — refusing this join");
                return 0;
            };
            slot.* = .{ .used = true, .client_id = @intCast(client_id), .container = 0 };
            const loaded = store.getCharVersioned(acct_name, char_name, &slot.save);
            slot.len = @intCast(loaded.len);
            if (loaded.len > 0) seats.setVersion(char_name, loaded.ver);
            sayFmt("d2host: fpGetDatabaseCharacter ({s}) — save bytes 0x{x}", .{ char_name, slot.len });
            return 0;
        }

        pub fn getDatabaseCharacter(ecx: usize, edx: usize, client_id: usize, account: usize) callconv(.c) usize {
            _ = .{ edx, account };
            const sz_char: [*:0]const u8 = @ptrFromInt(ecx -% client_fields.name);
            const sz_acct: [*:0]const u8 = @ptrFromInt(ecx -% client_fields.account);
            const char_name = std.mem.sliceTo(sz_char, 0);
            // The realm's JOINGAME is the only place the account is known; the engine leaves its
            // own field empty on this path, so fall back to it only if we were never told.
            var ab: [seats.max_account]u8 = undefined;
            const acct_name = accountFor(char_name, &ab) orelse std.mem.sliceTo(sz_acct, 0);
            if (acct_name.len == 0) {
                // Nothing told us the account: the engine leaves its field empty on this path and
                // no JOINGAME for this character reached us. Say so, because the alternative is a
                // fetch against `realmd:char::<char>` that misses for a reason nothing explains.
                sayFmt("d2host: no account known for '{s}' — the realm sent no JOINGAME for it", .{char_name});
            }

            const slot = for (&pending) |*p| {
                if (!p.used) break p;
            } else {
                say("d2host: no free character slot — refusing this join");
                return 0;
            };

            // pClient+0x60, which is ECX-8. The engine checks this against pClient[0x18] when the
            // save comes back and removes the client if it disagrees.
            const container_slot: *const usize = @ptrFromInt(ecx -% 8);
            slot.* = .{ .used = true, .client_id = @intCast(client_id), .container = container_slot.* };
            const loaded = store.getCharVersioned(acct_name, char_name, &slot.save);
            slot.len = @intCast(loaded.len);
            if (loaded.len > 0) seats.setVersion(char_name, loaded.ver);
            sayHex("d2host: fpGetDatabaseCharacter — save bytes ", slot.len);
            return 0;
        }

        /// Slot 0x18, the closed-realm join gate. `__fastcall` with five stack args on 1.10f.
        ///
        /// Called from `GAME_VerifyJoinGame`. Five stack args is from the call site's five pushes,
        /// which is the reliable count — the decompiler renders the indirect call with fewer
        /// because it cannot know an unnamed pointer's signature.
        ///
        /// **Nonzero accepts.** Zero makes the engine log
        /// `[HACKLIST] <D2CLTSYS_JOINGAME> ACCT:%s CLIENT:%s GAMEID:%d TOKEN:%x ERROR: Invalid Token`
        /// and refuse the join. That message is also where the argument names come from — it is
        /// built from EBP/EDI/ESI/EBX, the account, character, game id and token — so the
        /// identities below are read off the engine's own logging rather than guessed, but they
        /// are inference, unlike the count.
        ///
        /// The slot cannot be left null: the engine runs `IsBadCodePtr` on it first and a bad
        /// pointer is an assert and `exit(-1)`, not a skipped call.
        ///
        /// This is an authorisation decision, so it is made rather than assumed. The realm stages
        /// (account, character) here before it tells the client where to connect, and BOTH halves
        /// are checked: the character the engine reports must have been staged, and the account
        /// claimed alongside it must be the one the realm staged it under.
        ///
        /// Matching the character alone is not enough, which is the trap worth naming. Both fields
        /// arrive from the client's own join packet, so a client that knows a character currently
        /// staged on this server could otherwise name it and be handed that character's save.
        /// Requiring the pair means impersonation also needs the victim's account name.
        ///
        /// With no realm there is nothing to check against, and refusing would break the standalone
        /// smoke path that creates its own game — so enforcement follows the realm.
        /// Only the first two stack arguments are named: 1.10f pushes five and 1.09d three, but
        /// both push the game id first and the account second, and the shim cleans up whatever
        /// that version's count is.
        pub fn findPlayerToken(ecx: usize, edx: usize, game_id: usize, account: usize) callconv(.c) usize {
            const char_name: [*:0]const u8 = @ptrFromInt(ecx);
            const acct_name: [*:0]const u8 = @ptrFromInt(account);
            sayFmt("d2host: fpFindPlayerToken — {s}/{s} gameid={d} token=0x{x}", .{
                std.mem.sliceTo(acct_name, 0),
                std.mem.sliceTo(char_name, 0),
                game_id,
                edx,
            });
            if (!realmConfigured()) return 1;
            const want = std.mem.sliceTo(char_name, 0);
            var sb: [seats.max_account]u8 = undefined;
            const staged = accountFor(want, &sb) orelse {
                sayFmt("d2host: REFUSED join — the realm staged no context for '{s}'", .{want});
                return 0;
            };
            // The account is only checked where the build actually supplies one. Not every version
            // passes it here — 1.06b keeps it in a BSS global the create path leaves empty, and the
            // stack layout differs besides (1.10f pushes five arguments, 1.09d three) — so an empty
            // string means "this build did not tell us", not "the client claimed nothing".
            const claimed = std.mem.sliceTo(acct_name, 0);
            if (claimed.len != 0 and !std.mem.eql(u8, staged, claimed)) {
                sayFmt("d2host: REFUSED join — '{s}' is staged for '{s}', not '{s}'", .{ want, staged, claimed });
                return 0;
            }
            return 1;
        }

        /// Slot 0x14, a player is in the game. `__fastcall`, ECX = game id, EDX = the character
        /// name (client+0x0d), then class and level. 1.07, 1.08 and 1.09d all build it that way:
        /// class is pushed as a word in a dword, so the high half is whatever the register held.
        pub fn enterGame(ecx: usize, edx: usize, class: usize, level: usize) callconv(.c) usize {
            playerEntered(@truncate(ecx), cstr(edx), @truncate(level), class & 0xffff);
            return 0;
        }

        /// Slot 0x04, a player left. ECX = game data, EDX = game id, then class, level, the
        /// experience halves, status, the name, the portrait, an unlock flag, two zeros and the
        /// account; later builds push more after it.
        pub fn leaveGame(
            ecx: usize,
            edx: usize,
            class: usize,
            level: usize,
            exp_lo: usize,
            exp_hi: usize,
            status: usize,
            char: usize,
            portrait: usize,
            unlock: usize,
            zero1: usize,
            zero2: usize,
            account: usize,
        ) callconv(.c) usize {
            _ = .{ ecx, class, level, exp_lo, exp_hi, status, portrait, unlock, zero1, zero2 };
            playerLeft(@truncate(edx), cstr(char), cstr(account));
            return 0;
        }

        fn enterGameSlot() ?*const anyopaque {
            // An enter the realm hears about but never the matching leave is a ghost: see
            // `Spec.reportsPresence`.
            if (comptime !spec.reportsPresence() or !cb.dispatches(spec.stack_args, .fpEnterGame)) return stubFor(.fpEnterGame, "pfEnterGame");
            return @ptrCast(&fastcall.Callback2(cb.stackArgs(spec.stack_args, .fpEnterGame), enterGame).shim);
        }

        fn leaveGameSlot() ?*const anyopaque {
            if (comptime !spec.leave_game_names) return stubFor(.fpLeaveGame, "pfLeaveGame");
            return @ptrCast(&fastcall.Callback2(cb.stackArgs(spec.stack_args, .fpLeaveGame), leaveGame).shim);
        }

        /// A reporting stub for a slot this version dispatches, or null for one it never does.
        /// Null is the honest answer to "never dispatched": every dispatch site the scan found
        /// reads the slot and branches on it, so a null cannot be called by accident — whereas a
        /// stub for a call that never comes needs a stack-cleanup count nothing can check.
        inline fn stubFor(comptime which: cb.Slot, comptime name: []const u8) ?*const anyopaque {
            // A slot the sweep found no call site for still gets a POINTER, just not a returning
            // one. Leaving it null means the engine calls address zero, and the process dies as
            // "Illegal instruction at address 0x0" — which names neither the slot nor the fact
            // that a callback was involved at all.
            //
            // `no_site_found` is not proof there is no site: dispatch is often
            // `lea reg,[table+slot]; call [reg]`, which a displacement scan never sees. So this is
            // the case where a version's table is INCOMPLETE, and the useful thing is to say which
            // slot to go and measure.
            //
            // It cannot simply return: with the arity unknown there is no way to balance the
            // stack, and guessing corrupts the caller instead of the process. So it reports and
            // stops, which is what was going to happen anyway — just legibly.
            if (comptime !cb.dispatches(spec.stack_args, which)) return Unmeasured(name).ptr;
            return Stub(name, cb.stackArgs(spec.stack_args, which)).ptr;
        }

        // Every arity routes through `cb.stackArgs(spec.stack_args, .slot)` rather than a literal,
        // so a stub for a slot `version` has never had counted is a COMPILE ERROR, not a silent
        // reuse of another version's number under a different engine.
        pub fn buildCallbackTable() CallbackTable {
            return .{
                // Not a report. It is the only moment the realm learns a game ended, and until it
                // did the realm went on believing every character in that game was still in it.
                .close_game = @ptrCast(&fastcall.Callback2(
                    cb.stackArgs(spec.stack_args, .fpCloseGame),
                    closeGame,
                ).shim),
                // Who is in which game. The realm's roster, its seats and its player count all come
                // from these two; while they only reported, a pre-1.14 game listed nobody.
                .leave_game = leaveGameSlot(),
                // The one slot that is a real implementation rather than a report: it drives every join.
                .get_database_character = if (probing) @ptrCast(&fastcall.Callback2(
                    cb.stackArgs(spec.stack_args, .fpGetDatabaseCharacter),
                    probeClientFields,
                ).shim) else if (name_in_edx) @ptrCast(&fastcall.Callback2(
                    cb.stackArgs(spec.stack_args, .fpGetDatabaseCharacter),
                    getDatabaseCharacterEdx,
                ).shim) else @ptrCast(&fastcall.Callback2(
                    cb.stackArgs(spec.stack_args, .fpGetDatabaseCharacter),
                    getDatabaseCharacter,
                ).shim),
                // The slot that makes progress survive the game. It was a reporting stub, which
                // meant every pre-1.14 engine we host played perfectly and persisted nothing:
                // a player's character came back from whatever the realm last wrote, which is
                // character creation. Nothing logged a failure, because nothing failed.
                .save_database_character = @ptrCast(&fastcall.Callback2(
                    cb.stackArgs(spec.stack_args, .fpSaveDatabaseCharacter),
                    saveDatabaseCharacter,
                ).shim),
                .server_log_message = @ptrCast(&serverLogMessage),
                .enter_game = enterGameSlot(),
                .find_player_token = @ptrCast(&fastcall.Callback2(
                    cb.stackArgs(spec.stack_args, .fpFindPlayerToken),
                    findPlayerToken,
                ).shim),
                .save_database_guild = stubFor(.fpSaveDatabaseGuild, "pfSaveDatabaseGuild"),
                .unlock_database_character = stubFor(.fpUnlockDatabaseCharacter, "pfUnlockDatabaseCharacter"),
                .unk_0x24 = stubFor(.fpReserved0x24, "unk0x24"),
                .update_character_ladder = stubFor(.fpUpdateCharacterLadder, "pfUpdateCharacterLadder"),
                .update_game_information = stubFor(.fpUpdateGameInformation, "pfUpdateGameInformation"),
                .handle_packet = stubFor(.fpHandlePacket, "pfHandlePacket"),
                .set_game_data = stubFor(.fpSetGameData, "pfSetGameData"),
                .relock_database_character = stubFor(.fpRelockDatabaseCharacter, "pfRelockDatabaseCharacter"),
                .load_complete = @ptrCast(&loadComplete),
            };
        }

        /// The tail past 0x40. Every slot is filled on every build, including the builds believed
        /// not to index it — because that belief is a claim about a sweep, and a wrong sweep costs
        /// a call through a null pointer.
        ///
        /// A null tail slot is the worst possible failure here: the engine indexes it with no null
        /// test, so the process dies at EIP=0 with a return address one instruction past a call
        /// site, naming neither the slot nor the fact that a callback was involved. That is exactly
        /// how 1.13c's 0x54 was found, and it cost a day. A reporting stub turns the same fault
        /// into a line that says which slot was called, so the next one costs a minute.
        pub fn buildCallbackTail() cb.Ext113c {
            var t = cb.Ext113c{};
            inline for (&t.reserved_0x40, 0..) |*slot, i| {
                slot.* = Unmeasured(std.fmt.comptimePrint("callback slot 0x{x}", .{0x40 + i * 4})).ptr;
            }
            inline for (&t.reserved_0x58, 0..) |*slot, i| {
                slot.* = Unmeasured(std.fmt.comptimePrint("callback slot 0x{x}", .{0x58 + i * 4})).ptr;
            }
            t.fpGetDatabaseFileTime = if (spec.callback_tail)
                @ptrCast(&fastcall.Callback2(0, getDatabaseFileTime).shim)
            else
                Unmeasured("callback slot 0x54 (fpGetDatabaseFileTime)").ptr;
            return t;
        }
    };
}

/// Hand every fetched save to the engine, outside the join call stack. A zero-length fetch is a
/// refusal, not a silence: bLock nonzero tells the engine the load failed and it disconnects.
/// What this build wants a character handed to it as, or null for the builds that take the realm's
/// save unchanged. Set once, from `run`, where the version is known.
var char_record: ?charrecord.Layout = null;

fn pumpCharacterLoads() void {
    for (&pending) |*p| {
        if (!p.used) continue;
        p.used = false;
        var refused = p.len == 0;
        if (refused) say("d2host: character fetch failed — refusing the join");
        // Whatever this engine is handed it saves back in its own layout, over the stored save.
        if (!refused) if (char_record) |l| if (!charrecord.accepts(p.save[0..p.len], l)) {
            sayFmt("d2host: save is version 0x{x}, not this build's 0x{x} nor a new character — refusing the join rather than write it back older", .{
                std.mem.readInt(u32, p.save[4..8], .little), l.version,
            });
            refused = true;
        };
        // A pre-1.10 engine does not read the save the realm stores. It reads a 130-byte record
        // with its own field offsets and refuses the character otherwise — reporting the same
        // number whichever field it disliked, which is why this is a conversion and not a guess.
        if (!refused) {
            if (char_record) |l| {
                p.len = @intCast(charrecord.fromModern(p.save[0..p.len], l));
                sayFmt("d2host: converted the save into this build's character record (version 0x{x})", .{l.version});
            }
        }
        const size: u32 = if (refused) 0 else p.len;
        const lock: u32 = if (refused) 1 else 0;
        if (send_character7) |send| {
            // No container argument before 1.10: the engine had not started cross-checking it.
            _ = send(p.client_id, &p.save, size, size, lock, 0, &player_info_pre110);
        } else if (send_character) |send| {
            GetSystemTimeAsFileTime(&load_filetime);
            _ = send(p.client_id, &p.save, size, size, lock, 0, &load_filetime, p.container);
        } else return;
        if (!refused) {
            sayHex("d2host: character delivered, bytes ", p.len);
            // The four fields the engine's header parser gates on, before it will build anything.
            // Every one of its rejections comes back as the same opaque "Error:14=nError", so the
            // only way to tell a bad checksum from a stale new-character bit is to say what we sent.
            if (p.len >= 0x28) {
                const sig = std.mem.readInt(u32, p.save[0..4], .little);
                const ver = std.mem.readInt(u32, p.save[4..8], .little);
                const declared = std.mem.readInt(u32, p.save[8..12], .little);
                const status = std.mem.readInt(u32, p.save[0x24..0x28], .little);
                sayFmt("d2host: save sig=0x{x} ver=0x{x} declared={d} actual={d} status=0x{x} new_char={s}", .{
                    sig, ver, declared, p.len, status,
                    if (status & 1 != 0) "yes" else "NO — the engine will want a full save body",
                });
                // The header AS DELIVERED. A pre-1.10 engine reads a 96-byte record out of the
                // front of this and refuses the character on any of seven field checks, all of
                // which report the same opaque number — so the only way to tell which one is to
                // see the bytes it actually got. Reading them back out of the database instead has
                // already sent one search the wrong way: the row is not necessarily what arrives.
                const dump_len = @min(p.len, 0x60);
                var hex: [0x60 * 3]u8 = undefined;
                var w: usize = 0;
                for (p.save[0..dump_len]) |b| {
                    _ = std.mem.print(hex[w..][0..3], "{x:0>2} ", .{b}) catch break;
                    w += 3;
                }
                sayFmt("d2host: record head {s}", .{hex[0..w]});
            }
        }
    }
}

/// Resolved from our own D2Net, by name.
var connected_clients_fn: ?*const fn () callconv(.winapi) u32 = null;

fn connectedClients() u32 {
    const f = connected_clients_fn orelse return 0;
    return f();
}

var stack_drift_reports: u32 = 0;
var flush_logged = false;
var flushes: usize = 0;
var alloc_logged = false;

/// The engine call that makes a game, resolved once at startup so the realm handler can use it.
const CreateGameFn = *const fn (
    [*:0]u8, // game name (written to, not const)
    [*:0]const u8, // password
    [*:0]const u8, // description
    u32, // flags
    u8, // arena template
    u8, // max level difference
    u8, // max players
    *u16, // out: game id
) callconv(.winapi) i32;

var create_game: ?CreateGameFn = null;

/// Answer one CREATEGAME from the realm by actually creating it. The realm keeps the authoritative
/// game list; this only reports what the engine did, so a refusal has to be reported as a refusal
/// rather than a silence — a client left waiting on a game that was never made just times out.
fn handleCreateGame(seq: u32, body: []const u8) void {
    var reply = std.mem.zeroes(proto.CreateGameReply);
    reply.h = proto.header(.creategame, @sizeOf(proto.CreateGameReply), seq);

    const make = create_game orelse {
        reply.result = 1;
        _ = store.putReply(seq, std.mem.asBytes(&reply), 30);
        return;
    };
    if (body.len < 5) {
        reply.result = 1;
        _ = store.putReply(seq, std.mem.asBytes(&reply), 30);
        return;
    }

    // Flags are load-bearing, not cosmetic: without ARENAFLAG_ClientUpdate the engine halts the
    // whole process the first time this game's task is processed. Same builder the 1.14d server
    // uses, so the two cannot drift.
    const ladder = body[0];
    const is_expansion = body[1] != 0;
    const difficulty: u3 = @truncate(body[2]);
    const is_hardcore = body[3] != 0;
    const flags = gameflags.gameFlags(difficulty, is_expansion, is_hardcore, ladder != 0);

    var off: usize = 4;
    const want_name = proto.readCStr(body, &off);
    const want_pass = proto.readCStr(body, &off);

    // The engine writes into the name buffer, so it cannot be the realm's bytes.
    var name: [32:0]u8 = @splat(0);
    var pass: [32:0]u8 = @splat(0);
    @memcpy(name[0..@min(want_name.len, 31)], want_name[0..@min(want_name.len, 31)]);
    @memcpy(pass[0..@min(want_pass.len, 31)], want_pass[0..@min(want_pass.len, 31)]);

    var game_id: u16 = 0;
    const ok = make(&name, &pass, "", flags, ladder, 0, 8, &game_id);
    if (ok == 0) {
        say("d2host: CREATEGAME refused by the engine");
        reply.result = proto.CREATE_SERVER_FULL;
    } else {
        live_games += 1;
        health.games_created +%= 1;
        reply.gameid = game_id;
        sayHex("d2host: CREATEGAME made game ", game_id);
    }
    _ = store.putReply(seq, std.mem.asBytes(&reply), 30);
}

/// Who is joining, remembered from the realm's JOINGAME so the character fetch and every later
/// save can find them.
///
/// The table itself is `packages/gs-seats`, shared with both other game servers. It used to be a
/// local array here, and the 1.14d DLL had its own, and the Mac server had none — three answers to
/// one question, which is three chances for a save to be filed under the wrong account. It also
/// carries the store VERSION each character was loaded at, which is what every save is fenced
/// against.
/// Scratch for `probeClientFields`, which walks the seat table through a callback and so cannot
/// close over its own locals. Probe-only, single-threaded, and never read outside that path.
var probe_ecx: usize = 0;
var probe_edx: usize = 0;
var probe_found_any = false;

/// Search memory around ECX/EDX for a name the realm told us about, and report the distance. That
/// distance is the `hostapi.clientFields` measurement, taken from the only place the layout is
/// actually visible.
fn probeForNames(_: void, charname: []const u8, account: []const u8) void {
    const names = [_][]const u8{ charname, account };
    const labels = [_][]const u8{ "szCharName", "szAccName" };
    for (names, labels) |needle, label| {
        if (needle.len == 0) continue;
        const span: usize = 0x600;
        const anchors = [_]struct { name: []const u8, at: usize }{
            .{ .name = "ecx", .at = probe_ecx },
            .{ .name = "edx", .at = probe_edx },
        };
        for (anchors) |a| {
            if (a.at <= span) continue;
            const from = a.at -% span;
            var at: usize = 0;
            while (at < span * 2) : (at += 1) {
                const p: [*]const u8 = @ptrFromInt(from + at);
                if (!std.mem.eql(u8, p[0..needle.len], needle)) continue;
                // A field, not a stray copy: it should be NUL-terminated in place.
                if (p[needle.len] != 0) continue;
                const delta = @as(isize, @intCast(from + at)) - @as(isize, @intCast(a.at));
                sayFmt("  found {s} \"{s}\" at {s}{d} (0x{x} away)", .{ label, needle, a.name, delta, @abs(delta) });
                probe_found_any = true;
            }
        }
    }
}

fn accountFor(char: []const u8, out: []u8) ?[]const u8 {
    return seats.accountForChar(char, out);
}

/// `JOINGAMEREQ: gameid, token, charname\0, account\0`. The realm has already authorised this
/// join; the engine validates it again through `fpFindPlayerToken` when the client connects.
fn handleJoinGame(seq: u32, body: []const u8) void {
    sayFmt("d2host: JOINGAME seq {d}, {d} body bytes", .{ seq, body.len });
    var reply = std.mem.zeroes(proto.JoinGameReply);
    reply.h = proto.header(.joingame, @sizeOf(proto.JoinGameReply), seq);
    if (body.len < 8) {
        reply.result = 1;
        _ = store.putReply(seq, std.mem.asBytes(&reply), 30);
        return;
    }
    const gameid = std.mem.readInt(u32, body[0..4], .little);
    var off: usize = 8;
    const charname = proto.readCStr(body, &off);
    const account = proto.readCStr(body, &off);
    // Refused rather than served if the seat cannot be tracked: a join admitted without an
    // account is a session whose saves are silently lost, and a name already seated for a
    // DIFFERENT account is one whose saves would land under the wrong one.
    if (charname.len == 0 or account.len == 0 or !seats.remember(0, gameid, charname, account, "")) {
        sayFmt("d2host: REFUSING join — cannot track '{s}'/'{s}' (name seated elsewhere, or unusable)", .{ account, charname });
        reply.result = 1;
        _ = store.putReply(seq, std.mem.asBytes(&reply), 30);
        return;
    }
    sayFmt("d2host: JOINGAME cached {s}/{s} for the character fetch", .{ account, charname });
    health.players_joined +%= 1;
    reply.gameid = gameid;
    _ = store.putReply(seq, std.mem.asBytes(&reply), 30);
}

/// Take at most one request per tick, which is what the DLL server does — the queue is drained by
/// the tick rate rather than in a burst, so one slow creation cannot stall the game loop.
fn pumpRealm() void {
    var buf: [1024]u8 = undefined;
    const n = store.popRequest(gsid, &buf);
    if (n < proto.HEADER_LEN) return;
    const size = std.mem.readInt(u16, buf[0..2], .little);
    const typ = std.mem.readInt(u16, buf[2..4], .little);
    const seq = std.mem.readInt(u32, buf[4..8], .little);
    if (size > n or size < proto.HEADER_LEN) return; // truncated; nothing sensible to answer
    // Every request is announced, including ones we do not handle. A realm message that arrives
    // and is quietly ignored is indistinguishable from one that never arrived, and that ambiguity
    // is expensive to debug from the other end.
    switch (@as(proto.Type, @fromBackingInt(typ))) {
        .creategame => handleCreateGame(seq, buf[proto.HEADER_LEN .. size]),
        .joingame => handleJoinGame(seq, buf[proto.HEADER_LEN .. size]),
        else => sayFmt("d2host: realm request type 0x{x} seq {d} — not handled", .{ typ, seq }),
    }
}

/// Frames to run before exiting. 50 ms apart, so this is about a minute — enough to attach a
/// client by hand and watch what the engine makes of it.
const tick_frames = 1200;

var arg_buf: [512]u8 = undefined;

/// The one argument we take, straight off the command line: argv[0] may be quoted, everything after
/// the first unquoted space is the directory. Returns null when no argument was given.
fn firstArg() ?[*:0]const u8 {
    const cmd = GetCommandLineA();
    var i: usize = 0;
    if (cmd[0] == '"') {
        i = 1;
        while (cmd[i] != 0 and cmd[i] != '"') i += 1;
        if (cmd[i] == '"') i += 1;
    } else {
        while (cmd[i] != 0 and cmd[i] != ' ') i += 1;
    }
    while (cmd[i] == ' ') i += 1;
    if (cmd[i] == 0) return null;
    var n: usize = 0;
    while (cmd[i + n] != 0 and n + 1 < arg_buf.len) : (n += 1) arg_buf[n] = cmd[i + n];
    while (n > 0 and (arg_buf[n - 1] == ' ' or arg_buf[n - 1] == '"')) n -= 1;
    arg_buf[n] = 0;
    if (n == 0) return null;
    return @ptrCast(&arg_buf);
}

/// Resolve an export by ordinal: GetProcAddress takes the ordinal in the low word of the name ptr.
fn byOrdinal(m: HMODULE, ordinal: u16) ?*anyopaque {
    return GetProcAddress(m, @ptrFromInt(@as(usize, ordinal)));
}

// ── the callback table ───────────────────────────────────────────────────────
//
// 16 pointers, 0x40 bytes, packed. Every stub only reports that it was reached: the point of the
// spike is to learn which ones D2Game actually calls during init, and in what order.

const CallbackTable = extern struct {
    close_game: ?*const anyopaque,
    leave_game: ?*const anyopaque,
    get_database_character: ?*const anyopaque,
    save_database_character: ?*const anyopaque,
    server_log_message: ?*const anyopaque,
    enter_game: ?*const anyopaque,
    find_player_token: ?*const anyopaque,
    save_database_guild: ?*const anyopaque,
    unlock_database_character: ?*const anyopaque,
    unk_0x24: ?*const anyopaque,
    update_character_ladder: ?*const anyopaque,
    update_game_information: ?*const anyopaque,
    handle_packet: ?*const anyopaque,
    set_game_data: ?*const anyopaque,
    relock_database_character: ?*const anyopaque,
    load_complete: ?*const anyopaque
};

/// What the engine is actually handed. 1.13c and 1.14d index past the shared sixteen, and the one
/// appended slot they call — 0x54 — is dispatched with no null guard, so the table has to physically
/// extend that far even on a build that never reads it. The tail costs 0x18 bytes; getting it wrong
/// costs a call through whatever follows a 0x40-byte struct in BSS.
const EngineTable = extern struct {
    base: CallbackTable,
    ext: cb.Ext113c = .{},
};

comptime {
    // The engine indexes this table by fixed offset; a layout change silently corrupts dispatch.
    std.debug.assert(@sizeOf(CallbackTable) == 0x40);
    std.debug.assert(@offsetOf(EngineTable, "ext") == 0x40);
    std.debug.assert(@offsetOf(CallbackTable, "get_database_character") == 0x08);
    std.debug.assert(@offsetOf(CallbackTable, "save_database_character") == 0x0C);
    std.debug.assert(@offsetOf(CallbackTable, "enter_game") == 0x14);
    std.debug.assert(@offsetOf(CallbackTable, "find_player_token") == 0x18);
    std.debug.assert(@offsetOf(CallbackTable, "load_complete") == 0x3C);
}

/// Refuse to build a handler that names more stack parameters than the engine actually pushes.
/// The failure this prevents is quiet: the extra parameters would read whatever happened to be on
/// the engine's stack above the real arguments, which looks like plausible data right up until it
/// is a pointer.
fn assertReads(
    comptime version: d2version.Version,
    comptime which: cb.Slot,
    comptime reads: usize,
    comptime what: []const u8,
) void {
    const pushed = cb.stackArgs(d2version.spec(version).stack_args, which);
    if (pushed < reads) @compileError(std.fmt.comptimePrint(
        "{s}: the engine pushes {d} stack arg(s) for {s}, but {s} — a handler cannot read " ++
            "arguments the engine never pushed",
        .{ @tagName(version), pushed, @tagName(which), what },
    ));
}

/// Build a reporting stub for one slot. `n_stack` is the arg count past ECX/EDX, which is also what
/// the shim must pop — get it wrong and the engine's stack is corrupt on return.
/// A slot this version has no measured arity for. Reached only if the engine really does dispatch
/// it — which is itself the finding, because the table said it never would.
fn Unmeasured(comptime name: []const u8) type {
    return struct {
        fn impl(ecx: usize, edx: usize, ...) callconv(.c) usize {
            _ = ecx;
            _ = edx;
            say("d2host: FATAL — the engine called " ++ name ++ ", which this version has no measured");
            say("d2host:   stack-arg count for. It is listed as no_site_found, so the sweep missed a");
            say("d2host:   dispatch (typically `lea reg,[table+slot]; call [reg]`). Count the pushes at");
            say("d2host:   that site and give " ++ name ++ " its arity in packages/d2engine/callbacks.zig.");
            say("d2host:   Returning is not possible without it: the stack cannot be balanced.");
            ExitProcess(3);
            return 0;
        }
        const ptr: *const anyopaque = @ptrCast(&fastcall.Callback2(0, impl).shim);
    };
}

fn Stub(comptime name: []const u8, comptime n_stack: usize) type {
    return struct {
        fn impl(ecx: usize, edx: usize, ...) callconv(.c) usize {
            _ = edx;
            say("d2host: engine called " ++ name);
            _ = ecx;
            return 0;
        }
        const ptr: *const anyopaque = @ptrCast(&fastcall.Callback2(n_stack, impl).shim);
    };
}

/// The four QServer callbacks Fog takes. Same reporting shape as `Stub`, kept separate so the
/// network side is obvious in the log when a client eventually connects.
fn QStub(comptime name: []const u8, comptime n_stack: usize) type {
    return struct {
        fn impl(ecx: usize, edx: usize, ...) callconv(.c) usize {
            _ = ecx;
            _ = edx;
            say("d2host: qserver called " ++ name);
            return 0;
        }
        const ptr: *const anyopaque = @ptrCast(&fastcall.Callback2(n_stack, impl).shim);
    };
}

/// cdecl varargs, not fastcall — the engine's own logger, and the only channel through which it
/// explains itself. Formatting it rather than counting the calls is the difference between "the
/// join failed" and knowing which check refused it.
fn serverLogMessage(level: i32, fmt: [*:0]const u8, ...) callconv(.c) void {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    var buf: [512]u8 = undefined;
    sayFmt("engine[{d}]: {s}", .{ level, cformat(&buf, fmt, &ap) });
}

/// Enough of C's `%` vocabulary to read the engine's own messages. An unknown directive is emitted
/// verbatim, so a message we cannot fully format is still legible rather than lost.
fn cformat(buf: []u8, fmt: [*:0]const u8, ap: anytype) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (fmt[i] != 0 and n < buf.len) {
        if (fmt[i] != '%') {
            buf[n] = fmt[i];
            n += 1;
            i += 1;
            continue;
        }
        i += 1;
        while (fmt[i] != 0 and (fmt[i] == '-' or fmt[i] == '+' or fmt[i] == ' ' or fmt[i] == '#' or
            fmt[i] == '.' or fmt[i] == 'l' or fmt[i] == 'h' or (fmt[i] >= '0' and fmt[i] <= '9'))) i += 1;
        const rest = buf[n..];
        switch (fmt[i]) {
            0 => break,
            's' => {
                const p = @cVaArg(ap, ?[*:0]const u8);
                const v = if (p) |q| std.mem.sliceTo(q, 0) else "(null)";
                n += (std.mem.print(rest, "{s}", .{v}) catch break).len;
            },
            'd', 'i' => n += (std.mem.print(rest, "{d}", .{@cVaArg(ap, i32)}) catch break).len,
            'u' => n += (std.mem.print(rest, "{d}", .{@cVaArg(ap, u32)}) catch break).len,
            'x' => n += (std.mem.print(rest, "{x}", .{@cVaArg(ap, u32)}) catch break).len,
            'X' => n += (std.mem.print(rest, "{X}", .{@cVaArg(ap, u32)}) catch break).len,
            'c' => n += (std.mem.print(rest, "{c}", .{@as(u8, @truncate(@cVaArg(ap, u32)))}) catch break).len,
            else => |c| {
                buf[n] = c;
                n += 1;
            },
        }
        i += 1;
    }
    return buf[0..n];
}

/// stdcall, ONE arg — measured, not assumed.
///
/// pvpgn's d2gelib header declares `D2GSLoadComplete(WORD wGameId, LPCSTR lpCharName, BOOL
/// bExpansion)`, three arguments, and that was tried here: popping twelve where the engine pushes
/// four tears eight bytes off the caller's frame and the process dies immediately, before the
/// client is even greeted. So that header describes the D2GE layer's own API to its host, not the
/// engine's callback slot, and this slot really is one argument.
fn loadComplete(a: i32) callconv(.winapi) i32 {
    _ = a;
    say("d2host: engine called pfLoadComplete");
    return 0;
}

/// How long a realm event lives, and how many may queue. Same figures the 1.14d server publishes
/// with, because both feed the one drain loop in realmd.
const event_cap: u32 = 4096;
const event_ttl_s: u32 = 3600;

/// Slot 0x00, the end of a game. Every measured version passes the game id in ECX — 1.09's
/// `CloseGame(wGameId)` takes nothing else at all, and the builds that push two more stack
/// arguments still lead with it — so the handler names no stack argument and the shim cleans up
/// whatever that version's count is.
///
/// This has to reach the realm. `removeGameById` and `releaseGameChars` both sit on realmd's side
/// of a CLOSEGAME, so while this only reported, a finished game stayed in the join list forever and
/// every character in it stayed claimed. That surfaces three moves later and reads as three
/// separate bugs: `create game '<name>' -> name already exists`, `character '<name>' is held by
/// game:N`, and a join refused 0x2b "game is full" with nobody in it.
/// `fpSaveDatabaseCharacter` (slot 0x0C) — persist a character mid-game and on the way out.
///
/// `__fastcall (LPGAMEDATA, char *szCharName, char *szAccountName, void *pSave, u32 nSize,
/// PLAYERDATA)`, four stack arguments on every version we host. That signature is pvpgn's own
/// 1.09d game server header verbatim (`d2gelib/d2server.h`), and it matches what 1.14d's call site
/// @0x53220d builds — the shape is shared across the whole family, which is why one handler serves
/// every engine here.
///
/// `pSave` is a `u16` length followed by the .d2s; `packages/d2engine/charsave.zig` owns that
/// decode so this host and the 1.14d one cannot drift on the two-byte offset.
fn saveDatabaseCharacter(ecx: usize, edx: usize, account: usize, save: usize, size: usize, player: usize) callconv(.c) usize {
    _ = .{ ecx, player };

    if (save == 0 or size < charsave.min_blob or size > charsave.max_d2s + 2) {
        sayFmt("d2host: pfSaveDatabaseCharacter — implausible save size {d}, dropped", .{size});
        return 0;
    }
    const blob: [*]const u8 = @ptrFromInt(save);
    const decoded = charsave.decode(blob[0..size]) catch |e| {
        sayFmt("d2host: pfSaveDatabaseCharacter — not a save ({s}), dropped", .{@errorName(e)});
        return 0;
    };

    // The account is what the save is keyed by, and there is no honest guess: a save filed under
    // the wrong account is a well-formed save at an address no login path reads, so the player is
    // silently rolled back. Prefer the engine's own argument, fall back to the realm's JOINGAME
    // context, and drop it loudly rather than invent one.
    const from_engine = if (account != 0) std.mem.sliceTo(@as([*:0]const u8, @ptrFromInt(account)), 0) else "";
    var acct_fallback: [seats.max_account]u8 = undefined;
    const acct = if (store.keyable(from_engine) and !eqlIgnoreCase(from_engine, decoded.charname))
        from_engine
    else
        accountFor(decoded.charname, &acct_fallback) orelse {
            sayFmt("d2host: pfSaveDatabaseCharacter — no account known for '{s}', save DROPPED", .{decoded.charname});
            return 0;
        };

    // Fenced against the version this character was loaded at: the store accepts these bytes only
    // if nothing has written the character since. That is what makes a rollback impossible here
    // rather than merely unlikely.
    switch (store.putCharDurable(acct, decoded.charname, decoded.d2s, seats.version(decoded.charname))) {
        .stored => |ver| {
            seats.setVersion(decoded.charname, ver);
            sayFmt("d2host: saved {s}/{s} ({d} bytes, v{d})", .{ acct, decoded.charname, decoded.d2s.len, ver });
        },
        .stale => |cur| sayFmt(
            "d2host: save REFUSED as stale for {s}/{s} — store is at v{d}, ours was v{d}; NOT overwriting",
            .{ acct, decoded.charname, cur, seats.version(decoded.charname) },
        ),
        // Deferred, not lost: the bytes are queued with their fence and the service loop retries
        // them. Said plainly anyway, because a queue that is never empty needs looking at.
        .unavailable => sayFmt(
            "d2host: save DEFERRED for {s}/{s} — store did not answer, {d} waiting",
            .{ acct, decoded.charname, store.pending() },
        ),
    }
    _ = edx; // szCharName; the save's own header names it, and that is what we file it under
    return 1;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

var boot_announced = false;

fn announceBoot() bool {
    var ai = std.mem.zeroes(proto.AddrInfo);
    ai.h = proto.header(.addrinfo, @sizeOf(proto.AddrInfo), 0);
    ai.maxgame = max_games;
    ai.gsid = gsid;
    ai.ip = public_ip;
    ai.port = public_port;
    const ok = store.pushEvent(std.mem.asBytes(&ai), event_cap, event_ttl_s);
    if (ok) say("d2host: announced start to the realm (its stale games expire)");
    return ok;
}

fn closeGame(ecx: usize, edx: usize) callconv(.c) usize {
    _ = edx;
    const gid: u32 = @truncate(ecx);
    sayFmt("d2host: pfCloseGame — game {d} ended", .{gid});
    presence.dropGame(gid);
    if (live_games > 0) live_games -= 1;
    health.games_destroyed +%= 1;
    if (realmConfigured() and gid != 0) {
        var c = std.mem.zeroes(proto.CloseGame);
        c.h = proto.header(.closegame, @sizeOf(proto.CloseGame), 0);
        c.gameid = gid;
        _ = store.pushEvent(std.mem.asBytes(&c), event_cap, event_ttl_s);
    }
    return 0;
}

// ── who is in the games ──────────────────────────────────────────────────────
//
// The same UPDATEGAMEINFO the 1.14d server sends: ENTER and LEAVE as the engine reports them, and a
// PRESENT for everyone still in a game every `presence.interval_ms`, so a lost notice is put right.
// Callbacks and the repeat both run on the frame loop's thread, so the table needs no lock.

var presence: store.presence.Table = .{};

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

fn cstr(p: usize) []const u8 {
    if (p == 0) return "";
    const s: [*]const u8 = @ptrFromInt(p);
    var n: usize = 0;
    while (n < 32 and s[n] != 0) n += 1; // a name is 15, an account 15; never run past a field
    return s[0..n];
}

fn playerEntered(gid: u32, char: []const u8, level: u32, class: u32) void {
    var ab: [seats.max_account]u8 = undefined;
    // The engine does not pass the account here; the realm's JOINGAME staged it.
    const acct = accountFor(char, &ab) orelse "";
    presence.enter(gid, acct, char, level, class);
    const n = presence.countIn(gid);
    sayFmt("d2host: game {d} + {s} (level {d}), {d} in it", .{ gid, char, level, n });
    sendGameInfo(proto.GAMEINFO_ENTER, gid, n, level, class, char, acct);
}

fn playerLeft(gid: u32, char: []const u8, from_engine: []const u8) void {
    var ab: [seats.max_account]u8 = undefined;
    const acct = if (store.keyable(from_engine)) from_engine else accountFor(char, &ab) orelse "";
    presence.leave(gid, char);
    const n = presence.countIn(gid);
    sayFmt("d2host: game {d} - {s}, {d} left in it", .{ gid, char, n });
    sendGameInfo(proto.GAMEINFO_LEAVE, gid, n, 0, 0, char, acct);
}

fn repeatPresence() void {
    if (!presence.due(GetTickCount64())) return;
    for (&presence.items) |*e| {
        if (!e.used) continue;
        sendGameInfo(proto.GAMEINFO_PRESENT, e.gameid, presence.countIn(e.gameid), e.level, e.class, e.charName(), e.accountName());
    }
}

/// UPDATEGAMEINFO: the fixed part, then the character and the account as cstrs.
fn sendGameInfo(flag: u32, gid: u32, players: u32, level: u32, class: u32, char: []const u8, acct: []const u8) void {
    if (!realmConfigured() or gid == 0 or char.len == 0) return;
    var buf: [@sizeOf(proto.UpdateGameInfo) + 24 + 40]u8 = undefined;
    var r = std.mem.zeroes(proto.UpdateGameInfo);
    r.flag = flag;
    r.gameid = gid;
    r.players = players;
    r.charlevel = level;
    r.charclass = class;
    var total: usize = @sizeOf(proto.UpdateGameInfo);
    const cn: usize = @min(char.len, 23);
    @memcpy(buf[total..][0..cn], char[0..cn]);
    buf[total + cn] = 0;
    total += cn + 1;
    const an: usize = @min(acct.len, 32);
    @memcpy(buf[total..][0..an], acct[0..an]);
    buf[total + an] = 0;
    total += an + 1;
    r.h = proto.header(.updategameinfo, @intCast(total), 0);
    @memcpy(buf[0..@sizeOf(proto.UpdateGameInfo)], std.mem.asBytes(&r));
    _ = store.pushEvent(buf[0..total], event_cap, event_ttl_s);
}

/// Slot 0x54, `__fastcall(FILETIME *out)` — the one appended slot 1.13c and 1.14d call, and neither
/// guards it: the only thing in front of the dispatch is the "callbacks installed" flag.
///
/// The engine asks the realm for the timestamp of the character's stored save and compares it with
/// the stamp inside the save the client just uploaded (`SrvVerifyJoinGame` @0x6fd0baf0, then
/// `CompareFileTime` against the delivered data at +0x190) — so a client cannot hand back an older
/// copy of its own character. The realm keeps no per-save timestamp, so the honest answer is a zero
/// FILETIME: nothing on record, and every delivered save is at least as new as that.
fn getDatabaseFileTime(ecx: usize, edx: usize) callconv(.c) usize {
    _ = edx;
    if (ecx != 0) {
        const out: *[2]u32 = @ptrFromInt(ecx);
        out.* = .{ 0, 0 };
    }
    return 0;
}

/// MUST outlive every call into D2Game: SetServerCallbackFunctions stores this pointer rather than
/// copying the struct (verified at 1.10f 0x6FC358E0), so a stack temporary would dangle.
var callbacks: EngineTable = undefined;

/// The game-data table is not an opaque buffer — it is a host-owned object D2Game reaches into by
/// fixed offset, and Blizzard's own host built it with a C++ constructor. In 1.00's `D2Server.dll`
/// the two structures are statics 0x70 apart, and the ctor @0x1000A240 sets `[+0x24] = 3` and
/// points `[+0x1c]` at four 12-byte slots.
///
/// 1.10f's `GAME_CreateNewEmptyGame` shows how they are used (@0x6fc3b590):
/// `edx = [+0x24] & counter; entry = [+0x1c] + edx*12` — so **`+0x24` is a power-of-two mask**,
/// not a capacity, and `+0x1c` is its slot array. A zeroed buffer means a null array and mask 0,
/// which segfaults on the first game. The mask is also range-checked against 0x3FF, so it has to
/// stay below that.
const token_slots = 512;
const GameToken = extern struct { a: u32 = 0, b: u32 = 0, c: u32 = 0 };

comptime {
    std.debug.assert(@sizeOf(GameToken) == 12); // the engine's own stride: edx*12
    std.debug.assert(token_slots - 1 < 0x3FF); // the mask is rejected at or above this
}

var game_tokens: [token_slots]GameToken align(16) = @splat(.{});

/// Field offsets in the game-data table, named for what the engine does with them.
const gdt = struct {
    const vtable = 0x00; // -> GameDataVTable; the engine calls slot +0x04 to allocate a record
    const arena = 0x04; // record = [arena] + <slot1's return>; zero here makes that the pointer
    const list_head = 0x08; // intrusive list head, always a valid node (see linkRecord below)
    const counter = 0x10; // decremented in threes, floored at zero
    const slots = 0x1c; // -> game_tokens
    const mask = 0x24; // token_slots - 1
    const lock = 0x50; // CRITICAL_SECTION, the host's to initialise
};

/// The interface D2Game invokes on the game-data table. Four methods; the fifth entry in
/// Blizzard's is null, which is what bounds it. Arities are the `RET n` of D2Server's own
/// implementations — `__thiscall`, so `this` arrives in ECX and the callee pops the stack args.
const GameDataVTable = extern struct {
    destroy: *const anyopaque, // +0x00  (this, record)     ret 4   — a game's record comes back (see gdtDestroy)
    alloc_record: *const anyopaque, // +0x04  (this, slot*, a, b) ret 0xc — the only one game creation uses
    release: *const anyopaque, // +0x08  (this, flags)      ret 4
    reset: *const anyopaque, // +0x0C  (this)             ret 0
    terminator: ?*const anyopaque = null,
};

/// Well past the seven games a single engine has memory pools for. Records come back when their
/// game ends (`gdtDestroy`), so this bounds games running at once, not games since start.
var game_records: game_records_mod.Pool(64) = .{};

/// `[this+8]` is dereferenced as a node on every insert (`edx = [esi+8]; edi = [edx+4]`), including
/// the very first, so it can never be null. This is the sentinel it starts as.
var list_sentinel: [4]usize align(4) = @splat(0);

var vtable: GameDataVTable = undefined;

/// vtable +0x04. `__thiscall (this /*ECX*/, slot* /*the hash bucket*/, int, int) -> void*`.
///
/// Two jobs, and the second one is easy to miss. The engine takes the result as the new game's
/// record and links it into `[this+8]`, so returning null trips its assert. But it also expects
/// **the bucket to be populated by us**: `D2GameDataTable_Ptr` @0x6fc3b6a0 looks a game up as
///
///     slot = this[0x1c] + (gameId & this[0x24]) * 12
///     rec  = *(slot + 8);  while (rec > 0) { if (*rec == gameId) return rec;
///                                            rec = *(rec + *(slot + 0) + 4) }
///
/// so `slot+8` is the bucket head and `slot+0` is the byte offset of the chain link inside a
/// record. Leaving the bucket empty makes every lookup miss, which surfaces much later and much
/// less helpfully as `SrvJoinGame: *** Failed to lock game N ***`.
fn allocRecord(_: usize, _: usize, slot: usize, a: usize, b: usize) callconv(.c) usize {
    // The size is not passed — `(slot, 0, 0)` — because in Blizzard's host this is a template
    // that knows its element type. Recorded once so the next person does not go looking for it.
    if (!alloc_logged) {
        alloc_logged = true;
        sayFmt("d2host: alloc_record(slot=0x{x}, a=0x{x}, b=0x{x})", .{ slot, a, b });
    }
    // Linked into the bucket `slot` names by the pool; see game_records.zig.
    const rec = game_records.alloc(slot) orelse {
        say("d2host: game-data records exhausted");
        return 0;
    };
    return @intFromPtr(rec);
}

/// vtable +0x00. The engine calls it as `(table, record)` when a game has been torn down (1.08
/// D2Game @0x6fc691a6), so it is the record's free, not a destructor of the table: hand the record
/// back to the pool. Anything else is only logged.
fn gdtDestroy(_: usize, _: usize, arg: usize) callconv(.c) usize {
    if (!game_records.release(arg)) say("d2host: game-data table destroy");
    return 0;
}

fn gdtRelease(_: usize, _: usize, _: usize) callconv(.c) usize {
    say("d2host: game-data table release");
    return 0;
}

fn gdtReset(_: usize, _: usize) callconv(.c) usize {
    say("d2host: game-data table reset");
    return 0;
}

var game_data_table: [64 * 1024]u8 align(16) = @splat(0);
var game_list: [64 * 1024]u8 align(16) = @splat(0);

fn field(comptime T: type, offset: usize) *T {
    return @ptrCast(@alignCast(&game_data_table[offset]));
}

/// Put the table into the state D2Game expects before it is handed over. The engine treats it as a
/// live object from the first game creation onward, so every field it reads has to mean something
/// by then — there is no second chance to fill this in.
fn buildGameDataTable() void {
    // __thiscall is __stdcall with `this` in ECX, so the fastcall shims fit: they pop the same
    // stack args and simply pass an EDX the handlers ignore.
    vtable = .{
        .destroy = @ptrCast(&fastcall.Callback2(1, gdtDestroy).shim),
        .alloc_record = @ptrCast(&fastcall.Callback2(3, allocRecord).shim),
        .release = @ptrCast(&fastcall.Callback2(1, gdtRelease).shim),
        .reset = @ptrCast(&fastcall.Callback2(0, gdtReset).shim),
    };

    field(usize, gdt.vtable).* = @intFromPtr(&vtable);
    field(usize, gdt.arena).* = 0;
    field(usize, gdt.list_head).* = @intFromPtr(&list_sentinel);
    field(u32, gdt.counter).* = 0;
    field(usize, gdt.slots).* = @intFromPtr(&game_tokens);
    field(u32, gdt.mask).* = token_slots - 1;
    InitializeCriticalSection(@ptrCast(&game_data_table[gdt.lock]));
    sayHex("d2host: game-data table built, vtable at ", @intFromPtr(&vtable));
}

const Module = struct { name: [*:0]const u8, handle: ?HMODULE = null };

/// Which modules load, and in what order — sourced from `d2version.spec(version).modules` rather
/// than a literal, so the module set is exactly as version-agnostic as everything else here.
/// Presently that spec is the same list for every DLL-era version (see `version.zig`), but the
/// point is that a future version whose set genuinely differs needs a data change there, not a
/// second copy of this loop.
///
/// Load order matters twice over. Initialisation order — allocator and archives before the data
/// tables that use them, game logic last — is the obvious one.
///
/// The other is base addresses, and 1.10f's own layout is self-conflicting: D2Game
/// `0x6FC30000+0x127000` overruns D2Common's `0x6FD40000` by 92 KB (D2Game grew 160 KB in 1.10), and
/// D2Common in turn overruns D2CMP's `0x6FDF0000` by 16 KB. Whoever loads first keeps its link
/// address; the loser is relocated, so **D2Game and D2Common can never both sit at theirs**.
///
/// This order is the cheapest arrangement, measured: D2Game keeps `0x6FC30000` and only D2Common
/// moves. Loading D2Common first instead costs two relocations (D2CMP *and* D2Game). Either way,
/// resolve everything by ordinal — RVAs hold across relocation, absolute addresses do not.
/// Where each module landed, so a crash can name an address instead of printing a bare number.
///
/// This exists because the first version of the stack walk filtered on the engine's own address
/// range and silently dropped every frame in OUR modules — Fog and D2Net load far away from the
/// Blizzard DLLs — which is exactly the half you need when the question is whose code faulted.
const LoadedModule = struct { name: []const u8 = "", base: usize = 0, end: usize = 0 };
var loaded_modules: [16]LoadedModule = @splat(.{});
var loaded_module_count: usize = 0;

fn noteModule(name: []const u8, base: usize) void {
    if (loaded_module_count == loaded_modules.len) return;
    // The real image size, out of the PE header at the base we were just handed. A fixed guess does
    // not work: the engine's modules sit close enough together that a generous window swallows its
    // neighbours, and the first match wins — which mislabels every frame after the lowest module.
    var end = base + 0x1000;
    const lfanew: u32 = @as(*const u32, @ptrFromInt(base + 0x3c)).*;
    const nt = base + lfanew;
    if (@as(*const u32, @ptrFromInt(nt)).* == 0x0000_4550) { // "PE\0\0"
        end = base + @as(*const u32, @ptrFromInt(nt + 24 + 56)).*; // OptionalHeader.SizeOfImage
    }
    loaded_modules[loaded_module_count] = .{ .name = name, .base = base, .end = end };
    loaded_module_count += 1;
    // D2Game owns the server game loop, and with it the save interval. Done here rather than at a
    // fixed address because the address is different in every engine this host serves.
    if (std.mem.eql(u8, name, "D2Game.dll")) shortenSaveInterval(name, base, end);
}

/// Shorten how often the engine saves a character mid-game.
///
/// Every engine here autosaves on a game-frame interval — 8192 frames, about five and a half
/// minutes — and otherwise only on a clean leave. A game shorter than that never autosaves at all,
/// and a server lost mid-session hands the player back where they were minutes ago. Neither is a
/// rollback in the sense of old bytes overwriting new; both are simply progress that was never
/// written down, which the player experiences identically.
///
/// The site is FOUND rather than measured, because there are five engines here and the constant
/// identifies itself: see `saveinterval`. Exactly one match is required. Zero means this engine
/// does something else; more than one means the constant is not the identity we assumed. Both
/// leave the stock interval in place — a longer save interval is a known cost, and a byte written
/// into the middle of the wrong instruction is not.
fn shortenSaveInterval(module: []const u8, base: usize, end: usize) void {
    if (end <= base) return;
    const code: []const u8 = @as([*]const u8, @ptrFromInt(base))[0 .. end - base];

    var sites: [4]saveinterval.Site = undefined;
    const n = saveinterval.findMaskSites(code, saveinterval.stock_frames, &sites);
    if (n != 1) {
        sayFmt("d2host: autosave interval NOT shortened in {s} — {d} candidate sites, want exactly 1", .{ module, n });
        return;
    }

    const frames = saveinterval.round(autosave_frames);
    var mask_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &mask_bytes, saveinterval.mask(frames), .little);
    var fixup_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &fixup_bytes, saveinterval.fixup(frames), .little);
    const at = base + sites[0].imm_at;
    // Read as bytes. An instruction's immediate is wherever the encoding puts it, which is almost
    // never 4-byte aligned, and a typed load of it panics on "incorrect alignment" — which is
    // exactly what this did the first time it was pointed at a real D2Game.dll.
    const before = std.mem.readInt(u32, @as([*]const u8, @ptrFromInt(at))[0..4], .little);
    if (before != saveinterval.mask(saveinterval.stock_frames)) {
        sayFmt("d2host: autosave immediate moved under us in {s}; leaving it alone", .{module});
        return;
    }
    if (!writeProtected(at, &mask_bytes)) {
        sayFmt("d2host: could not write the autosave interval in {s}", .{module});
        return;
    }
    // The negative-frame fixup has to agree with the mask or the two contradict each other. It is
    // an unreachable path — the frame counter would have to run for years — so a miss here is
    // reported and not fatal.
    if (saveinterval.findFixupAfter(code, sites[0].at + sites[0].len, saveinterval.stock_frames, 32)) |fx| {
        _ = writeProtected(base + fx.imm_at, &fixup_bytes);
    }
    sayFmt("d2host: {s} autosaves every {d} frames (~{d}s), was {d}", .{
        module, frames, frames / saveinterval.fps, saveinterval.stock_frames,
    });
}

/// How often a character is saved mid-game, in engine frames. Overridable because the right value
/// is a trade between write load and how much play a crash costs, and that differs per realm.
var autosave_frames: u32 = 512;

/// Write bytes into a module's code, making the page writable for the duration.
fn writeProtected(at: usize, bytes: []const u8) bool {
    var old: u32 = 0;
    if (VirtualProtect(at, bytes.len, 0x40, &old) == 0) return false; // PAGE_EXECUTE_READWRITE
    @memcpy(@as([*]u8, @ptrFromInt(at))[0..bytes.len], bytes);
    var back: u32 = 0;
    _ = VirtualProtect(at, bytes.len, old, &back);
    return true;
}

/// Which module `addr` is in, or null when it is not in any of them.
fn moduleOf(addr: usize) ?[]const u8 {
    for (loaded_modules[0..loaded_module_count]) |m| {
        if (addr >= m.base and addr < m.end) return m.name;
    }
    return null;
}

fn loadModules(comptime module_names: []const [:0]const u8) ![module_names.len]Module {
    var modules: [module_names.len]Module = undefined;
    inline for (module_names, 0..) |name, i| {
        modules[i] = .{ .name = name };
        modules[i].handle = LoadLibraryA(name);
        if (modules[i].handle == null) {
            say("d2host: FAILED to load a module: " ++ name);
            sayHex("d2host:   err=", GetLastError());
            return error.LoadLibraryFailed;
        }
        sayHex("d2host: loaded " ++ name ++ ", base=", @intFromPtr(modules[i].handle.?));
        noteModule(name, @intFromPtr(modules[i].handle.?));
        reportNullImports(name, @intFromPtr(modules[i].handle.?));
    }
    return modules;
}

/// Report any import in `base`'s table that resolved to a null address.
///
/// The fault that stops the pre-1.10 builds is a JMP through a null pointer, and an import thunk is
/// `jmp dword ptr [IAT slot]` — so a slot the loader left at zero produces exactly that, with no
/// return address pushed and nothing on the stack to say where it came from. Normally a failed
/// import fails the whole load, but we SUPPLY Fog and D2Net: an ordinal our .def names but does not
/// really export can resolve to zero without the load failing, and then the first call to it jumps
/// to address zero from a thunk that names nothing.
///
/// Cheap to check from in-process and it either finds the fault or removes the hypothesis.
fn reportNullImports(name: []const u8, base: usize) void {
    const lfanew: u32 = @as(*const u32, @ptrFromInt(base + 0x3c)).*;
    const nt = base + lfanew;
    if (@as(*const u32, @ptrFromInt(nt)).* != 0x0000_4550) return;
    const dir = nt + 24 + 104; // OptionalHeader.DataDirectory[1] = imports
    const irva: u32 = @as(*const u32, @ptrFromInt(dir)).*;
    if (irva == 0) return;
    var desc = base + irva;
    var nulls: usize = 0;
    while (true) : (desc += 20) {
        const olt: u32 = @as(*const u32, @ptrFromInt(desc)).*;
        const name_rva: u32 = @as(*const u32, @ptrFromInt(desc + 12)).*;
        const first: u32 = @as(*const u32, @ptrFromInt(desc + 16)).*;
        if (name_rva == 0 and first == 0) break;
        const dll: [*:0]const u8 = @ptrFromInt(base + name_rva);
        // Walk the ORIGINAL thunk list for the length. The IAT itself cannot supply it: after the
        // loader has written addresses into it, a zero is indistinguishable from the terminator,
        // and reading past it walks straight into the next descriptor's array — which is what the
        // first version of this did, reporting every array boundary in Storm as a null import.
        const names_at = if (olt != 0) base + olt else base + first;
        var i: usize = 0;
        while (@as(*const u32, @ptrFromInt(names_at + i * 4)).* != 0) : (i += 1) {
            const v: usize = @as(*const usize, @ptrFromInt(base + first + i * 4)).*;
            if (v == 0) {
                sayFmt("d2host: NULL IMPORT — {s} imports entry {d} of {s} and it resolved to zero", .{
                    name, i, std.mem.sliceTo(dll, 0),
                });
                nulls += 1;
            }
        }
    }
    if (nulls != 0) sayFmt("d2host: {s} has {d} null import(s); a call to one jumps to address zero", .{ name, nulls });
}

fn moduleHandle(modules: []const Module, name: []const u8) ?HMODULE {
    for (modules) |m| {
        if (std.mem.eql(u8, std.mem.sliceTo(m.name, 0), name)) return m.handle;
    }
    return null;
}

/// Whether a version has everything `run`/`Binding` need to actually build and drive it: every
/// required callback slot counted, and the client-struct field offsets known. This is the gate
/// that turns "1.09d isn't finished yet" from a fact someone has to remember into something the
/// program checks and refuses to violate — a version can be *selected* long before it is *ready*,
/// and the two are meant to be handled differently: selecting an unknown version is a usage
/// mistake (reject early), selecting a known-but-incomplete one is expected, ongoing work (reject
/// clearly, naming exactly what is missing, not a build failure three files away).
/// Whether `v` can serve games: every arity counted AND a measured client layout.
fn ready(comptime v: d2version.Version) bool {
    return cb.isComplete(d2version.spec(v).stack_args) and hostapi.charNameSource(v) != null;
}

/// Whether `v` can be booted just far enough to measure what it is still missing. Arities have to
/// be counted either way — those are what keep the engine's stack balanced — but the client layout
/// is exactly what such a run is for, so it is not required.
fn probeable(comptime v: d2version.Version) bool {
    return cb.isComplete(d2version.spec(v).stack_args);
}

/// `D2GS_ENGINE_VERSION` picks which build this process drives, the same way `D2GS_REDIS_ADDR`
/// picks the store — a run-time knob, not a source edit. Defaults to 1.10f, the only version
/// `ready()` currently accepts; naming an unready or unknown one is reported by `main`, not here.
fn envFlag(comptime name: [:0]const u8) bool {
    var buf: [16]u8 = undefined;
    const v = env(name, &buf) orelse return false;
    return !std.mem.eql(u8, v, "0");
}

fn resolveVersion() d2version.Version {
    var buf: [32]u8 = undefined;
    const requested = env("D2GS_ENGINE_VERSION", &buf) orelse return .v110f;
    return d2version.Version.parse(requested) orelse {
        sayFmt("d2host: D2GS_ENGINE_VERSION='{s}' not a known version, defaulting to 1.10f", .{requested});
        return .v110f;
    };
}

// x86 CONTEXT, far enough in to reach the integer registers. The engine faults inside Blizzard
// code with no symbols, so the useful fact is never the fault address — it is the return address
// the CALL pushed, which names the instruction that dispatched through a null.
const ExceptionRecord = extern struct {
    code: u32,
    flags: u32,
    next: ?*ExceptionRecord,
    address: usize,
    n_params: u32,
    params: [15]usize,
};

const Context = extern struct {
    flags: u32,
    dr: [6]u32,
    float: [112]u8,
    seg_gs: u32,
    seg_fs: u32,
    seg_es: u32,
    seg_ds: u32,
    edi: u32,
    esi: u32,
    ebx: u32,
    edx: u32,
    ecx: u32,
    eax: u32,
    ebp: u32,
    eip: u32,
    seg_cs: u32,
    eflags: u32,
    esp: u32,
    seg_ss: u32,
};

const ExceptionPointers = extern struct {
    record: *ExceptionRecord,
    context: *Context,
};

/// Report a fault with the one thing a post-mortem register dump cannot give: who called.
/// A `CALL` through a null pointer leaves EIP at 0 and the caller's return address at [ESP], so
/// reading the top of the stack turns "it crashed somewhere in D2Common" into an address that maps
/// straight onto the disassembly.
fn onException(info: *ExceptionPointers) callconv(.winapi) i32 {
    const rec = info.record;
    if (rec.code != 0xC0000005) return 0; // EXCEPTION_CONTINUE_SEARCH
    const c = info.context;
    sayFmt("d2host: ACCESS VIOLATION eip=0x{x} esp=0x{x}", .{ c.eip, c.esp });
    sayFmt("d2host:   eax=0x{x} ebx=0x{x} ecx=0x{x} edx=0x{x} esi=0x{x} edi=0x{x} ebp=0x{x}", .{
        c.eax, c.ebx, c.ecx, c.edx, c.esi, c.edi, c.ebp,
    });
    // Only meaningful when EIP is null: then nothing has run in the callee, so [ESP] is exactly
    // the return address the CALL pushed.
    const stack: [*]const u32 = @ptrFromInt(c.esp);
    for (0..6) |i| sayFmt("d2host:   [esp+0x{x}] = 0x{x}", .{ i * 4, stack[i] });
    // What is actually executing. When EIP lands inside the stack the bytes are not code at all,
    // and seeing them says which data got jumped into — the register dump alone cannot.
    //
    // Not for a null EIP: reading around address 0 faults inside the handler and takes the rest of
    // the report with it — which is how the one fault that says most about its cause (a CALL through
    // a null slot) used to be the one that reported least.
    if (c.eip >= 0x10000) {
        const code: [*]const u8 = @ptrFromInt(c.eip -% 8);
        var buf: [96]u8 = undefined;
        var n: usize = 0;
        for (0..24) |i| {
            const b = code[i];
            const hex = "0123456789abcdef";
            buf[n] = hex[b >> 4];
            buf[n + 1] = hex[b & 15];
            buf[n + 2] = if (i == 7) '|' else ' ';
            n += 3;
        }
        sayFmt("d2host:   bytes at eip-8: {s}", .{buf[0..n]});
    } else {
        // Not necessarily a CALL. A call leaves its return address at [esp]; when what is there is
        // heap rather than code, the transfer was a JMP through a null pointer — a thunk or a
        // dispatch table entry that was never filled — and there is no return address to read.
        // Either way the stack still holds the frames that led here, so walk it for anything inside
        // the engine's address range and print those. That is the difference between "it died" and
        // "it died in this function".
        sayFmt("d2host:   EIP is not code — a null transfer. [esp]=0x{x} is {s}.", .{
            stack[0],
            if (stack[0] >= 0x6f00_0000 and stack[0] < 0x7000_0000) "a return address" else "not code, so this was a JMP not a CALL",
        });
        say("d2host:   stack, addresses inside a loaded module (innermost first):");
        var found: usize = 0;
        var off: usize = 0;
        while (off < 0x400 and found < 14) : (off += 4) {
            const v = stack[off / 4];
            if (moduleOf(v)) |m| {
                sayFmt("d2host:     [esp+0x{x:0>3}] = 0x{x}  {s}", .{ off, v, m });
                found += 1;
            }
        }
        if (found == 0) say("d2host:     none — no frame on the stack is in any module we loaded");
    }
    return 0;
}

pub fn main() !void {
    _ = AllocConsole();
    out_handle = GetStdHandle(@bitCast(@as(i32, -11))); // STD_OUTPUT_HANDLE
    _ = AddVectoredExceptionHandler(1, &onException);
    say("d2host: start");

    const install_dir = firstArg();

    // Built for one engine: the version is a constant, so `ready()` is checked by the compiler and
    // an unfinished version cannot produce a binary at all. `D2GS_ENGINE_VERSION` is refused
    // rather than ignored — an image tagged for one engine quietly serving another is exactly the
    // failure a per-version tag exists to prevent.
    if (comptime build_options.engine_version) |pinned| {
        const v = comptime d2version.Version.parse(pinned) orelse
            @compileError("-Dengine-version=" ++ pinned ++ " is not a known version");
        comptime {
            if (!ready(v)) @compileError("-Dengine-version=" ++ pinned ++ " is not ready to serve: " ++
                "missing " ++ cb.missingSlots(d2version.spec(v).stack_args) ++
                " (and/or no measured client layout) — see docs/dll-host.md");
        }
        var buf: [32]u8 = undefined;
        if (env("D2GS_ENGINE_VERSION", &buf)) |asked| {
            if (d2version.Version.parse(asked) != v) {
                sayFmt("d2host: built for {s}; refusing D2GS_ENGINE_VERSION='{s}'", .{ @tagName(v), asked });
                return error.WrongEngineForThisBuild;
            }
        }
        sayFmt("d2host: targeting {s} (pinned at build time)", .{@tagName(v)});
        return run(v, install_dir);
    }

    const requested = resolveVersion();

    // `inline else` monomorphizes this switch's body once per `d2version.Version` enum value, with
    // `v` comptime-known inside each generated copy — which is what lets `ready(v)` and
    // `run(v, ...)` below be ordinary compile-time-checked calls even though `requested` itself is
    // only known at runtime. The version genuinely is "just a suggestion" in the sense that asked:
    // the SAME binary carries every measured version's code, and a flag picks among them.
    switch (requested) {
        inline else => |v| {
            if (comptime !ready(v)) {
                // A version with every arity counted but no client layout is not broken, it is
                // half-measured — and the run that measures the rest is a run of this binary. That
                // is what D2GS_ENGINE_PROBE asks for, and it is opt-in so nobody gets a server that
                // silently refuses every join.
                if (comptime probeable(v)) {
                    if (envFlag("D2GS_ENGINE_PROBE")) {
                        sayFmt("d2host: {s} PROBE — arities counted, client layout not; " ++
                            "booting to dump it on the first character fetch", .{@tagName(v)});
                        return run(v, install_dir);
                    }
                    sayFmt("d2host: {s} has every arity counted but no client layout — " ++
                        "set D2GS_ENGINE_PROBE=1 to boot and measure it", .{@tagName(v)});
                    return error.VersionNotReady;
                }
                sayFmt("d2host: {s} is not ready yet — missing: {s}", .{
                    @tagName(v),
                    comptime cb.missingSlots(d2version.spec(v).stack_args),
                });
                return error.VersionNotReady;
            }
            sayFmt("d2host: targeting {s}", .{@tagName(v)});
            try run(v, install_dir);
            say("d2host: run returned cleanly, process exiting");
            return;
        },
    }
}

/// The whole bring-up and tick loop, generic over `version`. Selecting a different (measured)
/// version means the *caller* picks a different `version` to instantiate this with — nothing in
/// here is 1.10f-specific by name; every fact that differs between engine builds already lives in
/// `d2version`/`d2engine.hostapi`/`Binding`, and this function just consumes whichever version's
/// data it was handed.
fn run(comptime version: d2version.Version, install_dir: ?[*:0]const u8) !void {
    const spec = comptime d2version.spec(version);
    // The delivery path runs outside this template, so the one version-shaped fact it needs is
    // handed to it here rather than plumbed through every call.
    char_record = comptime charrecord.layout(version);

    if (install_dir) |dir| {
        if (SetCurrentDirectoryA(dir) == 0) {
            sayHex("d2host: SetCurrentDirectory failed, err=", GetLastError());
        } else {
            say("d2host: cwd set");
        }
    }

    var modules = try loadModules(spec.modules);
    say("d2host: all modules loaded");

    // Fog is stdcall and two builds disagree about what some of its entry points take, so it has
    // to be told which engine it is standing in for before anything calls it. Nothing does during
    // LoadLibrary, so here is early enough — and it must be before the D2Lang/D2Common init below,
    // whose table loading is exactly what the drift destroys.
    // The transport has the same problem for the same reason: the C->S size table and the join
    // opcode are per-version, and framing with the wrong table desynchronises on the first packet.
    if (moduleHandle(&modules, "D2Net.dll")) |net| {
        if (GetProcAddress(net, "D2NET_SetEngineVersion")) |p| {
            const set: *const fn (u32) callconv(.c) i32 = @ptrCast(@alignCast(p));
            if (set(@backingInt(version)) == 0)
                sayFmt("d2host: D2Net kept its default framing for {s}", .{@tagName(version)});
        }
    }

    if (envFlag("D2FOG_DUMP_FIELDS")) {
        if (moduleHandle(&modules, "Fog.dll")) |fog| {
            if (GetProcAddress(fog, "FOG_DumpFields")) |p| {
                const f: *const fn (u32) callconv(.c) void = @ptrCast(@alignCast(p));
                f(1);
                say("d2host: Fog will describe each table's column layout");
            }
        }
    }

    if (moduleHandle(&modules, "Fog.dll")) |fog| {
        if (GetProcAddress(fog, "FOG_SetEngineVersion")) |p| {
            const set: *const fn (u32) callconv(.c) i32 = @ptrCast(@alignCast(p));
            if (set(@backingInt(version)) == 0)
                sayFmt("d2host: Fog kept its default ABI for {s}", .{@tagName(version)});
        } else say("d2host: Fog has no FOG_SetEngineVersion — using its built-in ABI");
    }

    // By NAME. This used to take the last entry, which held for as long as D2Game happened to be
    // last in every version's list — and silently handed back the wrong module the moment one of
    // them loaded anything after it.
    const d2game = moduleHandle(&modules, "D2Game.dll") orelse {
        say("d2host: D2Game.dll is not in this version's module list");
        return error.MissingOrdinal;
    };
    const d2common = moduleHandle(&modules, "D2Common.dll").?;
    const d2lang = moduleHandle(&modules, "D2Lang.dll").?;
    const d2net = moduleHandle(&modules, "D2Net.dll").?;

    // Every one of these comes from the version spec. They were literals, and 1.13c is the build
    // that proves why: it renumbered its whole export table, so 10002 there is the client flush
    // and 10023 a bare `ret 4`. Calling those with this one's arguments faults on the first
    // instruction, which looks like a bad pointer rather than the wrong function.
    const game_ord = comptime d2version.spec(version).game;
    const init_table = byOrdinal(d2game, game_ord.init_game_data_table) orelse {
        say("d2host: D2Game init_game_data_table missing");
        return error.MissingOrdinal;
    };
    const set_callbacks = byOrdinal(d2game, game_ord.set_server_callbacks) orelse {
        say("d2host: D2Game set_server_callbacks missing");
        return error.MissingOrdinal;
    };
    sayHex("d2host: GAME_InitGameDataTable=", @intFromPtr(init_table));
    sayHex("d2host: GAME_SetServerCallbackFunctions=", @intFromPtr(set_callbacks));

    // Everything version-specific about the table — every slot's arity, and the two real
    // implementations' internals — lives in `Binding(version)`. `run` is generic, so this line is
    // the same regardless of which version the current instantiation is for.
    callbacks = .{
        .base = Binding(version).buildCallbackTable(),
        .ext = Binding(version).buildCallbackTail(),
    };
    say("d2host: callback table built");

    // Blizzard's own host (`D2Server.dll`, WinMain @0x10009EA0) defines the minimal init, and this
    // follows it. Two of its steps are deliberately absent: `FOG_10139` and `FOG_InitErrorMgr` are
    // Fog's HOST-facing API, and since we ship Fog ourselves there is nothing to initialise — our
    // Fog is ready on load. Likewise `LoadMPQArchives`: archives are our Fog's business, behind its
    // file ordinals. Everything below is the engine-facing part, in Blizzard's order.

    // D2Lang @10000, the string-table init, exactly where D2Server calls it. D2Lang's exports look
    // like nothing but `Unicode::` methods because the export NAME table is alphabetical while the
    // ordinal table is not: 10000-10013 are the NONAME C API and 10014+ are the named C++ ones.
    // It is __fastcall(hArchive, szLanguage, bExpansion), which is why calling it as stdcall faulted.
    // Skipping it leaves sghStringTable null and D2Common's charstats load asserts in strtable.cpp.
    if (byOrdinal(d2lang, comptime d2version.spec(version).lang.strtable_init)) |p| {
        say("d2host: calling D2Lang STRTABLE_Init");
        // Classic takes the two register arguments and nothing else. Pushing `bExpansion` at a
        // build that ends `ret 0` strands it: ESP is left four bytes low and the fault surfaces on
        // the next aligned SSE spill in OUR code, nowhere near a string table.
        const r = if (comptime d2version.spec(version).lang.strtable_init_takes_expansion) blk: {
            const Init = fn (u32, [*:0]const u8, u32) callconv(.c) u32;
            break :blk fastcall.fastcallAt(Init).call(@intFromPtr(p), .{ 0, "ENG", 1 });
        } else blk: {
            const Init = fn (u32, [*:0]const u8) callconv(.c) u32;
            break :blk fastcall.fastcallAt(Init).call(@intFromPtr(p), .{ 0, "ENG" });
        };
        sayHex("d2host: D2Lang init returned=", r);
    } else say("d2host: D2Lang @10000 missing");

    // Compile the tables instead of consuming them. D2Common @11242 sets the flag CompileTxt reads
    // at its top: with it on, the loader reads the `.txt`, decodes it through FOG @10207, and
    // WRITES the `.bin` back out — which is how a version whose compiled tables nobody shipped
    // gets them. The argument is inverted (`flag = (arg == 0)`), so zero turns compilation on.
    //
    // Opt-in, because it is a build step wearing a server's clothes: it wants `data/global/excel/`
    // to exist in the working directory and it rewrites tables there.
    if (envFlag("D2GS_COMPILE_TABLES")) {
        if (comptime spec.common.set_compile_tables) |ord| if (byOrdinal(d2common, ord)) |p| {
            const set_compile: *const fn (u32) callconv(.winapi) void = @ptrCast(@alignCast(p));
            set_compile(0);
            say("d2host: table COMPILE mode on — .txt in, .bin out");
        } else say("d2host: the compile-tables setter is missing — cannot enable it")
        else say("d2host: this engine has no compile-tables setter (it reads .txt directly)");
    }

    // DATATBLS_LoadAllTxts(a, lang, flags) — D2Server passes (0, 1, 0). The ordinal is per version:
    // classic renumbered D2Common, and 1.06b's @10576 is an unrelated bounds check that returns
    // without loading anything.
    if (byOrdinal(d2common, spec.common.load_all_txts)) |p| {
        sayFmt("d2host: calling D2Common @{d} (DATATBLS_LoadAllTxts)", .{spec.common.load_all_txts});
        @as(*const fn (u32, u32, u32) callconv(.winapi) void, @ptrCast(@alignCast(p)))(0, 1, 0);
        say("d2host: DATATBLS_LoadAllTxts returned");
    } else say("d2host: the table loader ordinal is missing");

    configureRealm();

    // Ours, by name: tell the transport where to listen before it binds. Not an ordinal, because
    // it is not part of the D2Net ABI the engine imports.
    connected_clients_fn = @ptrCast(@alignCast(GetProcAddress(d2net, "D2NET_ConnectedClients")));

    // A 1.14d client is the only pre-1.14-compatible client that runs here without the disc, so
    // allow it to join by translating its one incompatible packet. D2HOST_ACCEPT_114D_CLIENT=0
    // turns it off for a genuine same-version client.
    if (GetProcAddress(d2net, "D2NET_SetTranslate114dJoin")) |p| {
        var b: [8]u8 = undefined;
        const on: u32 = if (env("D2HOST_ACCEPT_114D_CLIENT", &b)) |v| @intFromBool(!std.mem.eql(u8, v, "0")) else 1;
        @as(*const fn (u32) callconv(.winapi) void, @ptrCast(@alignCast(p)))(on);
        if (on != 0) say("d2host: accepting 1.14d clients (join packet translated)");
    }
    if (GetProcAddress(d2net, "D2NET_SetListenPort")) |p| {
        const port = public_port;
        @as(*const fn (u16) callconv(.winapi) void, @ptrCast(@alignCast(p)))(port);
        sayHex("d2host: listen port set to ", port);
    }

    // D2Net: server up, client cap, hack list — the same three D2Server makes.
    const net_ord = comptime d2version.spec(version).net;
    if (byOrdinal(d2net, net_ord.initialize)) |p| {
        say("d2host: calling D2Net @10003 (SERVER_Initialize)");
        _ = @as(*const fn (u32, u32) callconv(.winapi) i32, @ptrCast(@alignCast(p)))(0, 0);
    }
    if (byOrdinal(d2net, net_ord.set_max_clients)) |p| {
        _ = @as(*const fn (u32) callconv(.winapi) i32, @ptrCast(@alignCast(p)))(8);
        say("d2host: D2Net SetMaxClientsPerGame(8)");
    }
    if (byOrdinal(d2net, net_ord.set_hacklist)) |p| {
        _ = @as(*const fn (u32) callconv(.winapi) i32, @ptrCast(@alignCast(p)))(1);
        say("d2host: D2Net SetHackListEnabled(1)");
    }

    // Two orders exist, and the version decides. On 1.07 through 1.10f the module init must come
    // FIRST: it runs InitializeCriticalSection on the game-list lock, and skipping it leaves the
    // first game-list operation blocked forever on an uninitialised section — wine says it plainly,
    // "RtlpWaitForCriticalSection section 6FD45800 blocked by 0000". It also clears the 0x400-entry
    // game array, initialises the client table, installs D2Game's Fog error handler and fills the
    // item cache.
    //
    // 1.13c wants the opposite, and that is not a guess: Marsgod's working 1.13c D2Server.dll
    // registers the callback table and the game-data table and only THEN calls the module init.
    // Doing it our way there faults inside the init itself.
    const init_last = comptime version == .v113c;

    const InitModule = *const fn () callconv(.winapi) i32;
    const SetFn = *const fn (*anyopaque) callconv(.winapi) void;
    const InitFn = *const fn (*anyopaque, *anyopaque) callconv(.winapi) void;
    const init_module = byOrdinal(d2game, game_ord.init_server_module) orelse {
        say("d2host: init_server_module missing — the game-list lock will never be initialised");
        return error.MissingOrdinal;
    };

    if (!init_last) {
        say("d2host: calling GAME_InitServerModule");
        sayHex("d2host: GAME_InitServerModule returned=", @intCast(@as(InitModule, @ptrCast(@alignCast(init_module)))()));
    }

    // GAME_SetServerCallbackFunctions(pTable) — stdcall, stores the pointer (does not copy).
    say("d2host: calling GAME_SetServerCallbackFunctions");
    @as(SetFn, @ptrCast(@alignCast(set_callbacks)))(@ptrCast(&callbacks));
    say("d2host: GAME_SetServerCallbackFunctions returned");

    // GAME_InitGameDataTable(ptGameDataTbl, phGameList) — stdcall, both asserted non-null.
    buildGameDataTable();
    // Which object the engine is given. From 1.10 on it takes the one built above; before that the
    // real servers hand it a C++ global that lives in D2Client and is constructed by that module's
    // static initialisers, whose address they read out of a `mov ecx, <addr>` operand because it is
    // not exported. The value is verified first, exactly as they verify it: a mismatch means the
    // offset was measured on a different build, and reading on would hand the engine a wild pointer.
    var gdt_ptr: *anyopaque = @ptrCast(&game_data_table);
    if (comptime d2version.spec(version).client_game_data) |cgd| {
        const client = moduleHandle(&modules, "D2Client.dll") orelse {
            say("d2host: this build wants D2Client's game-data object but D2Client.dll is not loaded");
            return error.MissingModule;
        };
        const at = @intFromPtr(client) + cgd.offset;
        const found = @as(*align(1) const u32, @ptrFromInt(at)).*;
        if (found != cgd.expect) {
            sayFmt("d2host: D2Client+0x{x} holds 0x{x}, expected 0x{x} — refusing to use it", .{ cgd.offset, found, cgd.expect });
            return error.MissingModule;
        }
        sayFmt("d2host: game-data object from D2Client+0x{x} = 0x{x}", .{ cgd.offset, found });
        gdt_ptr = @ptrFromInt(found);
    }
    say("d2host: calling GAME_InitGameDataTable");
    @as(InitFn, @ptrCast(@alignCast(init_table)))(gdt_ptr, @ptrCast(&game_list));
    say("d2host: GAME_InitGameDataTable returned");
    sayHex("d2host: esp after InitGameDataTable = ", espNow());

    if (init_last) {
        say("d2host: calling GAME_InitServerModule (after registration, 1.13c's order)");
        sayHex("d2host: GAME_InitServerModule returned=", @intCast(@as(InitModule, @ptrCast(@alignCast(init_module)))()));
    }

    say("d2host: init sequence survived");

    try createGame(version, d2game);
}

/// Try to stand a game up and tick it. Every call is announced before it happens, so a hard failure
/// names the step instead of just killing the process.
/// Roughly where our stack is. Only the TREND matters: two points at the same depth in our own
/// call tree must see the same value, so a baseline that walks between them is an engine call
/// whose callee popped a different amount than we pushed. That damage is invisible until some
/// unrelated function returns into the drift.
inline fn espNow() usize {
    return asm volatile (""
        : [ret] "={esp}" (-> usize),
    );
}

fn createGame(comptime version: d2version.Version, d2game: HMODULE) !void {
    const game_ord = comptime d2version.spec(version).game;
    // TASK_InitializeClock @10039 — the game clock the tick functions read.
    if (byOrdinal(d2game, game_ord.init_clock)) |p| {
        const InitClock = *const fn () callconv(.winapi) void;
        say("d2host: calling TASK_InitializeClock");
        @as(InitClock, @ptrCast(@alignCast(p)))();
        say("d2host: TASK_InitializeClock returned");
    } else say("d2host: ordinal 10039 (TASK_InitializeClock) missing");

    // GAME_SetInitSeed @10010 — fixes the world seed so a run is reproducible.
    if (byOrdinal(d2game, game_ord.set_init_seed)) |p| {
        const SetSeed = *const fn (i32) callconv(.winapi) void;
        say("d2host: calling GAME_SetInitSeed(1)");
        @as(SetSeed, @ptrCast(@alignCast(p)))(1);
        say("d2host: GAME_SetInitSeed returned");
    } else say("d2host: ordinal 10010 (GAME_SetInitSeed) missing");

    // GAME_CreateNewEmptyGame @10047 — stdcall, returns BOOL and writes the game id.
    const create = byOrdinal(d2game, game_ord.create_empty_game) orelse {
        say("d2host: ordinal 10047 (GAME_CreateNewEmptyGame) missing");
        return error.MissingOrdinal;
    };
    create_game = @ptrCast(@alignCast(create));

    // @10007 — the async half of fpGetDatabaseCharacter. Without it a fetched save has nowhere to
    // go and every join stalls, so say so at startup rather than at the first join.
    if (byOrdinal(d2game, hostapi.sendDatabaseCharacter(version).?.ordinal)) |p| {
        if (comptime hostapi.sendDatabaseCharacterArgs(version) orelse 8 == 7) {
            send_character7 = @ptrCast(@alignCast(p));
            say("d2host: D2GSSendDatabaseCharacter @10007 resolved (7-argument form)");
        } else {
            send_character = @ptrCast(@alignCast(p));
            say("d2host: D2GSSendDatabaseCharacter @10007 resolved");
        }
    } else say("d2host: ordinal 10007 missing — characters cannot be delivered");

    // With a realm, games are made on request and creating one here would be a phantom the realm
    // does not know about. Without one, this is still the quickest proof the engine works.
    var ok: i32 = 1;
    if (!realmConfigured()) {
        var name: [32:0]u8 = @splat(0);
        @memcpy(name[0..5], "spike");
        var game_id: u16 = 0;
        say("d2host: no realm configured — creating one game directly");
        ok = create_game.?(&name, "", "d2host spike", gameflags.gameFlags(0, true, false, false), 0, 0, 8, &game_id);
        sayHex("d2host: GAME_CreateNewEmptyGame returned=", @intCast(ok));
        sayHex("d2host: esp after CreateNewEmptyGame = ", espNow());
        sayHex("d2host:   gameId=", game_id);
        if (ok != 0) {
            live_games += 1;
            // Counted like any other, so the totals reconcile: a scrape showing one game live and
            // none ever created reads as a broken counter rather than as a standalone server.
            health.games_created +%= 1;
        }
    } else {
        sayHex("d2host: joined the realm as gsid ", gsid);
    }

    if (byOrdinal(d2game, 10012)) |p| {
        const Count = *const fn () callconv(.c) i32; // fastcall, no args — same as cdecl here
        const n = @as(Count, @ptrCast(@alignCast(p)))();
        sayHex("d2host: GAME_GetGamesCount=", @intCast(n));
    }

    if (ok == 0) {
        say("d2host: game creation refused — data tables are the likely gap");
        return;
    }

    // The tick is Blizzard's worker loop, argument for argument. Its shape is not guessable and
    // getting it wrong is what kept the engine's replies off the wire: it queues outbound packets
    // per client (`CLIENTS_PacketDataList_Append`) and only @10045 drains them to D2Net, so a tick
    // without it leaves a client joined and permanently silent.
    //
    // D2Server.dll @0x10009DE0:
    //     esi = @10041()                            acquire a worker context
    //     loop: @10043(ecx=esi, edx=&game)          process one game
    //           if (game) @10045(ecx=esi, edx=game) flush that game's clients
    //
    // Calling @10005 directly instead — it is the flush's inner half — halts the engine with
    // "This should never happen! [sUpdateClients]"; it is reached *through* @10045, and D2Server
    // does not import it at all.
    const netmsgs = byOrdinal(d2game, game_ord.net_messages);
    const worker_ctx_fn = byOrdinal(d2game, game_ord.worker_context);
    const process_game = byOrdinal(d2game, game_ord.process_game);
    const flush_game = byOrdinal(d2game, game_ord.flush_game);
    // The cooperative model, where this version has been measured against a real server. It
    // replaces the per-game worker loop below rather than joining it: `process_all_games` walks
    // the game array itself, so iterating games here as well would tick each one twice.
    const process_all = if (comptime game_ord.process_all_games) |o| byOrdinal(d2game, o) else null;
    const dispatch_cleanup = if (comptime game_ord.dispatch_cleanup) |o| byOrdinal(d2game, o) else null;
    if (process_all != null) say("d2host: driving the engine cooperatively (process-all-games)");

    var worker_ctx: usize = 0;
    if (worker_ctx_fn) |p| {
        worker_ctx = @as(*const fn () callconv(.c) usize, @ptrCast(@alignCast(p)))();
        sayHex("d2host: worker context ", worker_ctx);
    } else say("d2host: ordinal 10041 missing — games cannot be processed");
    // Announced per call, not per frame: a tick that never returns is the failure mode here, and
    // only naming the call in flight distinguishes "hung in @10004" from "hung in @10005".
    // Long enough to connect to by hand. The transport polls inside the read path, so a frame is
    // also a network poll — there is no separate accept loop to run.
    gs_labels = "v=" ++ comptime d2version.spec(version).name;
    sayFmt("d2host: publishing labels [{s}]", .{gs_labels});
    say("d2host: ticking");
    health.gsid = gsid;
    health.games_max = max_games;
    health.engine = comptime d2version.spec(version).name;
    health.start();
    var i: usize = 0;
    var last_beat: usize = 0;
    while (realmConfigured() or i < tick_frames) : (i += 1) {
        // Liveness is measured from HERE and nowhere else. A frame that never comes back is the
        // failure a health endpoint exists to catch, and any beat taken further down would be
        // skipped by exactly the hang worth reporting.
        health.tick();
        health.games_live = live_games;
        if (realmConfigured()) {
            pumpRealm();
            repeatPresence();
            // ~5s at 50ms a frame. The record carries a 90s TTL, so missing a few beats under
            // load takes this server out of rotation rather than handing the realm a stale route.
            if (i - last_beat >= 100) {
                last_beat = i;
                // The heartbeat's own answer IS readiness: a server the store did not accept is
                // one no game can be routed to, and saying so is the whole difference between
                // this and a TCP probe.
                //
                // The start is announced before the first heartbeat: a server that just started
                // hosts nothing, so the realm expires every game record still naming this gsid
                // (ADDRINFO). Without it games from before a restart stay listed for hours and
                // nobody can join them. Announcing first queues it before any route to this server
                // exists, the order the native server uses too, and a retried announcement cannot
                // delist a game this run created: nothing is published until it has gone out.
                if (!boot_announced) boot_announced = announceBoot();
                health.published = boot_announced and store.putHeartbeat(gsid, public_ip, public_port, max_games, live_games, live_games >= max_games, 90, gs_labels);
            }
        }
        // The stack pointer across the network pump. A callback whose declared arity does not match
        // what the engine pushes leaves ESP skewed by the difference, and nothing fails at the call
        // — the damage lands on whatever runs next, which is how it surfaces as a jump to a garbage
        // address. Measuring it here turns "something is corrupting the stack" into a number, and
        // names the frame it first moved on.
        const esp_before = espNow();
        if (netmsgs) |p| @as(*const fn () callconv(.c) void, @ptrCast(@alignCast(p)))();
        const esp_after = espNow();
        if (esp_after != esp_before and stack_drift_reports < 8) {
            stack_drift_reports += 1;
            sayFmt("d2host: STACK DRIFT across the network pump: esp 0x{x} -> 0x{x} ({d} bytes)", .{
                esp_before, esp_after, @as(isize, @bitCast(esp_after -% esp_before)),
            });
        }

        // Immediately after the network pump and BEFORE the game tasks run, because a join is
        // processed in the call above and the fetch it queues has to reach the engine within the
        // same frame. Left until the next one, `sSrvTaskProcessGame` gets there first, finds a game
        // whose only client has no player unit yet, and deletes it as empty -- so the delivery then
        // looks up a game that no longer exists, the lock returns null, and the engine reports
        // `SrvRecvDatabaseCharacter: *** Failed SrvLockGame ***` and drops the client.
        //
        // Still outside the callback, which is the thing that must not happen: delivering from
        // inside fpGetDatabaseCharacter would re-enter the engine's join continuation halfway
        // through its own join call. After the pump returns is late enough for that and early
        // enough for this.
        pumpCharacterLoads();

        // Drain every game the worker has ready, not just one per frame: at 50 ms a frame a
        // single game per tick is a hard cap on how fast anything reaches a client.
        if (process_all) |all| {
            // `SrvProcessAllGames(0)` returns whether any game ticked; the outbound dispatch runs
            // only when one did, exactly as the reference server does it. Stack drift is measured
            // because a wrong arity here is silent until something unrelated returns into it.
            const esp_pre = espNow();
            const ticked = @as(*const fn (u32) callconv(.winapi) u32, @ptrCast(@alignCast(all)))(0);
            if (ticked != 0) {
                flushes += 1;
                health.game_frames = @truncate(flushes);
                if (flushes % 500 == 1) sayFmt("d2host: processed {d} game frame(s)", .{flushes});
                if (dispatch_cleanup) |disp| {
                    _ = @as(*const fn (u32, u32) callconv(.winapi) u32, @ptrCast(@alignCast(disp)))(0, 0);
                }
            }
            const esp_post = espNow();
            if (esp_post != esp_pre and stack_drift_reports < 8) {
                stack_drift_reports += 1;
                sayFmt("d2host: STACK DRIFT across process-all-games: esp 0x{x} -> 0x{x}", .{ esp_pre, esp_post });
            }
        } else if (process_game) |proc| {
            var spins: usize = 0;
            while (spins < 64) : (spins += 1) {
                // One word is enough: given 128 bytes of room and 1.06b driving it, the engine
                // wrote slot 0 and nothing else, so EDX really is a single out-parameter here.
                var game: usize = 0;
                _ = fastcall.fastcallAt(fn (usize, *usize) callconv(.c) usize)
                    .call(@intFromPtr(proc), .{ worker_ctx, &game });
                if (game == 0) break;
                if (!flush_logged) {
                    flush_logged = true;
                    sayHex("d2host: worker handed us a game at ", game);
                }
                // @10045 ends in D2GAME_UpdateAllClients, which *halts the process* unless the
                // game wants a client update: it calls ARENA_NeedsClientUpdate first and treats a
                // false there as "this should never happen". The condition is the engine's own —
                // `(*(u8*)(inner[0x1d28] + 8) >> 2) & 1`, where `inner` is `*(game+8)` — so we
                // test it rather than discover it as a crash.
                // @10045 is not optional and must not be conditional: besides flushing, it is
                // what RE-ARMS the task — `*task += 0x28; TASK_LinkList_Insert(...)`, due again in
                // 40 ms. @10043 has already unlinked it, so skipping the flush even once drops
                // that game out of the scheduler for good, which is what made the engine go quiet
                // after the first frame.
                if (flush_game) |flush| {
                    flushes += 1;
                    health.game_frames = @truncate(flushes);
                    if (flushes % 500 == 1) sayFmt("d2host: processed {d} game frame(s)", .{flushes});
                    _ = fastcall.fastcallAt(fn (usize, usize) callconv(.c) usize)
                        .call(@intFromPtr(flush), .{ worker_ctx, game });
                }
            }
        }
        // Hand back any save the store refused earlier. A no-op on a healthy server; on an
        // unhealthy one it is what keeps a blip from costing somebody their session.
        _ = store.retryPending();
        // 10 ms is the idle cadence a third-party host publishes as DEFAULT_IDLE_SLEEP, and
        // Blizzard's own worker loop is tighter still — it spins on a network wait rather than
        // sleeping. At 50 ms the engine's scheduler rarely had a game ready when we asked.
        Sleep(10);
    }
    say("d2host: tick loop finished");
    sayHex("d2host: esp after tick loop = ", espNow());
}
