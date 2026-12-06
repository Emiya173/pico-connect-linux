// The portal owns the barrier and EIS owns the input descriptor. Closing the
// cancellation event releases both workers, including a pending permission dialog.
const std = @import("std");
const c = std.c;
const host = @import("host.zig");
const portal = @import("input_capture.zig");
const layout = @import("portal_layout.zig");
const eis = @import("eis.zig");
const reverse = @import("reverse_input.zig");
const events = @import("events.zig");
const a = host.alloc;
pub const Pch = struct {
    conn: *host.Connection,
    peer: ?@import("portal_grant.zig").Device,
    channel: std.atomic.Value(u8),
    wake: c_int,
    released: c_int,
    releasing: bool = false,
    finished: std.atomic.Value(bool) = .init(false),
    commands: [2]c_int,
    active: std.atomic.Value(bool) = .init(false),
    mutex: host.Mutex = .{},
    state: reverse.State = .{},
    activation: ?u32 = null,
    where: ?layout.Crossing = null,
    last_release: i64 = -1000,
    displays: std.ArrayList(layout.Display) = .empty,
    layout_changed: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    input_thread: ?std.Thread = null,
    pub fn start(conn: *host.Connection, ch: u8, peer: ?@import("portal_grant.zig").Device, displays: []const layout.Display) !*Pch {
        const p = try a.create(Pch);
        errdefer a.destroy(p);
        var pair: [2]c_int = undefined;
        if (c.socketpair(c.AF.UNIX, std.os.linux.SOCK.DGRAM | std.os.linux.SOCK.CLOEXEC, 0, &pair) < 0) return error.Socket;
        errdefer for (pair) |fd| {
            _ = c.close(fd);
        };
        const released = try host.eventfd();
        errdefer _ = c.close(released);
        p.* = .{ .released = released, .conn = conn, .peer = peer, .channel = .init(ch), .wake = try host.eventfd(), .commands = pair };
        errdefer _ = c.close(p.wake);
        try p.displays.appendSlice(a, displays);
        errdefer p.displays.deinit(a);
        p.thread = try std.Thread.spawn(.{}, run, .{p});
        return p;
    }
    pub fn stop(p: *Pch) void {
        host.signal(p.wake);
        p.thread.join();
        _ = c.close(p.wake);
        _ = c.close(p.released);
        for (p.commands) |fd| {
            _ = c.close(fd);
        }
        p.displays.deinit(a);
        a.destroy(p);
    }
    fn run(p: *Pch) void {
        defer p.finished.store(true, .release);
        defer {
            p.mutex.lock();
            p.clear();
            p.mutex.unlock();
        }
        defer if (p.input_thread) |t| {
            host.signal(p.wake);
            t.join();
        };
        portal.run(.all, p.wake, p.commands[1], p, post, p.peer) catch |err| {
            if (err != error.Cancelled) std.log.warn("InputCapture: {s}", .{@errorName(err)});
        };
    }
    fn post(ctx: *anyopaque, ev: *const portal.Event) callconv(.c) void {
        const p: *Pch = @ptrCast(@alignCast(ctx));
        p.mutex.lock();
        defer p.mutex.unlock();
        switch (ev.kind) {
            .ready => {
                p.input_thread = std.Thread.spawn(.{}, readInput, .{ p, ev.fd }) catch blk: {
                    _ = c.close(ev.fd);
                    break :blk null;
                };
            },
            .activated => {
                var stale: u64 = 0;
                _ = c.read(p.released, @ptrCast(&stale), @sizeOf(u64));
                p.releasing = false;
                p.where = null;
                p.activation = if (ev.has_id) ev.activation else null;
                var hit: layout.Crossing = std.mem.zeroes(layout.Crossing);
                hit.id = 1;
                hit.x = if (ev.edge == .left) 0 else 1;
                hit.y = 0.5;
                if (ev.has_cursor and layout.crossing(p.displays.items.ptr, p.displays.items.len, ev.x, ev.y, &hit)) p.where = hit;
                if (hit.id == 0 or @import("capture.zig").millis() - p.last_release < 350) {
                    _ = p.command(false);
                    return;
                }
                std.log.info("desktop edge handed pointer to headset on display {d}", .{hit.id});
                p.active.store(true, .release);
                p.focus(true, hit.id, hit.x, hit.y);
            },
            .deactivated, .disabled, .zones => {
                p.clear();
                if (ev.kind == .zones) p.layout_changed.store(true, .release);
                if (ev.kind != .deactivated) _ = p.command(true);
            },
            .armed => {
                std.log.info("desktop edge input capture enabled", .{});
                var b = Buffer{};
                if (events.hostNotice(&.{ .op = .pch, .flag = true, .display = 0, .values = @splat(0), .text = .from(""), .number = 0 }, &b, Buffer.reserve)) p.send(&b);
            },
        }
    }
    pub fn setDisplays(p: *Pch, displays: []const layout.Display) !void {
        p.mutex.lock();
        defer p.mutex.unlock();
        try p.displays.ensureTotalCapacity(a, displays.len);
        p.displays.clearRetainingCapacity();
        p.displays.appendSliceAssumeCapacity(displays);
    }
    fn command(p: *Pch, enable: bool) bool {
        const v = p.where;
        return portal.postCommand(p.commands[0], enable, p.activation orelse 0, p.activation != null, if (v) |h| h.return_x else 0, if (v) |h| h.return_y else 0, v != null) == 0;
    }
    fn clear(p: *Pch) void {
        p.releasing = false;
        defer host.signal(p.released);
        if (p.active.swap(false, .acq_rel)) {
            reverse.release(&p.state, p, emit);
            if (p.where) |hit| {
                p.focus(false, hit.id, hit.x, hit.y);
            } else {
                p.focus(false, 1, 0.5, 0.5);
            }
            p.last_release = @import("capture.zig").millis();
        }
    }
    pub fn giveBackTo(p: *Pch, target: @import("input.zig").Cursor, displays: []const layout.Display, wait_for_release: bool) bool {
        const id = std.fmt.parseInt(u64, target.display[0..target.length], 10) catch return false;
        return p.giveBackAt(id, target.x, target.y, displays, wait_for_release);
    }
    pub fn giveBackAt(p: *Pch, id: u64, x: f32, y: f32, displays: []const layout.Display, wait_for_release: bool) bool {
        if (id == 0) return false;
        for (displays) |monitor| {
            if (monitor.id != id) continue;
            var pos: [2]f64 = undefined;
            if (!layout.returnPosition(&monitor.rect, x, y, &pos)) return false;
            p.mutex.lock();
            if (p.active.load(.acquire) and !p.releasing) {
                p.where = .{ .id = id, .x = x, .y = y, .return_x = pos[0], .return_y = pos[1] };
                p.releaseLocked();
            }
            p.mutex.unlock();
            if (!wait_for_release) return true;
            if (p.active.load(.acquire)) _ = host.wait(p.released, 500);
            return !p.active.load(.acquire);
        }
        return false;
    }
    pub fn giveBack(p: *Pch) void {
        p.mutex.lock();
        defer p.mutex.unlock();
        p.releaseLocked();
    }
    fn releaseLocked(p: *Pch) void {
        if (p.active.load(.acquire) and !p.releasing) {
            p.releasing = p.command(false);
        }
    }
    fn readInput(p: *Pch, fd: c_int) void {
        defer host.signal(p.wake);
        var poll_fd: c_int = -1;
        const receiver = eis.init(fd, &poll_fd) orelse return;
        defer eis.destroy(receiver);
        var fds = [_]c.pollfd{ .{ .fd = p.wake, .events = c.POLL.IN }, .{ .fd = poll_fd, .events = c.POLL.IN } };
        while (c.poll(&fds, 2, -1) > 0 and fds[0].revents == 0) {
            var readable = true;
            while (true) {
                var ev: eis.Event = undefined;
                const status = eis.next(receiver, readable, &ev);
                readable = false;
                if (status < 0) return;
                if (status == 0) break;
                p.mutex.lock();
                defer p.mutex.unlock();
                if (ev.kind == .connected) {
                    _ = p.command(true);
                    continue;
                }
                if (!p.active.load(.acquire) or p.releasing) continue;
                if (reverse.update(&p.state, @fromBackingInt(@backingInt(ev.kind) - 1), ev.code, ev.down, ev.x, ev.y, p, emit)) {
                    p.releaseLocked();
                }
            }
        }
    }
    const Buffer = struct {
        bytes: [512]u8 = undefined,
        n: usize = 0,
        fn reserve(ctx: *anyopaque, n: usize) callconv(.c) ?[*]u8 {
            const b: *Buffer = @ptrCast(@alignCast(ctx));
            if (n > b.bytes.len) return null;
            b.n = n;
            return &b.bytes;
        }
    };
    fn send(p: *Pch, b: *Buffer) void {
        p.conn.send(p.channel.load(.acquire), "", b.bytes[0..b.n]) catch {};
    }
    fn focus(p: *Pch, on: bool, id: u64, x: f32, y: f32) void {
        var b = Buffer{};
        if (events.hostNotice(&.{ .op = .focus, .flag = on, .display = id, .values = .{ x, y, 0 }, .text = .from(""), .number = 0 }, &b, Buffer.reserve)) p.send(&b);
    }
    fn emit(ctx: *anyopaque, key: bool, code: i32, down: bool, x: f32, y: f32) callconv(.c) void {
        const p: *Pch = @ptrCast(@alignCast(ctx));
        var b = Buffer{};
        const delta = [3]f32{ x, y, 0 };
        if (@import("desktop_session.zig").inputDevice(if (key) 4 else 1, code, down, if (!key and (code == 100 or code == 101)) &delta else null, null, &b, Buffer.reserve)) p.send(&b);
    }
};
