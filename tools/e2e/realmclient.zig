//! Clientless wire-protocol clients for realmd: BNCS (bnetd) and MCP (d2cs) over raw TCP, no
//! wine/Game.exe. The realm<->game-server packets live in fakegs.zig, which carries them over
//! redis the way a real server does.
const std = @import("std");
const net = @import("net.zig");
const gsstore = @import("gsstore.zig");
const fakegs = @import("fakegs.zig");
const xsha1 = @import("libd2").bnet.xsha1;
const Socket = net.Socket;

// Ports the harness's own realmd listens on. Overridable as a block via E2E_PORT_BASE
// (set by main() before anything connects) so a run is not at the mercy of whatever else
// happens to be sitting on 6112 — which silently turns the whole suite into a test of
// someone else's server.
pub var HOST_BNET: u16 = 6112;
/// MCP is muxed onto the BNCS port, as real Battle.net does it, so this is the same port.
/// The standalone d2cs listener it used to name is gone.
pub var HOST_D2CS: u16 = 6112;

/// Move the client-facing port.
pub fn setPortBase(base: u16) void {
    HOST_BNET = base;
    HOST_D2CS = base; // muxed onto BNCS
}

// BNCS opcodes
const SID_ENTERCHAT = 0x0A;
const SID_JOINCHANNEL = 0x0C;
const SID_CHATEVENT = 0x0F;
const SID_CHATCOMMAND = 0x0E;
const SID_LOGONRESPONSE2 = 0x3A;
const SID_CREATEACCOUNT2 = 0x3D;
const SID_CHANGEPASSWORD = 0x31;
const SID_LOGONREALMEX = 0x3E;
const SID_LEAVECHAT = 0x10;
const SID_GETFILETIME = 0x33;
const SID_NOTIFYJOIN = 0x22;
const SID_FRIENDSLIST = 0x65;
const SID_CHECKAD = 0x15;
const SID_QUERYADURL = 0x41;

// Fixed client token used for OLS login double-hashing (any non-zero value works;
// the server combines it with the per-connection server_token it sent us).
const CLIENT_TOKEN: u32 = 0xCAFEBABE;
const SID_AUTH_INFO = 0x50;
const SID_AUTH_CHECK = 0x51;
// The pre-1.09 logon flow.
const SID_CLIENTID = 0x05;
const SID_STARTVERSIONING = 0x06;
const SID_REPORTVERSION = 0x07;
const SID_LOGONCHALLENGEEX = 0x1D;
const SID_CLIENTID2 = 0x1E;
const SID_LOGONRESPONSE = 0x29;
const SID_CREATEACCOUNT = 0x2A;
const SID_QUERYREALMS = 0x34;
const SID_LOGONREALM = 0x35;
const SID_CDKEY3 = 0x42;

// MCP opcodes
const MCP_STARTUP = 0x01;
const MCP_CHARCREATE = 0x02;
const MCP_CREATEGAME = 0x03;
const MCP_GAMELIST = 0x05;
const MCP_GAMEINFO = 0x06;
const MCP_CHARLOGON = 0x07;
const MCP_LADDERDATA = 0x11;
const MCP_CHARRANK = 0x16;
const MCP_JOINGAME = 0x04;
const MCP_CHARDELETE = 0x0a;
const MCP_CHARLIST2 = 0x19;
const MCP_CHARLIST = 0x17; // pre-1.10: no per-character expiration
const MCP_CHARUPGRADE = 0x18;

// realm <-> game-server control opcodes. The same packets as before; they travel redis now.
pub const GS_ADDRINFO = 0x24;
pub const GS_CREATEGAME = 0x20;
pub const GS_JOINGAME = 0x21;
pub const GS_UPDATEGAMEINFO = 0x22;
pub const GS_CLOSEGAME = 0x23;

pub const CLASS_NAMES = [_][]const u8{
    "Amazon", "Sorceress", "Necromancer", "Paladin",
    "Barbarian", "Druid", "Assassin",
};

// --- BNCS framing: <BBH ff,id,len> + body ---
fn bncsSend(fd: Socket, id: u8, body: []const u8) !void {
    var hdr: [4]u8 = undefined;
    var w = net.Writer.init(&hdr);
    w.u8v(0xFF);
    w.u8v(id);
    w.u16v(@intCast(4 + body.len));
    try net.writeAll(fd, w.slice());
    try net.writeAll(fd, body);
}

/// Read a BNCS packet body into `buf`; returns (id, body slice into buf).
fn bncsRecv(fd: Socket, buf: []u8) !struct { id: u8, body: []const u8 } {
    var hdr: [4]u8 = undefined;
    net.waitingOn("a BNCS packet from realmd (fd {d})", .{fd});
    try net.readFull(fd, &hdr);
    if (hdr[0] != 0xFF) return error.BadBncsHeader;
    const id = hdr[1];
    const ln = net.rdU16(&hdr, 2);
    const blen = ln - 4;
    try net.readFull(fd, buf[0..blen]);
    return .{ .id = id, .body = buf[0..blen] };
}

// --- MCP framing: <HB len,id> + body ---
fn mcpSend(fd: Socket, id: u8, body: []const u8) !void {
    var hdr: [3]u8 = undefined;
    var w = net.Writer.init(&hdr);
    w.u16v(@intCast(3 + body.len));
    w.u8v(id);
    try net.writeAll(fd, w.slice());
    try net.writeAll(fd, body);
}

fn mcpRecv(fd: Socket, buf: []u8) !struct { id: u8, body: []const u8 } {
    var hdr: [3]u8 = undefined;
    net.waitingOn("an MCP packet from realmd (fd {d})", .{fd});
    try net.readFull(fd, &hdr);
    const ln = net.rdU16(&hdr, 0);
    const id = hdr[2];
    const blen = ln - 3;
    try net.readFull(fd, buf[0..blen]);
    return .{ .id = id, .body = buf[0..blen] };
}

// --- realm <-> game-server control framing: <HHI size,type,seq> + body ---
pub fn ctlSend(fd: Socket, typ: u16, body: []const u8) !void {
    var hdr: [8]u8 = undefined;
    var w = net.Writer.init(&hdr);
    w.u16v(@intCast(8 + body.len));
    w.u16v(typ);
    w.u32v(1); // seq
    try net.writeAll(fd, w.slice());
    try net.writeAll(fd, body);
}

pub const Ctl = struct { typ: u16, seq: u32, body: []const u8 };

pub fn ctlRecv(fd: Socket, buf: []u8) !Ctl {
    var hdr: [8]u8 = undefined;
    net.waitingOn("a control packet (fd {d})", .{fd});
    try net.readFull(fd, &hdr);
    const size = net.rdU16(&hdr, 0);
    const typ = net.rdU16(&hdr, 2);
    const seq = net.rdU32(&hdr, 4);
    const blen = size - 8;
    try net.readFull(fd, buf[0..blen]);
    return .{ .typ = typ, .seq = seq, .body = buf[0..blen] };
}

fn dec14(b0: u8, b1: u8) u16 {
    return (@as(u16, b1) & 0x7F) * 128 + (@as(u16, b0) & 0x7F);
}

pub const ChatEvent = struct {
    eid: u32,
    flags: u32 = 0,
    username: []const u8, // slice into RealmClient.rxbuf (valid until next recv)
    text: []const u8,
};

