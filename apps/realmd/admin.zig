//! HTTP admin API on the same listener as health probes (health.zig routes /admin/* here). JSON,
//! bearer-token gated via REALMD_ADMIN_TOKEN — EMPTY disables the whole API (403), off by default
//! so a misconfigured deploy never exposes it. JSON is hand-rolled (tiny payloads, no std.json).
//!
//!   GET  /admin/status       counts + which instance/backends
//!   GET  /admin/gameservers  the registered GS fleet
//!   GET  /admin/games        active games (in-memory, or shared store when shared)
//!   GET  /admin/accounts     account names (filesystem)
//!   POST /admin/accounts     {"name","password"} -> create account
//!   POST /admin/games/close  {"name"} (or ?name=) -> expire a game
//!   POST /admin/chars/copy   {"src_account","src_char","dst_char"[,"dst_account"]} -> clone char
//!   POST /admin/chars/import {"account","char","d2s":"<base64>"[,"ladder","hardcore","expansion"]}
//!                            -> put a save on an account; unset modes follow the account's newest
//!                               character of the same expansion type, never the uploaded save
//!   POST /admin/chars/set-ladder {"account","char","ladder":bool[,"force":true]} -> flip ladder
//!   GET  /admin/online       who is logged on, on every instance (account, character, channel, game)
//!   POST /admin/kick         {"account"} -> close every realm connection it holds, on any instance
//!   POST /admin/ban          {"account"[,"reason","minutes"]} -> refuse its logons, and kick it
//!   POST /admin/unban        {"account"}
//!   POST /admin/accounts/chat-op {"name","chat_op":bool} -> the operator badge in chat
//!   GET  /admin/motd         {"motd","channel_motd"}
//!   POST /admin/motd         {["motd"][,"channel_motd"]} -> change either, live, on every instance
//!   POST /admin/announce     {"text"} -> one server-wide line to everyone in chat or in a game
//!
//! This listener is only reachable inside the cluster (ClusterIP, no ingress) and every call needs
//! the admin token; nothing a player or a Discord command can reach calls into it.
const std = @import("std");
const net = @import("realm_infra").net;
const fleet = @import("fleet.zig");
const state = @import("state.zig");
const store = @import("store.zig");
const xsha1 = @import("libd2").bnet.xsha1;
const log = @import("realm_infra").log;
const d2s = @import("d2s.zig");
const online = @import("online.zig");
const chat = @import("chat.zig");
const motd = @import("motd.zig");
const bncs = @import("bncs.zig");

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const b64 = std.base64.url_safe_no_pad;
extern "c" fn time(t: ?*c_long) c_long;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
extern "c" fn close(fd: c_int) c_int;

// Set by main(), mirroring how health.require_gs is wired — admin reflects config
// without importing config.zig (keeps the listener config-free).
pub var token: []const u8 = "";
pub var instance: []const u8 = "realmd-0";
pub var durable: []const u8 = "fs";
pub var ephemeral: []const u8 = "fs";
/// Comma-separated realm-account names allowed into the web UI (REALMD_ADMINS).
pub var admins: []const u8 = "";
/// Request header trusted as an authenticated username for SSO (forward-auth proxy).
/// Empty = SSO off. The value must still be in `admins`.
pub var trusted_header: []const u8 = "";

/// How long a web-UI session cookie is valid (seconds).
const session_ttl_s: i64 = 12 * 60 * 60;

// HMAC key signing session cookies. Set by initSigning(): the configured secret
// (stable across restarts/instances) or a per-process random key.
var key_buf: [64]u8 = undefined;
var sign_key: []const u8 = "";

/// Fill `out` with cryptographic randomness from /dev/urandom; on failure fall back
/// to a time-seeded PRNG (the fallback key is per-process anyway).
fn fillRandom(out: []u8) void {
    const fd = open("/dev/urandom", 0, @as(c_int, 0)); // O_RDONLY
    if (fd >= 0) {
        defer _ = close(fd);
        var off: usize = 0;
        while (off < out.len) {
            const r = read(fd, out.ptr + off, out.len - off);
            if (r <= 0) break;
            off += @intCast(r);
        }
        if (off == out.len) return;
    }
    var s: u64 = @bitCast(@as(i64, time(null)));
    for (out) |*b| {
        s = s *% 6364136223846793005 +% 1442695040888963407;
        b.* = @truncate(s >> 33);
    }
}

/// Wire the cookie-signing key. Call once from main(). Empty secret → random key.
pub fn initSigning(secret: []const u8) void {
    if (secret.len > 0) {
        const n = @min(secret.len, key_buf.len);
        @memcpy(key_buf[0..n], secret[0..n]);
        sign_key = key_buf[0..n];
    } else {
        fillRandom(key_buf[0..32]);
        sign_key = key_buf[0..32];
    }
}

/// Set by main() at startup (and on runtime promote) when ≥1 account carries the DB
/// admin flag — so account login stays available across restarts without env config.
pub var any_db_admin: bool = false;

/// The admin API is enabled if any auth path can grant access: bearer token (scripts /
/// break-glass), env allowlist, SSO (trusted header), or a stored DB admin account.
fn enabled() bool {
    return token.len > 0 or admins.len > 0 or trusted_header.len > 0 or any_db_admin;
}

/// Whether `name` may admin: the DB admin flag is the source of truth; the
/// REALMD_ADMINS env list is an OR'd-in static override (lockout escape hatch, and
/// the way an SSO user with no realm account is allowed in).
fn isAdmin(name: []const u8) bool {
    if (name.len == 0) return false;
    if (store.accountIsAdmin(name)) return true;
    return envAdmin(name);
}

/// Case-insensitive membership of `name` in the comma-separated `admins` env allowlist.
fn envAdmin(name: []const u8) bool {
    if (admins.len == 0) return false;
    var it = std.mem.tokenizeScalar(u8, admins, ',');
    while (it.next()) |a| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, a, " "), name)) return true;
    }
    return false;
}

fn ctEq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var d: u8 = 0;
    for (a, b) |x, y| d |= x ^ y;
    return d == 0;
}

/// Mint a signed session cookie value for `name`: b64(name|exp).b64(hmac). Stateless
/// (no server-side session table) so it works unchanged across instances given a
/// shared REALMD_ADMIN_SECRET.
fn mintSession(name: []const u8, out: []u8) ?[]const u8 {
    var pbuf: [128]u8 = undefined;
    const payload = std.mem.print(&pbuf, "{s}|{d}", .{ name, time(null) + session_ttl_s }) catch return null;
    var mac: [32]u8 = undefined;
    HmacSha256.create(&mac, payload, sign_key);
    var w: usize = 0;
    const e1 = b64.Encoder.encode(out[w..], payload);
    w += e1.len;
    if (w >= out.len) return null;
    out[w] = '.';
    w += 1;
    const e2 = b64.Encoder.encode(out[w..], &mac);
    w += e2.len;
    return out[0..w];
}

