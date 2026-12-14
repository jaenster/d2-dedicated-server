//! The realm, from the Mac image's side. Nothing is connected: this server publishes its own
//! record into redis, takes create/join from `realmd:gsq:<gsid>`, answers on `realmd:gsreply:<seq>`
//! and reports enter/leave/closed on `realmd:gsev`.
//!
//! Same wire types as `apps/d2gs/realmclient/d2cs.zig` on Windows, different engine: no
//! `GAME_CreateBattleNetGame`/realm callback table here, so a game is made via `GAME_CreateGame`
//! 0x001ac3f3 (the 0x67 packet's fn) with a null client — survivable because the only uses of the
//! client are storing it in the player record and a null-client singleton map branch, where the new
//! game's id also lands (0x00552568). Runs several games at once; see `max_games`.

const std = @import("std");
const macho = @import("macho");
const chardb = @import("chardb.zig");
const seats = @import("gs_seats");
const dedupe = @import("savededupe.zig");
const store = @import("store.zig");
const health = @import("health.zig");
const p = @import("realm_proto").protocol;

extern "c" fn usleep(usec: c_uint) c_int;
extern "c" fn time(t: ?*i64) i64;

/// Milliseconds off the monotonic clock, for the one deadline here that is too short to be
/// measured in whole seconds. Falls back to `time()` if the clock cannot be read, which only
/// costs this the sub-second precision it was reaching for.
fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return time(null) *% 1000;
    return @as(i64, @intCast(ts.sec)) *% 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

var image: *const macho.load.Loaded = undefined;
var seqno: u32 = 0;
var started = false;

/// What the GS tells the realm to send clients to, and who it says it is.
var public_ip: [4]u8 = .{ 127, 0, 0, 1 };
var public_port: u16 = 4000;
var gsid: u32 = 0;

const addr = struct {
    /// (client, name, u8, u8, desc, u16, flags, u8, u8, u8, u8, u8, 0, 0) — __cdecl, void.
    const game_create: u32 = 0x001ac3f3;
    /// (u16 token) -> game id, or 0. The engine only ever issues token 1, so this doubles as
    /// "is a game live".
    const is_token_valid: u32 = 0x001abcff;
    /// Where 0x002de1f9 files a game id whose client is null — i.e. every game we make.
    const last_gameid: u32 = 0x00552568;
    /// `uint32 gpGameTable[]`, indexed by the u16 token, and the critical section
    /// `SERVER_IsTokenValid` reads it under. 0 and -1 both mean "no game".
    const token_table: u32 = 0x0053756c;
    const token_table_cs: u32 = 0x00537578;
    const enter_critical_section: u32 = 0x0002af3a;
    const leave_critical_section: u32 = 0x0002af43;
    /// (game id) -> the game struct with its critical section HELD, or 0. What
    /// `QSERVER_DispatchAndCleanup` turns the id at 0x00537570 into before it reads anything out of
    /// the game — and what it hands back to `game_unlock` the moment it is done.
    const game_from_id: u32 = 0x001abd47;
    const game_unlock: u32 = 0x001abdda;
    /// One game's tick. `QSERVER_TickAllGames` reaches it through the lock/unlock pair above and
    /// passes the locked game, so it needs nothing from `gpGameTable` — which is what lets a host
    /// run more than the one game that table schedules.
    const server_game_loop: u32 = 0x001ae017;
    /// Flushes what the games queued. Unlike the loop it DOES read `gpGameTable[1]`, so it is run
    /// once per game with that word pointed at the game in question.
    const dispatch_and_cleanup: u32 = 0x001ae82b;
    /// (name, out_existing_name) -> 1 when the name is FREE, 0 when a client still holds the seat.
    /// The GAMELOGON path refuses on a 0 and refuses silently, so this is where a character that
    /// cannot come back gets stuck. Replaced outright, like `SERVER_IsTokenValid`.
    const find_player_by_name: u32 = 0x001aa39a;
    /// (game, client id, notify) — unlinks the client from its game and from both server tables and
    /// frees it. The character is saved either way; `notify` only gates one extra call, which a
    /// client whose socket is already gone has nobody to receive.
    const clean_up_client: u32 = 0x001a8e10;
    /// `D2ClientStrc*[256]`, keyed by a hash of the character name, and its critical section.
    const client_by_name: u32 = 0x0053716c;
    const client_by_name_cs: u32 = 0x00537140;
    /// The same clients keyed by id, which is the list `CleanUpClient` walks.
    const client_by_id: u32 = 0x00536d40;
    const client_by_id_cs: u32 = 0x00536d14;
};

/// Client fields, as `CreateClient` 0x001a88f5 fills them.
const client_id: u32 = 0x00;
const client_name: u32 = 0x0d;
const client_next_by_id: u32 = 0x4ac;
const client_next_by_name: u32 = 0x4b0;
const client_game: u32 = 0x1a8;

/// What `QSERVER_TickAllGames` writes into the game before running its loop, and the word the reap
/// stopwatch sits next to.
const game_tick_flag: u32 = 0x1dbc;

/// How many clients are in the game: what the reap reads to decide it is empty (0x001ae8bf) and
/// what the join gate compares against 7 before it will admit an eighth (0x001a7a66).
const game_clients: u32 = 0x8c;
/// When the game was last seen empty, in the same milliseconds the reap window is measured in.
/// Zero means "not empty yet", and the engine re-stamps it the next time it looks (0x001ae8dc).
const game_empty_since: u32 = 0x1dc0;

/// How long a game the realm has made is held open before the engine is allowed to collect it as
/// abandoned. It only has to cover the walk from "the realm answered CREATEGAME" to "that client
/// finished its GAMELOGON", which is well under a second — but a client that never arrives must not
/// hold the server's only game slot forever either.
const unjoined_grace_s: i64 = 30;

/// How long a create waits for the one slot to be freed by a game already over, rather than refuse
/// a realm just told this server had room. Must outlast the gap between a client's socket closing
/// and the engine noticing (up to 3s) — kept in ms because `time()`'s whole-second truncation alone
/// could cost a create the race.
const create_wait_ms: i64 = 4000;

/// The engine's token table has three entries and no bounds check, so a lookup past the end is a
/// wild read. Nothing above this may be handed to SERVER_IsTokenValid.
const engine_token_max: u32 = 2;

/// The engine's own scheduler only ever runs one game (not because a game is expensive):
/// `QSERVER_TickAllGames` 0x001ae778 services just `gpGameTable[1]` (0x00537570);
/// `QSERVER_GenerateGameToken` 0x001ac1d9 walks from a counter pinned at 1 so the table reports full
/// after two calls; `GAME_DestroyGame` 0x001acf33 clears that same word. Nothing stops running more:
/// `ServerGameLoop` just takes the game struct, so `runCreate` pulls each created game back out of
/// that word and `tickGames` points it at each game in turn to run the per-game body itself. The
/// real ceiling is Fog's pool allocator (8 managers, Global Pool System keeps 1) — the Windows
/// build's 7.
const max_games: u32 = 7;

/// How many of those slots are actually used, from `D2GS_MAX_GAMES`. Defaults to 1: concurrent
/// games SIGSEGV inside the engine's own `CleanUpClient` at 0x001a8ee1 shortly after a game's last
/// client leaves (measured with `--spread`; one game at a time ran 60/60 clean). `listedById` guards
/// this file's one call into that function but hasn't been proven against the fault. Raise via
/// D2GS_MAX_GAMES to test.
var game_cap: u32 = 1;