// SID_CHATEVENT event ids.
pub const EID_SHOWUSER = 0x01;
pub const EID_JOIN = 0x02;
pub const EID_LEAVE = 0x03;
pub const EID_WHISPER = 0x04;
pub const EID_TALK = 0x05;
pub const EID_BROADCAST = 0x06;
pub const EID_CHANNEL = 0x07;
pub const EID_WHISPERSENT = 0x0a;
pub const EID_INFO = 0x12;
pub const EID_ERROR = 0x13;
pub const EID_EMOTE = 0x17;

/// Reply to MCP_CREATEGAME / MCP_JOINGAME. Named rather than anonymous so the
/// no-password wrappers can forward the password-carrying versions' return value.
pub const CreateResult = struct { token: u16, result: u32 };
pub const JoinResult = struct { token: u16, ip: [4]u8, result: u32 };

/// The join screen's detail panel for one game (MCP_GAMEINFO).
pub const GameDetail = struct {
    token: u32 = 0,
    uptime: u32 = 0,
    level: u8 = 0,
    level_diff: u8 = 0,
    max_players: u8 = 0,
    players: u8 = 0,
    /// Parallel to `names`: class id and level of each listed player.
    classes: [16]u8 = @splat(0),
    levels: [16]u8 = @splat(0),
    description: []const u8 = "",
    names: [8][]const u8 = @splat(""),
};

/// One row of the join-screen game list.
pub const GameEntry = struct {
    name: []const u8, // slice into the caller's dst buffer
    description: []const u8, // ditto
    gameid: u32 = 0,
    players: u8 = 0,
};

pub const LadderEntry = struct {
    name: []const u8, // slice into the caller's dst buffer
    level: u32 = 0,
    class_id: u8 = 0,
    experience: u32 = 0,
};

pub const CharList = struct { total: u32, count: usize };

pub const CharEntry = struct {
    name: []const u8, // slice into the caller's recv buffer
    class_id: i32 = -1,
    level: u32 = 0,
    flags: u16 = 0,
};

/// Decode a CHARLIST2 statstring. Layout (CharSel.cpp):
///   [0..2) 14-bit realm count; [13] class byte (class_id=byte-1);
///   [25] level; [26..28) 14-bit flags — the low byte mirrors the .d2s status byte
///   (hardcore 0x04, died 0x08, expansion 0x20, ladder 0x40), progression above it.
fn decodeStatstring(ss: []const u8, e: *CharEntry) void {
    if (ss.len > 13) e.class_id = @as(i32, ss[13]) - 1;
    if (ss.len > 25) e.level = ss[25];
    if (ss.len >= 28) e.flags = dec14(ss[26], ss[27]);
}

