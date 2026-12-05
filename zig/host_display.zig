const std = @import("std");
const portal = @import("screencast.zig");
const layout = @import("portal_layout.zig");
const outputs = @import("outputs.zig");
const a = std.heap.c_allocator;
const grants = @import("portal_grant.zig");

pub fn command(args: []const []const u8) !void {
    var io = std.Io.Threaded.init(a, .{ .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer io.deinit();
    const r = try std.process.run(a, io.io(), .{ .argv = args, .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(8) } } });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) return error.CommandFailed;
}
const Selection = struct {
    alloc: std.mem.Allocator,
    physical_only: bool = false,
    peer: ?grants.Device = null,
    monitors: std.ArrayList(layout.Monitor) = .empty,
    rects: std.ArrayList(layout.Rect) = .empty,
    grants: std.ArrayList(layout.Grant) = .empty,
    failed: bool = false,
    fn remember(ctx: *anyopaque, value: [*:0]const u8) callconv(.c) void {
        const self: *Selection = @ptrCast(@alignCast(ctx));
        (grants.Grant{ .peer = self.peer, .kind = .screens }).save(value);
    }
    fn collect(ctx: *anyopaque, n: [*]const u8, len: usize, r: *const outputs.Record) callconv(.c) void {
        const self: *Selection = @ptrCast(@alignCast(ctx));
        const rect: layout.Rect = .{ .x = r.geometry.x, .y = r.geometry.y, .width = r.logical_width, .height = r.logical_height };
        self.rects.append(self.alloc, rect) catch {
            self.failed = true;
            return;
        };
        if (self.physical_only and r.managed) return;
        const name = self.alloc.dupe(u8, n[0..len]) catch {
            self.failed = true;
            return;
        };
        self.monitors.append(self.alloc, .{ .name = layout.text(name), .rect = rect, .native = .{ @intCast(r.geometry.width), @intCast(r.geometry.height) } }) catch {
            self.failed = true;
        };
    }
    fn stream(ctx: *anyopaque, s: *const portal.Stream) callconv(.c) void {
        const self: *Selection = @ptrCast(@alignCast(ctx));
        const n = self.alloc.dupe(u8, std.mem.span(s.id)) catch {
            self.failed = true;
            return;
        };
        const m = self.alloc.dupe(u8, std.mem.span(s.mapping)) catch {
            self.failed = true;
            return;
        };
        self.grants.append(self.alloc, .{ .id = layout.text(n), .mapping_id = layout.text(m), .node = s.node, .origin = .{ s.x, s.y }, .size = .{ s.width, s.height }, .positioned = s.positioned }) catch {
            self.failed = true;
        };
    }
};
fn token(_: *anyopaque, _: [*:0]const u8) callconv(.c) void {}
const host = @import("host.zig");

