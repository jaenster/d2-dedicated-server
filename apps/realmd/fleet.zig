//! The fleet of game servers, as the whole realm sees it.
//!
//! There is no control connection to a game server. Servers publish themselves into the shared
//! store; create and join are handed to a server's queue there and answered on a reply key; what
//! happens on a server comes back as events any instance drains. So every instance sees the same
//! fleet and can dispatch to all of it, which is the whole reason the realm can run as more than
//! one replica.
//!
//! The wire format did not change — the same `{ size:u16, type:u16, seqno:u32 }` control packets,
//! now carried by redis. The `seqno` does real work here: over one socket with one request in
//! flight "the next reply is mine" was true by construction, and through a shared queue it is
//! false. Correlating is the difference between an answer and somebody else's answer.
const std = @import("std");
const log = @import("realm_infra").log;
const state = @import("state.zig");
const store = @import("store.zig");
const hook = @import("hook.zig");
const p = @import("realm_proto").protocol;

extern "c" fn usleep(usec: c_uint) c_int;

/// Global override for the game-server address advertised to clients (single-host dev / NAT).
/// When set it wins over what a server reports for itself.
pub var gs_ip_override: ?[4]u8 = null;

/// Bound on one fleet snapshot.
const max_gs = 64;

/// Read-only view of one game server, for the admin API and for an extension choosing where a
/// game goes. Declared in hook.zig so an extension needs only that module; one type, so the two
/// cannot drift into disagreeing about what a server looks like.
pub const GsInfo = hook.GsInfo;

fn addrOf(rec: store.GsRec) [4]u8 {
    return gs_ip_override orelse rec.gs_ip;
}

/// The fleet, newest view the store has. Every call is a round trip, so callers that only want a
/// count use `registeredCount` and callers that only want a yes/no use `ready`.
pub fn snapshot(buf: []GsInfo) usize {
    var recs: [max_gs]store.GsRec = undefined;
    const n = store.snapshotGs(recs[0..@min(recs.len, buf.len)]);
    for (0..n) |i| {
        buf[i] = .{
            .gsid = recs[i].gsid,
            .ip = addrOf(recs[i]),
            .port = recs[i].gs_port,
            .maxgame = recs[i].maxgame,
            .live = recs[i].live_games,
        };
        buf[i].setLabels(recs[i].labels[0..recs[i].labels_len]);
    }
    return n;
}

/// The fleet, narrowed to the servers running `version`. Empty `version` means no constraint and
/// this is `snapshot`. Servers that publish no `v=` label are not in the result: an unlabelled
/// server matching every version is how a game ends up on an engine that cannot host it.
pub fn snapshotFor(buf: []GsInfo, version: []const u8) usize {
    const n = snapshot(buf);
    if (version.len == 0) return n;
    var kept: usize = 0;
    for (buf[0..n]) |g| {
        const v = g.version() orelse continue;
        if (!std.mem.eql(u8, v, version)) continue;
        buf[kept] = g;
        kept += 1;
    }
    return kept;
}

pub fn registeredCount() usize {
    var recs: [max_gs]store.GsRec = undefined;
    return store.snapshotGs(&recs);
}

/// True if the realm can host a game at all. Not the same as "has room" — a fleet that is full is
/// still a fleet, and the caller tells the player something different for each.
pub fn ready() bool {
    return registeredCount() > 0;
}

fn find(gsid: u32) ?store.GsRec {
    var recs: [max_gs]store.GsRec = undefined;
    const n = store.snapshotGs(&recs);
    for (recs[0..n]) |r| {
        if (r.gsid == gsid) return r;
    }
    return null;
}

// dispatch

const REPLY_TIMEOUT_US: u64 = 5_000_000;

/// How long a queued request is worth delivering. Past this the client that asked for it has given
/// up, and handing it to a server later would create a game nobody is waiting for.
const request_ttl_s: u32 = 30;

/// Request ids must not collide ACROSS instances — two realmds using the same seq would collect
/// each other's replies.
///
/// The instance owns the top half of the number and counts in the bottom half, so instances hold
/// disjoint ranges by construction rather than by being unlikely to meet. That is the same
/// discriminator session ids already use, and it costs nothing; a realm-wide counter would be a
/// store round trip on every create to buy the same property.
var seq_ctr = std.atomic.Value(u16).init(0);