fn readGameCap() void {
    const v = env("D2GS_MAX_GAMES") orelse return;
    const n = std.fmt.parseInt(u32, v, 10) catch return;
    game_cap = @min(@max(n, 1), max_games);
}

/// Where a game is in its life. Only `waiting` is held open: a game that has had a player in it is
/// finished the moment it empties, and one already given up on must not be revived.
const Phase = enum { waiting, played, released };

/// One hosted game. `gameid` is the engine's, from a large seed; `join_id` is the small one the
/// realm knows it by, because that is what survives being truncated to the u16 a client carries in
/// its GAMELOGON. A zero `gameid` means the slot is free.
const Slot = struct {
    gameid: u32 = 0,
    join_id: u16 = 0,
    /// What the realm calls it, as the engine holds it (see `req_name`). Kept because a create
    /// naming it is a client that wants in, not a new game — see `freeSlotFor`.
    name: [game_name_len]u8 = @splat(0),
    phase: Phase = .released,
    held_since_ms: i64 = 0,
    last_clients: u32 = 0,
    /// Whether a client has asked to join this game. The engine's own client count cannot answer
    /// that on its own — see `holdGameForItsFirstPlayer`.
    join_resolved: bool = false,
    empty_ms: i64 = 0,
    freeing: bool = false,
};

var slots: [max_games]Slot = @splat(.{});
var next_join_id: u16 = 0;

fn slotByJoinId(id: u16) ?*Slot {
    if (id == 0) return null;
    for (&slots) |*s| if (s.gameid != 0 and s.join_id == id) return s;
    return null;
}

fn liveGames() u32 {
    var n: u32 = 0;
    for (&slots) |*s| {
        if (s.gameid != 0) n += 1;
    }
    return n;
}

/// The engine schedules exactly one game, out of `gpGameTable[1]`. Everything that reads that word
/// is management — the name check, the dispatch, the destroy — so servicing several games is a
/// matter of pointing it at each in turn rather than leaving one there forever. It is left cleared
/// between passes, which is also what keeps `QSERVER_GenerateGameToken` willing to issue again.
fn setEngineSlot(id: u32) void {
    const enter: *const fn (usize) callconv(.c) void = @ptrFromInt(image.at(addr.enter_critical_section));
    const leave: *const fn (usize) callconv(.c) void = @ptrFromInt(image.at(addr.leave_critical_section));
    const cs = image.at(addr.token_table_cs);
    enter(cs);
    defer leave(cs);
    const table: [*]u32 = @ptrFromInt(image.at(addr.token_table));
    table[1] = id;
}

/// Answers "what game is this token", for realm join ids as well as engine ones.
///
/// One GAMELOGON asks this three times (0x001a7a36 handler, 0x001aca92 name check, 0x001acda1
/// seating), each handed the client's u16. Translating only the first made the second game per
/// process go silent instead of refused: name check asked the engine's table for token 2, got
/// nothing, returned 0, and its caller falls straight out of the switch on 0 — no seat, no 0xB4.
/// So translation lives here, not at a call site: a realm-issued id resolves to its live game;
/// anything else goes through the engine's own locked lookup (and refuses to index the table with a
/// realm id unchecked).
fn serverIsTokenValid(id: u32) callconv(.c) u32 {
    const token: u16 = @truncate(id);
    const mine = slotByJoinId(token);
    if (mine) |s| s.join_resolved = true;
    const answer = if (mine) |s|
        s.gameid
    else if (token <= engine_token_max) engineTokenValid(token) else 0;
    // The one line that tells a refused join apart from a join that never arrived. The engine asks
    // repeatedly with the same token, so only a change is worth a line.
    if (token != last_note_token or answer != last_note_answer) {
        last_note_token = token;
        last_note_answer = answer;
        note("d2gs-native: game token {d} -> 0x{x}\n", .{ token, answer });
    }
    return answer;
}

var last_note_token: u16 = 0;
var last_note_answer: u32 = 0;

/// The engine's table lookup, under the engine's own lock: `gpGameTable[token]`, where 0 and -1
/// both mean "no game". Open-coded rather than called, because the function it lives in is the one
/// being replaced.
fn engineTokenValid(token: u16) u32 {
    const enter: *const fn (usize) callconv(.c) void = @ptrFromInt(image.at(addr.enter_critical_section));
    const leave: *const fn (usize) callconv(.c) void = @ptrFromInt(image.at(addr.leave_critical_section));
    const cs = image.at(addr.token_table_cs);
    enter(cs);
    defer leave(cs);
    const table: [*]const u32 = @ptrFromInt(image.at(addr.token_table));
    const v = table[token];
    return if (v == 0 or v == 0xffff_ffff) 0 else v;
}

/// Replace `SERVER_IsTokenValid` outright: `jmp rel32` over its prologue. Runs before the image is
/// made read-only, and only where our own code is addressable in 32 bits — which is the same
/// condition the byte patches are already gated on.
pub fn installTokenResolver(loaded: *const macho.load.Loaded) void {
    image = loaded;
    jmpTo(loaded.at(addr.is_token_valid), @intFromPtr(&serverIsTokenValid));
    jmpTo(loaded.at(addr.find_player_by_name), @intFromPtr(&gameFindPlayerByName));
}

fn jmpTo(site: usize, target: usize) void {
    const rel: i32 = @bitCast(@as(u32, @truncate(target)) -% @as(u32, @truncate(site + 5)));
    const at: [*]u8 = @ptrFromInt(site);
    at[0] = 0xe9;
    std.mem.writeInt(i32, at[1..5], rel, .little);
}

/// What the realm last told us about a character; only realmd writes it, so a client cannot name
/// someone else's character to evict them. Also names the game the realm placed the character in: a
/// seat in THAT game is the character arriving (name rightly taken); a seat elsewhere is the game it
/// just left, not yet cleaned up. Without the distinction the release fires on the join it should
/// let through.
const Vouch = struct {
    name: [16]u8 = @splat(0),
    game: u32 = 0,
    at_ms: i64 = 0,
};
var vouches: [max_games * 4]Vouch = @splat(.{});
var vouch_next: usize = 0;

fn vouchFor(name: []const u8, game: u32) void {
    const v = &vouches[vouch_next % vouches.len];
    vouch_next += 1;
    v.* = .{ .game = game, .at_ms = nowMs() };
    const n = @min(name.len, v.name.len - 1);
    @memcpy(v.name[0..n], name[0..n]);
}

/// The realm's outstanding join for this character, if it has one. Single use: a released seat must
/// not authorise releasing the next one, or a character that legitimately re-joins is thrown out of
/// the game it just entered.
fn takeVouch(name: []const u8) ?u32 {
    for (&vouches) |*v| {
        if (v.at_ms == 0) continue;
        // Only has to cover the walk from JOINGAMEREQ to the GAMELOGON that follows it.
        if (nowMs() - v.at_ms > 30_000) {
            v.at_ms = 0;
            continue;
        }
        if (!eqlName(cstr(&v.name), name)) continue;
        const g = v.game;
        v.at_ms = 0;
        return g;
    }
    return null;
}

/// Whether the by-id table still lists this exact client, which is what makes it safe to hand to
/// `CleanUpClient`.
fn listedById(id: u32, client: u32) bool {
    const enter: *const fn (usize) callconv(.c) void = @ptrFromInt(image.at(addr.enter_critical_section));
    const leave: *const fn (usize) callconv(.c) void = @ptrFromInt(image.at(addr.leave_critical_section));
    const cs = image.at(addr.client_by_id_cs);
    enter(cs);
    defer leave(cs);
    const buckets: [*]const u32 = @ptrFromInt(image.at(addr.client_by_id));
    var c = buckets[id & 0xff];
    while (c != 0) : (c = @as(*const u32, @ptrFromInt(c + client_next_by_id)).*) {
        if (c == client) return true;
    }
    return false;
}