// A desktop session makes one multiselect request. Each encoder opens its own
// PipeWire connection to the granted node through the same portal session.
pub const Monitors = struct {
    peer: ?grants.Device,
    cancel: c_int,
    ready: c_int,
    thread: std.Thread = undefined,
    bus_lock: host.Mutex = .{},
    session: ?*portal.Session = null,
    sources: []layout.Source = &.{},
    published: std.atomic.Value(bool) = .init(false),

    pub fn start(peer: ?grants.Device) !*Monitors {
        const self = try a.create(Monitors);
        errdefer a.destroy(self);
        const cancel = try host.eventfd();
        errdefer _ = std.c.close(cancel);
        const ready = try host.eventfd();
        errdefer _ = std.c.close(ready);
        self.* = .{ .cancel = cancel, .ready = ready, .peer = peer };
        self.thread = try std.Thread.spawn(.{}, select, .{self});
        return self;
    }
    fn select(self: *Monitors) void {
        defer {
            self.published.store(true, .release);
            host.signal(self.ready);
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var sel: Selection = .{ .alloc = arena.allocator(), .physical_only = true, .peer = self.peer };
        _ = outputs.readLayout(2, &sel, Selection.collect);
        if (sel.failed or sel.monitors.items.len == 0) return;
        var why: [*:0]const u8 = "";
        const grant: grants.Grant = .{ .peer = self.peer, .kind = .screens };
        const restore = grant.load(arena.allocator());
        self.session = portal.open(1, true, if (restore) |r| r.ptr else null, self.cancel, &sel, Selection.stream, Selection.remember, &why) orelse {
            std.log.warn("ScreenCast: {s}", .{why});
            return;
        };
        if (sel.failed) return;
        self.sources = a.alloc(layout.Source, sel.monitors.items.len) catch return;
        layout.map(sel.monitors.items.ptr, self.sources.len, sel.rects.items.ptr, sel.rects.items.len, sel.grants.items.ptr, sel.grants.items.len, self.sources.ptr);
        std.log.info("ScreenCast granted {d} source(s) in one desktop session", .{sel.grants.items.len});
    }
    pub fn source(self: *Monitors, index: usize, stop: c_int) !layout.Source {
        var fds = [_]std.c.pollfd{ .{ .fd = stop, .events = std.c.POLL.IN }, .{ .fd = self.ready, .events = std.c.POLL.IN } };
        while (!self.published.load(.acquire)) {
            const ret = std.c.poll(&fds, 2, -1);
            if (ret < 0 and std.c.errno(ret) != .INTR) return error.Poll;
            if (fds[0].revents != 0) return error.Cancelled;
        }
        if (index == 0 or index > self.sources.len) return error.NoGrantedDisplay;
        const grant = self.sources[index - 1];
        if (grant.status != .direct and grant.status != .cropped) return error.RequestedMonitorNotGranted;
        return grant;
    }
    pub fn remote(self: *Monitors) c_int {
        self.bus_lock.lock();
        defer self.bus_lock.unlock();
        return portal.remote(self.session orelse return -1);
    }
    pub fn close(self: *Monitors) void {
        host.signal(self.cancel);
        self.thread.join();
        if (self.session) |session| portal.destroy(session);
        a.free(self.sources);
        _ = std.c.close(self.ready);
        _ = std.c.close(self.cancel);
        a.destroy(self);
    }
};
pub const Virtual = struct {
    id: usize,
    origin_x: f32 = 0,
    origin_y: f32 = 0,
    session: ?*portal.Session = null,
    node: u32 = 0,
    width: u32 = 1920,
    height: u32 = 1080,
    fps: u32,
    name: []const u8 = "PICO Virtual",
    owned: bool = false,
    pub fn create(id: usize, fps: u32, cancel: c_int) !Virtual {
        var v: Virtual = .{ .id = id, .fps = fps };
        const flags = portal.available();
        if (flags < 0) return error.PortalUnavailable;

        if (flags & 4 == 0) {
            const desktop = if (std.c.getenv("XDG_CURRENT_DESKTOP")) |s| std.mem.span(s) else "";
            if (flags & 1 == 0 or std.ascii.findIgnoreCase(desktop, "umbriel") == null) return error.VirtualOutputUnavailable;
            var random: [16]u8 = undefined;
            if (std.os.linux.getrandom(&random, random.len, 0) != random.len) return error.RandomFailed;
            v.name = try std.fmt.allocPrint(a, "PICO-Virtual-{x}", .{&random});
            errdefer a.free(v.name);
            var buf: [40]u8 = undefined;
            const mode = try std.fmt.bufPrint(&buf, "1920x1080@{d}", .{fps});
            try command(&.{ "umbriel", "output-create", v.name, mode });
            v.owned = true;
            std.log.info("created virtual display {d} on {s}", .{ id, v.name });
            return v;
        }
        errdefer v.destroy();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var sel: Selection = .{ .alloc = arena.allocator() };
        var why: [*:0]const u8 = "";
        v.session = portal.open(4, false, null, cancel, &sel, Selection.stream, token, &why) orelse return error.ScreenCastDenied;
        if (sel.failed or sel.grants.items.len != 1) return error.InvalidGrant;
        const g = sel.grants.items[0];
        v.node = g.node;
        if (g.size[0] > 0 and g.size[1] > 0) {
            v.width = @intCast(g.size[0]);
            v.height = @intCast(g.size[1]);
        }
        return v;
    }
    fn position(ctx: *anyopaque, name: [*]const u8, len: usize, r: *const outputs.Record) callconv(.c) void {
        const v: *Virtual = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, name[0..len], v.name)) {
            v.origin_x = @floatCast(r.origin_x);
            v.origin_y = @floatCast(r.origin_y);
        }
    }
    pub fn refreshOrigin(v: *Virtual) void {
        if (v.owned) _ = outputs.readLayout(1, v, position);
    }
    pub fn destroy(v: *Virtual) void {
        if (v.session) |s| portal.destroy(s);
        if (v.owned) {
            command(&.{ "umbriel", "output-destroy", v.name }) catch |e| std.log.warn("remove {s}: {s}", .{ v.name, @errorName(e) });
            a.free(v.name);
        }
    }
};