fn nextSeq() u32 {
    const low = seq_ctr.fetchAdd(1, .monotonic) +% 1;
    return (@as(u32, @truncate(state.instance_hash)) << 16) | low;
}

/// `timed_out` is a server that never answered (dead, or its record has outlived it), as opposed to
/// one that answered no.
const Result = struct { ok: bool, gameid: u32, result: u32 = 1, timed_out: bool = false };

/// Hand `packet` to `gsid` and wait for the answer carrying the same seq.
fn dispatch(gsid: u32, packet: []const u8, seq: u32) Result {
    const failed = Result{ .ok = false, .gameid = 0, .result = 1 };
    if (!store.pushGsRequest(gsid, packet, request_ttl_s)) return failed;
    var waited_us: u64 = 0;
    // Poll tightly at first — a healthy server answers in milliseconds — then back off, so a
    // server that never answers does not spin a thread for the whole timeout.
    var nap: c_uint = 200;
    var buf: [256]u8 = undefined;
    while (waited_us < REPLY_TIMEOUT_US) {
        if (store.takeGsReply(seq, &buf)) |n| {
            if (n < p.HEADER_LEN + 8) return failed;
            const body = buf[p.HEADER_LEN..n];
            const result = std.mem.readInt(u32, body[0..4], .little);
            return .{ .ok = result == 0, .gameid = std.mem.readInt(u32, body[4..8], .little), .result = result };
        }
        _ = usleep(nap);
        waited_us += nap;
        if (nap < 10_000) nap *= 2;
    }
    return .{ .ok = false, .gameid = 0, .result = 1, .timed_out = true };
}

fn writeHeader(buf: []u8, size: u16, typ: p.Type, seq: u32) void {
    std.mem.writeInt(u16, buf[0..2], size, .little);
    std.mem.writeInt(u16, buf[2..4], @backingInt(typ), .little);
    std.mem.writeInt(u32, buf[4..8], seq, .little);
}

fn putCStr(buf: []u8, pos: usize, s: []const u8) usize {
    @memcpy(buf[pos..][0..s.len], s);
    buf[pos + s.len] = 0;
    return pos + s.len + 1;
}

pub const CreateResult = struct { gsid: u32, gameid: u32, ip: [4]u8, port: u16 };

/// Why createGameRouted came back empty. The caller has three different things to say to the
/// player and only this tells them apart: a name someone else already has is not the same news as
/// a realm with no servers in it.
pub const CreateFailure = enum { no_gs, name_taken, refused, all_full };
/// Set by createGameRouted when it returns null. Read it immediately.
pub threadlocal var last_create_failure: CreateFailure = .no_gs;

/// A game to place on the fleet. A struct rather than nine positional parameters: the last three
/// are only here so an extension choosing the server knows who is asking for what, and as
/// arguments they would be three more booleans and names to line up correctly at the call.
pub const CreateRequest = struct {
    name: []const u8,
    pass: []const u8,
    desc: []const u8,
    ladder: u8,
    expansion: bool,
    difficulty: u8,
    hardcore: bool,
    /// Who is creating it. Not sent to the game server — it is what `hook.pickGs` decides on.
    account: []const u8 = "",
    charname: []const u8 = "",
    /// The engine the creating character belongs to. Empty means unconstrained, and a fleet whose
    /// servers publish no `v=` label behaves that way for every game — which is every realm that
    /// runs one engine, i.e. the case this must not make more complicated.
    version: []const u8 = "",
};

/// The realm's own choice: least-loaded server with room, among the ones that run this engine.
///
/// The version narrowing happens inside redis rather than here, because picking and reserving has
/// to be one round trip — reserving a server chosen from a snapshot would let two instances place
/// a game on the same last free slot.
fn stockPick(version: []const u8, exclude: []const u32) ?u32 {
    if (version.len == 0) return store.pickAndReserveGs(exclude);
    return store.pickAndReserveGsMatching("v", version, exclude);
}

/// What to do with one server's answer to a create. The answer is about that server, not about the
/// request: only a name that is taken is final.
pub const Disposition = enum {
    /// The game exists.
    placed,
    /// The name is taken on the server that answered; trying another would scatter same-named games.
    name_taken,
    /// This server is full. Its next heartbeat says so; the next pick skips it.
    server_full,
    /// This server refused for another reason (draining, shutting down, engine trouble).
    refused,
    /// This server did not answer.
    silent,
};

