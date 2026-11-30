//! `host:port` from the environment, where the host may be a name: in a cluster it is a Service,
//! and refusing names meant every deployment had to be handed a ClusterIP that changes whenever the
//! Service is recreated.
const std = @import("std");

pub fn parse(text: []const u8, ip: *[4]u8, port: *u16) !void {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.NoPort;
    port.* = try std.fmt.parseInt(u16, text[colon + 1 ..], 10);
    const host = text[0..colon];
    if (dottedQuad(host)) |oct| {
        ip.* = oct;
        return;
    }
    ip.* = try resolve(host);
}

pub fn dottedQuad(host: []const u8) ?[4]u8 {
    var oct: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    for (&oct) |*o| o.* = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    if (it.next() != null) return null;
    return oct;
}

const AddrInfo = extern struct {
    flags: c_int,
    family: c_int,
    socktype: c_int,
    protocol: c_int,
    addrlen: u32,
    addr: ?*extern struct { family: u16, port: u16, addr: [4]u8, zero: [8]u8 },
    canonname: ?[*:0]u8,
    next: ?*AddrInfo,
};
extern "c" fn getaddrinfo(node: [*:0]const u8, service: ?[*:0]const u8, hints: ?*const AddrInfo, res: **AddrInfo) c_int;
extern "c" fn freeaddrinfo(res: *AddrInfo) void;

fn resolve(host: []const u8) ![4]u8 {
    var z: [256]u8 = undefined;
    if (host.len >= z.len) return error.NameTooLong;
    @memcpy(z[0..host.len], host);
    z[host.len] = 0;

    var hints = std.mem.zeroes(AddrInfo);
    hints.family = 2; // AF_INET
    hints.socktype = 1; // SOCK_STREAM
    var res: *AddrInfo = undefined;
    if (getaddrinfo(@ptrCast(&z), null, &hints, &res) != 0) return error.NotResolved;
    defer freeaddrinfo(res);

    var it: ?*AddrInfo = res;
    while (it) |a| : (it = a.next) {
        if (a.family != 2) continue;
        const sa = a.addr orelse continue;
        return sa.addr;
    }
    return error.NotResolved;
}

test "host:port parses into octets and a port" {
    var ip: [4]u8 = undefined;
    var port: u16 = 0;
    try parse("10.1.2.3:6379", &ip, &port);
    try std.testing.expectEqual([4]u8{ 10, 1, 2, 3 }, ip);
    try std.testing.expectEqual(@as(u16, 6379), port);
    try std.testing.expectError(error.NoPort, parse("10.1.2.3", &ip, &port));
    try std.testing.expectEqual(@as(?[4]u8, null), dottedQuad("realm.example"));
    try std.testing.expectEqual(@as(?[4]u8, null), dottedQuad("10.1.2.3.4"));
}