fn eqlName(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

/// Let a character come straight back after the game it was in.
///
/// The engine refuses a GAMELOGON whose character still holds a seat, silently (caller falls out of
/// its switch on 0). The seat outlives the game because it belongs to the CLIENT — `GAME_DestroyGame`
/// never calls `CleanUpClient`, whose own teardown lands ~1s after the socket died. So the seat is
/// released, not the check bypassed: find the client in the by-name table, take its game off its own
/// `pGame`, hand both to the engine's own `CleanUpClient` (unlinks + saves the character). Realm
/// having issued a join is the authorization. Mac-build twin of `apps/d2gs/runtime/rejoin.zig`.
fn gameFindPlayerByName(name_ptr: [*:0]const u8, out: ?[*]u8) callconv(.c) u32 {
    const name = std.mem.span(name_ptr);

    var holder: u32 = 0;
    {
        const enter: *const fn (usize) callconv(.c) void = @ptrFromInt(image.at(addr.enter_critical_section));
        const leave: *const fn (usize) callconv(.c) void = @ptrFromInt(image.at(addr.leave_critical_section));
        const cs = image.at(addr.client_by_name_cs);
        enter(cs);
        defer leave(cs);
        // Every bucket, rather than the engine's hash of the name: it costs 256 pointer reads once
        // per join and needs no agreement about which hash this build uses.
        const buckets: [*]const u32 = @ptrFromInt(image.at(addr.client_by_name));
        outer: for (0..256) |b| {
            var c = buckets[b];
            while (c != 0) {
                const cname: [*:0]const u8 = @ptrFromInt(c + client_name);
                if (eqlName(std.mem.span(cname), name)) {
                    holder = c;
                    break :outer;
                }
                c = @as(*const u32, @ptrFromInt(c + client_next_by_name)).*;
            }
        }
    }

    if (holder == 0) return 1; // free, which is what the engine says with a 1

    const held_in = @as(*const u32, @ptrFromInt(holder + client_game)).*;
    const target = takeVouch(name);
    // Answer as the engine would when there is nothing to release: no realm join behind this
    // name, or the seat is in the very game the realm is sending it to, which is a duplicate
    // logon rather than a leftover. The caller wants the existing name for its message.
    if (held_in == 0 or target == null or held_in == target.?) {
        if (out) |o| {
            const cname: [*:0]const u8 = @ptrFromInt(holder + client_name);
            const s = std.mem.span(cname);
            const n = @min(s.len, 15);
            @memcpy(o[0..n], s[0..n]);
            o[n] = 0;
        }
        return 0;
    }

    const id = @as(*const u32, @ptrFromInt(holder + client_id)).*;
    // `CleanUpClient` walks the by-ID bucket for this id and dereferences each link BEFORE testing
    // it for null (0x001a8ee1; the `TEST EAX,EAX` two instructions later can never be reached with
    // a null). A client the by-name table still lists but the by-id table has already dropped
    // therefore faults instead of being cleaned up. The two go out of step exactly when a game's
    // last client is leaving, which is when this is called.
    if (!listedById(id, holder)) {
        note("d2gs-native: seat \"{s}\" is half-unlinked; leaving it to the engine\n", .{name});
        return 0;
    }
    const cleanup: *const fn (u32, u32, u32) callconv(.c) void = @ptrFromInt(image.at(addr.clean_up_client));
    cleanup(held_in, id, 0);
    note("d2gs-native: released \"{s}\" from game 0x{x} so it can join 0x{x}\n", .{ name, held_in, target.? });
    return 1;
}

/// The create is engine work, so it runs on the tick thread; this is the handoff.
var req_pending = std.atomic.Value(bool).init(false);
var req_done = std.atomic.Value(bool).init(false);
/// The game name, at most fifteen characters and a terminator. The Mac engine's create copies it
/// unbounded into the game at +0x2a, and when it collides with an existing game the rename path
/// builds the deduplicated name in a 16-byte stack buffer whose `0xf - strlen` bound wraps for a
/// name of sixteen or more: the stack protector then takes the whole server down. realmd already
/// refuses a client's create with a longer name (`validGameName` in apps/realmd/d2cs.zig), so this
/// only binds a request that did not come through it. Every later use of the name — the admission
/// check, the slot, the log — reads this same bounded copy, so all of them agree with the engine.
var req_name: [game_name_len]u8 = undefined;
const game_name_len = 16;
/// Argument five of the create is the creating client's name: the Mac engine `SStrCopy`s it,
/// unbounded, into the client's 16-byte name at +0x0d (0x1a89cc). The description is still its
/// source, with the last byte kept for the terminator; the realm keeps the full description.
var req_creator: [creator_name_len]u8 = undefined;
const creator_name_len = 16;
var req_flags: u32 = 0;
var req_result: u32 = p.CREATE_FAILED;
var req_gameid: u32 = 0;
/// When `pump` must stop waiting for the slot and answer whatever it can.
var req_deadline_ms: i64 = 0;
/// When the request was handed to the tick thread, and how much of the answer's latency was spent
/// waiting for the previous game to leave the one slot. On a server that hosts a single game that
/// wait is the gap between one game and the next, so it is the thing to measure before tuning it.
var req_armed_ms: i64 = 0;
var req_slot_ms: i64 = 0;

pub fn start(loaded: *const macho.load.Loaded) void {
    image = loaded;
    const addr_s = env("D2GS_REDIS_ADDR") orelse {
        note("d2gs-native: no realm (set D2GS_REDIS_ADDR=host:port to join one)\n", .{});
        return;
    };
    var rip: [4]u8 = undefined;
    var rport: u16 = 6379;
    parseAddr(addr_s, &rip, &rport) catch {
        note("d2gs-native: D2GS_REDIS_ADDR=\"{s}\" is not host:port\n", .{addr_s});
        return;
    };
    const advertised = env("D2GS_GS_ADDR") orelse "127.0.0.1:4000";
    parseAddr(advertised, &public_ip, &public_port) catch {
        note("d2gs-native: D2GS_GS_ADDR=\"{s}\" is not host:port\n", .{advertised});
        return;
    };
    store.configure(rip, rport);
    chardb.configure(image);
    gsid = identity();
    readGameCap();
    health.gsid = gsid;
    health.games_max = game_cap;
    started = true;
    _ = std.Thread.spawn(.{}, thread, .{}) catch |e| {
        note("d2gs-native: realm thread: {s}\n", .{@errorName(e)});
        started = false;
    };
}

/// Called once per server tick. Runs whatever the control thread queued, and watches for the game
/// going away — the engine has no hook to tell us, but its token stops resolving.
pub fn pump() void {
    if (!started) return;
    if (req_pending.load(.acquire)) switch (admit(cstr(&req_name))) {
        .wait => {},
        .refuse => {
            req_slot_ms = nowMs() - req_armed_ms;
            req_gameid = 0;
            req_result = p.CREATE_SERVER_FULL;
            req_pending.store(false, .release);
            req_done.store(true, .release);
        },
        .take => |s| {
            req_slot_ms = nowMs() - req_armed_ms;
            runCreate(s);
            req_pending.store(false, .release);
            req_done.store(true, .release);
        },
    };
    // A game with nobody left in it is finished as far as the realm is concerned, whether or not
    // the engine has got round to freeing it: it must stop being somewhere a client can be sent,
    // and its slot must stop counting against the realm's capacity. Waiting for the engine's
    // collect instead is what made the round after a finished one arrive at a realm that still
    // thought this server was full.
    for (&slots) |*s| {
        if (s.gameid == 0) continue;
        if (s.phase != .released and gameIsAlive(s.gameid)) continue;
        // A full queue means final saves are still pending. Keep the slot and retry next
        // tick rather than losing the only notification that can release these seats.
        const cell = freeCloseCell() orelse continue;
        const id = s.join_id;
        s.* = .{};
        cell.store(id, .release);
        sendCloseGame(id);
        note("d2gs-native: CLOSEGAME gameid={d} ({d} game(s) left)\n", .{ id, liveGames() });
    }
}

/// The slot a create should be answered into, or null to keep waiting for one.
///
/// The engine is ~1s behind a client that walks out, so a create arriving on a server with nothing
/// free must wait rather than be refused (a refusal reads to the player as "realm is down"). But the
/// other client of a game already here must NOT wait — it lost the create race to its partner, and
/// a refusal is what it wants, since the realm turns that into a join. Same name = the race,
/// different name = a new game.
const Admission = union(enum) {
    /// Make the game here.
    take: *Slot,
    /// Answer now, with a refusal the realm turns into a join or reports as full.
    refuse,
    /// Keep holding: nothing is free, but a game is on its way out.
    wait,
};

fn admit(name: []const u8) Admission {
    for (&slots) |*s| {
        if (s.gameid != 0 and std.mem.eql(u8, cstr(&s.name), name)) return .refuse;
    }
    for (slots[0..game_cap]) |*s| {
        if (s.gameid == 0) return .{ .take = s };
    }
    return if (nowMs() >= req_deadline_ms) .refuse else .wait;
}

/// Whether the engine still has this game. Not `gpGameTable` — the games we host are not in it —
/// but the engine's own id lookup, which is what the join path resolves through too. It hands the
/// game back LOCKED, so every caller has to give it up again.
fn gameIsAlive(id: u32) bool {
    const from_id: *const fn (u32) callconv(.c) u32 = @ptrFromInt(image.at(addr.game_from_id));
    const g = from_id(id);
    if (g == 0) return false;
    const unlock: *const fn (u32) callconv(.c) void = @ptrFromInt(image.at(addr.game_unlock));
    unlock(g);
    return true;
}

/// Service every game this server hosts, the way `QSERVER_TickAllGames` services the one the engine
/// schedules: lock the game, arm it, run its loop, unlock, then let the dispatch flush what it
/// queued. The pacing is ours because the engine's is a single global budget — calling its tick
/// once per game would advance the first and skip the rest.
pub fn tickGames() bool {
    if (nowMs() - last_tick_ms < tick_period_ms) return false;
    last_tick_ms = nowMs();

    const from_id: *const fn (u32) callconv(.c) u32 = @ptrFromInt(image.at(addr.game_from_id));
    const unlock: *const fn (u32) callconv(.c) void = @ptrFromInt(image.at(addr.game_unlock));
    const loop: *const fn (u32) callconv(.c) void = @ptrFromInt(image.at(addr.server_game_loop));
    const dispatch: *const fn (usize, u32) callconv(.c) u32 = @ptrFromInt(image.at(addr.dispatch_and_cleanup));

    var ticked = false;
    for (&slots) |*s| {
        if (s.gameid == 0) continue;
        // The dispatch reads this word, and a destroy during the loop clears it — so it is set for
        // the whole of one game's turn and cleared again below.
        setEngineSlot(s.gameid);
        const g = from_id(s.gameid);
        if (g != 0) {
            const armed: *u32 = @ptrFromInt(g + game_tick_flag);
            armed.* = 0x400;
            loop(g);
            unlock(g);
            ticked = true;
        }
        // Forced, because the dispatch keeps a 40 ms budget of its own in a global and honours it
        // only when both arguments are zero. Called the engine's way, the first game would spend
        // that budget and every game after it would return without flushing — which reads as
        // clients that never leave and joins that never land. A forced call does not touch the
        // global either, so the pacing stays the one `tickGames` does.
        _ = dispatch(1, 0);
    }
    // Left clear: `QSERVER_GenerateGameToken` will only issue while the slot it walks is free, and
    // the name check reads the same word.
    setEngineSlot(0);
    return ticked;
}

var last_tick_ms: i64 = 0;
/// The engine's own budget between passes over a game, in `QSERVER_TickAllGames`.
const tick_period_ms: i64 = 40;

var last_clients: u32 = 0;
/// When the game was seen with nobody in it, and whether the engine still has to free the slot.
var empty_ms: i64 = 0;
var freeing = false;
/// Whether a client has asked to join the game currently in the slot. The engine's own client count
/// cannot answer that on its own — see `holdGameForItsFirstPlayer`.
var join_resolved = false;

/// `applyPatches` shortens the engine's empty-game reap stopwatch to a millisecond so a finished
/// game frees its slot immediately — but that also reaps a just-created, still-playerless game
/// before its client can connect. So until a game has had a player, its empty-since stamp is
/// re-zeroed every pass (the engine's own "not empty yet"), and the window never elapses. Once
/// someone has been in, the stopwatch runs and the engine reaps it through its own locked destroy.
pub fn holdGameForItsFirstPlayer() void {
    for (&slots) |*s| {
        if (s.gameid != 0) holdOne(s);
    }
}

fn holdOne(s: *Slot) void {
    // This does not just find the game, it LOCKS it — `EnterCriticalSection(game->0x18)` — and
    // every one of the engine's own callers unlocks before it returns. Reading two fields out of a
    // game and walking away with its critical section held would leave the game permanently locked
    // against its own destroy, once per tick.
    const from_id: *const fn (u32) callconv(.c) u32 = @ptrFromInt(image.at(addr.game_from_id));
    const game = from_id(s.gameid);
    if (game == 0) return;
    const unlock: *const fn (u32) callconv(.c) void = @ptrFromInt(image.at(addr.game_unlock));
    defer unlock(game);

    const clients: *const u32 = @ptrFromInt(game + game_clients);
    if (clients.* != s.last_clients) {
        s.last_clients = clients.*;
        note("d2gs-native: game {d} has {d} client(s), {d}ms in\n", .{ s.join_id, clients.*, nowMs() - s.held_since_ms });
        // On every change, including back down to zero, which is the one realmd cannot work out
        // for itself.
        sendPlayers(s.join_id, clients.*);
    }
    // A brand-new game reports one client before it has any: `GAME_CreateGame` is given a null
    // client and still files a player record for it, which the engine drops again a tick or two
    // later. Taking that for a player is what let the reap collect a game the moment it was made —
    // the count went 1, then 0, and the game was gone before the client it existed for had
    // finished connecting. So a real player is one this server has answered a GAMELOGON for.
    if (clients.* != 0) {
        if (s.phase == .waiting and s.join_resolved) s.phase = .played;
        if (s.phase != .waiting) return;
    }
    switch (s.phase) {
        .played => {
            s.phase = .released;
            s.empty_ms = nowMs();
            note("d2gs-native: game {d} is empty — the engine may collect it\n", .{s.join_id});
        },
        .released => {},
        .waiting => {
            if (nowMs() - s.held_since_ms > unjoined_grace_s * 1000) {
                s.phase = .released;
                note("d2gs-native: game {d} was never joined — the engine may collect it\n", .{s.join_id});
                return;
            }
            const empty_since: *u32 = @ptrFromInt(game + game_empty_since);
            empty_since.* = 0;
        },
    }
}

/// The difficulty a game was asked for, from the flags `gameFlags` built: bits 12-14
/// (`GAMEFLAG_DIFFICULTY_BIT` in D2MOO), the bits realmd reads the client's create request with.
/// Capped at Hell, as realmd caps it.
fn difficultyOf(flags: u32) u32 {
    return @min((flags >> 12) & 7, 2);
}

/// The 0x67 handler's call, with the packet's fields spelled out. Everything but the name, the
/// creator name, the flags and the difficulty is the constant that path passes for a plain
/// expansion game.
///
/// Argument eleven (index 10) is the difficulty: the Mac engine stores it in the game's difficulty
/// at 0x1ac57c, and the 0x01 packet's writer reads it from there at 0x1b0553. The flags alone do
/// not set the difficulty a client is told.
fn runCreate(slot: *Slot) void {
    req_gameid = 0;
    // The engine files a new game in `gpGameTable[1]`, and `QSERVER_GenerateGameToken` only issues
    // while that word is free. It is kept clear between passes for exactly this.
    setEngineSlot(0);
    const Create = fn (
        client: u32,
        name: [*:0]const u8,
        a2: u32,
        a3: u32,
        client_name: [*:0]const u8,
        a5: u32,
        flags: u32,
        a7: u32,
        a8: u32,
        a9: u32,
        difficulty: u32,
        a11: u32,
        a12: u32,
        a13: u32,
    ) callconv(.c) void;
    const create: *const Create = @ptrFromInt(image.at(addr.game_create));
    create(0, @ptrCast(&req_name), 0, 1, @ptrCast(&req_creator), 0, req_flags, 0, 0, 0, difficultyOf(req_flags), 0, 0, 0);

    const singleton: *const u32 = @ptrFromInt(image.at(addr.last_gameid));
    const id = singleton.*;
    // A game the engine did not file under the token it schedules is one it never made.
    if (id == 0 or engineTokenValid(1) != id) {
        setEngineSlot(0);
        req_result = p.CREATE_FAILED;
        return;
    }
    // Take it out of the engine's one scheduled slot and keep it here instead. From now on this
    // server decides when the game is serviced, and the word is free for the next create. Nothing
    // is lost by moving it: `ServerGameLoop` is passed the game, and the join path resolves through
    // `SERVER_IsTokenValid`, which is ours.
    setEngineSlot(0);

    next_join_id = if (next_join_id == std.math.maxInt(u16)) 1 else next_join_id + 1;
    // Whatever id the engine reuses for it, this is a new game and nobody is in it yet. The phase
    // has to be set HERE and not left to the next tick's `holdGameForItsFirstPlayer`: the same pump
    // that ran this create goes on to look for a game that has finished, and a phase still reading
    // `released` from the last one makes it report the game it has just made as closed.
    slot.* = .{
        .gameid = id,
        .join_id = next_join_id,
        .name = req_name,
        .phase = .waiting,
        .held_since_ms = nowMs(),
    };
    req_gameid = slot.join_id;
    req_result = p.CREATE_OK;
}

/// How often the engine's saves are collected. The engine rewrites a changed character about
/// every 10 seconds, so polling faster only re-reads the same bytes; `savededupe` would drop them
/// anyway, but the read is the cost.
const save_poll_ms: i64 = 2000;
var last_poll_ms: i64 = 0;

/// What happened to the save the engine has on disk for one character.
const Upload = enum {
    /// Nothing to send: no file yet, or the same bytes the store already took.
    nothing,
    stored,
    /// The store has a newer copy; ours was refused, which is the correct end for it.
    stale,
    /// The store did not answer. The bytes are still on disk and will be offered again.
    deferred,

    /// Whether the character's last save is somewhere it can no longer be lost, which is what a
    /// seat release has to wait for.
    fn safe(self: Upload) bool {
        return self != .deferred;
    }
};

fn uploadOne(_: void, charname: []const u8, account: []const u8) void {
    _ = upload(charname, account);
}

fn upload(charname: []const u8, account: []const u8) Upload {
    var buf: [chardb.max_save]u8 = undefined;
    const n = chardb.readEngineSave(charname, &buf);
    if (n == 0) return .nothing; // no save written yet, or one too big to be real
    if (!dedupe.shouldUpload(charname, buf[0..n])) return .nothing;
    // Fenced against the version this character was loaded at: the store takes these bytes only if
    // nothing has written the character since. The engine's file on disk is a snapshot of THIS
    // server's session, and without the fence a stale one could land on a newer save made
    // somewhere else.
    switch (store.putCharFenced(account, charname, buf[0..n], seats.version(charname))) {
        .stored => |ver| {
            seats.setVersion(charname, ver);
            note("d2gs-native: saved {s}/{s} ({d} bytes, v{d})\n", .{ account, charname, n, ver });
            return .stored;
        },
        .stale => |cur| {
            // The store moved on: another server, an admin, an import. Our file is the OLD copy.
            // Refusing is correct, and it is recorded as uploaded so we stop offering it — the
            // next save the engine writes will be built from live state, not from this file.
            note("d2gs-native: save REFUSED as stale for {s}/{s} — store at v{d}, ours v{d}\n", .{ account, charname, cur, seats.version(charname) });
            return .stale;
        },
        .unavailable => {
            // The bytes stay on disk and `savededupe` is told to forget them, so the next poll
            // tries again — a store that blinks costs a delay, not a character.
            note("d2gs-native: save DEFERRED for {s}/{s} — the store did not answer, will retry\n", .{ account, charname });
            dedupe.forget(charname);
            return .deferred;
        },
    }
}

/// Games the tick thread has closed whose seats the realm thread still has to release. The tick
/// thread only records the id; the release itself runs here, on the thread that also runs
/// `remember`/`seat`, so a rejoin can never move a seat to another game halfway through a release.
/// Zero is a free cell. Sized for every game slot closing at once, twice over, and a cell is only
/// reused once its game is fully settled.
var closed_games: [max_games * 2]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0));