pub fn classify(ok: bool, gameid: u32, result: u32, timed_out: bool) Disposition {
    if (ok and gameid != 0) return .placed;
    if (timed_out) return .silent;
    if (result == p.CREATE_NAME_TAKEN) return .name_taken;
    if (result == p.CREATE_SERVER_FULL) return .server_full;
    return .refused;
}

/// The servers one create has already been refused by, so the retry goes elsewhere.
pub const Tried = struct {
    ids: [max_gs]u32 = undefined,
    n: usize = 0,

    pub fn add(t: *Tried, gsid: u32) void {
        if (t.has(gsid) or t.n == t.ids.len) return;
        t.ids[t.n] = gsid;
        t.n += 1;
    }
    pub fn has(t: *const Tried, gsid: u32) bool {
        return std.mem.indexOfScalar(u32, t.ids[0..t.n], gsid) != null;
    }
    pub fn slice(t: *const Tried) []const u32 {
        return t.ids[0..t.n];
    }
};

/// Ask an extension where this game should go, and reserve the server it names. Null when no
/// extension has an opinion, or when the one it named cannot take the game after all — in which
/// case the caller falls back to the stock pick rather than failing the create. An extension
/// expressing a preference must not be able to leave a realm unable to host anything.
fn extPickGs(req: CreateRequest) ?u32 {
    var servers: [max_gs]GsInfo = undefined;
    // Narrowed to the servers that can actually host this character's engine, so an extension
    // picking freely from what it is handed cannot mis-route by accident. An extension that wants
    // the whole fleet can still have it — `fleet.snapshot` is public.
    const n = snapshotFor(&servers, req.version);
    const chosen = hook.pickGs(.{
        .account = req.account,
        .charname = req.charname,
        .gamename = req.name,
        .difficulty = req.difficulty,
        .ladder = req.ladder,
        .expansion = req.expansion,
        .hardcore = req.hardcore,
        .version = req.version,
        .servers = servers[0..n],
    }) orelse return null;
    // The reserve is the same atomic increment the stock pick does, so a chosen server still
    // loses the race when two instances place a game on its last free slot at once.
    if (!store.reserveGs(chosen)) {
        log.line("fleet", "extension picked gs {x} but it could not take the game; falling back", .{chosen});
        return null;
    }
    return chosen;
}

/// How long a create waits for a full fleet to free a slot before the player is told it is full.
///
/// A player who leaves a game and makes the next one at once reaches the realm before the game
/// server has published the slot that leave frees: the server only learns of the leave from the
/// same client, a few milliseconds later, and then has to close the game and say so. Without the
/// wait, every player on a full server who goes straight into a new game is told the realm is
/// full while the slot is a heartbeat away.
pub const capacity_wait_us: u32 = 3_000_000;
const capacity_poll_us: u32 = 100_000;

/// Whether a create that found no room should look again: only when the fleet is FULL (not empty,
/// not refusing), and only until `capacity_wait_us` has gone. Sleeps one poll when it says yes.
fn waitForCapacity(why: CreateFailure, waited_us: *u32) bool {
    if (!shouldWaitForCapacity(why, waited_us.*)) return false;
    _ = usleep(capacity_poll_us);
    waited_us.* += capacity_poll_us;
    return true;
}

pub fn shouldWaitForCapacity(why: CreateFailure, waited_us: u32) bool {
    return why == .all_full and waited_us < capacity_wait_us;
}

