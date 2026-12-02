//! The messages of the day, changeable while the realm runs.
//!
//! There are two, because the client asks in two places. The news MOTD is what SID_NEWS_INFO (and
//! MCP_MOTD, for a client that asks there) answers with: the text on the chat screen before anyone
//! joins a channel. The channel MOTD is an info line the realm sends when a player first joins a
//! channel, which is where Battle.net put its own; it is empty unless an operator sets one, so a
//! realm that never touches it sends nothing it did not send before.
//!
//! Both live in the store of record, so every instance shows the same text and a restart keeps
//! it. Every logon reads the news MOTD, so each instance keeps a copy and asks the store again only
//! once it is a few seconds old: a change reaches every instance within that window without a
//! Postgres round trip per logon.
const std = @import("std");
const Lock = @import("realm_infra").lock.Lock;
const store = @import("store.zig");

extern "c" fn time(t: ?*c_long) c_long;

/// What the news MOTD says when nobody has set one.
pub const default_news = "Welcome to the realm.";
/// Longest text either one may hold. The news reply is built in a 256-byte packet and a chat
/// event's text is drawn on one line; past this the client would truncate anyway.
pub const max_len = 200;

const news_key = "motd";
const channel_key = "channel_motd";
const cache_s: i64 = 5;

const Cached = struct {
    text: [max_len]u8 = undefined,
    len: usize = 0,
    fetched: i64 = 0,
    have: bool = false,
};

var lock: Lock = .{};
var news_cache: Cached = .{};
var channel_cache: Cached = .{};

fn read(c: *Cached, key: []const u8, default: []const u8, out: []u8) []const u8 {
    const now: i64 = time(null);
    lock.lock();
    const fresh = c.have and now - c.fetched < cache_s;
    lock.unlock();
    if (!fresh) {
        var buf: [max_len]u8 = undefined;
        const got = store.getSetting(key, &buf);
        lock.lock();
        if (got) |n| {
            @memcpy(c.text[0..n], buf[0..n]);
            c.len = n;
        } else if (!c.have) {
            // Never written, or the store is away on the first read: the default, and asked again
            // next time rather than cached as though it were an answer.
            const n = @min(default.len, max_len);
            @memcpy(c.text[0..n], default[0..n]);
            c.len = n;
        }
        if (got != null) {
            c.have = true;
            c.fetched = now;
        }
        lock.unlock();
    }
    lock.lock();
    defer lock.unlock();
    const n = @min(c.len, out.len);
    @memcpy(out[0..n], c.text[0..n]);
    return out[0..n];
}

/// The chat-screen MOTD, copied into `out`.
pub fn news(out: []u8) []const u8 {
    return read(&news_cache, news_key, default_news, out);
}

/// The channel MOTD, copied into `out`; empty when none is set.
pub fn channel(out: []u8) []const u8 {
    return read(&channel_cache, channel_key, "", out);
}

pub const SetError = error{ TooLong, Unprintable, StoreFailed };

/// Whether `text` can go out as a NUL-terminated chat string: no control bytes (a NUL would end it
/// early; a newline is drawn as garbage) and within `max_len`.
pub fn validate(text: []const u8) SetError!void {
    if (text.len > max_len) return error.TooLong;
    for (text) |ch| if (ch < 0x20 or ch == 0x7f) return error.Unprintable;
}

fn write(c: *Cached, key: []const u8, text: []const u8) SetError!void {
    try validate(text);
    if (!store.setSetting(key, text)) return error.StoreFailed;
    lock.lock();
    defer lock.unlock();
    @memcpy(c.text[0..text.len], text);
    c.len = text.len;
    c.have = true;
    c.fetched = time(null);
}

pub fn setNews(text: []const u8) SetError!void {
    return write(&news_cache, news_key, text);
}

pub fn setChannel(text: []const u8) SetError!void {
    return write(&channel_cache, channel_key, text);
}

test "a MOTD must fit one chat line" {
    try validate("Ladder resets Friday.");
    try validate("");
    try std.testing.expectError(error.Unprintable, validate("two\nlines"));
    try std.testing.expectError(error.Unprintable, validate("nul\x00"));
    const long: [max_len + 1]u8 = @splat('x');
    try std.testing.expectError(error.TooLong, validate(&long));
}

test "with nothing stored the news MOTD is the default and the channel MOTD is empty" {
    var b: [max_len]u8 = undefined;
    try std.testing.expectEqualStrings(default_news, news(&b));
    try std.testing.expectEqualStrings("", channel(&b));
}
