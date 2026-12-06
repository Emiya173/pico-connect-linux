//! Own InputCapture authorization, pointer barriers, and portal signals for
//! one compositor session. EIS data uses the separately granted descriptor.
const std = @import("std");
const s = @import("portal_abi");
const bus = @import("portal_bus.zig");
const layout = @import("portal_layout.zig");
const alloc = std.heap.c_allocator;
const c = std.c;
const iface = "org.freedesktop.portal.InputCapture";
const capabilities: u32 = 1 | 2; // keyboard and pointer
const Signal = enum(u8) { ready, armed, activated, deactivated, disabled, zones };
pub const Event = extern struct {
    x: f64 = 0,
    y: f64 = 0,
    activation: u32 = 0,
    barrier: u32 = 0,
    fd: c_int = -1,
    kind: Signal,
    edge: layout.Edge = .all,
    has_id: bool = false,
    has_cursor: bool = false,
};
const Post = *const fn (*anyopaque, *const Event) callconv(.c) void;
const Command = extern struct { x: f64, y: f64, activation: u32, enable: bool, has_id: bool, has_cursor: bool, padding: u8 = 0 };
const Barrier = struct { line: [4]i32, edge: layout.Edge };
const Barriers = struct {
    entries: std.ArrayList(Barrier) = .empty,
    failed: bool = false,
    fn add(ctx: *anyopaque, edge: layout.Edge, x: i32, y: i32, x2: i32, y2: i32) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.entries.append(alloc, .{ .edge = edge, .line = .{ x, y, x2, y2 } }) catch {
            self.failed = true;
        };
    }
};
fn create(b: bus.Bus, cancel: c_int, peer: ?@import("portal_grant.zig").Device) ![:0]u8 {
    const version = try bus.uintProperty(b, iface, "version", cancel);
    const v2 = version >= 2;
    const msg = try bus.method(b, bus.desktop, iface, if (v2) "CreateSession2" else "CreateSession");
    defer _ = s.sd_bus_message_unref(msg);
    if (!v2) try bus.basic(msg, 's', "");
    try bus.openDict(msg);
    try bus.option(msg, "session_handle_token", 's', "pico_session");
    if (!v2) {
        try bus.option(msg, "handle_token", 's', "pico_create");
        try bus.option(msg, "capabilities", 'u', &capabilities);
    }
    try bus.end(msg);
    const created = if (v2) try bus.call(b, msg, cancel) else try bus.request(b, msg, "pico_create", cancel);
    defer _ = s.sd_bus_message_unref(created);
    if (v2) try bus.enter(created, 'a', "{sv}");
    const path = try bus.sessionPath(created);
    errdefer bus.closeObject(b, path, bus.session_iface);
    if (v2) {
        const start = try bus.method(b, bus.desktop, iface, "Start");
        defer _ = s.sd_bus_message_unref(start);
        try bus.basic(start, 'o', path);
        try bus.basic(start, 's', "");
        try bus.openDict(start);
        try bus.option(start, "handle_token", 's', "pico_start");
        try bus.option(start, "capabilities", 'u', &capabilities);
        const grant: @import("portal_grant.zig").Grant = .{ .peer = peer, .kind = .input };
        const restore = grant.load(alloc);
        defer if (restore) |r| alloc.free(r);
        if (peer == null) std.log.warn("input permission is session-only: headset has no device ID", .{});
        if (restore != null) std.log.info("restoring input permission for this headset", .{});
        if (peer != null) try bus.option(start, "persist_mode", 'u', &@as(u32, 2));
        if (restore) |r| try bus.option(start, "restore_token", 's', r.ptr);
        try bus.end(start);
        const response = try bus.request(b, start, "pico_start", cancel);
        defer _ = s.sd_bus_message_unref(response);
        var remembered = false;
        while (try bus.nextEntry(response)) |key| {
            if (bus.equal(key, "restore_token")) {
                grant.save(try bus.propString(response, 's'));
                remembered = true;
            } else try bus.check(s.sd_bus_message_skip(response, "v"));
            try bus.leave(response);
        }
        if (peer != null and !remembered) std.log.info("input permission granted for this session only; select the portal's remember option for future connections", .{});
    }
    return alloc.dupeSentinel(u8, std.mem.span(path), 0);
}
const Session = struct {
    b: bus.Bus,
    path: [:0]const u8,
    cancel: c_int,
    edge: layout.Edge,
    barriers: std.ArrayList(Barrier) = .empty,
    queue: std.ArrayList(Event) = .empty,
    invalid: bool = false,
    closed: bool = false,

    fn begin(self: *Session, name: bus.Word, token: ?bus.Word) !bus.Msg {
        const msg = try bus.method(self.b, bus.desktop, iface, name);
        errdefer _ = s.sd_bus_message_unref(msg);
        try bus.basic(msg, 'o', self.path.ptr);
        try bus.openDict(msg);
        if (token) |t| try bus.option(msg, "handle_token", 's', t);
        return msg;
    }
    fn queryZones(self: *Session, zones: *std.ArrayList(layout.Rect)) !u32 {
        const req = try self.begin("GetZones", "pico_zones");
        defer _ = s.sd_bus_message_unref(req);
        try bus.end(req);
        const resp = try bus.request(self.b, req, "pico_zones", self.cancel);
        defer _ = s.sd_bus_message_unref(resp);
        var id: ?u32 = null;
        while (try bus.nextEntry(resp)) |key| {
            if (bus.equal(key, "zone_set")) {
                id = try variantUint(resp);
            } else if (bus.equal(key, "zones")) {
                try bus.enter(resp, 'v', "a(uuii)");
                try bus.enter(resp, 'a', "(uuii)");
                while (true) {
                    const rc = s.sd_bus_message_enter_container(resp, 'r', "uuii");
                    try bus.check(rc);
                    if (rc == 0) break;
                    var width: u32 = undefined;
                    var height: u32 = undefined;
                    var x: i32 = undefined;
                    var y: i32 = undefined;
                    try bus.get(resp, 'u', &width);
                    try bus.get(resp, 'u', &height);
                    try bus.get(resp, 'i', &x);
                    try bus.get(resp, 'i', &y);
                    try bus.leave(resp);
                    if (width <= std.math.maxInt(i32) and height <= std.math.maxInt(i32)) {
                        try zones.append(alloc, .{ .width = @intCast(width), .height = @intCast(height), .x = x, .y = y });
                    }
                }
                try bus.leave(resp);
                try bus.leave(resp);
            } else try bus.check(s.sd_bus_message_skip(resp, "v"));
            try bus.leave(resp);
        }
        return id orelse error.MissingZones;
    }
    fn install(self: *Session) !void {
        var zones: std.ArrayList(layout.Rect) = .empty;
        defer zones.deinit(alloc);
        const id = try self.queryZones(&zones);
        var fresh: Barriers = .{};
        defer fresh.entries.deinit(alloc);
        layout.barriers(zones.items.ptr, zones.items.len, self.edge, &fresh, Barriers.add);
        if (fresh.failed or fresh.entries.items.len == 0 or fresh.entries.items.len >= std.math.maxInt(u32)) return error.NoBarriers;
        const req = try self.begin("SetPointerBarriers", "pico_barriers");
        defer _ = s.sd_bus_message_unref(req);
        try bus.end(req);
        try bus.check(s.sd_bus_message_open_container(req, 'a', "a{sv}"));
        for (fresh.entries.items, 1..) |item, i| {
            try bus.openDict(req);
            try bus.option(req, "barrier_id", 'u', &@as(u32, @intCast(i)));
            try bus.check(s.sd_bus_message_open_container(req, 'e', "sv"));
            try bus.basic(req, 's', "position");
            try bus.check(s.sd_bus_message_open_container(req, 'v', "(iiii)"));
            try bus.check(s.sd_bus_message_open_container(req, 'r', "iiii"));
            for (item.line) |v| try bus.basic(req, 'i', &v);
            try bus.end(req);
            try bus.end(req);
            try bus.end(req);
            try bus.end(req);
        }
        try bus.end(req);
        try bus.basic(req, 'u', &id);
        const resp = try bus.request(self.b, req, "pico_barriers", self.cancel);
        defer _ = s.sd_bus_message_unref(resp);
        while (try bus.nextEntry(resp)) |key| {
            if (bus.equal(key, "failed_barriers")) {
                try bus.enter(resp, 'v', "au");
                var data: ?*const anyopaque = null;
                var size: usize = 0;
                try bus.expect(s.sd_bus_message_read_array(resp, 'u', &data, &size));
                if (size / @sizeOf(u32) >= fresh.entries.items.len) return error.BarriersRejected;
                try bus.leave(resp);
            } else try bus.check(s.sd_bus_message_skip(resp, "v"));
            try bus.leave(resp);
        }
        std.mem.swap(std.ArrayList(Barrier), &self.barriers, &fresh.entries);
    }
    fn command(self: *Session, cmd: Command) !void {
        const req = try self.begin(if (cmd.enable) "Enable" else "Release", null);
        defer _ = s.sd_bus_message_unref(req);
        if (cmd.has_id) try bus.option(req, "activation_id", 'u', &cmd.activation);
        if (cmd.has_cursor) {
            try bus.check(s.sd_bus_message_open_container(req, 'e', "sv"));
            try bus.basic(req, 's', "cursor_position");
            try bus.check(s.sd_bus_message_open_container(req, 'v', "(dd)"));
            try bus.check(s.sd_bus_message_open_container(req, 'r', "dd"));
            try bus.basic(req, 'd', &cmd.x);
            try bus.basic(req, 'd', &cmd.y);
            try bus.end(req);
            try bus.end(req);
            try bus.end(req);
        }
        try bus.end(req);
        _ = s.sd_bus_message_unref(try bus.call(self.b, req, self.cancel));
    }
    fn signal(self: *Session, msg: bus.Msg) !void {
        const member = s.sd_bus_message_get_member(msg) orelse return;
        const kind: Signal = if (bus.equal(member, "Activated")) .activated else if (bus.equal(member, "Deactivated")) .deactivated else if (bus.equal(member, "Disabled")) .disabled else if (bus.equal(member, "ZonesChanged")) .zones else return;
        if (!bus.equal(try bus.string(msg, 'o'), self.path)) return;
        var ev: Event = .{ .kind = kind, .edge = if (self.edge == .all) .right else self.edge };
        if (kind == .activated) {
            try bus.enter(msg, 'a', "{sv}");
            while (try bus.nextEntry(msg)) |key| {
                if (bus.equal(key, "activation_id")) {
                    ev.activation = try variantUint(msg);
                    ev.has_id = true;
                } else if (bus.equal(key, "barrier_id")) {
                    ev.barrier = try variantUint(msg);
                    if (ev.barrier > 0 and ev.barrier <= self.barriers.items.len) ev.edge = self.barriers.items[ev.barrier - 1].edge;
                } else if (bus.equal(key, "cursor_position")) {
                    try bus.enter(msg, 'v', "(dd)");
                    try bus.enter(msg, 'r', "dd");
                    try bus.get(msg, 'd', &ev.x);
                    try bus.get(msg, 'd', &ev.y);
                    try bus.leave(msg);
                    try bus.leave(msg);
                    ev.has_cursor = std.math.isFinite(ev.x) and std.math.isFinite(ev.y);
                } else try bus.check(s.sd_bus_message_skip(msg, "v"));
                try bus.leave(msg);
            }
        }
        try self.queue.append(alloc, ev);
    }
};
fn variantUint(msg: bus.Msg) !u32 {
    var v: u32 = undefined;
    try bus.enter(msg, 'v', "u");
    try bus.get(msg, 'u', &v);
    try bus.leave(msg);
    return v;
}
fn incoming(msg: ?bus.Msg, data: ?*anyopaque, _: [*c]s.sd_bus_error) callconv(.c) c_int {
    const self: *Session = @ptrCast(@alignCast(data.?));
    self.signal(msg.?) catch {
        self.invalid = true;
    };
    return 1;
}