/// Only the tick thread fills cells. The realm thread only clears them.
fn freeCloseCell() ?*std.atomic.Value(u32) {
    for (&closed_games) |*c| {
        if (c.load(.acquire) == 0) return c;
    }
    return null;
}

/// Upload the final save before the entry can be recycled for somebody else.
fn settleOne(_: void, charname: []const u8, account: []const u8) bool {
    if (!upload(charname, account).safe()) return false;
    // No client is coming for a save still parked for this character: the game is gone.
    chardb.drop(charname);
    return true;
}

/// Per cell, realm thread only: when a cell whose seats are held for a save may be tried again,
/// and how many it held last time, so the log says when that changes rather than on every pass.
/// A newly filled cell reads zero in both and is settled on the first pass that sees it.
var close_retry_at_ms: [closed_games.len]i64 = @splat(0);
var close_held: [closed_games.len]usize = @splat(0);

fn settleClosedGames() void {
    settleClosedGamesWith(nowMs(), settleOne);
}

/// A held seat waits on a store that did not answer, so it is offered again on the save poll's
/// cadence, not on every 20ms pass of this loop.
fn settleClosedGamesWith(now: i64, settle: *const fn (void, []const u8, []const u8) bool) void {
    for (&closed_games, 0..) |*c, i| {
        const id = c.load(.acquire);
        if (id == 0) continue;
        if (now < close_retry_at_ms[i]) continue;
        const r = seats.releaseByGameSettled(id, {}, settle);
        if (r.released > 0 or r.held != close_held[i]) {
            note("d2gs-native: CLOSEGAME {d}: released {d} seat(s), {d} held for a save, {d} seated in all\n", .{
                id, r.released, r.held, seats.seatedCount(),
            });
        }
        if (r.held == 0) {
            close_retry_at_ms[i] = 0;
            close_held[i] = 0;
            c.store(0, .release);
        } else {
            close_retry_at_ms[i] = now + save_poll_ms;
            close_held[i] = r.held;
        }
    }
}