/// Verify a session cookie; on success copy the account name into `name_out` and
/// return it. Rejects bad signatures and expired cookies.
fn verifySession(tok: []const u8, name_out: []u8) ?[]const u8 {
    const dot = std.mem.indexOfScalar(u8, tok, '.') orelse return null;
    const p_b64 = tok[0..dot];
    const s_b64 = tok[dot + 1 ..];
    var pbuf: [128]u8 = undefined;
    const plen = b64.Decoder.calcSizeForSlice(p_b64) catch return null;
    if (plen == 0 or plen > pbuf.len) return null;
    b64.Decoder.decode(pbuf[0..plen], p_b64) catch return null;
    const payload = pbuf[0..plen];
    var sbuf: [32]u8 = undefined;
    const slen = b64.Decoder.calcSizeForSlice(s_b64) catch return null;
    if (slen != 32) return null;
    b64.Decoder.decode(sbuf[0..32], s_b64) catch return null;
    var mac: [32]u8 = undefined;
    HmacSha256.create(&mac, payload, sign_key);
    if (!ctEq(&mac, &sbuf)) return null;
    const bar = std.mem.lastIndexOfScalar(u8, payload, '|') orelse return null;
    const exp = std.fmt.parseInt(i64, payload[bar + 1 ..], 10) catch return null;
    if (time(null) >= exp) return null;
    const nm = payload[0..bar];
    const n = @min(nm.len, name_out.len);
    @memcpy(name_out[0..n], nm[0..n]);
    return name_out[0..n];
}

const Status = struct { code: u16, text: []const u8 };
const ok: Status = .{ .code = 200, .text = "200 OK" };
const bad_request: Status = .{ .code = 400, .text = "400 Bad Request" };
const unauthorized: Status = .{ .code = 401, .text = "401 Unauthorized" };
const forbidden: Status = .{ .code = 403, .text = "403 Forbidden" };
const not_found: Status = .{ .code = 404, .text = "404 Not Found" };
const method_not_allowed: Status = .{ .code = 405, .text = "405 Method Not Allowed" };
const conflict: Status = .{ .code = 409, .text = "409 Conflict" };

fn respond(fd: net.Socket, st: Status, body: []const u8) void {
    respondCookie(fd, st, body, "");
}

/// Like respond(), but also emits a Set-Cookie header when `set_cookie` is non-empty.
fn respondCookie(fd: net.Socket, st: Status, body: []const u8, set_cookie: []const u8) void {
    var hdr: [512]u8 = undefined;
    const h = if (set_cookie.len > 0)
        std.mem.print(&hdr, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nSet-Cookie: {s}\r\nConnection: close\r\n\r\n", .{ st.text, body.len, set_cookie }) catch return
    else
        std.mem.print(&hdr, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ st.text, body.len }) catch return;
    _ = net.writeAll(fd, h);
    if (body.len > 0) _ = net.writeAll(fd, body);
}

/// Value of the case-insensitive `hname` header in the raw request bytes; trims
/// surrounding whitespace. Null if absent.
fn headerValue(req: []const u8, hname: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, req, "\r\n");
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], hname)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

/// Value of cookie `name` from the request's `Cookie:` header, or null.
fn cookieValue(req: []const u8, name: []const u8) ?[]const u8 {
    const cookies = headerValue(req, "cookie") orelse return null;
    var it = std.mem.splitScalar(u8, cookies, ';');
    while (it.next()) |pair| {
        const p = std.mem.trim(u8, pair, " \t");
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        if (std.mem.eql(u8, p[0..eq], name)) return p[eq + 1 ..];
    }
    return null;
}

/// True if the request carries `Authorization: Bearer <token>` matching `token`.
fn bearerMatches(req: []const u8) bool {
    if (token.len == 0) return false;
    const hv = headerValue(req, "authorization") orelse return false;
    const prefix = "Bearer ";
    if (hv.len <= prefix.len) return false;
    if (!std.ascii.eqlIgnoreCase(hv[0..prefix.len], prefix)) return false;
    return ctEq(hv[prefix.len..], token);
}

const Auth = struct { name: []const u8, via: []const u8 };

/// Resolve the caller's identity, or null if unauthenticated. Precedence: SSO
/// (trusted header) → session cookie → bearer token. `name_out` backs the returned
/// name slice (so the result stays valid after return). SSO/session identities must
/// be in the `admins` allowlist; the bearer token is the unnamed break-glass path.
fn identify(req: []const u8, name_out: []u8) ?Auth {
    if (trusted_header.len > 0) {
        if (headerValue(req, trusted_header)) |u| {
            if (isAdmin(u)) {
                const n = @min(u.len, name_out.len);
                @memcpy(name_out[0..n], u[0..n]);
                return .{ .name = name_out[0..n], .via = "sso" };
            }
        }
    }
    if (cookieValue(req, "realmd_admin")) |tok| {
        if (verifySession(tok, name_out)) |nm| {
            if (isAdmin(nm)) return .{ .name = nm, .via = "session" };
        }
    }
    if (bearerMatches(req)) return .{ .name = "token", .via = "token" };
    return null;
}

/// The request body is whatever follows the blank line (\r\n\r\n).
fn bodyOf(req: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return "";
    return req[sep + 4 ..];
}