/// Route a game create to a server that can host it: whichever one an extension names, else the
/// least-loaded with room. Null if none could.
pub fn createGameRouted(req: CreateRequest) ?CreateResult {
    last_create_failure = .no_gs;
    // Retry across servers: "I am full" is a fact about one server, not about the request, so a
    // refusal there should not fail a create while the rest of the fleet is idle.
    var attempts: usize = 0;
    // Only the FIRST attempt is the extension's to place. Once a server has refused the game, the
    // retry is the realm working around that refusal, and asking again would get the same answer.
    var ext_pick: ?u32 = extPickGs(req);
    // Every server that has answered this create with anything but a place for the game. They are
    // not picked again, so a refusal from one server (a drained machine, one that is shutting
    // down) is never the final answer while another could host the game.
    var tried: Tried = .{};
    var refused_any = false;
    var waited_us: u32 = 0;
    while (attempts < max_gs) : (attempts += 1) {
        const gsid = ext_pick orelse stockPick(req.version, tried.slice()) orelse {
            // Nothing has room. Which answer that is depends on whether anything refused, and
            // whether there is a fleet at all; the player is told something different for each.
            last_create_failure = if (refused_any) .refused else if (registeredCount() > 0) .all_full else .no_gs;
            if (waitForCapacity(last_create_failure, &waited_us)) {
                attempts -|= 1; // a wait is not an attempt on a server
                continue;
            }
            return null;
        };
        ext_pick = null;
        const rec = find(gsid) orelse {
            store.releaseGsSlot(gsid);
            continue; // expired between the pick and the lookup
        };

        var buf: [512]u8 = undefined;
        var pos: usize = p.HEADER_LEN;
        buf[pos] = req.ladder;
        buf[pos + 1] = @intFromBool(req.expansion);
        buf[pos + 2] = req.difficulty;
        buf[pos + 3] = @intFromBool(req.hardcore);
        pos += 4;
        pos = putCStr(&buf, pos, req.name);
        pos = putCStr(&buf, pos, req.pass);
        pos = putCStr(&buf, pos, req.desc);
        const seq = nextSeq();
        writeHeader(buf[0..p.HEADER_LEN], @intCast(pos), .creategame, seq);

        const r = dispatch(gsid, buf[0..pos], seq);
        const d = classify(r.ok, r.gameid, r.result, r.timed_out);
        if (d == .placed) return .{ .gsid = gsid, .gameid = r.gameid, .ip = addrOf(rec), .port = rec.gs_port };
        // The game did not happen, so the slot we reserved for it is free again.
        store.releaseGsSlot(gsid);
        switch (d) {
            // A name this server already hosts is final; trying the next one would only scatter
            // same-named games across the fleet.
            .name_taken => {
                last_create_failure = .name_taken;
                return null;
            },
            .server_full => {
                // The server publishes its own `full` as it answers, so the next pick skips it.
                last_create_failure = .all_full;
                tried.add(gsid);
            },
            .refused => {
                log.line("fleet", "gs {x} refused the create (result {d}); trying another", .{ gsid, r.result });
                refused_any = true;
                last_create_failure = .refused;
                tried.add(gsid);
            },
            .silent => {
                log.line("fleet", "gs {x} did not answer in time; trying another", .{gsid});
                refused_any = true;
                last_create_failure = .refused;
                tried.add(gsid);
                // Take the request back: a server that revives later must not create a game for a
                // client that has moved on, and the retry may name the same game.
                _ = store.dropGsRequest(gsid, buf[0..pos]);
            },
            .placed => unreachable,
        }
    }
    return null;
}

/// Tell the server that owns `gsid` a client is joining `gameid`, so it can fetch that account's
/// character save. Returns true on ack.
pub fn notifyJoin(gsid: u32, gameid: u32, token: u32, charname: []const u8, account: []const u8, guild_tag: []const u8) bool {
    var buf: [160]u8 = undefined;
    std.mem.writeInt(u32, buf[8..12], gameid, .little);
    std.mem.writeInt(u32, buf[12..16], token, .little);
    var pos = putCStr(&buf, 16, charname);
    pos = putCStr(&buf, pos, account);
    pos = putCStr(&buf, pos, guild_tag); // cut Guild Halls: the player's guild tag (empty = none)
    const seq = nextSeq();
    writeHeader(buf[0..p.HEADER_LEN], @intCast(pos), .joingame, seq);
    return dispatch(gsid, buf[0..pos], seq).ok;
}

// events (game server -> realm)

