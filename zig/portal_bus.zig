//! Private D-Bus connection, cancellable request/reply and portal dictionaries.
const std = @import("std");
const s = @import("portal_abi");
const c = std.c;
const alloc = std.heap.c_allocator;
pub const peer = "org.freedesktop.portal.Desktop";
pub const desktop = "/org/freedesktop/portal/desktop";
const request_iface = "org.freedesktop.portal.Request";
pub const session_iface = "org.freedesktop.portal.Session";
pub const Msg = *s.sd_bus_message;
pub const Bus = *s.sd_bus;
pub const Word = [*:0]const u8;
pub fn check(result: c_int) !void {
    if (result < 0) return error.BusFailed;
}
pub fn expect(result: c_int) !void {
    if (result <= 0) return error.InvalidReply;
}
pub fn method(bus: Bus, path: Word, interface: Word, member: Word) !Msg {
    var msg: ?Msg = null;
    try check(s.sd_bus_message_new_method_call(bus, &msg, peer, path, interface, member));
    return msg.?;
}
pub fn basic(msg: Msg, tag: u8, ptr: *const anyopaque) !void {
    try check(s.sd_bus_message_append_basic(msg, tag, ptr));
}
pub fn get(msg: Msg, tag: u8, ptr: *anyopaque) !void {
    try expect(s.sd_bus_message_read_basic(msg, tag, ptr));
}
pub fn string(msg: Msg, tag: u8) !Word {
    var value: Word = undefined;
    try get(msg, tag, @ptrCast(&value));
    return value;
}
pub fn enter(msg: Msg, tag: u8, signature: Word) !void {
    try expect(s.sd_bus_message_enter_container(msg, tag, signature));
}
pub fn leave(msg: Msg) !void {
    try check(s.sd_bus_message_exit_container(msg));
}
pub fn openDict(msg: Msg) !void {
    try check(s.sd_bus_message_open_container(msg, 'a', "{sv}"));
}
pub fn end(msg: Msg) !void {
    try check(s.sd_bus_message_close_container(msg));
}
pub fn option(msg: Msg, key: Word, comptime tag: u8, value: *const anyopaque) !void {
    try check(s.sd_bus_message_open_container(msg, 'e', "sv"));
    try basic(msg, 's', key);
    try check(s.sd_bus_message_open_container(msg, 'v', &[1:0]u8{tag}));
    try basic(msg, tag, value);
    try end(msg);
    try end(msg);
}

const Mailbox = struct {
    msg: ?Msg = null,
    fn take(self: *Mailbox) Msg {
        const msg = self.msg.?;
        self.msg = null;
        return msg;
    }
    fn clear(self: *Mailbox) void {
        _ = s.sd_bus_message_unref(self.msg);
    }
};
fn arrived(msg: ?Msg, data: ?*anyopaque, _: [*c]s.sd_bus_error) callconv(.c) c_int {
    const box: *Mailbox = @ptrCast(@alignCast(data.?));
    if (box.msg == null) box.msg = s.sd_bus_message_ref(msg);
    return 1;
}

// sd-bus reports its next timeout as an absolute monotonic time in microseconds.
pub fn pollBus(bus: Bus, cancel: c_int, command: c_int) !bool {
    const fd = s.sd_bus_get_fd(bus);
    const flags = s.sd_bus_get_events(bus);
    try check(fd);
    try check(flags);
    var until: u64 = undefined;
    try check(s.sd_bus_get_timeout(bus, &until));
    const timeout: c_int = if (until == std.math.maxInt(u64)) -1 else blk: {
        var ts: c.timespec = undefined;
        try check(c.clock_gettime(.MONOTONIC, &ts));
        const now: u64 = @intCast(ts.sec * 1_000_000 + @divTrunc(ts.nsec, 1000));
        break :blk @intCast(@min(std.math.divCeil(u64, until -| now, 1000) catch unreachable, std.math.maxInt(c_int)));
    };
    var fds = [_]c.pollfd{ .{ .fd = fd, .events = @intCast(flags) }, .{ .fd = cancel, .events = c.POLL.IN }, .{ .fd = command, .events = c.POLL.IN } };
    const rc = c.poll(&fds, fds.len, timeout);
    if (rc < 0 and c.errno(rc) != .INTR) return error.PollFailed;
    if (fds[1].revents != 0) return error.Cancelled;
    return fds[2].revents != 0;
}
fn awaitMessage(bus: Bus, box: *Mailbox, cancel: c_int) !Msg {
    while (box.msg == null) {
        const n = s.sd_bus_process(bus, null);
        try check(n);
        if (n == 0) _ = try pollBus(bus, cancel, -1);
    }
    return box.take();
}
pub fn call(bus: Bus, msg: Msg, cancel: c_int) !Msg {
    var box = Mailbox{};
    defer box.clear();
    var slot: ?*s.sd_bus_slot = null;
    try check(s.sd_bus_call_async(bus, &slot, msg, arrived, &box, 0));
    defer _ = s.sd_bus_slot_unref(slot);
    const reply = try awaitMessage(bus, &box, cancel);
    errdefer _ = s.sd_bus_message_unref(reply);
    if (s.sd_bus_message_is_method_error(reply, null) > 0) return error.MethodRejected;
    return reply;
}
pub fn uintProperty(bus: Bus, interface: Word, name: Word, cancel: c_int) !u32 {
    const msg = try method(bus, desktop, "org.freedesktop.DBus.Properties", "Get");
    defer _ = s.sd_bus_message_unref(msg);
    try basic(msg, 's', interface);
    try basic(msg, 's', name);
    const response = try call(bus, msg, cancel);
    defer _ = s.sd_bus_message_unref(response);
    try enter(response, 'v', "u");
    var value: u32 = undefined;
    try get(response, 'u', &value);
    return value;
}
pub fn closeObject(bus: Bus, path: Word, interface: Word) void {
    const msg = method(bus, path, interface, "Close") catch return;
    defer _ = s.sd_bus_message_unref(msg);
    _ = s.sd_bus_message_set_expect_reply(msg, 0);
    _ = s.sd_bus_send(bus, msg, null);
}
pub fn connect() !Bus {
    var bus: ?Bus = null;
    try check(s.sd_bus_open_user(&bus));
    return bus.?;
}