/// Extract the string value of `"key": "value"` from a tiny flat JSON object.
/// No escape handling — inputs are simple test values. Null if the key is missing.
fn jsonStr(body: []const u8, key: []const u8) ?[]const u8 {
    var kbuf: [64]u8 = undefined;
    if (key.len + 2 > kbuf.len) return null;
    kbuf[0] = '"';
    @memcpy(kbuf[1 .. 1 + key.len], key);
    kbuf[1 + key.len] = '"';
    const needle = kbuf[0 .. key.len + 2];
    const ki = std.mem.indexOf(u8, body, needle) orelse return null;
    var i = ki + needle.len;
    // skip past ':' and the opening quote
    const colon = std.mem.indexOfScalarPos(u8, body, i, ':') orelse return null;
    i = colon + 1;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t')) i += 1;
    if (i >= body.len or body[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < body.len and body[i] != '"') i += 1;
    if (i >= body.len) return null;
    return body[start..i];
}

/// `?name=x` style query value, or null.
fn queryParam(path: []const u8, key: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, path, '?') orelse return null;
    var it = std.mem.splitScalar(u8, path[q + 1 ..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

fn pathOnly(path: []const u8) []const u8 {
    const q = std.mem.indexOfScalar(u8, path, '?') orelse return path;
    return path[0..q];
}

/// Entry point from health.zig for any /admin/* request. `req` is the full raw
/// request buffer (request line + headers + body); `method` and `path` are parsed.
pub fn handle(fd: net.Socket, method: []const u8, path: []const u8, req: []const u8) void {
    if (!enabled()) return respond(fd, forbidden, "{\"error\":\"admin disabled\"}");

    const p = pathOnly(path);
    const is_get = std.mem.eql(u8, method, "GET");
    const is_post = std.mem.eql(u8, method, "POST");

    // Pre-auth endpoints: login establishes a session; logout clears it.
    if (std.mem.eql(u8, p, "/admin/login")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return login(fd, req);
    }
    if (std.mem.eql(u8, p, "/admin/logout")) {
        // Idempotent: always clear the cookie.
        return respondCookie(fd, ok, "{\"ok\":true}", "realmd_admin=; HttpOnly; Path=/; SameSite=Strict; Max-Age=0");
    }

    var name_buf: [33]u8 = undefined;
    const auth = identify(req, &name_buf);

    // /admin/me reports the current identity (the UI uses it to skip the login form,
    // e.g. when SSO already authenticated upstream). 401 when not logged in.
    if (std.mem.eql(u8, p, "/admin/me")) {
        const a = auth orelse return respond(fd, unauthorized, "{\"error\":\"unauthorized\"}");
        var b: [128]u8 = undefined;
        return respond(fd, ok, std.mem.print(&b, "{{\"name\":\"{s}\",\"via\":\"{s}\"}}", .{ a.name, a.via }) catch "{}");
    }

    if (auth == null) return respond(fd, unauthorized, "{\"error\":\"unauthorized\"}");

    if (std.mem.eql(u8, p, "/admin/status")) {
        if (!is_get) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return status(fd);
    } else if (std.mem.eql(u8, p, "/admin/gameservers")) {
        if (!is_get) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return gameservers(fd);
    } else if (std.mem.eql(u8, p, "/admin/games")) {
        if (!is_get) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return games(fd);
    } else if (std.mem.eql(u8, p, "/admin/games/close")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return closeGame(fd, path, req);
    } else if (std.mem.eql(u8, p, "/admin/accounts")) {
        if (is_get) return accountsList(fd);
        if (is_post) return accountsCreate(fd, req);
        return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
    } else if (std.mem.eql(u8, p, "/admin/accounts/delete")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return accountsDelete(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/accounts/password")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return setPasswordEndpoint(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/accounts/admin")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return setAdminEndpoint(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/chars/delete")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return charsDelete(fd, req);
    } else if (std.mem.eql(u8, p, "/admin/chars/import")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return charsImport(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/chars/set-ladder")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return charsSetLadder(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/chars/copy")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return charsCopy(fd, req);
    } else if (std.mem.eql(u8, p, "/admin/online")) {
        if (!is_get) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return onlineList(fd);
    } else if (std.mem.eql(u8, p, "/admin/kick")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return kick(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/ban")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return ban(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/unban")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return unban(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/accounts/chat-op")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return setChatOpEndpoint(fd, req, auth.?.name);
    } else if (std.mem.eql(u8, p, "/admin/motd")) {
        if (is_get) return motdGet(fd);
        if (is_post) return motdSet(fd, req, auth.?.name);
        return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
    } else if (std.mem.eql(u8, p, "/admin/announce")) {
        if (!is_post) return respond(fd, method_not_allowed, "{\"error\":\"method not allowed\"}");
        return announce(fd, req, auth.?.name);
    }
    return respond(fd, not_found, "{\"error\":\"not found\"}");
}

const server_error: Status = .{ .code = 500, .text = "500 Internal Server Error" };

// POST /admin/login {"name","password"} — authenticate a realm account that is in the
// `admins` allowlist, by its stored password hash (xsha1 of the lowercased password,
// matching account creation). On success sets an HMAC-signed session cookie.
fn login(fd: net.Socket, req: []const u8) void {
    const body = bodyOf(req);
    const name = jsonStr(body, "name") orelse return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    const password = jsonStr(body, "password") orelse return respond(fd, bad_request, "{\"error\":\"missing password\"}");
    const invalid = "{\"error\":\"invalid credentials\"}";
    if (!isAdmin(name)) return respond(fd, unauthorized, invalid);
    var stored: [20]u8 = undefined;
    const has = store.accountPwHash(name, &stored) orelse return respond(fd, unauthorized, invalid);
    if (!has) return respond(fd, unauthorized, invalid); // password-less account can't admin-login
    const got = xsha1.passwordHash(password);
    if (!ctEq(&got, &stored)) return respond(fd, unauthorized, invalid);

    var tokbuf: [256]u8 = undefined;
    const sess = mintSession(name, &tokbuf) orelse return respond(fd, server_error, "{\"error\":\"sign failed\"}");
    var cbuf: [384]u8 = undefined;
    const cookie = std.mem.print(&cbuf, "realmd_admin={s}; HttpOnly; Path=/; SameSite=Strict; Max-Age={d}", .{ sess, session_ttl_s }) catch return respond(fd, server_error, "{\"error\":\"cookie\"}");
    var nb: [128]u8 = undefined;
    respondCookie(fd, ok, std.mem.print(&nb, "{{\"name\":\"{s}\",\"via\":\"session\"}}", .{name}) catch "{}", cookie);
}

fn status(fd: net.Socket) void {
    var buf: [512]u8 = undefined;
    const body = std.mem.print(&buf, "{{\"sessions\":{d},\"games\":{d},\"gameservers\":{d},\"instance\":\"{s}\",\"durable\":\"{s}\",\"ephemeral\":\"{s}\"}}", .{
        state.global.sessionCount(),
        countGames(),
        fleet.registeredCount(),
        instance,
        durable,
        ephemeral,
    }) catch return respond(fd, ok, "{}");
    respond(fd, ok, body);
}

fn countGames() usize {
    var gbuf: [512]state.GameInfo = undefined;
    return state.snapshotGames(&gbuf);
}

fn gameservers(fd: net.Socket) void {
    var gs: [fleetMax]fleet.GsInfo = undefined;
    const n = fleet.snapshot(&gs);
    var buf: [4096]u8 = undefined;
    var w: usize = 0;
    buf[w] = '[';
    w += 1;
    for (gs[0..n], 0..) |g, i| {
        const seg = std.mem.print(buf[w..], "{s}{{\"gsid\":\"0x{x}\",\"addr\":\"{d}.{d}.{d}.{d}:{d}\",\"maxgame\":{d},\"live_games\":{d}}}", .{
            if (i == 0) "" else ",",
            g.gsid,
            g.ip[0],
            g.ip[1],
            g.ip[2],
            g.ip[3],
            g.port,
            g.maxgame,
            g.live,
        }) catch break;
        w += seg.len;
    }
    if (w < buf.len) {
        buf[w] = ']';
        w += 1;
    }
    respond(fd, ok, buf[0..w]);
}

const fleetMax = 64;

/// JSON booleans: the format string needs a string, not a Zig bool.
fn boolJson(v: bool) []const u8 {
    return if (v) "true" else "false";
}

fn games(fd: net.Socket) void {
    var gms: [512]state.GameInfo = undefined;
    const n = state.snapshotGames(&gms);
    var buf: [8192]u8 = undefined;
    var w: usize = 0;
    buf[w] = '[';
    w += 1;
    for (gms[0..n], 0..) |g, i| {
        // Everything an operator would want to know about a live game and, until now, had
        // no way to see: how full it is, what the creator called it, and which kind of
        // game it is — the same status bits a joining character has to match.
        const seg = std.mem.print(
            buf[w..],
            "{s}{{\"name\":\"{s}\",\"gameid\":{d},\"gsid\":\"0x{x}\",\"ip\":\"{d}.{d}.{d}.{d}:{d}\"," ++
                "\"players\":{d},\"description\":\"{s}\",\"expansion\":{s},\"hardcore\":{s},\"ladder\":{s}}}",
            .{
                if (i == 0) "" else ",",
                g.name_slice(),
                g.gameid,
                g.gsid,
                g.ip[0],
                g.ip[1],
                g.ip[2],
                g.ip[3],
                g.port,
                g.players,
                g.desc(),
                boolJson(g.status & 0x20 != 0),
                boolJson(g.status & 0x04 != 0),
                boolJson(g.status & 0x40 != 0),
            },
        ) catch break;
        w += seg.len;
    }
    if (w < buf.len) {
        buf[w] = ']';
        w += 1;
    }
    respond(fd, ok, buf[0..w]);
}

fn accountsList(fd: net.Socket) void {
    var names: [256][32]u8 = undefined;
    const n = store.listAccounts(&names);
    var buf: [65536]u8 = undefined;
    var w: usize = 0;
    const head = "{\"accounts\":[";
    @memcpy(buf[0..head.len], head);
    w = head.len;
    const now: i64 = time(null);
    for (names[0..n], 0..) |nm, i| {
        const name = std.mem.sliceTo(&nm, 0);
        var rb: [128]u8 = undefined;
        var rl: usize = 0;
        const f = store.accountFlags(name, &rb, &rl) orelse store.AccountFlags{};
        var eb: [256]u8 = undefined;
        // `ban_until`: null when not banned, 0 for a ban without an end, else when it lifts. A lapsed
        // ban still lists (with banned false) so the page can say who was banned and why.
        var ub: [24]u8 = undefined;
        const until = if (f.ban_until) |u| (std.mem.print(&ub, "{d}", .{u}) catch "null") else "null";
        const seg = std.mem.print(buf[w..], "{s}{{\"name\":\"{s}\",\"admin\":{},\"chat_op\":{},\"password\":{},\"banned\":{},\"ban_until\":{s},\"ban_reason\":\"{s}\"}}", .{
            if (i == 0) "" else ",",
            name,
            f.admin,
            f.chat_op,
            f.password,
            store.banActive(f.ban_until, now),
            until,
            jsonEscape(&eb, rb[0..rl]),
        }) catch break;
        w += seg.len;
    }
    const tail = "]}";
    if (w + tail.len <= buf.len) {
        @memcpy(buf[w..][0..tail.len], tail);
        w += tail.len;
    }
    respond(fd, ok, buf[0..w]);
}

// POST /admin/chars/copy {"src_account","src_char","dst_char"[,"dst_account"]} — clone a
// character to a new name. dst_account defaults to src_account (clone within the account).
// The .d2s name + checksum are rewritten so the client accepts the copy.
fn charsCopy(fd: net.Socket, req: []const u8) void {
    const body = bodyOf(req);
    const src_account = jsonStr(body, "src_account") orelse return respond(fd, bad_request, "{\"error\":\"missing src_account\"}");
    const src_char = jsonStr(body, "src_char") orelse return respond(fd, bad_request, "{\"error\":\"missing src_char\"}");
    const dst_char = jsonStr(body, "dst_char") orelse return respond(fd, bad_request, "{\"error\":\"missing dst_char\"}");
    const dst_account = jsonStr(body, "dst_account") orelse src_account;
    if (store.copyChar(src_account, src_char, dst_account, dst_char)) {
        respond(fd, ok, "{\"copied\":true}");
    } else {
        respond(fd, conflict, "{\"error\":\"copy failed (missing source, invalid name, or destination exists)\"}");
    }
}

// POST /admin/chars/import {"account","char","d2s":"<base64>"[,"ladder":bool,"hardcore":bool,"expansion":bool]}
// — put a save file on an account.
//
// Base64 because this is a JSON API and a .d2s is binary; standard alphabet with padding, which is
// what every tool that will produce one emits. The realm rewrites the name and repairs the checksum
// on the way in, so a save exported under one name lands correctly under another.
//
// The mode is the caller's to state, not the file's. A ladder or hardcore bit that arrives inside
// an uploaded save would decide which stash the character sees and which games it can join, so the
// bits the caller leaves out come from the account's most recently played character of the same
// expansion type (softcore non-ladder if there is none) and the file's own bits are discarded.
// `expansion` defaults to the save's; true upgrades a classic save, false on a Lord of Destruction
// save is refused because nothing can undo that.
fn charsImport(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const account = jsonStr(body, "account") orelse return respond(fd, bad_request, "{\"error\":\"missing account\"}");
    const char = jsonStr(body, "char") orelse return respond(fd, bad_request, "{\"error\":\"missing char\"}");
    const encoded = jsonStr(body, "d2s") orelse return respond(fd, bad_request, "{\"error\":\"missing d2s\"}");

    var raw: [store.max_d2s]u8 = undefined;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(encoded) catch return respond(fd, bad_request, "{\"error\":\"d2s is not base64\"}");
    if (n > raw.len) return respond(fd, bad_request, "{\"error\":\"d2s too large\"}");
    dec.decode(raw[0..n], encoded) catch return respond(fd, bad_request, "{\"error\":\"d2s is not base64\"}");

    const st = d2s.status(raw[0..n]) orelse return respond(fd, conflict, "{\"error\":\"import failed (bad save, invalid name, or character exists)\"}");
    var expansion = st & d2s.status_expansion != 0;
    if (jsonOptBool(body, "expansion")) |want| {
        if (!want and expansion) return respond(fd, bad_request, "{\"error\":\"cannot import an expansion save as classic\"}");
        if (want and !expansion) {
            d2s.setStatus(raw[0..n], st | d2s.status_expansion);
            expansion = true;
        }
    }
    const want_ladder = jsonOptBool(body, "ladder");
    const want_hardcore = jsonOptBool(body, "hardcore");
    var mode: u8 = store.accountDefaultMode(account, expansion) orelse 0;
    if (want_ladder) |l| mode = if (l) mode | d2s.status_ladder else mode & ~d2s.status_ladder;
    if (want_hardcore) |h| mode = if (h) mode | d2s.status_hardcore else mode & ~d2s.status_hardcore;

    if (!store.importChar(account, char, raw[0..n], mode)) {
        return respond(fd, conflict, "{\"error\":\"import failed (bad save, invalid name, or character exists)\"}");
    }
    const it = d2s.items(raw[0..n]);
    log.line("admin", "chars/import by {s}: {s}/{s} expansion={} hardcore={} ladder={} (ladder {s}, hardcore {s}) items={d} digest={s}", .{
        caller,                                          account,                                           char,
        expansion,                                       mode & d2s.status_hardcore != 0,                   mode & d2s.status_ladder != 0,
        if (want_ladder != null) "given" else "default", if (want_hardcore != null) "given" else "default", it.count orelse 0,
        &it.digest,
    });
    respond(fd, ok, "{\"imported\":true}");
}

// POST /admin/chars/set-ladder {"account","char","ladder":bool[,"force":true]} — set or clear a
// character's ladder flag.
//
// Ladder is the status bit and nothing else (no season field, no column, no cache of its own), so
// this is one save through the normal path: cache, dirty mark, durable row. It is also an item
// transfer between two stash scopes, which is why it is an operator action only, why every call
// leaves an audit line with the item count and digest, and why ladder -> non-ladder is refused
// unless `force` is set. A character in a game is refused too: the game server holds it in memory
// and would write the old flags back.
fn charsSetLadder(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const account = jsonStr(body, "account") orelse return respond(fd, bad_request, "{\"error\":\"missing account\"}");
    const char = jsonStr(body, "char") orelse return respond(fd, bad_request, "{\"error\":\"missing char\"}");
    const want = jsonOptBool(body, "ladder") orelse return respond(fd, bad_request, "{\"error\":\"missing ladder (true or false)\"}");
    const force = jsonBool(body, "force");
    if (store.charInUse(account, char)) return respond(fd, conflict, "{\"error\":\"character is in a game\"}");

    var cur: [store.max_d2s]u8 = undefined;
    const n = store.getCharD2s(account, char, &cur);
    if (n == 0) return respond(fd, not_found, "{\"error\":\"no such character\"}");
    const had = (d2s.status(cur[0..n]) orelse 0) & d2s.status_ladder != 0;
    if (had and !want and !force) {
        log.line("admin", "chars/set-ladder by {s}: {s}/{s} ladder -> non-ladder REFUSED (no force)", .{ caller, account, char });
        return respond(fd, conflict, "{\"error\":\"ladder to non-ladder needs force\"}");
    }

    const st = d2s.status(cur[0..n]).?;
    const mode: u8 = (st & d2s.mode_mask & ~d2s.status_ladder) | (if (want) d2s.status_ladder else 0);
    var before: u8 = 0;
    var after: u8 = 0;
    var it: d2s.Items = undefined;
    const res = store.setCharMode(account, char, mode, &before, &after, &it);
    log.line("admin", "chars/set-ladder by {s}: {s}/{s} ladder {} -> {} status 0x{x:0>2} -> 0x{x:0>2} items={d} digest={s} result={s}", .{
        caller, account, char, had, want, before, after, it.count orelse 0, &it.digest, @tagName(res),
    });
    switch (res) {
        .changed => respond(fd, ok, "{\"changed\":true}"),
        .unchanged => respond(fd, ok, "{\"changed\":false}"),
        .no_such_char => respond(fd, not_found, "{\"error\":\"no such character\"}"),
        .failed => respond(fd, conflict, "{\"error\":\"save failed\"}"),
    }
}

// POST /admin/chars/delete {"account","char"} — remove one character. The companion to
// chars/copy: an operator who can clone a character should be able to undo it. Idempotent, so
// a repeat is not an error.
fn charsDelete(fd: net.Socket, req: []const u8) void {
    const body = bodyOf(req);
    const account = jsonStr(body, "account") orelse return respond(fd, bad_request, "{\"error\":\"missing account\"}");
    const char = jsonStr(body, "char") orelse return respond(fd, bad_request, "{\"error\":\"missing char\"}");
    // Same rule as the client's own delete: a character in a game is held in memory by the game
    // server and written back on its next save, so deleting it here loses a race rather than
    // ending a session — and if the name is reused before that save lands, the old session's bytes
    // arrive on top of a brand-new character. An operator gets told to wait, not a silent no-op.
    if (store.charInUse(account, char)) return respond(fd, conflict, "{\"error\":\"character is in a game\"}");
    if (!store.deleteCharD2s(account, char)) return respond(fd, conflict, "{\"error\":\"delete failed\"}");
    store.releaseCharName(account, char);
    respond(fd, ok, "{\"deleted\":true}");
}

/// `"key": true|false` if present, null when the key is absent or holds anything else.
fn jsonOptBool(body: []const u8, key: []const u8) ?bool {
    var kbuf: [64]u8 = undefined;
    if (key.len + 2 > kbuf.len) return null;
    kbuf[0] = '"';
    @memcpy(kbuf[1 .. 1 + key.len], key);
    kbuf[1 + key.len] = '"';
    const needle = kbuf[0 .. key.len + 2];
    const ki = std.mem.indexOf(u8, body, needle) orelse return null;
    const colon = std.mem.indexOfScalarPos(u8, body, ki + needle.len, ':') orelse return null;
    var i = colon + 1;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t')) i += 1;
    if (std.mem.startsWith(u8, body[i..], "true")) return true;
    if (std.mem.startsWith(u8, body[i..], "false")) return false;
    return null;
}

/// True if the flat JSON body has `"key": true`. Crude (no nesting), matches jsonStr.
fn jsonBool(body: []const u8, key: []const u8) bool {
    var kbuf: [64]u8 = undefined;
    if (key.len + 2 > kbuf.len) return false;
    kbuf[0] = '"';
    @memcpy(kbuf[1 .. 1 + key.len], key);
    kbuf[1 + key.len] = '"';
    const needle = kbuf[0 .. key.len + 2];
    const ki = std.mem.indexOf(u8, body, needle) orelse return false;
    const colon = std.mem.indexOfScalarPos(u8, body, ki + needle.len, ':') orelse return false;
    var i = colon + 1;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t')) i += 1;
    return std.mem.startsWith(u8, body[i..], "true");
}

fn accountsCreate(fd: net.Socket, req: []const u8) void {
    const body = bodyOf(req);
    const name = jsonStr(body, "name") orelse return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    const password = jsonStr(body, "password") orelse return respond(fd, bad_request, "{\"error\":\"missing password\"}");
    if (name.len == 0) return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    const pwhash = xsha1.passwordHash(password);
    if (!store.createAccount(name, pwhash)) return respond(fd, conflict, "{\"error\":\"exists\"}");
    if (jsonBool(body, "admin")) _ = store.setAdmin(name, true);
    respond(fd, ok, "{\"created\":true}");
}

// POST /admin/accounts/delete {"name"} — remove an account and everything under it.
// `caller` is the logged-in identity: you cannot delete the account you are using, which is the
// same lockout guard the demote path has and for the same reason.
fn accountsDelete(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const name = jsonStr(body, "name") orelse return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    if (name.len == 0) return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    if (std.ascii.eqlIgnoreCase(name, caller))
        return respond(fd, conflict, "{\"error\":\"refusing to delete yourself\"}");
    if (!store.accountExists(name)) return respond(fd, not_found, "{\"error\":\"no such account\"}");
    if (!store.deleteAccount(name)) return respond(fd, conflict, "{\"error\":\"delete failed\"}");
    respond(fd, ok, "{\"deleted\":true}");
}

// POST /admin/accounts/password {"name","password"} - set or reset an existing account's
// password. The way out for an account without one: a strict realm refuses those at logon, and
// the client's own change-password needs the old one (or an open logon, which strict refuses),
// so without this the account and its characters stay locked until somebody edits the database.
fn setPasswordEndpoint(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const name = jsonStr(body, "name") orelse return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    if (name.len == 0) return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    const password = jsonStr(body, "password") orelse return respond(fd, bad_request, "{\"error\":\"missing password\"}");
    // Empty would store the hash of "", which is a password anybody can type.
    if (password.len == 0) return respond(fd, bad_request, "{\"error\":\"empty password\"}");
    if (!store.accountExists(name)) return respond(fd, not_found, "{\"error\":\"no such account\"}");
    if (!store.setAccountPassword(name, xsha1.passwordHash(password)))
        return respond(fd, server_error, "{\"error\":\"update failed\"}");
    log.line("admin", "password set by {s}: {s}", .{ caller, name });
    respond(fd, ok, "{\"password\":true}");
}

// POST /admin/accounts/admin {"name","admin":bool} — promote/demote an account's web-UI
// admin flag. `caller` is the logged-in identity: you cannot demote yourself (lockout
// guard; an env-allowlisted admin can always undo via REALMD_ADMINS).
fn setAdminEndpoint(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const name = jsonStr(body, "name") orelse return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    const want = jsonBool(body, "admin");
    if (!want and std.ascii.eqlIgnoreCase(name, caller))
        return respond(fd, conflict, "{\"error\":\"refusing to demote yourself\"}");
    if (!store.accountExists(name)) return respond(fd, not_found, "{\"error\":\"no such account\"}");
    _ = store.setAdmin(name, want);
    if (want) any_db_admin = true; // keep the API enabled across restarts
    var b: [64]u8 = undefined;
    respond(fd, ok, std.mem.print(&b, "{{\"name\":\"{s}\",\"admin\":{}}}", .{ name, want }) catch "{}");
}

fn closeGame(fd: net.Socket, path: []const u8, req: []const u8) void {
    const body = bodyOf(req);
    const name = jsonStr(body, "name") orelse queryParam(path, "name") orelse return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    if (name.len == 0) return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    _ = state.global.closeGameByName(name);
    respond(fd, ok, "{\"closed\":true}");
}

// moderation

/// Longest ban reason kept. It is shown to the player in the logon refusal, after "Account closed: ".
const max_reason = 96;

/// GET /admin/online: everyone logged on, on every instance, one row per account. A player holds
/// more than one connection (the realm's and MCP's, and the chat link a game keeps), and an operator
/// asking who is online means people, not sockets, so connections fold into their account and the
/// row says how many there were. Character, channel and game come from the shared chat record,
/// which is current the moment a player moves; a player still on the character screen has none and
/// lists with the account alone.
fn onlineList(fd: net.Socket) void {
    const max_rows = 512;
    const Row = struct {
        account: [state.max_name + 1]u8 = undefined,
        account_len: usize = 0,
        instance: u32 = 0,
        since: i64 = 0,
        conns: u32 = 0,
        version: [state.max_version]u8 = undefined,
        version_len: usize = 0,
    };
    const Collect = struct {
        rows: [max_rows]Row = undefined,
        n: usize = 0,
        fn each(self: *@This(), c: online.Conn) void {
            for (self.rows[0..self.n]) |*r| {
                if (std.ascii.eqlIgnoreCase(r.account[0..r.account_len], c.account)) {
                    r.conns += 1;
                    if (c.since < r.since) r.since = c.since;
                    if (r.version_len == 0 and c.version.len > 0) {
                        r.version_len = @min(c.version.len, r.version.len);
                        @memcpy(r.version[0..r.version_len], c.version[0..r.version_len]);
                    }
                    return;
                }
            }
            if (self.n >= max_rows) return;
            var r = &self.rows[self.n];
            r.* = .{ .instance = c.instance, .since = c.since, .conns = 1 };
            r.account_len = @min(c.account.len, r.account.len);
            @memcpy(r.account[0..r.account_len], c.account[0..r.account_len]);
            r.version_len = @min(c.version.len, r.version.len);
            @memcpy(r.version[0..r.version_len], c.version[0..r.version_len]);
            self.n += 1;
        }
    };
    const S = struct {
        var col: Collect = .{};
        var lock: @import("realm_infra").lock.Lock = .{};
        var buf: [98304]u8 = undefined;
    };
    // Static, under a lock: the collection and the reply are bigger than a listener thread's stack
    // should carry, and admin requests are rare enough that serialising them costs nothing.
    S.lock.lock();
    defer S.lock.unlock();
    S.col.n = 0;
    online.forEach(&S.col, Collect.each);

    const buf = &S.buf;
    var w: usize = 0;
    const head = "{\"online\":[";
    @memcpy(buf[0..head.len], head);
    w = head.len;
    for (S.col.rows[0..S.col.n], 0..) |*r, i| {
        const acct = r.account[0..r.account_len];
        const pres = chat.sharedPresence(acct);
        var db: [64]u8 = undefined;
        var cb: [96]u8 = undefined;
        var gb: [96]u8 = undefined;
        const display = if (pres) |*pp| pp.displaySlice() else "";
        const star = std.mem.indexOfScalar(u8, display, '*');
        const character = if (star) |st| display[0..st] else "";
        const seg = std.mem.print(buf[w..], "{s}{{\"account\":\"{s}\",\"character\":\"{s}\",\"channel\":\"{s}\",\"game\":\"{s}\",\"instance\":\"0x{x}\",\"connections\":{d},\"since\":{d},\"version\":\"{s}\"}}", .{
            if (i == 0) "" else ",",
            acct,
            jsonEscape(&db, character),
            jsonEscape(&cb, if (pres) |*pp| pp.channelSlice() else ""),
            jsonEscape(&gb, if (pres) |*pp| pp.gameSlice() else ""),
            r.instance,
            r.conns,
            r.since,
            r.version[0..r.version_len],
        }) catch break;
        w += seg.len;
    }
    const tail = std.mem.print(buf[w..], "],\"instance\":\"0x{x}\"}}", .{chat.instance}) catch "]}";
    w += tail.len;
    respond(fd, ok, buf[0..w]);
}

/// Close every realm connection `account` holds: here directly, elsewhere through the owning
/// instance's inbox. Returns local connections closed; `remote` gets the instances asked.
///
/// The realm's connections, not the game: a player in a game is on a game server, which the realm
/// has no command to drop a player from. Without their realm connection they cannot create, join or
/// chat, and a ban keeps them from coming back; the game they are in runs until they leave it.
fn kickEverywhere(account: []const u8, remote: *usize) usize {
    const local = online.kickLocal(account);
    var ids: [32]u32 = undefined;
    const n = online.otherInstances(account, &ids);
    remote.* = 0;
    for (ids[0..n]) |id| {
        if (chat.kickRemote(id, account)) remote.* += 1;
    }
    return local;
}

// POST /admin/kick {"account"}
fn kick(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const account = jsonStr(body, "account") orelse return respond(fd, bad_request, "{\"error\":\"missing account\"}");
    if (account.len == 0) return respond(fd, bad_request, "{\"error\":\"missing account\"}");
    var remote: usize = 0;
    const local = kickEverywhere(account, &remote);
    log.line("admin", "kick by {s}: {s} (local connections {d}, other instances asked {d})", .{ caller, account, local, remote });
    var b: [96]u8 = undefined;
    respond(fd, ok, std.mem.print(&b, "{{\"local\":{d},\"remote_instances\":{d}}}", .{ local, remote }) catch "{}");
}

// POST /admin/ban {"account"[,"reason","minutes"]} - refuse the account's logons until `minutes`
// from now (absent or 0: until unbanned), and kick it so the ban does not wait for its next logon.
// The reason is shown to the player in the refusal. You cannot ban yourself, for the same reason
// you cannot demote or delete yourself.
fn ban(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const account = jsonStr(body, "account") orelse return respond(fd, bad_request, "{\"error\":\"missing account\"}");
    if (account.len == 0) return respond(fd, bad_request, "{\"error\":\"missing account\"}");
    if (std.ascii.eqlIgnoreCase(account, caller)) return respond(fd, conflict, "{\"error\":\"refusing to ban yourself\"}");
    var rb: [max_reason]u8 = undefined;
    const reason = jsonText(body, "reason", &rb) catch return respond(fd, bad_request, "{\"error\":\"reason is too long or unprintable\"}");
    const minutes = jsonOptInt(body, "minutes") orelse 0;
    if (minutes < 0) return respond(fd, bad_request, "{\"error\":\"minutes must not be negative\"}");
    const until: i64 = if (minutes == 0) 0 else time(null) + minutes * 60;
    if (!store.accountExists(account)) return respond(fd, not_found, "{\"error\":\"no such account\"}");
    if (!store.setBan(account, until, reason orelse "")) return respond(fd, server_error, "{\"error\":\"store failed\"}");
    var remote: usize = 0;
    const local = kickEverywhere(account, &remote);
    log.line("admin", "ban by {s}: {s} until={d} reason='{s}' (kicked local {d}, other instances asked {d})", .{ caller, account, until, reason orelse "", local, remote });
    var b: [128]u8 = undefined;
    respond(fd, ok, std.mem.print(&b, "{{\"banned\":true,\"until\":{d},\"local\":{d},\"remote_instances\":{d}}}", .{ until, local, remote }) catch "{}");
}

// POST /admin/unban {"account"}
fn unban(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const account = jsonStr(body, "account") orelse return respond(fd, bad_request, "{\"error\":\"missing account\"}");
    if (!store.accountExists(account)) return respond(fd, not_found, "{\"error\":\"no such account\"}");
    if (!store.setBan(account, null, "")) return respond(fd, server_error, "{\"error\":\"store failed\"}");
    log.line("admin", "unban by {s}: {s}", .{ caller, account });
    respond(fd, ok, "{\"banned\":false}");
}

// POST /admin/accounts/chat-op {"name","chat_op":bool} - the operator badge in chat, beside the
// accounts REALMD_CHAT_OPS lists. Takes effect from the player's next channel join.
fn setChatOpEndpoint(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    const name = jsonStr(body, "name") orelse return respond(fd, bad_request, "{\"error\":\"missing name\"}");
    const want = jsonOptBool(body, "chat_op") orelse return respond(fd, bad_request, "{\"error\":\"missing chat_op (true or false)\"}");
    if (!store.accountExists(name)) return respond(fd, not_found, "{\"error\":\"no such account\"}");
    if (!store.setChatOp(name, want)) return respond(fd, server_error, "{\"error\":\"store failed\"}");
    log.line("admin", "chat-op by {s}: {s} -> {}", .{ caller, name, want });
    var b: [96]u8 = undefined;
    respond(fd, ok, std.mem.print(&b, "{{\"name\":\"{s}\",\"chat_op\":{}}}", .{ name, want }) catch "{}");
}

fn motdGet(fd: net.Socket) void {
    var nb: [motd.max_len]u8 = undefined;
    var cb: [motd.max_len]u8 = undefined;
    var ne: [motd.max_len * 6]u8 = undefined;
    var ce: [motd.max_len * 6]u8 = undefined;
    var b: [motd.max_len * 12 + 64]u8 = undefined;
    respond(fd, ok, std.mem.print(&b, "{{\"motd\":\"{s}\",\"channel_motd\":\"{s}\"}}", .{
        jsonEscape(&ne, motd.news(&nb)),
        jsonEscape(&ce, motd.channel(&cb)),
    }) catch "{}");
}

// POST /admin/motd {["motd"][,"channel_motd"]} - either or both; a key left out is left alone, and
// an empty string clears the channel MOTD (or sets an empty news MOTD).
fn motdSet(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    var nb: [motd.max_len]u8 = undefined;
    var cb: [motd.max_len]u8 = undefined;
    const news = jsonText(body, "motd", &nb) catch return respond(fd, bad_request, "{\"error\":\"motd is too long or unprintable\"}");
    const chan = jsonText(body, "channel_motd", &cb) catch return respond(fd, bad_request, "{\"error\":\"channel_motd is too long or unprintable\"}");
    if (news == null and chan == null) return respond(fd, bad_request, "{\"error\":\"give motd, channel_motd or both\"}");
    if (news) |t| motd.setNews(t) catch return respond(fd, bad_request, "{\"error\":\"motd rejected\"}");
    if (chan) |t| motd.setChannel(t) catch return respond(fd, bad_request, "{\"error\":\"channel_motd rejected\"}");
    log.line("admin", "motd by {s}: news={s} channel={s}", .{ caller, news orelse "(unchanged)", chan orelse "(unchanged)" });
    motdGet(fd);
}

// POST /admin/announce {"text"}
fn announce(fd: net.Socket, req: []const u8, caller: []const u8) void {
    const body = bodyOf(req);
    var tb: [motd.max_len]u8 = undefined;
    const text = (jsonText(body, "text", &tb) catch return respond(fd, bad_request, "{\"error\":\"text is too long or unprintable\"}")) orelse
        return respond(fd, bad_request, "{\"error\":\"missing text\"}");
    if (text.len == 0) return respond(fd, bad_request, "{\"error\":\"missing text\"}");
    var remote: usize = 0;
    const local = bncs.announce(text, &remote);
    log.line("admin", "announce by {s}: '{s}' (local members {d}, other instances asked {d})", .{ caller, text, local, remote });
    var b: [96]u8 = undefined;
    respond(fd, ok, std.mem.print(&b, "{{\"local\":{d},\"remote_instances\":{d}}}", .{ local, remote }) catch "{}");
}

/// A free-text JSON string value (a MOTD, a reason, an announcement), with its escapes decoded into
/// `out`. Null when the key is absent. `jsonStr` reads names and stops at the first quote, which is
/// fine for an account and wrong for a sentence someone typed: an apostrophe-free sentence with a
/// quoted word in it would be cut short. \uXXXX outside ASCII becomes '?', since what it ends up in
/// is a C string the client draws in its own code page. Control characters are refused rather than
/// passed on, as they are for a MOTD.
fn jsonText(body: []const u8, key: []const u8, out: []u8) error{Invalid}!?[]const u8 {
    var kbuf: [64]u8 = undefined;
    if (key.len + 2 > kbuf.len) return null;
    kbuf[0] = '"';
    @memcpy(kbuf[1 .. 1 + key.len], key);
    kbuf[1 + key.len] = '"';
    const needle = kbuf[0 .. key.len + 2];
    const ki = std.mem.indexOf(u8, body, needle) orelse return null;
    const colon = std.mem.indexOfScalarPos(u8, body, ki + needle.len, ':') orelse return null;
    var i = colon + 1;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t')) i += 1;
    if (i >= body.len or body[i] != '"') return null;
    i += 1;
    var w: usize = 0;
    while (i < body.len) : (i += 1) {
        var ch = body[i];
        if (ch == '"') return out[0..w];
        if (ch == '\\') {
            i += 1;
            if (i >= body.len) return error.Invalid;
            ch = switch (body[i]) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'u' => blk: {
                    if (i + 4 >= body.len) return error.Invalid;
                    const cp = std.fmt.parseInt(u16, body[i + 1 .. i + 5], 16) catch return error.Invalid;
                    i += 4;
                    break :blk if (cp >= 0x20 and cp < 0x7f) @as(u8, @intCast(cp)) else '?';
                },
                else => return error.Invalid, // \n, \t and the rest are control characters
            };
        } else if (ch < 0x20 or ch == 0x7f) return error.Invalid;
        if (w >= out.len) return error.Invalid;
        out[w] = ch;
        w += 1;
    }
    return error.Invalid; // unterminated
}

/// `s` made safe to put between JSON quotes, in `out`. Truncated (never split mid-escape) if `out`
/// is too small.
fn jsonEscape(out: []u8, s: []const u8) []const u8 {
    var w: usize = 0;
    for (s) |ch| {
        var tmp: [6]u8 = undefined;
        const piece: []const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0...0x1f, 0x7f...0xff => std.mem.print(&tmp, "\\u{x:0>4}", .{ch}) catch break,
            else => blk: {
                tmp[0] = ch;
                break :blk tmp[0..1];
            },
        };
        if (w + piece.len > out.len) break;
        @memcpy(out[w..][0..piece.len], piece);
        w += piece.len;
    }
    return out[0..w];
}

/// `"key": <integer>` if present and an integer, else null.
fn jsonOptInt(body: []const u8, key: []const u8) ?i64 {
    var kbuf: [64]u8 = undefined;
    if (key.len + 2 > kbuf.len) return null;
    kbuf[0] = '"';
    @memcpy(kbuf[1 .. 1 + key.len], key);
    kbuf[1 + key.len] = '"';
    const needle = kbuf[0 .. key.len + 2];
    const ki = std.mem.indexOf(u8, body, needle) orelse return null;
    const colon = std.mem.indexOfScalarPos(u8, body, ki + needle.len, ':') orelse return null;
    var i = colon + 1;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t')) i += 1;
    var e = i;
    if (e < body.len and body[e] == '-') e += 1;
    while (e < body.len and body[e] >= '0' and body[e] <= '9') e += 1;
    return std.fmt.parseInt(i64, body[i..e], 10) catch null;
}

test "jsonText decodes escapes and refuses control characters" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("say \"hi\" \\ ok", (try jsonText("{\"text\":\"say \\\"hi\\\" \\\\ ok\"}", "text", &b)).?);
    try std.testing.expectEqualStrings("A?", (try jsonText("{\"text\":\"\\u0041\\u00e9\"}", "text", &b)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try jsonText("{\"other\":\"x\"}", "text", &b));
    try std.testing.expectError(error.Invalid, jsonText("{\"text\":\"a\\nb\"}", "text", &b));
    try std.testing.expectError(error.Invalid, jsonText("{\"text\":\"open", "text", &b));
    var small: [2]u8 = undefined;
    try std.testing.expectError(error.Invalid, jsonText("{\"text\":\"abc\"}", "text", &small));
}

test "jsonEscape keeps a string inside its quotes" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a\\\"b\\\\c\\u000a", jsonEscape(&b, "a\"b\\c\n"));
    try std.testing.expectEqualStrings("plain", jsonEscape(&b, "plain"));
}

test "jsonOptInt reads integers and nothing else" {
    try std.testing.expectEqual(@as(?i64, 60), jsonOptInt("{\"minutes\": 60}", "minutes"));
    try std.testing.expectEqual(@as(?i64, -5), jsonOptInt("{\"minutes\":-5}", "minutes"));
    try std.testing.expectEqual(@as(?i64, null), jsonOptInt("{\"minutes\":\"x\"}", "minutes"));
    try std.testing.expectEqual(@as(?i64, null), jsonOptInt("{}", "minutes"));
}

test "jsonOptBool tells absent from false" {
    try std.testing.expectEqual(@as(?bool, true), jsonOptBool("{\"ladder\": true}", "ladder"));
    try std.testing.expectEqual(@as(?bool, false), jsonOptBool("{\"ladder\":false}", "ladder"));
    try std.testing.expectEqual(@as(?bool, null), jsonOptBool("{\"char\":\"x\"}", "ladder"));
    try std.testing.expectEqual(@as(?bool, null), jsonOptBool("{\"ladder\":\"yes\"}", "ladder"));
}