/// Collect what the engine has written for every character this server is responsible for.
///
/// The engine persists on its own timer into `<save path><charname>.d2s` and nothing reads those
/// files back, so this is the step that turns a played session into a character the realm has.
/// Polling rather than hooking the engine's save is on purpose: it uses the serializer Blizzard
/// shipped, on the schedule Blizzard shipped, and needs no assumptions about a Mach-O function's
/// arguments.
fn collectSaves() void {
    const now = nowMs();
    if (now - last_poll_ms < save_poll_ms) return;
    last_poll_ms = now;
    seats.forEachRemembered({}, uploadOne);
}

/// Publish this server, then take create/join from its own queue. There is nothing to connect to:
/// the realm is reached through the store, so an instance restarting is not an event here.
fn thread() void {
    var announced = false;
    var complained = false;
    while (true) {
        if (!store.ping()) {
            // Say it once. A store that is not up yet is the normal case at boot, but a server
            // that can never reach it and never mentions it looks like a server the realm is
            // ignoring — which is a much harder thing to go and look for.
            if (!complained) {
                complained = true;
                note("d2gs-native: cannot reach the realm store — retrying\n", .{});
            }
            _ = usleep(2_000_000);
            continue;
        }
        complained = false;
        publish();
        if (!announced) {
            announceBoot();
            announced = true;
            note("d2gs-native: published to the realm store gsid=0x{x} {d}.{d}.{d}.{d}:{d} maxgame={d}\n", .{
                gsid, public_ip[0], public_ip[1], public_ip[2], public_ip[3], public_port, game_cap,
            });
        }
        // A rejoin must not clear the previous session's file before it has been uploaded.
        settleClosedGames();
        var drained: usize = 0;
        while (drained < 8) : (drained += 1) {
            var buf: [1024]u8 = undefined;
            const n = store.popRequest(gsid, &buf);
            if (n < p.HEADER_LEN) break;
            const size = std.mem.readInt(u16, buf[0..2], .little);
            const typ = std.mem.readInt(u16, buf[2..4], .little);
            const seq = std.mem.readInt(u32, buf[4..8], .little);
            if (size > n or size < p.HEADER_LEN) continue;
            onPacket(typ, seq, buf[p.HEADER_LEN..size]);
        }
        // The seat table has no clock of its own off Windows; this loop is it. Only the eviction
        // ordering and the join TTL read it, so 20ms of granularity is ample.
        seats.advanceClock(20);
        collectSaves();
        _ = usleep(20_000);
    }
}