pub fn request(bus: Bus, msg: Msg, token: Word, cancel: c_int) !Msg {
    var unique: Word = undefined;
    try check(s.sd_bus_get_unique_name(bus, @ptrCast(&unique)));
    const sender = try alloc.dupe(u8, std.mem.span(unique)[1..]);
    defer alloc.free(sender);
    std.mem.replaceScalar(u8, sender, '.', '_');
    const path = try std.fmt.allocPrintSentinel(alloc, "{s}/request/{s}/{s}", .{ desktop, sender, token }, 0);
    defer alloc.free(path);
    var box = Mailbox{};
    defer box.clear();
    var slot: ?*s.sd_bus_slot = null;
    try check(s.sd_bus_match_signal(bus, &slot, peer, path.ptr, request_iface, "Response", arrived, &box));
    defer _ = s.sd_bus_slot_unref(slot);
    const handle = call(bus, msg, cancel) catch |err| {
        if (err == error.Cancelled) closeObject(bus, path.ptr, request_iface);
        return err;
    };
    defer _ = s.sd_bus_message_unref(handle);
    const returned = try string(handle, 'o');
    if (!std.mem.eql(u8, path, std.mem.span(returned))) return error.UnexpectedRequestHandle;
    const response = awaitMessage(bus, &box, cancel) catch |err| {
        closeObject(bus, returned, request_iface);
        return err;
    };
    errdefer _ = s.sd_bus_message_unref(response);
    var code: u32 = undefined;
    try get(response, 'u', &code);
    if (code != 0) {
        const member = s.sd_bus_message_get_member(msg);
        std.log.warn("portal {s} returned response {d}", .{ if (member != null) std.mem.span(member) else "request", code });
        return if (code == 1) error.ChooserRejected else error.PortalRequestFailed;
    }
    try enter(response, 'a', "{sv}");
    return response;
}

pub fn equal(src: Word, value: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(src), value);
}
pub fn nextEntry(msg: Msg) !?Word {
    const n = s.sd_bus_message_enter_container(msg, 'e', "sv");
    try check(n);
    return if (n == 0) null else try string(msg, 's');
}
pub fn propString(msg: Msg, tag: u8) !Word {
    try enter(msg, 'v', if (tag == 's') "s" else "o");
    const result = try string(msg, tag);
    try leave(msg);
    return result;
}

pub fn sessionPath(created: Msg) !Word {
    var session_path: ?Word = null;
    while (try nextEntry(created)) |key| {
        if (equal(key, "session_handle")) {
            var signature: [*c]const u8 = null;
            try expect(s.sd_bus_message_peek_type(created, null, &signature));
            session_path = try propString(created, if (equal(signature, "o")) 'o' else 's');
        } else try check(s.sd_bus_message_skip(created, "v"));
        try leave(created);
    }
    return session_path orelse error.NoSession;
}

pub fn fdReply(bus: Bus, msg: Msg, cancel: c_int) !c_int {
    const resp = try call(bus, msg, cancel);
    defer _ = s.sd_bus_message_unref(resp);
    var fd: c_int = -1;
    try get(resp, 'h', &fd);
    const dup = c.fcntl(fd, c.F.DUPFD_CLOEXEC, @as(c_int, 0));
    try check(dup);
    return @intCast(dup);
}
