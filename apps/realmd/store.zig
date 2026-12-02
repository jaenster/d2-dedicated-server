//! Persistence — the domain's storage vocabulary, in D2 ubiquitous language. Callers say
//! `getCharD2s` / `registerGame` / `putSession`; where it lands is not their business.
//!
//! Two places, no way to configure a third: Postgres is the store of record (characters, accounts,
//! profiles, guilds), Redis is what is in flight (sessions, games, the fleet and its queues, and
//! the live character in front of Postgres). The old per-half backend choice defaulted to the
//! filesystem, which quietly put account flags, profiles and guilds on one instance's local disk
//! while everything else was shared; removing the option removes the mistake.
//!
//! BNFTP assets are the exception and live in realm-store/assets.zig — read-only, identical
//! everywhere, nothing to keep in sync.
const std = @import("std");
const d2s = @import("d2s.zig");
const hook = @import("hook.zig");
const adapter = @import("realm_store");
const assets = adapter.assets;
const redis = adapter.redis;
const pg = adapter.pg;
const types = @import("realm_infra").types;

pub const Name = types.Name;
pub const CharRec = types.CharRec;
pub const VersionTag = types.VersionTag;
pub const GameRec = types.GameRec;
pub const Route = types.Route;
pub const TokenRoute = types.TokenRoute;
pub const max_chars = types.max_chars;

// TTLs (seconds) for ephemeral records; 0 = no expiry. Games also get torn down
// explicitly on CLOSEGAME / GS disconnect — the TTL is a backstop against leaks.
var session_ttl_s: u32 = 3600; // 1h
var game_ttl_s: u32 = 21600; // 6h

pub const Config = struct {
    io: std.Io,
    /// Where BNFTP assets are read from. Not a store — see assets.zig.
    data_dir: []const u8,
    redis_addr: []const u8 = "",
    pg_dsn: []const u8 = "",
    session_ttl_s: u32 = 3600,
    game_ttl_s: u32 = 21600,
};

pub fn init(cfg: Config) void {
    session_ttl_s = cfg.session_ttl_s;
    game_ttl_s = cfg.game_ttl_s;
    assets.init(cfg.io, cfg.data_dir);
    redis.init(cfg.redis_addr);
    pg.init(cfg.pg_dsn);
}

// characters (durable)

/// Read the live character. Redis first, because that is where a game's most recent save lands
/// and Postgres may still be a flush behind it — reading Postgres first would hand back a stale
/// character and undo the player's last session.
pub fn getCharD2s(account: []const u8, charname: []const u8, out: []u8) usize {
    const cached = redis.getCharD2s(account, charname, out);
    if (cached != 0) return cached;
    const n = pg.getCharD2s(account, charname, out);
    // Populate the cache, but do NOT mark it dirty: these bytes came FROM the durable store, so
    // flushing them back would be a write for no reason.
    //
    // `n == out.len` means the read exactly filled the caller's buffer, which cannot be told apart
    // from a save too big for it. Caching that would store a TRUNCATED character and then serve it
    // in preference to the intact one on disk — a silent corruption that survives every later read.
    //
    // Written only if the cache is still empty. An unconditional write here could put these
    // durable bytes OVER a newer save that landed while we were reading — losing whatever the
    // player did in between — and with several instances a shared miss makes that ordinary. The
    // conditional write is also why loading needs no lock: everyone who missed may read, one
    // wins, the rest discard.
    if (n != 0 and n != out.len) _ = redis.cacheCharIfAbsent(account, charname, out[0..n]);
    return n;
}

/// Write the live character. Redis takes it and the character is marked dirty; the flush worker
/// moves it to the store of record. The save is acknowledged once redis has it, so a game's save
/// never waits on Postgres — which is the point of the cache, and why the dirty set has to be
/// crash-safe.
pub fn saveCharD2s(account: []const u8, charname: []const u8, bytes: []const u8) bool {
    if (!redis.saveCharD2s(account, charname, bytes)) return false;
    hook.charSave(account, charname, bytes);
    // A save redis accepted but that never got marked would sit there looking clean while
    // Postgres stayed behind, so a failed mark has to fail the save.
    return markCharDirty(account, charname) != null;
}

/// The account's characters: the store of record, plus any the cache holds that it has not seen
/// yet.
///
/// The union is not an optimisation. A save lands in redis and is moved to the durable store by a
/// worker afterwards, so between those two moments the durable store does not know the character
/// exists — and asking it alone means a player who just made a character is shown an empty list.
/// It is the same gap for a copy, an upgrade, and the first save of a character created in-game.
fn caseEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const lx = if (x >= 'A' and x <= 'Z') x + 32 else x;
        const ly = if (y >= 'A' and y <= 'Z') y + 32 else y;
        if (lx != ly) return false;
    }
    return true;
}

/// Fold the cache's names into the durable list, which arrives oldest first.
///
/// A name only the cache knows is a character whose first save has not flushed yet, so it is the
/// newest there is and goes last. Among themselves they are put in name order — the cache's set
/// has no order of its own, and a list that reshuffles between logins is exactly what this exists
/// to prevent. Names already listed (any case) are skipped; whatever does not fit is dropped.
fn mergeOldestFirst(names: []Name, durable: usize, cached: []const Name) usize {
    var n = durable;
    const first = n;
    for (cached) |c| {
        if (n >= names.len) break;
        var seen = false;
        for (names[0..n]) |have| {
            if (caseEql(have.slice(), c.slice())) seen = true;
        }
        if (!seen) {
            names[n] = c;
            n += 1;
        }
    }
    std.mem.sort(Name, names[first..n], {}, struct {
        fn lt(_: void, x: Name, y: Name) bool {
            return std.ascii.lessThanIgnoreCase(x.slice(), y.slice());
        }
    }.lt);
    return n;
}

