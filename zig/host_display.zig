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
    records: std.ArrayList(outputs.Record) = .empty,
    monitors: std.ArrayList(layout.Monitor) = .empty,
    rects: std.ArrayList(layout.Rect) = .empty,
    grants: std.ArrayList(layout.Grant) = .empty,
    failed: bool = false,
    fn remember(_: *anyopaque, value: [*:0]const u8) callconv(.c) void {
        (grants.Grant{ .kind = .screens }).save(value);
    }
    fn collect(ctx: *anyopaque, n: [*]const u8, len: usize, r: *const outputs.Record) callconv(.c) void {
        const self: *Selection = @ptrCast(@alignCast(ctx));
        const rect: layout.Rect = .{ .x = r.geometry.x, .y = r.geometry.y, .width = r.logical_width, .height = r.logical_height };
        self.rects.append(self.alloc, rect) catch {
            self.failed = true;
            return;
        };
        if (self.physical_only and r.managed) return;
        self.records.append(self.alloc, r.*) catch {
            self.failed = true;
            return;
        };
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

// The host owns one portal session across headset reconnects. Encoders borrow
// its PipeWire nodes and only run while a headset requests the selected output.
pub const Monitors = struct {
    arena: std.heap.ArenaAllocator = .init(a),
    bus_lock: host.Mutex = .{},
    session: ?*portal.Session = null,
    selected: std.ArrayList(Entry) = .empty,
    primary: usize = 0,
    origin: [2]f64 = .{ 0, 0 },

    const Entry = struct { id: usize, name: []const u8, source: layout.Source };

    pub fn select(self: *Monitors, wake: c_int, choose_again: bool) !void {
        const mem = self.arena.allocator();
        var sel: Selection = .{ .alloc = mem, .physical_only = true };
        _ = outputs.readLayout(2, &sel, Selection.collect);
        if (sel.failed) return error.OutOfMemory;
        if (sel.monitors.items.len == 0) return;
        const grant: grants.Grant = .{ .kind = .screens };
        const restore = if (choose_again) null else grant.load(mem);
        var why: [*:0]const u8 = "";
        std.log.info("selecting shared displays on the host", .{});
        self.session = portal.open(1, true, if (restore) |r| r.ptr else null, wake, &sel, Selection.stream, Selection.remember, &why) orelse {
            std.log.warn("ScreenCast: {s}; no physical displays shared", .{why});
            return;
        };
        if (sel.failed) return error.OutOfMemory;
        const sources = try mem.alloc(layout.Source, sel.monitors.items.len);
        layout.map(sel.monitors.items.ptr, sources.len, sel.rects.items.ptr, sel.rects.items.len, sel.grants.items.ptr, sel.grants.items.len, sources.ptr);
        for (sources, sel.monitors.items, sel.records.items, 1..) |src, monitor, record, id| {
            if (src.status != .direct and src.status != .cropped) continue;
            try self.selected.append(mem, .{ .id = id, .name = monitor.name.ptr[0..monitor.name.len], .source = src });
            if (self.primary == 0 or record.geometry.primary) {
                self.primary = id;
                self.origin = .{ record.origin_x, record.origin_y };
            }
        }
        std.log.info("sharing {d} physical display(s)", .{self.selected.items.len});
    }
    pub fn idFor(self: *const Monitors, name: []const u8) ?usize {
        for (self.selected.items) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.id;
        return null;
    }
    pub fn source(self: *const Monitors, id: usize) !layout.Source {
        for (self.selected.items) |entry| if (entry.id == id) return entry.source;
        return error.RequestedMonitorNotGranted;
    }
    pub fn remote(self: *Monitors) c_int {
        self.bus_lock.lock();
        defer self.bus_lock.unlock();
        return portal.remote(self.session orelse return -1);
    }
    pub fn close(self: *Monitors) void {
        if (self.session) |session| portal.destroy(session);
        self.arena.deinit();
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