const reply_ttl_s: u32 = 30;
const heartbeat_ttl_s: u32 = 90;
const event_cap: u32 = 4096;
const event_ttl_s: u32 = 3600;

/// Our record: address, capacity, load, and whether we are full. `full` answers what the count
/// alone cannot — a finished game holds its slot until the engine collects it.
fn publish() void {
    // Same ENGINE as the wine 1.14d server — the realm is choosing a game version, not a runtime.
    // Which of the two hosts it is is our business, and `d2gs:1.14d-native` already says it to a
    // human; a client only cares that it is 1.14d.
    //
    // The store's answer IS readiness: a server whose record the store did not take is one no game
    // can be routed to, and reporting that is the whole difference between this and a TCP probe.
    health.published = store.putHeartbeat(gsid, public_ip, public_port, game_cap, liveGames(), liveGames() >= game_cap, heartbeat_ttl_s, "v=1.14d");
    health.games_live = liveGames();
}

/// A server that just started hosts nothing, so the realm must drop whatever still names it.
fn announceBoot() void {
    var ai = std.mem.zeroes(p.AddrInfo);
    ai.h = header(.addrinfo, @sizeOf(p.AddrInfo));
    ai.maxgame = game_cap;
    ai.gsid = gsid;
    ai.ip = public_ip;
    ai.port = public_port;
    _ = store.pushEvent(std.mem.asBytes(&ai), event_cap, event_ttl_s);
}

fn onPacket(typ: u16, seq: u32, body: []const u8) void {
    switch (typ) {
        @backingInt(p.Type.creategame) => onCreateGame(seq, body),
        @backingInt(p.Type.joingame) => onJoinGame(seq, body),
        else => {},
    }
}

fn onCreateGame(seq: u32, body: []const u8) void {
    var result: u32 = p.CREATE_FAILED;
    var gid: u32 = 0;
    if (body.len >= 4) {
        var off: usize = 4;
        const asked = readCStr(body, &off);
        copyz(&req_name, asked);
        if (asked.len >= game_name_len) note("d2gs-native: game name \"{s}\" cut to \"{s}\"\n", .{ asked, cstr(&req_name) });
        _ = readCStr(body, &off); // password: the realm already matched it
        // The description, as the creating client's name: see `req_creator`.
        copyz(&req_creator, readCStr(body, &off));
        req_flags = gameFlags(body[2], body[1] != 0, body[3] != 0, body[0] != 0);

        req_done.store(false, .release);
        req_armed_ms = nowMs();
        req_slot_ms = -1;
        req_deadline_ms = req_armed_ms + create_wait_ms;
        req_pending.store(true, .release);
        var waited: u32 = 0;
        while (!req_done.load(.acquire) and waited < 5000) : (waited += 5) _ = usleep(5000);
        // A request the tick thread never got to must not stay armed, or it would create a game
        // nobody is waiting for the moment the slot frees.
        req_pending.store(false, .release);
        if (req_done.load(.acquire)) {
            result = req_result;
            gid = req_gameid;
        }
    }
    var r = std.mem.zeroes(p.CreateGameReply);
    r.h = header(.creategame, @sizeOf(p.CreateGameReply));
    r.h.seqno = seq; // the reply is keyed by the request's seq, not by ours
    r.result = result;
    r.gameid = gid;
    _ = store.putReply(seq, std.mem.asBytes(&r), reply_ttl_s);
    note("d2gs-native: CREATEGAME \"{s}\" -> result={d} gameid={d} slot={d}ms total={d}ms\n", .{
        cstr(&req_name), result, gid, req_slot_ms, nowMs() - req_armed_ms,
    });
}

fn canPlace(gid: u32, charname: []const u8) bool {
    if (gid > std.math.maxInt(u16) or slotByJoinId(@intCast(gid)) == null) return false;
    const previous = seats.seatedGame(charname) orelse return true;
    return slotByJoinId(@truncate(previous)) != null;
}