/// In the order the characters were made, oldest first. The order is stored, so it holds across
/// logins and across realm instances, and a request for the first sixteen of more gets the
/// sixteen that sort first rather than whichever the store returned.
pub fn listChars(account: []const u8, names: []Name) usize {
    const n = pg.listChars(account, names);
    var cached: [max_chars]Name = undefined;
    const m = redis.listChars(account, &cached);
    return mergeOldestFirst(names, n, cached[0..m]);
}

/// Record that the character was made now. Idempotent: a character that already has a row keeps
/// its original stamp.
pub fn markCreated(account: []const u8, charname: []const u8) void {
    _ = pg.markCreated(account, charname);
}

/// The same list, with the engine each character belongs to.
///
/// Characters the cache holds but the store of record has not seen yet come back with no version:
/// the version is durable-only, and a character is in that state for as long as it takes the flush
/// worker to move its first save. An unknown version is no constraint, so the effect is that a
/// brand-new character is briefly unrestricted rather than briefly unusable.
pub fn listCharsFull(account: []const u8, out: []CharRec) usize {
    var n = pg.listCharsFull(account, out);
    var cached: [max_chars]Name = undefined;
    const m = redis.listChars(account, &cached);
    for (cached[0..m]) |c| {
        if (n >= out.len) break;
        var seen = false;
        for (out[0..n]) |have| {
            if (caseEql(have.name.slice(), c.slice())) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        out[n] = .{ .name = c };
        n += 1;
    }
    return n;
}

/// Which engine a character belongs to, empty when nothing recorded one — every character created
/// before the realm started stamping them, and every character whose first save has not flushed.
pub fn charVersion(account: []const u8, charname: []const u8) VersionTag {
    var v: VersionTag = .{};
    var buf: [types.version_max]u8 = undefined;
    const n = pg.charVersion(account, charname, &buf);
    v.set(buf[0..n]);
    return v;
}

/// Record the engine a character belongs to. Called once, when it is created.
pub fn setCharVersion(account: []const u8, charname: []const u8, version: []const u8) bool {
    return pg.setCharVersion(account, charname, version);
}

/// A character's metadata document, as JSON text. Free-form and shared: the realm writes nothing
/// into it, so an extension owns whatever keys it puts there — and so does every other extension,
/// which is why the writers merge rather than replace.
pub fn charMeta(account: []const u8, charname: []const u8, out: []u8) usize {
    return pg.getCharMeta(account, charname, out);
}

pub fn mergeCharMeta(account: []const u8, charname: []const u8, json: []const u8) bool {
    return pg.mergeCharMeta(account, charname, json);
}

pub fn charMetaKey(account: []const u8, charname: []const u8, key: []const u8, out: []u8) usize {
    return pg.getCharMetaKey(account, charname, key, out);
}

pub fn setCharMetaKey(account: []const u8, charname: []const u8, key: []const u8, value: []const u8) bool {
    return pg.setCharMetaKey(account, charname, key, value);
}

/// Delete a character's save. Idempotent — true even if it was already gone.
///
/// The cache is purged too, and it has to be: `listChars` shows what the cache holds as well as
/// what the durable store does, so a character deleted from one and left in the other comes
/// straight back. Cache first — a delete that removed the record of it but left the bytes would
/// leave a character nobody can see and nobody can remove.
pub fn deleteCharD2s(account: []const u8, charname: []const u8) bool {
    _ = redis.deleteCharD2s(account, charname);
    return pg.deleteCharD2s(account, charname);
}

// the extension keyspace

pub const ExtKey = types.ExtKey;

/// One extension's private corner of the realm's storage. Every operation is scoped to `name`, so
/// an extension can never read or overwrite the realm's own rows or another extension's — which is
/// the compatibility promise: nothing we change to this schema can break what an extension keeps.
///
/// The two halves are the same two the realm itself uses and mean the same things. `get`/`put`/
/// `del`/`keys` are DURABLE — the store of record, where a ladder's standings or a season's state
/// belongs. `cacheGet`/`cachePut`/`cacheDel`/`incr` are IN FLIGHT and shared across instances —
/// rate limits, a computed leaderboard, anything the extension is willing to lose on a restart.
pub const Ext = struct {
    name: []const u8,

    pub fn get(e: Ext, key: []const u8, out: []u8) usize {
        return pg.getExt(e.name, key, out);
    }
    pub fn put(e: Ext, key: []const u8, value: []const u8) bool {
        return pg.setExt(e.name, key, value);
    }
    pub fn del(e: Ext, key: []const u8) bool {
        return pg.delExt(e.name, key);
    }
    /// Durable keys starting with `prefix` (empty = all), into a caller-owned array. A full array
    /// is a truncated answer: ask for more room rather than assuming you saw everything.
    pub fn keys(e: Ext, prefix: []const u8, out: []ExtKey) usize {
        return pg.listExtKeys(e.name, prefix, out);
    }

    pub fn cacheGet(e: Ext, key: []const u8, out: []u8) usize {
        return redis.getExtCache(e.name, key, out);
    }
    /// `ttl_s` 0 = no expiry.
    pub fn cachePut(e: Ext, key: []const u8, value: []const u8, ttl_s: u32) bool {
        return redis.setExtCache(e.name, key, value, ttl_s);
    }
    pub fn cacheDel(e: Ext, key: []const u8) void {
        redis.delExtCache(e.name, key);
    }
    /// Append to a shared list, keeping the newest `cap` entries: a queue for a consumer outside
    /// the realm, which drains `realmd:ext:<name>:<key>` with LPOP.
    pub fn cachePush(e: Ext, key: []const u8, value: []const u8, cap: u32) bool {
        return redis.pushExtList(e.name, key, value, cap);
    }
    /// Add to a shared counter and read back the new total. The TTL arms only on the increment
    /// that creates the key, so a rate-limit window ends rather than sliding forever.
    pub fn incr(e: Ext, key: []const u8, by: i64, ttl_s: u32) ?i64 {
        return redis.incrExtCache(e.name, key, by, ttl_s);
    }
};

/// The storage an extension addresses everything through: `store.ext("ladder").put("season", ...)`.
/// `name` must be letters, digits, `_` or `-` — it is the namespace, and a name the backend cannot
/// sanitise makes every operation on it fail rather than land somewhere unexpected.
pub fn ext(name: []const u8) Ext {
    return .{ .name = name };
}

// per-account userdata (BNCS profile: SID_READ/WRITEUSERDATA 0x26/0x27)
// Key-path addressed ("profile\\sex").
pub fn getUserData(account: []const u8, key: []const u8, out: []u8) usize {
    return pg.getUserData(account, key, out);
}
pub fn setUserData(account: []const u8, key: []const u8, value: []const u8) bool {
    return pg.setUserData(account, key, value);
}

/// Largest .d2s we will clone. A real 1.14d save is a few KB (a full char with stash is
/// well under this); refusing larger avoids a silently-truncated, corrupt copy.
pub const max_d2s = 32 * 1024;

/// Clone a character to a new name (and optionally a different account): read the source
/// save, rewrite its embedded name + checksum, and persist it at the destination. Works on
/// every backend (it goes through get/saveCharD2s). Returns false if the source is missing,
/// the name is invalid, the save is implausibly large, or the destination already exists.
pub fn copyChar(src_account: []const u8, src_char: []const u8, dst_account: []const u8, dst_char: []const u8) bool {
    // The copy brings a new NAME into existence, so it claims one like any other creation.
    if (!claimCharName(dst_account, dst_char)) return false;
    if (dst_char.len == 0 or dst_char.len > d2s.name_max) return false;
    var buf: [max_d2s]u8 = undefined;
    const n = getCharD2s(src_account, src_char, &buf);
    if (n == 0 or n == buf.len) return false; // missing, or too large (likely truncated)
    // Don't clobber an existing destination char.
    var probe: [16]u8 = undefined;
    if (getCharD2s(dst_account, dst_char, &probe) != 0) return false;
    if (!d2s.setName(buf[0..n], dst_char)) return false;
    d2s.fixChecksum(buf[0..n]);
    return saveCharD2s(dst_account, dst_char, buf[0..n]);
}

/// Put a save file on an account under `name`.
///
/// The same rewrite `copyChar` does, for the same reason: the .d2s carries its own name and its own
/// checksum, and a client refuses one whose name does not match the character it asked for. So the
/// name is written in and the checksum repaired rather than trusting whatever the file arrived with.
///
/// It will not overwrite. An import that silently replaced a character would be the one operation
/// here with no way back.
pub fn importChar(account: []const u8, name: []const u8, bytes: []const u8, mode: u8) bool {
    if (!claimCharName(account, name)) return false;
    if (name.len == 0 or name.len > d2s.name_max) return false;
    if (bytes.len == 0 or bytes.len > max_d2s) return false;
    if (d2s.status(bytes) == null) return false; // not a save, or too short to be one

    var probe: [16]u8 = undefined;
    if (getCharD2s(account, name, &probe) != 0) return false;

    var buf: [max_d2s]u8 = undefined;
    @memcpy(buf[0..bytes.len], bytes);
    if (!d2s.setName(buf[0..bytes.len], name)) return false;
    // clears the new-character bit on a full save, sets the mode, repairs the checksum
    if (!d2s.prepareImport(buf[0..bytes.len], mode)) return false;
    return saveCharD2s(account, name, buf[0..bytes.len]);
}

/// The hardcore/ladder flags the account's most recently played character of the given expansion
/// type carries, or null if it has none of that type. Reads headers only.
pub fn accountDefaultMode(account: []const u8, expansion: bool) ?u8 {
    var names: [max_chars]Name = @splat(.{});
    const n = listChars(account, &names);
    var bufs: [max_chars][1024]u8 = undefined;
    var saves: [max_chars][]const u8 = undefined;
    var m: usize = 0;
    for (names[0..n]) |nm| {
        const got = getCharD2s(account, nm.slice(), &bufs[m]);
        if (got == 0) continue;
        saves[m] = bufs[m][0..got];
        m += 1;
    }
    return d2s.defaultMode(saves[0..m], expansion);
}

/// Result of a ladder flag change.
pub const SetModeResult = enum { changed, unchanged, no_such_char, failed };

/// Set a character's hardcore/ladder flags (and nothing else) through the normal save path, so
/// the cache, the dirty mark and the durable row all follow. `before`/`after` report the status
/// byte; `items` the item summary of the bytes written, for the audit line.
pub fn setCharMode(account: []const u8, charname: []const u8, mode: u8, before: *u8, after: *u8, items: *d2s.Items) SetModeResult {
    var buf: [max_d2s]u8 = undefined;
    const n = getCharD2s(account, charname, &buf);
    if (n == 0) return .no_such_char;
    if (n == buf.len) return .failed;
    const st = d2s.status(buf[0..n]) orelse return .failed;
    before.* = st;
    items.* = d2s.items(buf[0..n]);
    if (st & d2s.mode_mask == mode & d2s.mode_mask) {
        after.* = st;
        return .unchanged;
    }
    if (!d2s.setMode(buf[0..n], mode)) return .failed;
    after.* = d2s.status(buf[0..n]).?;
    return if (saveCharD2s(account, charname, buf[0..n])) .changed else .failed;
}

/// Result of a classic -> expansion conversion.
pub const UpgradeResult = enum { upgraded, already_expansion, no_such_char, failed };

/// Convert to Lord of Destruction by setting the expansion bit in the .d2s status byte and
/// repairing the checksum; the game materializes the rest on load. Already-expansion characters
/// report that rather than failing, since the client's only test is result == 0.
pub fn upgradeCharToExpansion(account: []const u8, charname: []const u8) UpgradeResult {
    var buf: [max_d2s]u8 = undefined;
    const n = getCharD2s(account, charname, &buf);
    if (n == 0) return .no_such_char;
    if (n == buf.len) return .failed; // implausibly large, likely truncated
    const st = d2s.status(buf[0..n]) orelse return .failed;
    if (st & d2s.status_expansion != 0) return .already_expansion;
    d2s.setStatus(buf[0..n], st | d2s.status_expansion);
    d2s.fixChecksum(buf[0..n]);
    return if (saveCharD2s(account, charname, buf[0..n])) .upgraded else .failed;
}

// accounts (durable)

/// Create an account. `pwhash` null = password-less. Returns false if it exists.
pub fn createAccount(name: []const u8, pwhash: ?[20]u8) bool {
    return pg.createAccount(name, pwhash);
}

pub fn accountExists(name: []const u8) bool {
    return pg.accountExists(name);
}

/// Whether the account has a password (filling `out` when true), null if no such
/// account.
pub fn accountPwHash(name: []const u8, out: *[20]u8) ?bool {
    return pg.accountPwHash(name, out);
}

/// Set an account's password hash (single xSHA-1 of the new password). False if no account.
pub fn setAccountPassword(name: []const u8, hash: [20]u8) bool {
    return pg.setAccountPassword(name, hash);
}

/// Remove an account, its characters and its profile. Idempotent.
///
/// The characters go with it deliberately: leaving them behind means saves no login can ever
/// reach again, taking space and showing up in a ladder nobody can explain.
pub fn deleteAccount(name: []const u8) bool {
    var names: [max_chars]Name = undefined;
    const n = listChars(name, &names);
    for (names[0..n]) |c| _ = deleteCharD2s(name, c.slice());
    return pg.deleteAccount(name);
}

/// List account names for the admin API.
pub fn listAccounts(names: [][32]u8) usize {
    return pg.listAccounts(names);
}

/// Set/clear an account's admin flag (web-UI access).
pub fn setAdmin(name: []const u8, admin: bool) bool {
    return pg.setAdmin(name, admin);
}

/// Whether an account is flagged admin in the store.
pub fn accountIsAdmin(name: []const u8) bool {
    return pg.accountIsAdmin(name);
}

// moderation (durable)

pub const AccountFlags = pg.AccountFlags;

/// Admin flag, chat-operator flag and ban of one account in one read; null if there is no such
/// account (or the store is away). The ban reason lands in `reason_out`.
pub fn accountFlags(name: []const u8, reason_out: []u8, reason_len: *usize) ?AccountFlags {
    return pg.accountFlags(name, reason_out, reason_len);
}

/// Whether a ban is in force at `now` (unix seconds). Pure so it can be tested without a store:
/// 0 means no end, and a ban whose end has passed is over even though its row is still there.
pub fn banActive(ban_until: ?i64, now: i64) bool {
    const u = ban_until orelse return false;
    return u == 0 or u > now;
}

/// The reason an account may not log on, copied into `out`, or null when it may. A store that does
/// not answer lets the player in: a Postgres outage is not a reason to lock out the whole realm,
/// and the password check right before this one has already failed closed.
pub fn activeBan(name: []const u8, now: i64, out: []u8) ?[]const u8 {
    var n: usize = 0;
    const f = pg.accountFlags(name, out, &n) orelse return null;
    if (!banActive(f.ban_until, now)) return null;
    return out[0..n];
}

/// Ban (`until` 0 = no end, else the unix second it lifts) or, with null, unban. False if there is
/// no such account.
pub fn setBan(name: []const u8, until: ?i64, reason: []const u8) bool {
    return pg.setBan(name, until, reason);
}

pub fn setChatOp(name: []const u8, op: bool) bool {
    return pg.setChatOp(name, op);
}

pub fn accountIsChatOp(name: []const u8) bool {
    return pg.accountIsChatOp(name);
}

/// A realm-wide setting, null when never written (the caller's default applies).
pub fn getSetting(key: []const u8, out: []u8) ?usize {
    return pg.getSetting(key, out);
}

pub fn setSetting(key: []const u8, value: []const u8) bool {
    return pg.setSetting(key, value);
}

/// BNFTP assets (the version-check MPQ, the banner ad) — read-only image content, so a file is
/// the right place for them and there is nothing to keep in sync.
pub fn getBnftp(filename: []const u8, out: []u8) ?[]const u8 {
    return assets.getBnftp(filename, out);
}

/// Last-modified time of a BNFTP asset (unix seconds), or null if we don't have it.
pub fn bnftpMtime(filename: []const u8) ?i64 {
    return assets.bnftpMtime(filename);
}

// guilds (durable)
// The cut Guild Halls feature; the service layer (guilds.zig) owns the blob format.

pub fn saveGuild(name: []const u8, bytes: []const u8) bool {
    return pg.saveGuild(name, bytes);
}

pub fn getGuild(name: []const u8, out: []u8) usize {
    return pg.getGuild(name, out);
}

pub fn deleteGuild(name: []const u8) bool {
    return pg.deleteGuild(name);
}

pub fn listGuilds(names: []Name) usize {
    return pg.listGuilds(names);
}

// sessions (ephemeral)

pub fn saveSession(id: u64, account: []const u8, version: []const u8) bool {
    return redis.saveSession(id, account, version, session_ttl_s);
}

pub fn versionForSession(id: u64, out: []u8) []const u8 {
    return redis.versionForSession(id, out);
}

pub fn accountForSession(id: u64, out: []u8) ?[]const u8 {
    return redis.accountForSession(id, out);
}

/// A single-use login password, issued out of band. In flight, so redis and nothing else — see
/// `auth.zig` for what it is for.
pub fn putLoginTicket(account: []const u8, ticket: []const u8, ttl_s: u32) bool {
    return redis.putLoginTicket(account, ticket, ttl_s);
}

pub fn takeLoginTicket(account: []const u8, out: []u8) usize {
    return redis.takeLoginTicket(account, out);
}

/// The account's outstanding tickets, oldest first. Nothing is consumed.
pub fn listLoginTickets(account: []const u8, out: [][32]u8, lens: []u8) usize {
    return redis.listLoginTickets(account, out, lens);
}

/// Consume `ticket` if it is one of the account's outstanding tickets.
pub fn redeemLoginTicket(account: []const u8, ticket: []const u8) bool {
    return redis.redeemLoginTicket(account, ticket);
}

pub fn expireSession(id: u64) void {
    redis.expireSession(id);
}

// games (ephemeral)

/// Why the last `registerGame` on this thread failed.
pub fn registerGameError() []const u8 {
    return redis.game_register_error;
}

pub fn registerGame(name: []const u8, gameid: u32, gs_ip: [4]u8, gs_port: u16, gsid: u32, players: u16, status: u8, difficulty: u8, password: []const u8, description: []const u8, max_players: u8) bool {
    return redis.registerGame(name, gameid, gs_ip, gs_port, gsid, players, status, difficulty, password, description, max_players, game_ttl_s);
}

/// Overwrite a hosted game's player count (UPDATEGAMEINFO from the GS that hosts it).
/// False if no live game carries that id.
pub fn setGamePlayers(gameid: u32, players: u16) bool {
    return redis.setGamePlayers(gameid, players);
}

pub fn bumpGamePlayers(gameid: u32, n: u16) bool {
    return redis.bumpGamePlayers(gameid, n);
}

pub fn dropGamePlayers(gameid: u32, n: u16) bool {
    return redis.dropGamePlayers(gameid, n);
}

pub fn findGame(name: []const u8) ?GameRec {
    return redis.findGame(name);
}

pub fn removeGameById(gameid: u32) void {
    redis.removeGameById(gameid);
}

pub fn removeGameByName(name: []const u8) bool {
    return redis.removeGameByName(name);
}

pub fn expireGamesByGs(gsid: u32) void {
    redis.expireGamesByGs(gsid);
}

pub const NamedGame = types.NamedGame;

/// Enumerate active games from the shared store (for /admin/games when shared). Each
/// backend walks its own game index: fs the games dir, redis the `games` set, pg the
/// games table — all filtering on TTL/expiry.
pub fn snapshotGames(out: []types.NamedGame) usize {
    return redis.snapshotGames(out);
}

// routes (ephemeral)
// {client source IP → backend GS addr}, recorded by realmd on JOINGAME and looked
// up by the d2ingress per connection to splice game traffic to the right GS.

pub fn recordRoute(client_ip: [4]u8, gs_ip: [4]u8, gs_port: u16, ttl_s: u32) bool {
    return redis.recordRoute(client_ip, gs_ip, gs_port, ttl_s);
}

pub fn lookupRoute(client_ip: [4]u8) ?Route {
    return redis.lookupRoute(client_ip);
}

// token routes (ephemeral)
// {realm-global token → backend GS addr + engine gameid}, recorded by realmd on
// CREATE/JOIN and looked up by the d2ingress from the token in the client's first
// GAMELOGON packet. NAT-proof: the token is unique across the realm so two clients
// behind one public IP never collide (unlike the source-IP route map above).

/// Move one character from the cache to the store of record.
///
/// Reads the CURRENT bytes rather than anything handed in, which is what makes a flush idempotent
/// and order-independent: two workers doing this at once both write the newest save.
pub fn flushCharToDurable(account: []const u8, charname: []const u8) bool {
    var buf: [max_d2s]u8 = undefined;
    const n = redis.getCharD2s(account, charname, &buf);
    if (n == 0) return false;
    if (n == buf.len) return false; // implausibly large, likely truncated — do not persist it
    return pg.saveCharD2s(account, charname, buf[0..n]);
}

/// Is the shared store actually reachable? Asked once at startup, because everything the realm
/// coordinates through it — characters, the seat a character holds, tokens, the fleet — fails in a
/// way that looks like a game bug rather than a missing dependency.
pub fn ephemeralReachable() bool {
    return redis.ping();
}

/// Is the store of record reachable? Same argument as above: a realm that starts without it
/// serves logins and then loses every save.
pub fn durableReachable() bool {
    return pg.healthy();
}

// dispatch
//
// Create and join reach a game server through the store rather than down the socket one instance
// happens to hold. Redis only, and not a gap: dispatch that is not shared is exactly what keeps
// the realm to a single instance.

pub fn pushGsRequest(gsid: u32, packet: []const u8, ttl_s: u32) bool {
    return redis.pushGsRequest(gsid, packet, ttl_s);
}

pub fn takeGsReply(seq: u32, out: []u8) ?usize {
    return redis.takeGsReply(seq, out);
}

/// Pick the least-loaded game server with room and reserve a slot on it, atomically.
/// Null when every server is full, which the caller reports differently from an empty fleet.
pub fn pickAndReserveGs(exclude: []const u32) ?u32 {
    return redis.pickAndReserveGs(exclude);
}

/// The same pick, restricted to servers publishing `key=value`. Null when none of the ones that
/// match has room, which is a different answer from "the fleet is full".
pub fn pickAndReserveGsMatching(key: []const u8, value: []const u8, exclude: []const u32) ?u32 {
    return redis.pickAndReserveGsMatching(key, value, exclude);
}

/// Reserve a slot on one named server, for a caller that chose it rather than asking us to.
/// False when that server is gone or has no room — the choice still has to survive the race.
pub fn reserveGs(gsid: u32) bool {
    return redis.reserveGs(gsid);
}

pub fn dropGsRequest(gsid: u32, packet: []const u8) bool {
    return redis.dropGsRequest(gsid, packet);
}

/// Give back a slot whose create did not happen.
pub fn releaseGsSlot(gsid: u32) void {
    redis.releaseGsSlot(gsid);
}

/// How many events a realm with nothing draining them keeps, and for how long. Both are backstops:
/// in a running realm the list is empty nearly all the time.
pub const gs_event_cap: u32 = 4096;
pub const gs_event_ttl_s: u32 = 3600;

pub fn popGsEvent(out: []u8) ?usize {
    return redis.popGsEvent(out);
}

pub fn pushGsEvent(packet: []const u8) bool {
    return redis.pushGsEvent(packet, gs_event_cap, gs_event_ttl_s);
}

// save durability
//
// Redis is the mem-cache holding the live character; Postgres is the store of record. A save is
// marked dirty when redis has bytes Postgres has not seen, and the flush worker (any instance)
// walks that set. The mark carries a VERSION, which is what makes the flush safe: the flag is
// only cleared if no newer save landed while the flush was in flight.
//
// Redis-only for the same reason as the char lock: one instance's idea of "dirty" is not a
// durability mechanism.

pub fn markCharDirty(account: []const u8, charname: []const u8) ?u64 {
    return redis.markCharDirty(account, charname);
}

pub fn dirtyChars(out: [][]u8, lens: []usize) usize {
    return redis.dirtyChars(out, lens);
}

/// Which revision of a character's cached save this is — the counter the flush worker uses to tell
/// whether it flushed THIS save or an older one. Nothing to do with which ENGINE the character
/// belongs to; that is `charVersion`.
pub fn charSaveRevision(account: []const u8, charname: []const u8) u64 {
    return redis.charVersion(account, charname);
}

pub fn clearDirtyIfUnchanged(account: []const u8, charname: []const u8, ver: u64) bool {
    return redis.clearDirtyIfUnchanged(account, charname, ver);
}

// character ownership
// A character belongs to one game at a time; the lock records WHICH, so a second login can be
// refused with a reason instead of silently dropped by the game server. Redis only — a lock not
// shared enforces nothing across instances. On fs/pg `lockChar` just reports success.

/// How long a character stays claimed without a refresh. Long enough to outlive a slow join,
/// short enough that a game server lost mid-session frees its characters within a game's length.
pub const char_lock_ttl_s: u32 = 300;

/// Claim a character name for `account` across the whole realm, or report that somebody else has
/// it. Every path that brings a NEW character name into existence goes through here — create,
/// copy, import — because a name that is unique only within an account is a name that identifies
/// two different characters, and half the realm identifies a character by name alone.
pub fn claimCharName(account: []const u8, charname: []const u8) bool {
    return pg.claimCharName(account, charname);
}

/// Give a character name back, so somebody else may take it. Called after a delete.
pub fn releaseCharName(account: []const u8, charname: []const u8) void {
    pg.releaseCharName(account, charname);
}

/// Is this character in a game right now? Deleting, copying onto, or importing over one that is
/// costs the player whatever they are doing: the game server holds it in memory and will write it
/// back on its next save, which either resurrects what was deleted or — if the name was reused in
/// between — lands an old session's bytes on a brand-new character.
pub fn charInUse(account: []const u8, charname: []const u8) bool {
    var buf: [64]u8 = undefined;
    return charLockOwner(account, charname, &buf) != null;
}

/// How long a join's claim holds a character before the game server has confirmed the player is
/// in. Long enough for a slow load, short enough that a join whose client never arrived does not
/// keep the character from its next one.
pub const seat_pending_s: u32 = 60;

/// How long a seat may go unreported by a game server that reports its players before the realm
/// stops carrying it. Longer than the server holds a leave notice back for the player's last save
/// (150 s), so a leave that is merely waiting is never overtaken.
pub const seat_unreported_s: u32 = 240;

/// Take a character for a join. The claim is short until the game server confirms the player is in
/// (`confirmGameChar`) — see `seat_pending_s`.
pub fn lockChar(account: []const u8, charname: []const u8, owner: []const u8) bool {
    return redis.lockChar(account, charname, owner, seat_pending_s);
}

/// A client asking again for the game it already has an unconfirmed seat in.
pub fn retakePendingChar(gameid: u32, account: []const u8, charname: []const u8) bool {
    var ob: [32]u8 = undefined;
    return redis.retakePendingChar(gameid, account, charname, gameOwnerId(&ob, gameid), seat_pending_s);
}

pub fn refreshCharLock(account: []const u8, charname: []const u8, owner: []const u8) bool {
    return redis.refreshCharLock(account, charname, owner, char_lock_ttl_s);
}

pub fn unlockChar(account: []const u8, charname: []const u8, owner: []const u8) bool {
    return redis.unlockChar(account, charname, owner);
}

/// How long an unfinished create may hold a name. A backstop for a create that dies in flight,
/// comfortably longer than the server's own reply timeout.
pub const game_name_ttl_s: u32 = 30;

/// Claim a game name before dispatching the create, so two clients racing on one name resolve
/// here — where the loser can still be told — instead of at the game server, after which it has
/// nothing to join.
pub fn reserveGameName(name: []const u8) bool {
    return redis.reserveGameName(name, game_name_ttl_s);
}

/// Whether a create is holding this name right now.
pub fn gameNameReserved(name: []const u8) bool {
    return redis.gameNameReserved(name);
}

pub fn releaseGameName(name: []const u8) void {
    redis.releaseGameName(name);
}

/// The owner id a game uses for the characters it holds. Stable across instances, because any
/// realmd may be the one that closes the game.
pub fn gameOwnerId(buf: []u8, gameid: u32) []const u8 {
    return std.mem.print(buf, "game:{d}", .{gameid}) catch buf[0..0];
}

pub fn addGameChar(gameid: u32, account: []const u8, charname: []const u8, max: u32) redis.SeatResult {
    return redis.addGameChar(gameid, account, charname, max);
}

/// One pass over a live game's seats: renew the confirmed ones, drop the ones that never arrived
/// and, for a server that reports presence, the ones it stopped reporting. The realm calls this on
/// a timer for every game still in the index — see `fleet.renewCharLeases`.
pub fn sweepGameSeats(gameid: u32) redis.SeatSweep {
    var ob: [32]u8 = undefined;
    return redis.sweepGameSeats(gameid, gameOwnerId(&ob, gameid), char_lock_ttl_s, seat_pending_s * 1000, seat_unreported_s * 1000);
}

/// The game server says this player is in the game. `account` is empty when it could not say.
pub fn confirmGameChar(gameid: u32, account: []const u8, charname: []const u8, present: bool) usize {
    var ob: [32]u8 = undefined;
    return redis.confirmGameChar(gameid, account, charname, gameOwnerId(&ob, gameid), char_lock_ttl_s, present);
}

/// Free the characters held by games the realm no longer lists (a game server that restarted or was
/// reaped never closes them), leaving every live game's locks alone.
pub fn releaseOrphanCharLocks() usize {
    return redis.releaseOrphanCharLocks();
}

pub fn releaseGameChars(gameid: u32) usize {
    var ob: [32]u8 = undefined;
    const owner = gameOwnerId(&ob, gameid);
    return redis.releaseGameChars(gameid, owner);
}

/// Release the seat this game holds for exactly this character. Preferred over the by-name form
/// wherever the game server told us the account — it cannot pick the wrong player.
pub fn releaseGameCharExact(gameid: u32, account: []const u8, charname: []const u8) bool {
    var buf: [32]u8 = undefined;
    return redis.releaseGameCharExact(gameid, account, charname, gameOwnerId(&buf, gameid));
}

pub fn releaseGameCharByName(gameid: u32, charname: []const u8) bool {
    var ob: [32]u8 = undefined;
    const owner = gameOwnerId(&ob, gameid);
    return redis.releaseGameCharByName(gameid, charname, owner);
}

/// Which game holds this character, or null if it is free.
pub fn charLockOwner(account: []const u8, charname: []const u8, out: []u8) ?[]const u8 {
    return redis.charLockOwner(account, charname, out);
}

// the game-server fleet (ephemeral, shared)
// Redis only: the point is an instance without a server's control connection can still see it.
// fs/pg report an empty fleet and callers fall back to their own in-process registry.

pub const GsRec = types.GsRec;

/// How long a published game server survives without a refresh. Comfortably longer than the
/// control link's own liveness traffic, so a healthy server never blinks out, and short enough
/// that one lost with its realmd disappears within a game's lifetime.
pub const gs_ttl_s: u32 = 90;

pub fn registerGs(rec: GsRec) bool {
    return redis.registerGs(rec, gs_ttl_s);
}

pub fn removeGs(gsid: u32) void {
    redis.removeGs(gsid);
}

/// The fleet as the whole realm sees it. 0 means "nothing shared" — not "no servers".
pub fn snapshotGs(out: []GsRec) usize {
    return redis.snapshotGs(out);
}

/// Process-local fallback counter for the backends that cannot mint across instances.
var local_token_ctr = std.atomic.Value(u16).init(1);

/// Next game token, unique across the whole realm.
///
/// The token identifies a route the gateway will resolve, so two instances handing out the same
/// number splices the second client into the first one's game. INCR is atomic across instances,
/// which is the only reason this can be answered at all; the process-local counter is a fallback
/// for a redis that is briefly away, and is single-instance by nature.
pub fn mintToken() u16 {
    if (redis.mintToken()) |t| return t;
    // Wrap at u16, skipping 0 — the engine and the game list both read 0 as "no game".
    const n = local_token_ctr.fetchAdd(1, .monotonic);
    return if (n == 0) 1 else n;
}

pub fn recordTokenRoute(token: u16, gs_ip: [4]u8, gs_port: u16, real_gameid: u32, ttl_s: u32) bool {
    return redis.recordTokenRoute(token, gs_ip, gs_port, real_gameid, ttl_s);
}

pub fn lookupTokenRoute(token: u16) ?TokenRoute {
    return redis.lookupTokenRoute(token);
}

// health

/// Ready only if both stores answer. Neither is optional: without redis nothing coordinates, and
/// without Postgres nothing is kept.
pub fn healthy() bool {
    return redis.healthy() and pg.healthy();
}

// chat (cross-instance)
//
// The room is shared; the sockets are not. An instance keeps its own members and publishes them
// here, and anything that has to reach someone else's member goes to that instance's inbox.

/// How long a published chat member survives without a refresh. Long enough that a healthy
/// instance never blinks its users out of the room, short enough that one that died takes them
/// with it before anyone tries to whisper a ghost.
pub const chat_member_ttl_s: u32 = 90;
/// A chat line nobody collected is worthless shortly afterwards, and an inbox for an instance
/// that has gone must not grow without bound.
pub const chat_inbox_ttl_s: u32 = 60;

pub fn chatPutMember(channel: []const u8, name: []const u8, rec: []const u8) bool {
    return redis.chatPutMember(channel, name, rec, chat_member_ttl_s);
}

pub fn chatPutIndex(name: []const u8, rec: []const u8) bool {
    return redis.chatPutIndex(name, rec, chat_member_ttl_s);
}

pub fn chatDelMember(channel: []const u8, name: []const u8, drop_index: bool) void {
    redis.chatDelMember(channel, name, drop_index);
}

pub fn chatRoster(channel: []const u8, ctx: anytype, cb: *const fn (@TypeOf(ctx), []const u8, []const u8) void) usize {
    return redis.chatRoster(channel, ctx, cb);
}

pub fn chatChannelSize(channel: []const u8) usize {
    return redis.chatChannelSize(channel);
}

pub fn chatFindMember(name: []const u8, out: []u8) ?usize {
    return redis.chatFindMember(name, out);
}

pub fn chatPush(instance: u32, packet: []const u8) bool {
    return redis.chatPush(instance, packet, chat_inbox_ttl_s);
}

pub fn chatPop(instance: u32, out: []u8) ?usize {
    return redis.chatPop(instance, out);
}

// who is logged on (cross-instance); see online.zig

/// How long a published logged-on list survives without a refresh — the chat roster's lifetime,
/// because the same loop refreshes both.
pub const online_ttl_s: u32 = chat_member_ttl_s;

pub fn onlinePut(instance: u32, field: []const u8, rec: []const u8) bool {
    return redis.onlinePut(instance, field, rec, online_ttl_s);
}

pub fn onlineDel(instance: u32, field: []const u8) void {
    redis.onlineDel(instance, field);
}

pub fn onlineReplace(instance: u32, fields: []const []const u8, recs: []const []const u8) bool {
    return redis.onlineReplace(instance, fields, recs, online_ttl_s);
}

pub fn onlineAll(ctx: anytype, cb: *const fn (@TypeOf(ctx), []const u8) void) usize {
    return redis.onlineAll(ctx, cb);
}

fn setName(n: *Name, v: []const u8) void {
    @memcpy(n.buf[0..v.len], v);
    n.len = @intCast(v.len);
}

test "mergeOldestFirst puts unflushed characters last, in name order" {
    var names: [5]Name = @splat(.{});
    setName(&names[0], "Old");
    setName(&names[1], "Older");
    var cached: [3]Name = .{ .{}, .{}, .{} };
    setName(&cached[0], "zed");
    setName(&cached[1], "OLD");
    setName(&cached[2], "Amy");
    const n = mergeOldestFirst(&names, 2, &cached);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("Old", names[0].slice());
    try std.testing.expectEqualStrings("Older", names[1].slice());
    try std.testing.expectEqualStrings("Amy", names[2].slice());
    try std.testing.expectEqualStrings("zed", names[3].slice());
}

test "mergeOldestFirst drops the newest when the list is full" {
    var names: [2]Name = @splat(.{});
    setName(&names[0], "A");
    setName(&names[1], "B");
    var cached: [1]Name = .{.{}};
    setName(&cached[0], "New");
    const n = mergeOldestFirst(&names, 2, &cached);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("A", names[0].slice());
    try std.testing.expectEqualStrings("B", names[1].slice());
}

test "a ban is in force until it ends, and a zero end never comes" {
    try std.testing.expect(!banActive(null, 1000));
    try std.testing.expect(banActive(0, 1000));
    try std.testing.expect(banActive(1001, 1000));
    try std.testing.expect(!banActive(1000, 1000));
    try std.testing.expect(!banActive(5, 1000));
}