/// Apply one event. Shape and meaning are unchanged from when these travelled a socket; what
/// changed is that any instance may be the one to apply it.
fn apply(typ: p.Type, body: []const u8) void {
    switch (typ) {
        .addrinfo => {
            // A server that just started hosts nothing, so any game record still naming it is a
            // leftover — from one that died without deregistering, or from records that outlived
            // a realmd restart. They must go, or their names stay taken forever and create-game
            // rejects them as duplicates.
            if (body.len < 14) return;
            const gsid = std.mem.readInt(u32, body[4..8], .little);
            state.global.expireGamesByGs(gsid);
            // The games it hosted are gone and never sent CLOSEGAME: their characters are free now,
            // not when the lease runs out. Games on other servers still have records and are kept.
            const freed = store.releaseOrphanCharLocks();
            log.line("fleet", "game server 0x{x} started; its stale games expired, {d} character lock(s) freed", .{ gsid, freed });
        },
        .updategameinfo => {
            // The server is the only party that sees players leave, so its count replaces ours
            // outright rather than adjusting it — an absolute value cannot drift if an event
            // is lost.
            if (body.len < 20) return;
            const flag = std.mem.readInt(u32, body[0..4], .little);
            const gameid = std.mem.readInt(u32, body[4..8], .little);
            const players = std.mem.readInt(u32, body[8..12], .little);
            const level = std.mem.readInt(u32, body[12..16], .little);
            const class = std.mem.readInt(u32, body[16..20], .little);
            var off: usize = 20;
            const char = p.readCStr(body, &off);
            _ = state.global.setGamePlayers(gameid, @intCast(@min(players, 0xFFFF)));
            // The roster is what makes the join screen's detail panel able to name anyone; the
            // count alone only fills the PLAYERS column.
            state.global.setGameMember(gameid, flag != p.GAMEINFO_LEAVE, char, @intCast(@min(level, 255)), @intCast(@min(class, 255)));
            // Freed as the player leaves rather than when the game ends, so a character is
            // available for its next game immediately.
            //
            // With the account, the seat is named exactly. Without it — an older game server, or
            // one that had lost the pairing — the fallback matches by character name, and that is
            // only safe while the name is unambiguous inside the game: names are unique per
            // account on this realm, so two "Bob"s in one game means guessing, and guessing frees
            // a lock belonging to a player who is still in the world. `releaseGameCharByName`
            // therefore releases nothing when it cannot tell them apart, and the seat waits for
            // the game-close sweep, which needs no names at all.
            const acct = if (off < body.len) p.readCStr(body, &off) else "";
            // The seat becomes real once the server says the player is in, and stays so for as long
            // as the server keeps saying it. Without the account it is matched by name, which only
            // ever keeps a lock.
            if ((flag == p.GAMEINFO_ENTER or flag == p.GAMEINFO_PRESENT) and char.len > 0)
                _ = store.confirmGameChar(gameid, acct, char, flag == p.GAMEINFO_PRESENT);
            if (flag == p.GAMEINFO_ENTER or flag == p.GAMEINFO_LEAVE) hook.gamePlayer(.{
                .gameid = gameid,
                .account = acct,
                .charname = char,
                .level = @intCast(@min(level, 255)),
                .class = @intCast(@min(class, 255)),
                .entered = flag == p.GAMEINFO_ENTER,
                .players = players,
            });
            if (flag == p.GAMEINFO_LEAVE and char.len > 0) {
                if (acct.len > 0) {
                    _ = store.releaseGameCharExact(gameid, acct, char);
                } else {
                    _ = store.releaseGameCharByName(gameid, char);
                }
            }
        },
        .closegame => {
            if (body.len < 8) return;
            const gameid = std.mem.readInt(u32, body[4..8], .little);
            if (gameid == 0) return;
            // Whatever the game still holds is free now. A backstop for players the engine never
            // reported leaving — a client that vanished, or a server lost mid-game — since
            // otherwise those characters would stay claimed until their lease ran out.
            _ = store.releaseGameChars(gameid);
            hook.gameClosed(gameid);
            state.global.removeGameById(gameid);
            log.line("fleet", "game {d} closed", .{gameid});
        },
        else => {},
    }
}

/// How often the realm goes over the seats of live games, and the bound on how many games one pass
/// covers. Short enough that a join that never completed is given up within a pass of its own
/// timeout; the lease it renews is five minutes.
const lease_renew_us: c_uint = 20 * 1_000_000;
const lease_pass_games = 256;

