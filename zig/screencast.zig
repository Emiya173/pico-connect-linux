//! Each ScreenCast session uses a private bus connection, so dropping a
//! request also releases compositor resources acquired before its reply.
const std = @import("std");
const s = @import("portal_abi");
const bus_api = @import("portal_bus.zig");
const alloc = std.heap.c_allocator;
const peer = "org.freedesktop.portal.Desktop";
const desktop = "/org/freedesktop/portal/desktop";
const screencast = "org.freedesktop.portal.ScreenCast";
const session_iface = "org.freedesktop.portal.Session";
const Msg = *s.sd_bus_message;
const Bus = *s.sd_bus;
const Word = [*:0]const u8;
pub const Session = struct { bus: Bus, path: [:0]u8 };
pub const Stream = extern struct {
    id: Word = "",
    mapping: Word = "",
    node: u32,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    positioned: bool = false,
    sized: bool = false,
};
const Sink = *const fn (*anyopaque, *const Stream) callconv(.c) void;
const Token = *const fn (*anyopaque, Word) callconv(.c) void;

fn pair(msg: Msg, x: *i32, y: *i32) !void {
    try bus_api.enter(msg, 'v', "(ii)");
    try bus_api.enter(msg, 'r', "ii");
    try bus_api.get(msg, 'i', x);
    try bus_api.get(msg, 'i', y);
    try bus_api.leave(msg);
    try bus_api.leave(msg);
}
fn streams(msg: Msg, ctx: *anyopaque, publish: Sink) !usize {
    try bus_api.enter(msg, 'v', "a(ua{sv})");
    try bus_api.enter(msg, 'a', "(ua{sv})");
    var count: usize = 0;
    while (true) {
        const rc = s.sd_bus_message_enter_container(msg, 'r', "ua{sv}");
        try bus_api.check(rc);
        if (rc == 0) break;
        var stream: Stream = .{ .node = 0 };
        try bus_api.get(msg, 'u', &stream.node);
        try bus_api.enter(msg, 'a', "{sv}");
        while (try bus_api.nextEntry(msg)) |key| {
            if (bus_api.equal(key, "id")) {
                stream.id = try bus_api.propString(msg, 's');
            } else if (bus_api.equal(key, "mapping_id")) {
                stream.mapping = try bus_api.propString(msg, 's');
            } else if (bus_api.equal(key, "position")) {
                try pair(msg, &stream.x, &stream.y);
                stream.positioned = true;
            } else if (bus_api.equal(key, "size")) {
                try pair(msg, &stream.width, &stream.height);
                stream.sized = true;
            } else try bus_api.check(s.sd_bus_message_skip(msg, "v"));
            try bus_api.leave(msg);
        }
        try bus_api.leave(msg);
        try bus_api.leave(msg);
        publish(ctx, &stream);
        count += 1;
    }
    try bus_api.leave(msg);
    try bus_api.leave(msg);
    return count;
}

fn acquire(source: u32, multiple: bool, restore: ?Word, cancel: c_int, ctx: *anyopaque, publish: Sink, save: Token) !*Session {
    const bus = try bus_api.connect();
    errdefer _ = s.sd_bus_flush_close_unref(bus);
    const create = try bus_api.method(bus, desktop, screencast, "CreateSession");
    defer _ = s.sd_bus_message_unref(create);
    // Tokens are scoped to the bus connection; this connection owns one session.
    try bus_api.openDict(create);
    try bus_api.option(create, "handle_token", 's', "pico_create");
    try bus_api.option(create, "session_handle_token", 's', "pico_session");
    try bus_api.end(create);
    const created = try bus_api.request(bus, create, "pico_create", cancel);
    defer _ = s.sd_bus_message_unref(created);
    const path = try bus_api.sessionPath(created);
    errdefer bus_api.closeObject(bus, path, session_iface);

    const select = try bus_api.method(bus, desktop, screencast, "SelectSources");
    defer _ = s.sd_bus_message_unref(select);
    try bus_api.basic(select, 'o', path);
    try bus_api.openDict(select);
    try bus_api.option(select, "handle_token", 's', "pico_select");
    try bus_api.option(select, "types", 'u', &source);
    try bus_api.option(select, "cursor_mode", 'u', &@as(u32, 2));
    try bus_api.option(select, "multiple", 'b', &@as(c_int, @intFromBool(multiple)));
    if (multiple) {
        try bus_api.option(select, "persist_mode", 'u', &@as(u32, 2));
        if (restore) |token| try bus_api.option(select, "restore_token", 's', token);
    }
    try bus_api.end(select);
    const selected = try bus_api.request(bus, select, "pico_select", cancel);
    _ = s.sd_bus_message_unref(selected);

    const start = try bus_api.method(bus, desktop, screencast, "Start");
    defer _ = s.sd_bus_message_unref(start);
    try bus_api.basic(start, 'o', path);
    try bus_api.basic(start, 's', "");
    try bus_api.openDict(start);
    try bus_api.option(start, "handle_token", 's', "pico_start");
    try bus_api.end(start);
    const started = try bus_api.request(bus, start, "pico_start", cancel);
    defer _ = s.sd_bus_message_unref(started);
    var count: usize = 0;
    while (try bus_api.nextEntry(started)) |key| {
        if (bus_api.equal(key, "streams")) {
            count = try streams(started, ctx, publish);
        } else if (bus_api.equal(key, "restore_token")) {
            save(ctx, try bus_api.propString(started, 's'));
        } else try bus_api.check(s.sd_bus_message_skip(started, "v"));
        try bus_api.leave(started);
    }
    if (count == 0) return error.NoStreams;
    const session = try alloc.create(Session);
    errdefer alloc.destroy(session);
    session.* = .{ .bus = bus, .path = try alloc.dupeSentinel(u8, std.mem.span(path), 0) };
    return session;
}

pub fn open(source: u32, multiple: bool, restore: ?Word, cancel: c_int, ctx: *anyopaque, publish: Sink, save: Token, reason: *Word) callconv(.c) ?*Session {
    return acquire(source, multiple, restore, cancel, ctx, publish, save) catch |err| {
        reason.* = @errorName(err);
        return null;
    };
}

pub fn available() callconv(.c) c_int {
    const bus = bus_api.connect() catch return -1;
    defer _ = s.sd_bus_flush_close_unref(bus);
    var flags: u32 = 0;
    const rc = s.sd_bus_get_property_trivial(bus, peer, desktop, screencast, "AvailableSourceTypes", null, 'u', &flags);
    return if (rc < 0) rc else @intCast(flags & 7);
}

pub fn remote(session: *Session) callconv(.c) c_int {
    const msg = bus_api.method(session.bus, desktop, screencast, "OpenPipeWireRemote") catch return -1;
    defer _ = s.sd_bus_message_unref(msg);
    bus_api.basic(msg, 'o', session.path.ptr) catch return -1;
    bus_api.openDict(msg) catch return -1;
    bus_api.end(msg) catch return -1;
    return bus_api.fdReply(session.bus, msg, -1) catch -1;
}
pub fn destroy(session: *Session) callconv(.c) void {
    bus_api.closeObject(session.bus, session.path.ptr, session_iface);
    _ = s.sd_bus_flush_close_unref(session.bus);
    alloc.free(session.path);
    alloc.destroy(session);
}