fn sessionClosed(_: ?bus.Msg, data: ?*anyopaque, _: [*c]s.sd_bus_error) callconv(.c) c_int {
    const session: *Session = @ptrCast(@alignCast(data.?));
    session.closed = true;
    return 1;
}

pub fn run(edge: layout.Edge, cancel: c_int, commands: c_int, ctx: *anyopaque, post: Post, peer: ?@import("portal_grant.zig").Device) !void {
    const b = try bus.connect();
    defer _ = s.sd_bus_flush_close_unref(b);
    const path = try create(b, cancel, peer);
    defer alloc.free(path);
    defer bus.closeObject(b, path.ptr, bus.session_iface);
    var session = Session{ .b = b, .path = path, .cancel = cancel, .edge = edge };
    defer session.queue.deinit(alloc);
    defer session.barriers.deinit(alloc);
    var slot: ?*s.sd_bus_slot = null;
    try bus.check(s.sd_bus_match_signal(b, &slot, bus.peer, bus.desktop, iface, null, incoming, &session));
    defer _ = s.sd_bus_slot_unref(slot);
    var close_slot: ?*s.sd_bus_slot = null;
    try bus.check(s.sd_bus_match_signal(b, &close_slot, bus.peer, path.ptr, bus.session_iface, "Closed", sessionClosed, &session));
    defer _ = s.sd_bus_slot_unref(close_slot);
    try session.install();
    const req = try session.begin("ConnectToEIS", null);
    defer _ = s.sd_bus_message_unref(req);
    try bus.end(req);
    const fd = try bus.fdReply(b, req, cancel);
    post(ctx, &.{ .kind = .ready, .fd = fd });
    while (true) {
        if (session.closed) return error.SessionClosed;
        if (session.invalid) return error.InvalidSignal;
        // Signal handlers can also run while waiting for a method reply.
        // Remove the current entry before issuing further calls.
        while (session.queue.items.len != 0) {
            const event = session.queue.orderedRemove(0);
            post(ctx, &event);
            if (event.kind == .zones) try session.install();
        }
        const n = s.sd_bus_process(b, null);
        try bus.check(n);
        if (n > 0) continue;
        if (try bus.pollBus(b, cancel, commands)) {
            var command: Command = undefined;
            if (c.recv(commands, @ptrCast(&command), @sizeOf(Command), 0) != @sizeOf(Command)) return error.ControlClosed;
            try session.command(command);
            if (command.enable) post(ctx, &.{ .kind = .armed });
        }
    }
}
pub fn postCommand(fd: c_int, enable: bool, id: u32, has_id: bool, x: f64, y: f64, has_cursor: bool) callconv(.c) c_int {
    const cmd: Command = .{ .enable = enable, .activation = id, .has_id = has_id, .x = x, .y = y, .has_cursor = has_cursor };
    while (true) {
        const n = c.send(fd, @ptrCast(&cmd), @sizeOf(Command), std.os.linux.MSG.DONTWAIT | std.os.linux.MSG.NOSIGNAL);
        if (n == @sizeOf(Command)) return 0;
        if (n >= 0) return @backingInt(std.os.linux.E.IO);
        const err = c.errno(n);
        if (err != .INTR) return @backingInt(err);
    }
}
pub fn serve(edge: layout.Edge, cancel: c_int, commands: c_int, ctx: *anyopaque, post: Post) callconv(.c) ?bus.Word {
    run(edge, cancel, commands, ctx, post, null) catch |err| return if (err == error.Cancelled) null else @errorName(err);
    return null;
}