// RealmClient: bnetd handshake -> d2cs session
pub const RealmClient = struct {
    bnet: ?Socket = null,
    d2cs: ?Socket = null,
    // Ports default to the single-instance harness layout; the multi-instance
    // scenario overrides these to point at a specific realmd instance.
    // 0 = "the harness's own realmd", resolved at connect time so the port block can be
    // moved without every scenario having to know. A scenario that targets a specific
    // instance sets these explicitly.
    bnet_port: u16 = 0,
    d2cs_port: u16 = 0,
    realm_name: []const u8 = "TypeGuru",
    /// The EXE version this client claims in SID_AUTH_CHECK — what the realm resolves an engine
    /// from. Zero is what every scenario but the version one wants: unmapped, so unconstrained.
    exe_version: u32 = 0,
    account: []const u8 = "",
    server_token: u32 = 0,
    cookie: u32 = 0,
    status: u32 = 0,
    lo: u32 = 0,
    hi: u32 = 0,
    rxbuf: [4096]u8 = undefined,
    unique_name_buf: [64]u8 = undefined,
    unique_name_len: usize = 0,

    pub fn sessionId(self: *RealmClient) u64 {
        return @as(u64, self.lo) | (@as(u64, self.hi) << 32);
    }

    pub fn connectBnet(self: *RealmClient) !void {
        const fd = try net.connectLocal(if (self.bnet_port != 0) self.bnet_port else HOST_BNET);
        try net.writeAll(fd, &[_]u8{0x01}); // protocol selector
        self.bnet = fd;
    }

    pub fn auth(self: *RealmClient) !void {
        const fd = self.bnet.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(0);
        w.u32v(0x49583836);
        w.u32v(0x44325850);
        w.u32v(0x0E);
        w.zeros(20); // five u32 zeros
        w.bytes("US\x00US\x00");
        try bncsSend(fd, SID_AUTH_INFO, w.slice());

        var r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_AUTH_INFO) return error.AuthInfoBadId;
        const logon_type = net.rdU32(r.body, 0);
        self.server_token = net.rdU32(r.body, 4);
        if (logon_type != 0) return error.UnexpectedLogonType;

        var cbuf: [16]u8 = undefined;
        var cw = net.Writer.init(&cbuf);
        cw.u32v(1);
        cw.u32v(self.exe_version);
        cw.u32v(0);
        cw.u32v(0);
        // followed by "\x00i\x00o\x00"
        var c2: [21]u8 = undefined;
        @memcpy(c2[0..16], cw.slice());
        @memcpy(c2[16..21], "\x00i\x00o\x00");
        try bncsSend(fd, SID_AUTH_CHECK, &c2);
        r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_AUTH_CHECK or net.rdU32(r.body, 0) != 0) return error.AuthCheckFailed;
    }

    pub fn login(self: *RealmClient, acct: []const u8) !void {
        const fd = self.bnet.?;
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(1);
        w.u32v(self.server_token);
        w.zeros(20);
        w.cstr(acct);
        try bncsSend(fd, SID_LOGONRESPONSE2, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_LOGONRESPONSE2 or net.rdU32(r.body, 0) != 0) return error.LogonFailed;
        self.account = acct;
    }

    /// SID_CREATEACCOUNT2 — body: u8[20] xsha1(lowercased password) + cstr name.
    /// Returns the server's result u32 (0 = created, non-zero = name taken/invalid).
    pub fn createAccount(self: *RealmClient, acct: []const u8, password: []const u8) !u32 {
        const fd = self.bnet.?;
        const pwhash = xsha1.passwordHash(password);
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.bytes(&pwhash);
        w.cstr(acct);
        try bncsSend(fd, SID_CREATEACCOUNT2, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_CREATEACCOUNT2) return error.CreateAccountBadId;
        return net.rdU32(r.body, 0);
    }

    /// Password-aware OLS login. Sends the double-hash computed from CLIENT_TOKEN,
    /// the server_token read during auth(), and xsha1(password). Returns the
    /// server's result u32 (0 = success, 2 = bad password).
    pub fn loginPwResult(self: *RealmClient, acct: []const u8, password: []const u8) !u32 {
        const fd = self.bnet.?;
        const dbl = xsha1.doubleHash(CLIENT_TOKEN, self.server_token, xsha1.passwordHash(password));
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(CLIENT_TOKEN);
        w.u32v(self.server_token);
        w.bytes(&dbl);
        w.cstr(acct);
        try bncsSend(fd, SID_LOGONRESPONSE2, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_LOGONRESPONSE2) return error.LogonBadId;
        const result = net.rdU32(r.body, 0);
        if (result == 0) self.account = acct;
        return result;
    }

    /// SID_CHANGEPASSWORD as the client sends it: the OLS proof of the OLD password against this
    /// connection's server token, xsha1 of the NEW one, then the name. Returns the reply's u32
    /// (the client reads 1 as changed, anything else as refused).
    pub fn changePassword(self: *RealmClient, acct: []const u8, old: []const u8, new: []const u8) !u32 {
        const fd = self.bnet.?;
        const proof = xsha1.doubleHash(CLIENT_TOKEN, self.server_token, xsha1.passwordHash(old));
        const new_hash = xsha1.passwordHash(new);
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(CLIENT_TOKEN);
        w.u32v(self.server_token);
        w.bytes(&proof);
        w.bytes(&new_hash);
        w.cstr(acct);
        try bncsSend(fd, SID_CHANGEPASSWORD, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_CHANGEPASSWORD) return error.ChangePasswordBadId;
        if (r.body.len != 4) return error.ChangePasswordBadLength;
        return net.rdU32(r.body, 0);
    }

    /// Like loginPwResult, but also hands back the reason string an "account closed" (6) carries,
    /// copied into `dst`.
    pub fn loginPwReason(self: *RealmClient, acct: []const u8, password: []const u8, dst: []u8) !struct { result: u32, reason: []const u8 } {
        const fd = self.bnet.?;
        const dbl = xsha1.doubleHash(CLIENT_TOKEN, self.server_token, xsha1.passwordHash(password));
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(CLIENT_TOKEN);
        w.u32v(self.server_token);
        w.bytes(&dbl);
        w.cstr(acct);
        try bncsSend(fd, SID_LOGONRESPONSE2, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_LOGONRESPONSE2) return error.LogonBadId;
        const result = net.rdU32(r.body, 0);
        if (result == 0) self.account = acct;
        const text = if (r.body.len > 4) std.mem.sliceTo(r.body[4..], 0) else "";
        const n = @min(text.len, dst.len);
        @memcpy(dst[0..n], text[0..n]);
        return .{ .result = result, .reason = dst[0..n] };
    }

    /// The pre-1.09 logon up to the key check, as a 1.08 client sends it: CLIENTID2 (answered
    /// with CLIENTID and LOGONCHALLENGEEX, which carries the server token), STARTVERSIONING,
    /// REPORTVERSION, CDKEY3. Returns the version MPQ the realm named.
    pub fn legacyAuth(self: *RealmClient, verbyte: u32, mpq: []u8) ![]const u8 {
        const fd = self.bnet.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.zeros(20); // registration version, authority, account number, registration token, ?
        w.cstr("PC");
        w.cstr("user");
        try bncsSend(fd, SID_CLIENTID2, w.slice());
        var r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_CLIENTID) return error.ClientIdBadId;
        r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_LOGONCHALLENGEEX) return error.NoLogonChallenge;
        self.server_token = net.rdU32(r.body, 4);

        w = net.Writer.init(&body);
        w.u32v(0x49583836); // IX86
        w.u32v(0x44325850); // D2XP
        w.u32v(verbyte);
        w.u32v(0);
        try bncsSend(fd, SID_STARTVERSIONING, w.slice());
        r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_STARTVERSIONING) return error.StartVersioningBadId;
        const name = std.mem.sliceTo(r.body[8..], 0);
        const n = @min(name.len, mpq.len);
        @memcpy(mpq[0..n], name[0..n]);

        w = net.Writer.init(&body);
        w.u32v(0x49583836);
        w.u32v(0x44325850);
        w.u32v(verbyte);
        w.u32v(self.exe_version);
        w.u32v(0); // checksum
        w.cstr("Game.exe");
        try bncsSend(fd, SID_REPORTVERSION, w.slice());
        r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_REPORTVERSION or net.rdU32(r.body, 0) != 2) return error.ReportVersionFailed;

        w = net.Writer.init(&body);
        w.u32v(0); // spawn
        w.u32v(2); // key count
        w.zeros(16);
        try bncsSend(fd, SID_CDKEY3, w.slice());
        r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_CDKEY3 or net.rdU32(r.body, 0) != 0) return error.CdKeyFailed;
        return mpq[0..n];
    }

    /// SID_CREATEACCOUNT (0x2A): 1 = created, 0 = failed.
    pub fn legacyCreateAccount(self: *RealmClient, acct: []const u8, password: []const u8) !u32 {
        const fd = self.bnet.?;
        const pwhash = xsha1.passwordHash(password);
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.bytes(&pwhash);
        w.cstr(acct);
        try bncsSend(fd, SID_CREATEACCOUNT, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_CREATEACCOUNT) return error.CreateAccountBadId;
        return net.rdU32(r.body, 0);
    }

    /// SID_LOGONRESPONSE (0x29), proof over the token LOGONCHALLENGEEX gave: 1 = logged on, 0 = refused.
    pub fn legacyLogin(self: *RealmClient, acct: []const u8, password: []const u8) !u32 {
        const fd = self.bnet.?;
        const dbl = xsha1.doubleHash(CLIENT_TOKEN, self.server_token, xsha1.passwordHash(password));
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(CLIENT_TOKEN);
        w.u32v(self.server_token);
        w.bytes(&dbl);
        w.cstr(acct);
        try bncsSend(fd, SID_LOGONRESPONSE, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_LOGONRESPONSE) return error.LogonBadId;
        const result = net.rdU32(r.body, 0);
        if (result == 1) self.account = acct;
        return result;
    }

    /// SID_QUERYREALMS (0x34) then SID_LOGONREALM (0x35). Checks the legacy list layout (seven
    /// extra dwords before the realm name) on the way.
    pub fn legacyEnterRealm(self: *RealmClient) !void {
        const fd = self.bnet.?;
        try bncsSend(fd, SID_QUERYREALMS, &.{});
        var r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_QUERYREALMS or net.rdU32(r.body, 4) != 1) return error.QueryRealmsBadReply;
        if (r.body.len < 8 + 28 or !std.mem.eql(u8, std.mem.sliceTo(r.body[8 + 28 ..], 0), self.realm_name))
            return error.QueryRealmsLayout;

        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(1);
        w.zeros(20);
        w.cstr(self.realm_name);
        try bncsSend(fd, SID_LOGONREALM, w.slice());
        r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_LOGONREALM) return error.RealmBadId;
        self.cookie = net.rdU32(r.body, 0);
        self.status = net.rdU32(r.body, 4);
        self.lo = net.rdU32(r.body, 8);
        self.hi = net.rdU32(r.body, 12);
        if (self.status != 0) return error.RealmLogonStatus;
    }

    /// Send SID_CLIENTID2 after SID_AUTH_INFO, as no 1.09+ client does, and report whether the
    /// realm answered with anything besides SID_CLIENTID (it must not).
    pub fn clientId2AfterAuth(self: *RealmClient) !bool {
        const fd = self.bnet.?;
        var body: [32]u8 = undefined;
        var w = net.Writer.init(&body);
        w.zeros(20);
        w.cstr("PC");
        w.cstr("user");
        try bncsSend(fd, SID_CLIENTID2, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_CLIENTID) return error.ClientIdBadId;
        // Whatever arrives within 300 ms would be the extra reply.
        self.setBnetTimeout(300);
        defer self.setBnetTimeout(0);
        const extra = bncsRecv(fd, &self.rxbuf) catch return false;
        return extra.id == SID_LOGONCHALLENGEEX;
    }

    pub fn enterRealm(self: *RealmClient) !void {
        const fd = self.bnet.?;
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(1);
        w.zeros(20);
        w.cstr(self.realm_name);
        try bncsSend(fd, SID_LOGONREALMEX, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_LOGONREALMEX) return error.RealmExBadId;
        self.cookie = net.rdU32(r.body, 0);
        self.status = net.rdU32(r.body, 4);
        self.lo = net.rdU32(r.body, 8);
        self.hi = net.rdU32(r.body, 12);
        if (self.status != 0) return error.RealmLogonStatus;
    }

    /// SID_ENTERCHAT — announce ourselves into chat. Server replies with our
    /// unique/account name (consumed, not validated here).
    pub fn enterChat(self: *RealmClient) !void {
        return self.enterChatAs(self.account, "");
    }

    /// SID_ENTERCHAT with an explicit requested username and statstring. A real D2 client
    /// asks to be known as `clan*charname`; the reply's first string is the identity the
    /// client then adopts, so this returns it for the caller to check.
    pub fn enterChatAs(self: *RealmClient, username: []const u8, statstring: []const u8) !void {
        const fd = self.bnet.?;
        var body: [256]u8 = undefined;
        var w = net.Writer.init(&body);
        w.cstr(username);
        w.cstr(statstring);
        try bncsSend(fd, SID_ENTERCHAT, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_ENTERCHAT) return error.EnterChatBadId;
        const unique = std.mem.sliceTo(r.body, 0);
        const n = @min(unique.len, self.unique_name_buf.len);
        @memcpy(self.unique_name_buf[0..n], unique[0..n]);
        self.unique_name_len = n;
    }

    /// The unique name SID_ENTERCHAT came back with (valid after enterChatAs).
    pub fn uniqueName(self: *RealmClient) []const u8 {
        return self.unique_name_buf[0..self.unique_name_len];
    }