/// JOINGAMEREQ: gameid, token, charname\0, account\0, guild\0. It arrives before the client does,
/// and it is the only place this server is ever told which account a character belongs to — the
/// GAMELOGON that follows carries the name alone. That is what makes it the moment to fetch the
/// save: `chardb.place` writes it where the engine's own loader looks, and without it every join
/// ends in reason 0x0e, "no character".
fn onJoinGame(seq: u32, body: []const u8) void {
    const gid = if (body.len >= 4) std.mem.readInt(u32, body[0..4], .little) else 0;
    var off: usize = 8;
    const charname = readCStr(body, &off);
    const account = readCStr(body, &off);

    var seated = false;
    // Reject an unknown game before remember() can overwrite an existing seat's game
    // and version. If the previous game has closed, its seat is still waiting for a save.
    if (charname.len > 0 and account.len > 0 and canPlace(gid, charname)) {
        // Remember WHICH ACCOUNT owns this character before fetching anything. Every save this
        // server later writes is keyed by it, and this packet is the only place it is ever
        // stated — the GAMELOGON that follows carries the name alone.
        // Refused rather than served if we cannot keep it: a join admitted without an account is
        // a session whose saves are silently lost, which is worse than a join that failed. The
        // reply below still goes out — dropping it would leave the realm waiting on a join that
        // never answered.
        const tracked = seats.remember(0, gid, charname, account, "");
        if (!tracked) {
            note("d2gs-native: cannot track {s}/{s} — refusing the join rather than losing its saves\n", .{ account, charname });
        }
        if (tracked) {
            if (chardb.place(account, charname)) |ver| {
                seated = true;
                // Hold the account for as long as the character is here (released on leave, which
                // lets the seat be recycled without ever taking it from somebody still playing),
                // and remember the version these bytes came at — every save this session makes is
                // fenced against it.
                seats.seat(charname);
                seats.setVersion(charname, ver);
                dedupe.forget(charname);
            }
        }
        // The realm has placed this character in a game, which is what makes releasing whatever
        // seat it still holds ELSEWHERE legitimate — see `takeVouch`.
        // Only when the game is actually known. A vouch recorded with a zero target authorises
        // releasing the seat from ANY game, since no game's id is zero — which evicts a player who
        // is still in the world rather than one who has left.
        if (slotByJoinId(@truncate(gid))) |s| vouchFor(charname, s.gameid);
    }
    note("d2gs-native: JOINGAMEREQ gameid={d} char=\"{s}\" seated={} known={}\n", .{
        gid, charname, seated, slotByJoinId(@truncate(gid)) != null,
    });

    var r = std.mem.zeroes(p.JoinGameReply);
    r.h = header(.joingame, @sizeOf(p.JoinGameReply));
    r.h.seqno = seq; // the reply is keyed by the request's seq, not by ours
    r.result = if (slotByJoinId(@truncate(gid)) != null and seated) 0 else 1;
    r.gameid = gid;
    // If the game closed during the fetch, its close is queued. The realm thread
    // will drop the unclaimed save and release the seat on its next pass.
    _ = store.putReply(seq, std.mem.asBytes(&r), reply_ttl_s);
}

/// Tell the realm how many players a game holds now.
///
/// realmd increments its count on every join it authorises (`d2cs.zig` `g.players + 1`) and never
/// decrements — it only ever sees the join request, not arrival/departure. Without this, a reused
/// game name hit the engine's 8-player ceiling and every join was refused `0x2b` "game is full" with
/// nobody in it. Sent as an absolute figure, never a delta, so a lost message can't drift it. Name
/// left empty: realmd's roster ignores a blank one rather than filing a member. A GS that knows who
/// arrived should send name + `GAMEINFO_ENTER`/`_LEAVE` instead.
fn sendPlayers(gid: u16, players: u32) void {
    var buf: [@sizeOf(p.UpdateGameInfo) + 1]u8 = undefined;
    var r = std.mem.zeroes(p.UpdateGameInfo);
    r.h = header(.updategameinfo, buf.len);
    r.flag = p.GAMEINFO_UPDATE;
    r.gameid = gid;
    r.players = players;
    @memcpy(buf[0..@sizeOf(p.UpdateGameInfo)], std.mem.asBytes(&r));
    buf[@sizeOf(p.UpdateGameInfo)] = 0; // the empty character name
    _ = store.pushEvent(&buf, event_cap, event_ttl_s);
}

fn sendCloseGame(gid: u32) void {
    var c = std.mem.zeroes(p.CloseGame);
    c.h = header(.closegame, @sizeOf(p.CloseGame));
    c.gameid = gid;
    _ = store.pushEvent(std.mem.asBytes(&c), event_cap, event_ttl_s);
    publish(); // a freed slot the realm learns about only at the next heartbeat is a slot it will not use
}

/// Bit 2 gates the per-frame client update and the engine asserts without it; bits 12-14 are the
/// difficulty; bit 21 is ladder, which the join gate matches against the character's own status.
/// Same set `packages/d2engine/gameflags.zig` builds — kept local only because this server does not
/// link the engine package.
fn gameFlags(difficulty: u8, expansion: bool, hardcore: bool, ladder: bool) u32 {
    var f: u32 = @as(u32, difficulty & 7) << 12;
    f |= 0x04;
    if (expansion) f |= 0x10_0000;
    if (hardcore) f |= 0x800;
    if (ladder) f |= 0x20_0000;
    return f;
}

fn header(t: p.Type, size: u16) p.Header {
    seqno +%= 1;
    return .{ .size = size, .type = @backingInt(t), .seqno = seqno };
}

fn writeHeader(buf: []u8, size: u16, typ: u16) void {
    seqno +%= 1;
    std.mem.writeInt(u16, buf[0..2], size, .little);
    std.mem.writeInt(u16, buf[2..4], typ, .little);
    std.mem.writeInt(u32, buf[4..8], seqno, .little);
}



fn readCStr(body: []const u8, off: *usize) []const u8 {
    const from = off.*;
    var i = from;
    while (i < body.len and body[i] != 0) : (i += 1) {}
    off.* = @min(i + 1, body.len);
    return body[from..i];
}

fn copyz(dst: []u8, src: []const u8) void {
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
    @memset(dst[n..], 0);
}

fn cstr(buf: []const u8) []const u8 {
    return buf[0 .. std.mem.indexOfScalar(u8, buf, 0) orelse buf.len];
}

fn env(name: []const u8) ?[]const u8 {
    var nbuf: [64]u8 = undefined;
    const z = std.mem.printSentinel(&nbuf, "{s}", .{name}, 0) catch return null;
    const v = std.c.getenv(z.ptr) orelse return null;
    const s = std.mem.span(v);
    return if (s.len == 0) null else s;
}

fn parseAddr(text: []const u8, ip: *[4]u8, port: *u16) !void {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.NoPort;
    port.* = try std.fmt.parseInt(u16, text[colon + 1 ..], 10);
    const host = text[0..colon];
    if (dottedQuad(host)) |oct| {
        ip.* = oct;
        return;
    }
    // A name, which is what a k8s Service is. Refusing one meant every deployment had to be given a
    // ClusterIP by hand, and that changes whenever the Service is recreated.
    ip.* = try resolve(host);
}

fn dottedQuad(host: []const u8) ?[4]u8 {
    var oct: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    for (&oct) |*o| o.* = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    if (it.next() != null) return null;
    return oct;
}

const AddrInfoC = extern struct {
    flags: c_int,
    family: c_int,
    socktype: c_int,
    protocol: c_int,
    addrlen: u32,
    addr: ?*std.posix.sockaddr.in,
    canonname: ?[*:0]u8,
    next: ?*AddrInfoC,
};
extern "c" fn getaddrinfo(node: [*:0]const u8, service: ?[*:0]const u8, hints: ?*const AddrInfoC, res: **AddrInfoC) c_int;
extern "c" fn freeaddrinfo(res: *AddrInfoC) void;

fn resolve(host: []const u8) ![4]u8 {
    var z: [256]u8 = undefined;
    if (host.len >= z.len) return error.NameTooLong;
    @memcpy(z[0..host.len], host);
    z[host.len] = 0;

    var hints = std.mem.zeroes(AddrInfoC);
    hints.family = std.posix.AF.INET;
    hints.socktype = std.posix.SOCK.STREAM;
    var res: *AddrInfoC = undefined;
    if (getaddrinfo(@ptrCast(&z), null, &hints, &res) != 0) return error.NotResolved;
    defer freeaddrinfo(res);

    var it: ?*AddrInfoC = res;
    while (it) |a| : (it = a.next) {
        if (a.family != std.posix.AF.INET) continue;
        const sa = a.addr orelse continue;
        return @bitCast(sa.addr);
    }
    return error.NotResolved;
}