/// Go over every live game's seats, forever: renew the leases of players the game server stands
/// behind, and let go of the rest.
///
/// The claim a join takes is a LEASE with a TTL, so a game server that dies cannot strand a
/// character. Nothing renewed it, which turns that safety into the opposite defect — and a worse
/// one: a game that outlives the TTL loses its claim mid-session, another game takes the character,
/// and then two games hold it with neither able to release the other's.
///
/// The realm renews rather than the game server, for two reasons. The lease's owner is the GAME
/// (`game:<id>`), not the server, so the server is not the party that can prove ownership. And a
/// game only stays in this index while its server is still heartbeating — a server that dies has
/// its games expired on the spot, so nothing renews them and they lapse on schedule. Liveness still
/// comes from the server; the realm only carries it.
///
/// What it renews is only what the server has confirmed. A join the realm authorised is a seat
/// nobody has seen anyone sit in, and renewing it as long as the game lives is what kept a player
/// out of their own character after a join that never reached the server. Such a seat is dropped
/// when its short lease is up, together with the player the realm had counted for it.
pub fn renewCharLeases() void {
    var games: [lease_pass_games]state.GameInfo = undefined;
    var passes: u32 = 0;
    while (true) {
        _ = usleep(lease_renew_us);
        passes +%= 1;
        const n = state.snapshotGames(&games);
        var renewed: usize = 0;
        for (games[0..n]) |g| {
            const sw = store.sweepGameSeats(g.gameid);
            renewed += sw.renewed;
            if (sw.unconfirmed > 0) {
                state.global.dropGamePlayers(g.gameid, @intCast(@min(sw.unconfirmed, 0xFFFF)));
                log.line("fleet", "game {d}: {d} join(s) never reached the game server, seat(s) released", .{ g.gameid, sw.unconfirmed });
            }
            if (sw.unreported > 0)
                log.line("fleet", "game {d}: {d} seat(s) the game server no longer reports, released", .{ g.gameid, sw.unreported });
        }
        // A server that was reaped (stopped heartbeating) had its game records expired without a close.
        const freed = store.releaseOrphanCharLocks();
        if (freed > 0) log.line("fleet", "freed {d} character lock(s) held by games that are gone", .{freed});
        if (renewed > 0 and passes % 3 == 0) log.line("fleet", "renewed {d} character lease(s) across {d} game(s)", .{ renewed, n });
    }
}

/// Drain game-server events forever. Every instance runs one; each event is consumed by exactly
/// one of them, which is what makes applying it safe.
pub fn consumeEvents() void {
    var buf: [1024]u8 = undefined;
    // Idle at 50 ms rather than blocking: a BLPOP would hold a store connection open per instance
    // for the whole time nothing is happening, and 50 ms is far below anything a player can see.
    var nap: c_uint = 1_000;
    while (true) {
        const n = store.popGsEvent(&buf) orelse {
            _ = usleep(nap);
            if (nap < 50_000) nap *= 2;
            continue;
        };
        nap = 1_000; // busy: come straight back for the next one
        if (n < p.HEADER_LEN) continue;
        const size = std.mem.readInt(u16, buf[0..2], .little);
        const typ = std.mem.readInt(u16, buf[2..4], .little);
        if (size > n or size < p.HEADER_LEN) continue;
        apply(@fromBackingInt(typ), buf[p.HEADER_LEN..size]);
    }
}

test "classify: only a taken name is final; a refusal or silence moves on to the next server" {
    const t = std.testing;
    try t.expectEqual(Disposition.placed, classify(true, 7, 0, false));
    try t.expectEqual(Disposition.name_taken, classify(false, 0, p.CREATE_NAME_TAKEN, false));
    try t.expectEqual(Disposition.server_full, classify(false, 0, p.CREATE_SERVER_FULL, false));
    // a draining or shutting-down server answers with some other code: not final
    try t.expectEqual(Disposition.refused, classify(false, 0, 1, false));
    try t.expectEqual(Disposition.refused, classify(false, 0, 0x77, false));
    // "ok" with no game id is not a game
    try t.expectEqual(Disposition.refused, classify(true, 0, 0, false));
    // no answer at all is its own case
    try t.expectEqual(Disposition.silent, classify(false, 0, 1, true));
}

test "a full fleet is waited on briefly; an empty or refusing one is not" {
    try std.testing.expect(shouldWaitForCapacity(.all_full, 0));
    try std.testing.expect(shouldWaitForCapacity(.all_full, capacity_wait_us - 1));
    try std.testing.expect(!shouldWaitForCapacity(.all_full, capacity_wait_us));
    try std.testing.expect(!shouldWaitForCapacity(.no_gs, 0));
    try std.testing.expect(!shouldWaitForCapacity(.refused, 0));
    try std.testing.expect(!shouldWaitForCapacity(.name_taken, 0));
}

test "Tried: remembers each server once and keeps the order" {
    const t = std.testing;
    var tr: Tried = .{};
    tr.add(5);
    tr.add(9);
    tr.add(5);
    try t.expectEqual(@as(usize, 2), tr.slice().len);
    try t.expect(tr.has(9));
    try t.expect(!tr.has(6));
    try t.expectEqual(@as(u32, 5), tr.slice()[0]);
}