/// SID_CHECKAD reply, as NET_SID_CLIENT_Incoming_CheckAd @0x521150 reads it.
pub const AdInfo = struct {
    id: u32 = 0,
    extension: u32 = 0,
    filetime: u64 = 0,
    filename: []const u8 = "",
    url: []const u8 = "",
    /// Whether the client would actually act on this: the handler needs a body longer
    /// than 0x10, a new id, and BOTH strings non-empty before it fetches anything.
    body_len: usize = 0,
};

    /// SID_GETFILETIME (0x33): how old is a server file? Request is
    /// { u32 requestId, u32 unknown, cstr filename }; the reply echoes both dwords, then
    /// a FILETIME and the filename. Returns the FILETIME (0 = the server has no such file).
    pub fn getFileTime(self: *RealmClient, filename: []const u8) !u64 {
        const fd = self.bnet.?;
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(1); // request id
        w.u32v(0);
        w.cstr(filename);
        try bncsSend(fd, SID_GETFILETIME, w.slice());
        var r = try bncsRecv(fd, &self.rxbuf);
        var tries: usize = 0;
        while (r.id != SID_GETFILETIME) : (tries += 1) {
            if (tries >= 8) return error.GetFileTimeBadId;
            r = try bncsRecv(fd, &self.rxbuf);
        }
        if (r.body.len < 16) return error.GetFileTimeShort;
        return @as(u64, net.rdU32(r.body, 8)) | (@as(u64, net.rdU32(r.body, 12)) << 32);
    }

    /// SID_NOTIFYJOIN (0x22): tell bnetd we went off to play. Body is
    /// { u32 product, u32 0x0e, cstr game name, cstr password } — the shape
    /// NET_SID_CLIENT_Send_0x22_NotifyJoin @0x51b320 builds. No reply.
    pub fn notifyJoin(self: *RealmClient, game_name: []const u8) !void {
        const fd = self.bnet.?;
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(0x44325850); // D2XP
        w.u32v(0x0e);
        w.cstr(game_name);
        w.cstr("");
        try bncsSend(fd, SID_NOTIFYJOIN, w.slice());
    }

    /// SID_LEAVECHAT (0x10): leave the channel. No reply.
    pub fn leaveChat(self: *RealmClient) !void {
        try bncsSend(self.bnet.?, SID_LEAVECHAT, "");
    }

    /// SID_FRIENDSLIST (0x65): u8 count, then per friend cstr name, u8 status,
    /// u8 location, u32 product, cstr location-string. Names are copied into `dst`.
    pub fn friendsList(self: *RealmClient, out: [][]const u8, dst: []u8) !usize {
        const fd = self.bnet.?;
        try bncsSend(fd, SID_FRIENDSLIST, "");
        // Chat events queue up on the same socket, so skip whatever is already in flight
        // rather than mistaking the first packet back for the reply.
        var r = try bncsRecv(fd, &self.rxbuf);
        // Chat events queue ahead of the reply and there can be a lot of them — every
        // /f add answers with one — so the skip allowance has to exceed the list itself.
        var tries: usize = 0;
        while (r.id != SID_FRIENDSLIST) : (tries += 1) {
            if (tries >= 256) return error.FriendsListBadId;
            r = try bncsRecv(fd, &self.rxbuf);
        }
        if (r.body.len < 1) return error.FriendsListShort;
        const count = r.body[0];
        var off: usize = 1;
        var di: usize = 0;
        var n: usize = 0;
        while (n < count and n < out.len) : (n += 1) {
            if (off >= r.body.len) break;
            const nm = std.mem.sliceTo(r.body[off..], 0);
            @memcpy(dst[di .. di + nm.len], nm);
            out[n] = dst[di .. di + nm.len];
            di += nm.len;
            off += nm.len + 1 + 1 + 1 + 4; // name NUL, status, location, product
            const loc = std.mem.sliceTo(r.body[@min(off, r.body.len)..], 0);
            off += loc.len + 1;
        }
        return n;
    }

    /// SID_CHECKAD (0x15): ask for a banner. Body is { "IX86", product, last-ad-id,
    /// unix time } — 16 bytes, matching NET_SID_CLIENT_Send_0x15_CheckAd @0x51b010.
    /// Returns null when the server sends nothing back (its "no ad" answer).
    pub fn checkAd(self: *RealmClient, last_ad_id: u32, dst: []u8) !?AdInfo {
        const fd = self.bnet.?;
        var body: [16]u8 = undefined;
        var w = net.Writer.init(&body);
        w.bytes("IX86");
        w.u32v(0x44325850); // product D2XP
        w.u32v(last_ad_id);
        w.u32v(0);
        try bncsSend(fd, SID_CHECKAD, w.slice());
        const r = bncsRecv(fd, &self.rxbuf) catch return null;
        if (r.id != SID_CHECKAD) return error.CheckAdBadId;
        if (r.body.len < 0x10) return error.CheckAdShort;
        var ad = AdInfo{
            .id = net.rdU32(r.body, 0),
            .extension = net.rdU32(r.body, 4),
            .body_len = r.body.len,
        };
        ad.filetime = @as(u64, net.rdU32(r.body, 8)) | (@as(u64, net.rdU32(r.body, 12)) << 32);
        const fname = std.mem.sliceTo(r.body[0x10..], 0);
        @memcpy(dst[0..fname.len], fname);
        ad.filename = dst[0..fname.len];
        const url = std.mem.sliceTo(r.body[0x10 + fname.len + 1 ..], 0);
        @memcpy(dst[fname.len .. fname.len + url.len], url);
        ad.url = dst[fname.len .. fname.len + url.len];
        return ad;
    }

    /// SID_QUERYADURL (0x41): where a clicked banner goes. Returns { id, url }.
    pub fn queryAdUrl(self: *RealmClient, ad_id: u32, dst: []u8) !struct { id: u32, url: []const u8 } {
        const fd = self.bnet.?;
        var body: [4]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(ad_id);
        try bncsSend(fd, SID_QUERYADURL, w.slice());
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_QUERYADURL) return error.QueryAdUrlBadId;
        const id = net.rdU32(r.body, 0);
        const url = std.mem.sliceTo(r.body[4..], 0);
        @memcpy(dst[0..url.len], url);
        return .{ .id = id, .url = dst[0..url.len] };
    }

    /// SID_JOINCHANNEL — body is u32 flags + cstr channel name.
    pub fn joinChannel(self: *RealmClient, channel: []const u8) !void {
        const fd = self.bnet.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(0); // flags
        w.cstr(channel);
        try bncsSend(fd, SID_JOINCHANNEL, w.slice());
    }

    /// SID_CHATCOMMAND — body is cstr text (channel talk or /w whisper).
    pub fn chatCommand(self: *RealmClient, text: []const u8) !void {
        const fd = self.bnet.?;
        var body: [256]u8 = undefined;
        var w = net.Writer.init(&body);
        w.cstr(text);
        try bncsSend(fd, SID_CHATCOMMAND, w.slice());
    }

    /// Read one SID_CHATEVENT. Body: u32 eid, u32 flags, u32 ping, u32 ip,
    /// u32 acctNumber, u32 regAuthority, cstr username, cstr text. The username
    /// and text are sliced into self.rxbuf (valid until the next recv).
    pub fn readChatEvent(self: *RealmClient) !ChatEvent {
        const fd = self.bnet.?;
        const r = try bncsRecv(fd, &self.rxbuf);
        if (r.id != SID_CHATEVENT) return error.NotChatEvent;
        const b = r.body;
        const eid = net.rdU32(b, 0);
        var off: usize = 24; // 6 u32s
        const ustart = off;
        while (off < b.len and b[off] != 0) off += 1;
        const username = b[ustart..off];
        off += 1; // NUL
        const tstart = off;
        while (off < b.len and b[off] != 0) off += 1;
        const text = b[tstart..off];
        return .{ .eid = eid, .flags = net.rdU32(b, 4), .username = username, .text = text };
    }

    /// Replay a recorded client session (format in test/fixtures/pre109/1.08-logon.txt): send
    /// each `c` message as recorded, check each `s` reply's id and body start. Fills in what the
    /// recording had to leave out: the password hash (0x3d), the token and proof over the live
    /// server token (0x3a), and the MCP startup block from the live 0x35 reply. `line` is set to
    /// the fixture line being worked on, so a failure can name it.
    pub fn replay(self: *RealmClient, fixture: []const u8, password: []const u8, line: *usize) !void {
        const pwhash = xsha1.passwordHash(password);
        var realm_block: [16]u8 = @splat(0); // cookie, status, session id from the 0x35 reply
        var lines = std.mem.splitScalar(u8, fixture, '\n');
        line.* = 0;
        while (lines.next()) |raw| {
            line.* += 1;
            const text = std.mem.trim(u8, raw, " \r");
            if (text.len == 0 or text[0] == '#') continue;
            var f = std.mem.tokenizeScalar(u8, text, ' ');
            const conn = f.next() orelse return error.FixtureSyntax;
            const dir = f.next() orelse return error.FixtureSyntax;
            const id = std.fmt.parseInt(u8, f.next() orelse return error.FixtureSyntax, 16) catch return error.FixtureSyntax;
            const hex = f.next() orelse "";
            var buf: [256]u8 = undefined;
            if (hex.len / 2 > buf.len) return error.FixtureSyntax;
            const bytes = std.fmt.hexToBytes(&buf, hex) catch return error.FixtureSyntax;

            const mcp = std.mem.eql(u8, conn, "mcp");
            if (mcp and self.d2cs == null) {
                try self.connectD2cs();
                net.setRecvTimeout(self.d2cs.?, 5000);
            }
            const fd = if (mcp) self.d2cs.? else self.bnet.?;
            if (dir[0] == 'c') {
                const hdr: usize = if (mcp) 3 else 4;
                if (bytes.len < hdr) return error.FixtureSyntax;
                const body = bytes[hdr..];
                if (!mcp and id == SID_CREATEACCOUNT2) @memcpy(body[0..20], &pwhash);
                if (!mcp and id == SID_LOGONRESPONSE2) {
                    std.mem.writeInt(u32, body[4..8], self.server_token, .little);
                    const proof = xsha1.doubleHash(net.rdU32(body, 0), self.server_token, pwhash);
                    @memcpy(body[8..28], &proof);
                }
                if (mcp and id == MCP_STARTUP) @memcpy(body[0..16], &realm_block);
                if (mcp) try mcpSend(fd, id, body) else try bncsSend(fd, id, body);
            } else {
                var got: u8 = undefined;
                var rbody: []const u8 = undefined;
                if (mcp) {
                    const r = try mcpRecv(fd, &self.rxbuf);
                    got = r.id;
                    rbody = r.body;
                } else {
                    const r = try bncsRecv(fd, &self.rxbuf);
                    got = r.id;
                    rbody = r.body;
                }
                if (got != id) return error.ReplyId;
                if (!std.mem.startsWith(u8, rbody, bytes)) return error.ReplyBody;
                if (!mcp and id == SID_LOGONCHALLENGEEX) self.server_token = net.rdU32(rbody, 4);
                if (!mcp and id == SID_LOGONREALM) {
                    if (rbody.len < 16 or net.rdU32(rbody, 4) != 0) return error.RealmLogonStatus;
                    @memcpy(&realm_block, rbody[0..16]);
                }
            }
        }
    }

    /// Give bnet reads a deadline so a missing event fails instead of hanging.
    pub fn setBnetTimeout(self: *RealmClient, ms: u32) void {
        net.setRecvTimeout(self.bnet.?, ms);
    }

    /// The same for the realm connection, for a request the realm itself is allowed to sit on.
    pub fn setD2csTimeout(self: *RealmClient, ms: u32) void {
        net.setRecvTimeout(self.d2cs.?, ms);
    }

    pub fn connectD2cs(self: *RealmClient) !void {
        const fd = try net.connectLocal(if (self.d2cs_port != 0) self.d2cs_port else HOST_D2CS);
        try net.writeAll(fd, &[_]u8{0x01});
        self.d2cs = fd;
    }

    /// MCP_STARTUP -> result (0 = identified).
    pub fn startup(self: *RealmClient) !u32 {
        const fd = self.d2cs.?;
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(self.cookie);
        w.u32v(self.status);
        w.u32v(self.lo);
        w.u32v(self.hi);
        w.zeros(48);
        w.cstr(self.account);
        try mcpSend(fd, MCP_STARTUP, w.slice());
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != MCP_STARTUP) return error.StartupBadId;
        return net.rdU32(r.body, 0);
    }

    /// MCP_CHARLIST2 -> total; fills `out` with up to out.len entries, returns
    /// (total, count). Names/statstrings are sliced from `dst` (caller-owned).
    pub fn charList(self: *RealmClient, out: []CharEntry, dst: []u8) !CharList {
        return self.charListAs(MCP_CHARLIST2, 64, out, dst);
    }

    /// The same, asking for `requested` characters, as the game does (its own request carries the count).
    pub fn charListAsking(self: *RealmClient, requested: u32, out: []CharEntry, dst: []u8) !CharList {
        return self.charListAs(MCP_CHARLIST2, requested, out, dst);
    }

    /// MCP_CHARLIST (0x17), the pre-1.10 list: the same entries without the expiration dword.
    pub fn charListLegacy(self: *RealmClient, out: []CharEntry, dst: []u8) !CharList {
        return self.charListAs(MCP_CHARLIST, 64, out, dst);
    }

    fn charListAs(self: *RealmClient, id: u8, requested: u32, out: []CharEntry, dst: []u8) !CharList {
        const fd = self.d2cs.?;
        var rq: [4]u8 = undefined;
        std.mem.writeInt(u32, &rq, requested, .little);
        try mcpSend(fd, id, &rq);
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != id) return error.CharListBadId;
        const b = r.body;
        const total = net.rdU32(b, 2);
        const ret = net.rdU16(b, 6);
        // copy body into dst so name slices outlive rxbuf reuse
        @memcpy(dst[0..b.len], b);
        const body = dst[0..b.len];
        var off: usize = 8;
        var count: usize = 0;
        var i: usize = 0;
        while (i < ret and count < out.len) : (i += 1) {
            if (id == MCP_CHARLIST2) off += 4; // expiration u32
            const nstart = off;
            while (off < body.len and body[off] != 0) off += 1;
            const name = body[nstart..off];
            off += 1; // NUL
            const sstart = off;
            while (off < body.len and body[off] != 0) off += 1;
            const ss = body[sstart..off];
            off += 1;
            var e = CharEntry{ .name = name };
            decodeStatstring(ss, &e);
            out[count] = e;
            count += 1;
        }
        return .{ .total = total, .count = count };
    }

    /// MCP_CHARDELETE -> result (0 = deleted). Reply: reqid@0, result@2.
    pub fn charDelete(self: *RealmClient, charname: []const u8) !u32 {
        const fd = self.d2cs.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u16v(9); // reqid
        w.cstr(charname);
        try mcpSend(fd, MCP_CHARDELETE, w.slice());
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != MCP_CHARDELETE) return error.CharDeleteBadId;
        return net.rdU32(r.body, 2);
    }

    /// Create a character, first removing any left from an earlier run.
    ///
    /// Fixture setup, not a test of delete. The suite used to be re-runnable only because the
    /// filesystem data dir was wiped between runs; against a store that actually persists —
    /// Postgres — the second run met its own characters and every create failed as a name
    /// already taken. A fixture that establishes what it needs rather than assuming an empty
    /// world is re-runnable against any backend.
    pub fn charCreateFresh(self: *RealmClient, class: u8, flags: u8, charname: []const u8) !u32 {
        _ = self.charDelete(charname) catch 0;
        return self.charCreate(class, flags, charname);
    }

    /// MCP_LADDERDATA (0x11): ask for one of the ladder screen's lists from row `start`, put the
    /// pieces back together the way NET_MCP_CLIENT_Incoming0x11 does, and parse the block into
    /// `out` (names copied into `dst`). Each packet body = [u8 mode][u16 total][u16 chunk]
    /// [u16 offset][chunk bytes of the block]; the block = [u32 rankBase][u32 count][u32 entrySize]
    /// then count x [u32 expLo][u32 expHi][u32 stats][entrySize-byte name]. An empty list gets no
    /// reply at all, so a quiet second is 0 entries. Fails if any packet is longer than the 1024
    /// bytes the client reads in one go.
    pub fn ladderData(self: *RealmClient, mode: u8, start: u16, out: []LadderEntry, dst: []u8) !usize {
        const fd = self.d2cs.?;
        var body: [3]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u8v(mode);
        w.u16v(start);
        try mcpSend(fd, MCP_LADDERDATA, w.slice());
        return self.readLadder(mode, out, dst);
    }

    /// MCP_CHARRANK (0x16): the ladder screen's search. Body: [u32 hardcore][u32 expansion]
    /// [cstr name]. The answer is a 0x11 for that group's overall list, from the page the
    /// character is on; `rank_base` is set to that page's first rank. A name that is not on the
    /// ladder gets the all-zero 0x11, returned here as 0 entries.
    pub fn charRank(self: *RealmClient, hardcore: bool, expansion: bool, name: []const u8, out: []LadderEntry, dst: []u8, rank_base: *u32) !usize {
        const fd = self.d2cs.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(@intFromBool(hardcore));
        w.u32v(@intFromBool(expansion));
        for (name) |ch| w.u8v(ch);
        w.u8v(0);
        try mcpSend(fd, MCP_CHARRANK, w.slice());
        const mode: u8 = if (expansion) (if (hardcore) 0x13 else 0x1b) else (if (hardcore) 0x00 else 0x09);
        return self.readLadderAt(mode, out, dst, rank_base);
    }

    fn readLadder(self: *RealmClient, mode: u8, out: []LadderEntry, dst: []u8) !usize {
        var base: u32 = 0;
        return self.readLadderAt(mode, out, dst, &base);
    }

    fn readLadderAt(self: *RealmClient, mode: u8, out: []LadderEntry, dst: []u8, rank_base: *u32) !usize {
        const fd = self.d2cs.?;
        var block: [8192]u8 = undefined;
        var total: usize = 0;
        var got: usize = 0;
        net.setRecvTimeout(fd, 1500);
        defer net.setRecvTimeout(fd, net.default_recv_ms);
        while (true) {
            const r = mcpRecv(fd, &self.rxbuf) catch |e| switch (e) {
                error.Timeout => if (got == 0) return 0 else return error.LadderIncomplete,
                else => return e,
            };
            if (r.id != MCP_LADDERDATA) return error.LadderBadId;
            if (r.body.len + 3 - 2 > 1024) return error.LadderPacketTooBigForClient;
            if (r.body.len < 7) return error.LadderShort;
            const t = net.rdU16(r.body, 1);
            const chunk = net.rdU16(r.body, 3);
            const off = net.rdU16(r.body, 5);
            if (t == 0 and chunk == 0 and off == 0) return 0; // "not on the ladder"
            if (r.body[0] != mode) return error.LadderWrongMode;
            if (off + chunk > t or chunk != r.body.len - 7 or t > block.len) return error.LadderBadChunk;
            total = t;
            @memcpy(block[off..][0..chunk], r.body[7..][0..chunk]);
            got += chunk;
            if (got >= total) break;
        }
        const data = block[0..total];
        if (data.len < 12) return 0;
        rank_base.* = net.rdU32(data, 0);
        const count = net.rdU32(data, 4);
        const entry_size = net.rdU32(data, 8);
        var off: usize = 12;
        var di: usize = 0;
        var n: usize = 0;
        while (n < count and n < out.len) : (n += 1) {
            if (off + 12 + entry_size > data.len) break;
            const experience = net.rdU32(data, off + 0);
            const stats = net.rdU32(data, off + 8);
            const nm = std.mem.sliceTo(data[off + 12 .. off + 12 + entry_size], 0);
            if (di + nm.len > dst.len) break;
            @memcpy(dst[di .. di + nm.len], nm);
            out[n] = .{ .name = dst[di .. di + nm.len], .level = stats >> 16, .class_id = @intCast(stats & 0xf), .experience = experience };
            di += nm.len;
            off += 12 + entry_size;
        }
        return n;
    }

    /// MCP_GAMELIST (0x05): the join-screen list. The realm sends ONE packet PER GAME
    /// and then a terminator whose token is -2, so we read until we see it. Per-game
    /// body: [u16 reqid][u32 gameid][u8 players][u32 token][cstr name][cstr description].
    /// Names/descriptions are copied into `dst`; returns how many games were listed.
    pub fn gameList(self: *RealmClient, out: []GameEntry, dst: []u8) !usize {
        const fd = self.d2cs.?;
        var body: [8]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u16v(0); // reqid
        w.u32v(0); // difficulty filter
        w.u8v(0); // empty search cstr
        try mcpSend(fd, MCP_GAMELIST, w.slice());

        var n: usize = 0;
        var di: usize = 0;
        while (true) {
            const r = try mcpRecv(fd, &self.rxbuf);
            if (r.id != MCP_GAMELIST) return error.GameListBadId;
            if (r.body.len < 11) return error.GameListShort;
            if (net.rdU32(r.body, 7) == 0xFFFF_FFFE) return n; // -2 = end of list
            const nm = std.mem.sliceTo(r.body[11..], 0);
            const dsc = std.mem.sliceTo(r.body[11 + nm.len + 1 ..], 0);
            if (n < out.len) {
                @memcpy(dst[di .. di + nm.len], nm);
                @memcpy(dst[di + nm.len .. di + nm.len + dsc.len], dsc);
                out[n] = .{
                    .name = dst[di .. di + nm.len],
                    .description = dst[di + nm.len .. di + nm.len + dsc.len],
                    .gameid = net.rdU32(r.body, 2),
                    .players = r.body[6],
                };
                di += nm.len + dsc.len;
                n += 1;
            }
        }
    }

    /// MCP_CHARUPGRADE (0x18) -> result (0 = converted, non-zero = refused). Request body
    /// is just the character name as a cstr (Send_0x18_CharUpgrade @0x44a810).
    pub fn charUpgrade(self: *RealmClient, charname: []const u8) !u32 {
        const fd = self.d2cs.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.cstr(charname);
        try mcpSend(fd, MCP_CHARUPGRADE, w.slice());
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != MCP_CHARUPGRADE) return error.CharUpgradeBadId;
        return net.rdU32(r.body, 0);
    }

    /// MCP_GAMEINFO (0x06): the detail panel. Mirrors NET_MCP_CLIENT_Incoming0x06 —
    /// reqid@1, token@3, uptime@7, level@0xb, diff@0xc, maxplayers@0xd, count@0xe,
    /// class[16]@0xf, level[16]@0x1f, then the description cstr and `count` name cstrs.
    pub fn gameInfo(self: *RealmClient, name: []const u8, dst: []u8) !GameDetail {
        const fd = self.d2cs.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u16v(0); // reqid
        w.cstr(name);
        try mcpSend(fd, MCP_GAMEINFO, w.slice());
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != MCP_GAMEINFO) return error.GameInfoBadId;
        if (r.body.len < 10) return error.GameInfoShort;

        var d = GameDetail{ .token = net.rdU32(r.body, 2) };
        if (d.token == 0xFFFF_FFFF or d.token == 0xFFFF_FFFE) return d; // "no info" / end
        if (r.body.len < 0x2e) return error.GameInfoShort;
        d.uptime = net.rdU32(r.body, 6);
        d.level = r.body[10];
        d.level_diff = r.body[11];
        d.max_players = r.body[12];
        d.players = r.body[13];
        @memcpy(&d.classes, r.body[14..30]);
        @memcpy(&d.levels, r.body[30..46]);

        var off: usize = 46;
        const desc = std.mem.sliceTo(r.body[off..], 0);
        var di: usize = 0;
        @memcpy(dst[di .. di + desc.len], desc);
        d.description = dst[di .. di + desc.len];
        di += desc.len;
        off += desc.len + 1;
        var i: usize = 0;
        while (i < d.players and i < d.names.len) : (i += 1) {
            if (off >= r.body.len) break;
            const nm = std.mem.sliceTo(r.body[off..], 0);
            @memcpy(dst[di .. di + nm.len], nm);
            d.names[i] = dst[di .. di + nm.len];
            di += nm.len;
            off += nm.len + 1;
        }
        return d;
    }

    /// MCP_CHARCREATE (0x02) -> result (0 ok, 0x14 name taken, 0x15 invalid).
    /// Body: [u32 class][u16 status (expansion 0x20 / hardcore 0x04 / ladder 0x40)][cstr name].
    pub fn charCreate(self: *RealmClient, class: u8, status: u16, charname: []const u8) !u32 {
        const fd = self.d2cs.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u32v(class);
        w.u16v(status);
        w.cstr(charname);
        try mcpSend(fd, MCP_CHARCREATE, w.slice());
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != MCP_CHARCREATE) return error.CharCreateBadId;
        return net.rdU32(r.body, 0);
    }

    /// MCP_CREATEGAME -> (token, result).
    pub fn createGame(self: *RealmClient, name: []const u8, desc: []const u8) !CreateResult {
        return self.createGameWithPassword(name, desc, "");
    }

    /// MCP_CHARLOGON (0x07): select the character this connection is playing. Reply is a
    /// u32 result (0 = ok). Needed before anything that depends on WHICH character it is.
    pub fn charLogon(self: *RealmClient, charname: []const u8) !u32 {
        const fd = self.d2cs.?;
        var body: [64]u8 = undefined;
        var w = net.Writer.init(&body);
        w.cstr(charname);
        try mcpSend(fd, MCP_CHARLOGON, w.slice());
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != MCP_CHARLOGON) return error.CharLogonBadId;
        return net.rdU32(r.body, 0);
    }

    /// Create a game at a specific difficulty. It rides in bits 12-14 of the create flags
    /// (Normal 0, Nightmare 0x1000, Hell 0x2000).
    pub fn createGameDiff(self: *RealmClient, name: []const u8, desc: []const u8, difficulty: u2) !CreateResult {
        return self.createGameFull(name, desc, "", @as(u32, difficulty) << 12, 8);
    }

    pub fn createGameWithPassword(self: *RealmClient, name: []const u8, desc: []const u8, password: []const u8) !CreateResult {
        return self.createGameFull(name, desc, password, 0, 8);
    }

    /// Create a game that takes at most `max_players` players.
    pub fn createGameMax(self: *RealmClient, name: []const u8, desc: []const u8, max_players: u8) !CreateResult {
        return self.createGameFull(name, desc, "", 0, max_players);
    }

    fn createGameFull(self: *RealmClient, name: []const u8, desc: []const u8, password: []const u8, flags: u32, max_players: u8) !CreateResult {
        const fd = self.d2cs.?;
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u16v(7);
        w.u32v(flags);
        w.u8v(1);
        w.u8v(0);
        w.u8v(max_players);
        w.cstr(name);
        w.cstr(password);
        w.cstr(desc);
        try mcpSend(fd, MCP_CREATEGAME, w.slice());
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != MCP_CREATEGAME) return error.CreateGameBadId;
        // <HHHI reqid,token,unk,result>
        const token = net.rdU16(r.body, 2);
        const result = net.rdU32(r.body, 6);
        return .{ .token = token, .result = result };
    }

    /// MCP_JOINGAME -> (token, gs_ip octets, result).
    pub fn joinGame(self: *RealmClient, name: []const u8) !JoinResult {
        return self.joinGameWithPassword(name, "");
    }

    pub fn joinGameWithPassword(self: *RealmClient, name: []const u8, password: []const u8) !JoinResult {
        const fd = self.d2cs.?;
        var body: [128]u8 = undefined;
        var w = net.Writer.init(&body);
        w.u16v(8);
        w.cstr(name);
        w.cstr(password);
        try mcpSend(fd, MCP_JOINGAME, w.slice());
        const r = try mcpRecv(fd, &self.rxbuf);
        if (r.id != MCP_JOINGAME) return error.JoinGameBadId;
        // <HHHIII reqid,token,unk,ip,gh,result>
        const token = net.rdU16(r.body, 2);
        const ip_le = net.rdU32(r.body, 6);
        const result = net.rdU32(r.body, 14);
        var ip: [4]u8 = undefined;
        std.mem.writeInt(u32, &ip, ip_le, .little);
        return .{ .token = token, .ip = ip, .result = result };
    }

    pub fn close(self: *RealmClient) void {
        if (self.bnet) |fd| net.closeSocket(fd);
        if (self.d2cs) |fd| net.closeSocket(fd);
        self.bnet = null;
        self.d2cs = null;
    }
};

