// The portal owns the barrier and EIS owns the input descriptor. Closing the
// cancellation event releases both workers, including a pending permission dialog.
const std = @import("std");
const c = std.c;
const host = @import("host.zig");
const portal = @import("input_capture.zig");
const layout = @import("portal_layout.zig");
const eis = @import("eis.zig");
const reverse = @import("reverse_input.zig");
const outputs = @import("outputs.zig");
const events = @import("events.zig");
const a = host.alloc;
pub const Pch = struct {
    conn: *host.Connection,
    peer: ?@import("portal_grant.zig").Device,
    channel: std.atomic.Value(u8),
    wake: c_int,
    commands: [2]c_int,
    active: std.atomic.Value(bool) = .init(false),
    mutex: host.Mutex = .{},
    state: reverse.State = .{},
    activation: ?u32 = null,
    where: ?layout.Crossing = null,
    last_release: i64 = -1000,
    displays: std.ArrayList(layout.Display) = .empty,
    thread: std.Thread = undefined,
    input_thread: ?std.Thread = null,
    pub fn start(conn: *host.Connection, ch: u8, peer: ?@import("portal_grant.zig").Device) !*Pch {
        const p = try a.create(Pch);
        errdefer a.destroy(p);
        var pair: [2]c_int = undefined;
        if (c.socketpair(c.AF.UNIX, std.os.linux.SOCK.DGRAM | std.os.linux.SOCK.CLOEXEC, 0, &pair) < 0) return error.Socket;
        errdefer for (pair) |fd| {
            _ = c.close(fd);
        };
        p.* = .{ .conn = conn, .peer = peer, .channel = .init(ch), .wake = try host.eventfd(), .commands = pair };
        errdefer _ = c.close(p.wake);
        p.thread = try std.Thread.spawn(.{}, run, .{p});
        return p;
    }
    pub fn stop(p: *Pch) void {
        host.signal(p.wake);
        p.thread.join();
        _ = c.close(p.wake);
        for (p.commands) |fd| {
            _ = c.close(fd);
        }
        p.displays.deinit(a);
        a.destroy(p);
    }
    fn run(p: *Pch) void {
        defer if (p.input_thread) |t| {
            host.signal(p.wake);
            t.join();
        };
        portal.run(.all, p.wake, p.commands[1], p, post, p.peer) catch |err| {
            if (err != error.Cancelled) std.log.warn("InputCapture: {s}", .{@errorName(err)});
        };
    }
    fn display(ctx: *anyopaque, _: [*]const u8, _: usize, r: *const outputs.Record) callconv(.c) void {
        const p: *Pch = @ptrCast(@alignCast(ctx));
        p.displays.append(a, .{ .id = p.displays.items.len + 1, .rect = .{ .x = r.geometry.x, .y = r.geometry.y, .width = r.logical_width, .height = r.logical_height } }) catch {};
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
                p.refresh();
            },
            .activated => {
                p.activation = if (ev.has_id) ev.activation else null;
                var hit: layout.Crossing = std.mem.zeroes(layout.Crossing);
                hit.id = 1;
                hit.x = if (ev.edge == .left) 0 else 1;
                hit.y = 0.5;
                if (ev.has_cursor and layout.crossing(p.displays.items.ptr, p.displays.items.len, ev.x, ev.y, &hit)) p.where = hit;
                if (@import("capture.zig").millis() - p.last_release < 350) {
                    p.command(false);
                    return;
                }
                p.active.store(true, .release);
                p.focus(true, hit.id, hit.x, hit.y);
            },
            .deactivated, .disabled, .zones => {
                p.clear();
                if (ev.kind == .zones) p.refresh();
                if (ev.kind != .deactivated) p.command(true);
            },
            .armed => {
                var b = Buffer{};
                if (events.hostNotice(&.{ .op = .pch, .flag = true, .display = 0, .values = @splat(0), .text = .from(""), .number = 0 }, &b, Buffer.reserve)) p.send(&b);
            },
        }
    }
    fn refresh(p: *Pch) void {
        p.displays.clearRetainingCapacity();
        _ = outputs.readLayout(2, p, display);
    }
    fn command(p: *Pch, enable: bool) void {
        const v = p.where;
        _ = portal.postCommand(p.commands[0], enable, p.activation orelse 0, p.activation != null, if (v) |h| h.return_x else 0, if (v) |h| h.return_y else 0, v != null);
    }
    fn clear(p: *Pch) void {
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
    pub fn giveBackTo(p: *Pch, target: @import("input.zig").Cursor, displays: []const layout.Display) void {
        const id = std.fmt.parseInt(u64, target.display[0..target.length], 10) catch return;
        p.mutex.lock();
        defer p.mutex.unlock();
        for (displays) |monitor| {
            if (monitor.id != id) continue;
            var pos: [2]f64 = undefined;
            if (!layout.returnPosition(&monitor.rect, target.x, target.y, &pos)) return;
            p.where = .{ .id = id, .x = target.x, .y = target.y, .return_x = pos[0], .return_y = pos[1] };
            p.releaseLocked();
            return;
        }
    }
    pub fn giveBack(p: *Pch) void {
        p.mutex.lock();
        defer p.mutex.unlock();
        p.releaseLocked();
    }
    fn releaseLocked(p: *Pch) void {
        if (p.active.load(.acquire)) p.command(false);
        p.clear();
    }
    fn readInput(p: *Pch, fd: c_int) void {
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
                    p.command(true);
                    continue;
                }
                if (!p.active.load(.acquire)) continue;
                if (reverse.update(&p.state, @fromBackingInt(@backingInt(ev.kind) - 1), ev.code, ev.down, ev.x, ev.y, p, emit)) {
                    p.command(false);
                    p.clear();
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