/// A fleet needs one id per server, and the host name alone is not it: two servers on one machine
/// would collide. FNV-1a over name and port, as the Windows side derives it.
fn identity() u32 {
    if (env("D2GS_GSID")) |s| {
        if (std.fmt.parseInt(u32, s, 0)) |v| return v else |_| {}
    }
    var h: u32 = 2166136261;
    var name: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = std.posix.gethostname(&name) catch name[0..0];
    for (host) |c| h = (h ^ c) *% 16777619;
    for (std.mem.asBytes(&public_port)) |c| h = (h ^ c) *% 16777619;
    return h;
}

fn note(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const s = std.mem.print(&buf, fmt, args) catch return;
    _ = std.c.write(2, s.ptr, s.len);
}

test "a game name reaches the engine as fifteen characters at most, and the slot agrees" {
    defer slots = @splat(.{});
    var name: [game_name_len]u8 = undefined;
    copyz(&name, "a name far longer than fifteen");
    try std.testing.expectEqualStrings("a name far long", cstr(&name));
    try std.testing.expectEqual(@as(u8, 0), name[game_name_len - 1]);
    // The slot keeps the engine's copy, so a second create for the same long name is the race
    // with its partner, recognised against the bounded name both of them were cut to.
    slots[0] = .{ .gameid = 7, .join_id = 1, .name = name };
    var again: [game_name_len]u8 = undefined;
    copyz(&again, "a name far longer than fifteen");
    try std.testing.expect(admit(cstr(&again)) == .refuse);
}

test "the create call's client name never outgrows the engine's 16-byte field" {
    var name: [creator_name_len]u8 = undefined;
    // The last byte must always be a terminator.
    copyz(&name, "sixteen chars ok");
    try std.testing.expectEqualStrings("sixteen chars o", cstr(&name));
    try std.testing.expectEqual(@as(u8, 0), name[creator_name_len - 1]);
    // A longer value uses the same limit.
    copyz(&name, "a description of 35 characters, max");
    try std.testing.expectEqualStrings("a description o", cstr(&name));
    try std.testing.expectEqual(@as(u8, 0), name[creator_name_len - 1]);
    // Values of up to fifteen bytes pass unchanged.
    copyz(&name, "fifteen chars..");
    try std.testing.expectEqualStrings("fifteen chars..", cstr(&name));
    copyz(&name, "");
    try std.testing.expectEqualStrings("", cstr(&name));
}

test {
    _ = chardb;
}

test "a refused join cannot replace an active seat or a pending final save" {
    seats.resetForTest();
    defer seats.resetForTest();
    defer slots = @splat(.{});
    slots[0] = .{ .gameid = 100, .join_id = 1 };
    slots[1] = .{ .gameid = 200, .join_id = 2 };
    try std.testing.expect(!canPlace(3, "New"));
    try std.testing.expect(canPlace(1, "Hero"));
    try std.testing.expect(seats.remember(0, 1, "Hero", "account", ""));
    seats.seat("Hero");
    try std.testing.expect(!canPlace(3, "Hero"));
    try std.testing.expect(canPlace(2, "Hero"));
    slots[0] = .{};
    try std.testing.expect(!canPlace(2, "Hero"));
    seats.release("Hero");
    try std.testing.expect(canPlace(2, "Hero"));
}

test "a seat held for a save is retried on the poll's cadence, not every pass" {
    seats.resetForTest();
    defer seats.resetForTest();
    defer for (&closed_games, 0..) |*c, i| {
        c.store(0, .release);
        close_retry_at_ms[i] = 0;
        close_held[i] = 0;
    };
    const Store = struct {
        var up = false;
        var tries: usize = 0;
        fn settle(_: void, charname: []const u8, account: []const u8) bool {
            _ = .{ charname, account };
            tries += 1;
            return up;
        }
    };
    try std.testing.expect(seats.remember(0, 5, "Hero", "alice", ""));
    seats.seat("Hero");
    freeCloseCell().?.store(5, .release);

    // The first pass tries at once; the store is down, so the seat is held.
    settleClosedGamesWith(1000, Store.settle);
    try std.testing.expectEqual(@as(usize, 1), Store.tries);
    // A second of 20ms passes: nothing is tried again.
    var t: i64 = 1000;
    while (t < 1000 + save_poll_ms) : (t += 20) settleClosedGamesWith(t, Store.settle);
    try std.testing.expectEqual(@as(usize, 1), Store.tries);
    try std.testing.expectEqual(@as(?u32, 5), seats.seatedGame("Hero"));
    // One poll later it is tried again, and once the store answers the cell is freed.
    Store.up = true;
    settleClosedGamesWith(1000 + save_poll_ms, Store.settle);
    try std.testing.expectEqual(@as(usize, 2), Store.tries);
    try std.testing.expect(seats.seatedGame("Hero") == null);
    try std.testing.expectEqual(@as(u32, 0), closed_games[0].load(.acquire));
    try std.testing.expectEqual(@as(i64, 0), close_retry_at_ms[0]);
}

test "a full close queue admits another game once a save settles" {
    defer for (&closed_games) |*c| c.store(0, .release);
    for (0..closed_games.len) |i| freeCloseCell().?.store(@intCast(i + 1), .release);
    try std.testing.expect(freeCloseCell() == null);
    closed_games[0].store(0, .release);
    try std.testing.expect(freeCloseCell().? == &closed_games[0]);
}

test "host:port parses into octets and a port" {
    var ip: [4]u8 = undefined;
    var port: u16 = 0;
    try parseAddr("10.1.2.3:6379", &ip, &port);
    try std.testing.expectEqual([4]u8{ 10, 1, 2, 3 }, ip);
    try std.testing.expectEqual(@as(u16, 6379), port);
    try std.testing.expectError(error.NoPort, parseAddr("10.1.2.3", &ip, &port));
    // Anything that is not a dotted quad — a name, or "10.1.2.3.4" — is handed to resolve() on
    // purpose, so there is no parse error left to assert and the outcome depends on DNS. Only
    // `dottedQuad` can be checked without a resolver.
    try std.testing.expectEqual(@as(?[4]u8, null), dottedQuad("realm.example"));
    try std.testing.expectEqual(@as(?[4]u8, null), dottedQuad("10.1.2.3.4"));
    try std.testing.expectEqual(@as(?[4]u8, .{ 10, 1, 2, 3 }), dottedQuad("10.1.2.3"));
}

test "the create gets the difficulty the realm asked for" {
    try std.testing.expectEqual(@as(u32, 0), difficultyOf(gameFlags(0, true, false, false)));
    try std.testing.expectEqual(@as(u32, 1), difficultyOf(gameFlags(1, true, false, false)));
    try std.testing.expectEqual(@as(u32, 2), difficultyOf(gameFlags(2, true, true, true)));
    // realmd's own Hell create, as it logs it: flags=0x2000.
    try std.testing.expectEqual(@as(u32, 2), difficultyOf(0x2000));
    // Nothing above Hell reaches the engine, whatever the bits say.
    try std.testing.expectEqual(@as(u32, 2), difficultyOf(0x7000));
}

test "game flags carry difficulty, the client-update gate and expansion" {
    try std.testing.expectEqual(@as(u32, 0x10_0004), gameFlags(0, true, false, false));
    try std.testing.expectEqual(@as(u32, 0x10_2804), gameFlags(2, true, true, false));
    try std.testing.expectEqual(@as(u32, 0x30_2804), gameFlags(2, true, true, true));
}