// character store
/// Put a character where a game server would: into redis, marked for the realm's flush worker.
/// Fixture staging for the tests that need a character to exist before logging onto it — the realm
/// has no listener to hand one to any more, so this writes what the store holds.
///
/// It then WAITS for the flush worker to move it to the store of record, because that is where the
/// character list is read from. Waiting rather than writing there directly keeps the fixture on the
/// same path a real save takes, so a break in that path fails these tests instead of hiding behind
/// them.
///
/// Returns 0 on success, to keep the shape the callers already check.
/// The store's current version for a character, 0 if it has none.
pub fn storeCharVersion(account: []const u8, charname: []const u8) !u64 {
    var c = try gsstore.Client.connect(fakegs.redis_port);
    defer c.close();
    var vb: [192]u8 = undefined;
    const verkey = std.mem.print(&vb, "realmd:charver:{s}/{s}", .{ account, charname }) catch return error.NameTooLong;
    return switch (try c.cmd(&.{ "GET", verkey })) {
        .bulk => |b| if (b) |v| std.fmt.parseInt(u64, v, 10) catch 0 else 0,
        else => 0,
    };
}

/// A fenced save, exactly as a game server performs one: the store takes the bytes only if nothing
/// has written this character since version `expect`. The script is the same one
/// `gs_store.putCharFenced` runs, kept here in the harness so the rule can be exercised against a
/// real redis without a game server.
///
/// Returns the new version, or null when the store refused it as stale.
pub fn storePutCharFenced(account: []const u8, charname: []const u8, d2s: []const u8, expect: u64) !?u64 {
    var c = try gsstore.Client.connect(fakegs.redis_port);
    defer c.close();
    var kb: [192]u8 = undefined;
    const key = std.mem.print(&kb, "realmd:char:{s}:{s}", .{ account, charname }) catch return error.NameTooLong;
    var vb: [192]u8 = undefined;
    const verkey = std.mem.print(&vb, "realmd:charver:{s}/{s}", .{ account, charname }) catch return error.NameTooLong;
    var sb: [192]u8 = undefined;
    const setkey = std.mem.print(&sb, "realmd:chars:{s}", .{account}) catch return error.NameTooLong;
    var mb: [192]u8 = undefined;
    const member = std.mem.print(&mb, "{s}/{s}", .{ account, charname }) catch return error.NameTooLong;
    var eb: [24]u8 = undefined;
    const expect_s = std.mem.print(&eb, "{d}", .{expect}) catch return error.NameTooLong;
    const script =
        \\local cur = tonumber(redis.call('GET', KEYS[2]) or '0')
        \\if cur ~= 0 and cur ~= tonumber(ARGV[1]) then return -(cur + 1) end
        \\redis.call('SET', KEYS[1], ARGV[4])
        \\redis.call('SADD', KEYS[3], ARGV[2])
        \\redis.call('SADD', KEYS[4], ARGV[3])
        \\return redis.call('INCR', KEYS[2])
    ;
    const rep = try c.cmdBig(&.{
        "EVAL",   script,   "4",      key,
        verkey,   setkey,   "realmd:dirty",
        expect_s, charname, member,
    }, d2s);
    return switch (rep) {
        .int => |v| if (v > 0) @as(u64, @intCast(v)) else null,
        else => error.UnexpectedReply,
    };
}

pub fn storePutChar(account: []const u8, charname: []const u8, d2s: []const u8) !u32 {
    var c = try gsstore.Client.connect(fakegs.redis_port);
    defer c.close();
    var kb: [192]u8 = undefined;
    const key = std.mem.print(&kb, "realmd:char:{s}:{s}", .{ account, charname }) catch return error.NameTooLong;
    _ = try c.cmdBig(&.{ "SET", key }, d2s);
    // The account's character set, exactly as the game server's own `putChar` writes it: that
    // set is what CHARLIST reads for anything postgres has not caught up with yet, so a harness
    // that skipped it would be testing a save path the server does not have.
    var sb: [192]u8 = undefined;
    const setkey = std.mem.print(&sb, "realmd:chars:{s}", .{account}) catch return error.NameTooLong;
    _ = try c.cmd(&.{ "SADD", setkey, charname });
    var vb: [192]u8 = undefined;
    _ = try c.cmd(&.{ "INCR", std.mem.print(&vb, "realmd:charver:{s}/{s}", .{ account, charname }) catch return error.NameTooLong });
    var mb: [128]u8 = undefined;
    const member = std.mem.print(&mb, "{s}/{s}", .{ account, charname }) catch return error.NameTooLong;
    _ = try c.cmd(&.{ "SADD", "realmd:dirty", member });

    var waited: u32 = 0;
    while (waited < 5_000) : (waited += 20) {
        const r = try c.cmd(&.{ "SISMEMBER", "realmd:dirty", member });
        switch (r) {
            .int => |v| if (v == 0) return 0,
            else => {},
        }
        _ = net.usleep(20_000);
    }
    return error.FlushTimeout;
}
