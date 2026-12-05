//! Associate ScreenCast grants with physical outputs in compositor coordinates.
//! A single workspace grant can supply multiple cropped monitor streams.
const std = @import("std");
const Text = extern struct {
    ptr: [*]const u8,
    len: usize,

    fn eql(self: Text, other: Text) bool {
        return self.len != 0 and std.mem.eql(u8, self.ptr[0..self.len], other.ptr[0..other.len]);
    }
};
const Pair = [2]i32;
pub const Rect = extern struct { x: i32, y: i32, width: i32, height: i32 };
pub const Monitor = extern struct { name: Text, rect: Rect, native: Pair };
pub const Grant = extern struct { id: Text, mapping_id: Text, origin: Pair, size: Pair, node: u32, positioned: bool };
pub const Source = extern struct {
    node: u32 = 0,
    size: Pair = .{ 0, 0 },
    crop: [4]i32 = .{ 0, 0, 0, 0 }, // left, top, right, bottom
    status: enum(u8) { missing, direct, cropped, ambiguous } = .missing,
};

fn positive(size: Pair) bool {
    return size[0] > 0 and size[1] > 0;
}

fn logicalSize(monitor: Monitor, size: Pair) bool {
    const rect = monitor.rect;
    return positive(size) and rect.width > 0 and rect.height > 0 and
        @abs(@as(i64, rect.width) - size[0]) <= 1 and @abs(@as(i64, rect.height) - size[1]) <= 1;
}

const Candidate = union(enum) {
    none,
    one: usize,
    ambiguous,

    fn add(self: *Candidate, index: usize) void {
        self.* = if (self.* == .none) .{ .one = index } else .ambiguous;
    }
};

fn match(monitors: []const Monitor, grant: Grant) Candidate {
    var named: Candidate = .none;
    var located: Candidate = .none;
    var sized: Candidate = .none;
    for (monitors, 0..) |m, i| {
        if (m.name.eql(grant.id) or m.name.eql(grant.mapping_id)) named.add(i);
        if (grant.positioned and (grant.origin[0] != m.rect.x or grant.origin[1] != m.rect.y)) continue;
        located.add(i);
        if (logicalSize(m, grant.size) or (positive(grant.size) and std.meta.eql(m.native, grant.size))) sized.add(i);
    }
    if (named != .none) return named;
    if (located == .one and (grant.positioned or monitors.len == 1)) return located;
    return sized;
}

fn even(size: Pair) Pair {
    if (!positive(size)) return .{ 0, 0 };
    return .{ size[0] & ~@as(i32, 1), size[1] & ~@as(i32, 1) };
}

fn pixels(value: i64, scale: f64) i32 {
    return std.math.lossyCast(i32, @round(@as(f64, @floatFromInt(value)) * scale));
}

fn workspace(monitors: []const Monitor, rects: []const Rect, grant: Grant, sources: []Source) void {
    if (grant.positioned or rects.len < 2 or !positive(grant.size)) return;
    var low: [2]i64 = @splat(std.math.maxInt(i64));
    var high: [2]i64 = @splat(std.math.minInt(i64));
    for (rects) |r| {
        if (r.width <= 0 or r.height <= 0) return;
        low = .{ @min(low[0], r.x), @min(low[1], r.y) };
        high = .{ @max(high[0], @as(i64, r.x) + r.width), @max(high[1], @as(i64, r.y) + r.height) };
    }
    const width = high[0] - low[0];
    const height = high[1] - low[1];
    const sw, const sh = grant.size;
    if (sw < width - 8 or sh < height - 8) return;
    const sx = @as(f64, @floatFromInt(sw)) / @as(f64, @floatFromInt(width));
    const sy = @as(f64, @floatFromInt(sh)) / @as(f64, @floatFromInt(height));
    if (@abs(sx - sy) * @as(f64, @floatFromInt(@min(width, height))) > 2.0) return;
    for (monitors, sources) |m, *source| {
        const r = m.rect;
        if (r.width <= 0 or r.height <= 0) continue;
        const left = pixels(@as(i64, r.x) - low[0], sx);
        const top = pixels(@as(i64, r.y) - low[1], sy);
        if (left < 0 or left >= sw or top < 0 or top >= sh) continue;
        const size = even(.{ @min(sw - left, pixels(r.width, sx)), @min(sh - top, pixels(r.height, sy)) });
        if (!positive(size)) continue;
        source.* = .{ .status = .cropped, .node = grant.node, .size = size, .crop = .{ left, top, sw - left - size[0], sh - top - size[1] } };
    }
}

pub fn map(mptr: [*]const Monitor, count: usize, rptr: [*]const Rect, rc: usize, gptr: [*]const Grant, gc: usize, result: [*]Source) callconv(.c) void {
    const monitors = mptr[0..count];
    const sources = result[0..count];
    @memset(sources, .{});
    for (gptr[0..gc]) |grant| switch (match(monitors, grant)) {
        .none => if (gc == 1) workspace(monitors, rptr[0..rc], grant, sources),
        .ambiguous => {},
        .one => |index| {
            const out = &sources[index];
            if (out.status != .missing) {
                out.* = .{ .status = .ambiguous };
                continue;
            }
            const m = monitors[index];
            out.* = .{ .status = .direct, .node = grant.node, .size = even(if (logicalSize(m, grant.size) and positive(m.native)) m.native else grant.size) };
        },
    };
}

pub fn text(s: []const u8) Text {
    return .{ .ptr = s.ptr, .len = s.len };
}

test "identical monitors require an unambiguous connector or position" {
    const rects = [_]Rect{ .{ .x = 0, .y = 0, .width = 1067, .height = 1707 }, .{ .x = -1067, .y = 0, .width = 1067, .height = 1707 } };
    const monitors = [_]Monitor{ .{ .name = text("DP-1"), .rect = rects[0], .native = .{ 1600, 2560 } }, .{ .name = text("DP-2"), .rect = rects[1], .native = .{ 1600, 2560 } } };
    var grant: Grant = .{ .id = text("opaque"), .mapping_id = text(""), .origin = .{ 0, 0 }, .size = .{ 1066, 1706 }, .node = 88, .positioned = false };
    var sources: [2]Source = undefined;
    try std.testing.expect(match(&monitors, grant) == .ambiguous);
    grant.positioned = true;
    grant.origin = .{ -1067, 0 };
    try std.testing.expectEqual(@as(usize, 1), match(&monitors, grant).one);
    grant.origin = .{ 123, 0 };
    try std.testing.expect(match(&monitors, grant) == .none);
    grant.mapping_id = text("DP-1");
    map(&monitors, 2, &rects, 2, &.{grant}, 1, &sources);
    try std.testing.expect(sources[0].status == .direct and sources[1].status == .missing);
    try std.testing.expectEqual(Pair{ 1600, 2560 }, sources[0].size);
    try std.testing.expectEqual(@as(u32, 88), sources[0].node);
    map(&monitors, 2, &rects, 2, &.{ grant, grant, grant }, 3, &sources);
    try std.testing.expect(sources[0].status == .ambiguous);
    grant.id = text("DP-2");
    try std.testing.expect(match(&monitors, grant) == .ambiguous);
}

test "a scaled workspace with negative origins gives each monitor its own even crop" {
    const rects = [_]Rect{ .{ .x = -100, .y = -50, .width = 100, .height = 250 }, .{ .x = 0, .y = 0, .width = 200, .height = 150 } };
    const monitors = [_]Monitor{ .{ .name = text("A"), .rect = rects[0], .native = .{ 200, 500 } }, .{ .name = text("B"), .rect = rects[1], .native = .{ 400, 300 } } };
    var grant: Grant = .{ .id = text(""), .mapping_id = text(""), .origin = .{ 0, 0 }, .size = .{ 600, 500 }, .node = 123, .positioned = false };
    var out: [2]Source = undefined;
    map(&monitors, 2, &rects, 2, &.{grant}, 1, &out);
    try std.testing.expect(out[0].status == .cropped and out[1].status == .cropped);
    try std.testing.expectEqual([4]i32{ 0, 0, 400, 0 }, out[0].crop);
    try std.testing.expectEqual([4]i32{ 200, 100, 0, 100 }, out[1].crop);
    try std.testing.expectEqual(Pair{ 400, 300 }, out[1].size);
    grant.size = .{ 600, 400 };
    map(&monitors, 2, &rects, 2, &.{grant}, 1, &out);
    try std.testing.expect(out[0].status == .missing and out[1].status == .missing);
}

pub const Edge = enum(u8) { all, right, left, top, bottom };
const EmitBarrier = *const fn (*anyopaque, Edge, i32, i32, i32, i32) callconv(.c) void;
const Extent = struct {
    low: i32,
    high: i32,
    start: i32,
    end: i32,

    fn from(rect: Rect, vertical: bool) ?Extent {
        if (rect.width <= 0 or rect.height <= 0) return null;
        const right = std.math.add(i32, rect.x, rect.width) catch return null;
        const bottom = std.math.add(i32, rect.y, rect.height) catch return null;
        return if (vertical)
            .{ .low = rect.x, .high = right, .start = rect.y, .end = bottom }
        else
            .{ .low = rect.y, .high = bottom, .start = rect.x, .end = right };
    }
};

// The portal takes inclusive endpoints along a barrier and the coordinate of
// the pixel boundary across it. Keep intervals half-open until emission.
pub fn barriers(ptr: [*]const Rect, count: usize, selected: Edge, ctx: *anyopaque, emit: EmitBarrier) callconv(.c) void {
    const zones = ptr[0..count];
    for ([_]Edge{ .left, .right, .top, .bottom }) |direction| {
        if (selected != .all and selected != direction) continue;
        const vertical = direction == .left or direction == .right;
        const positive_side = direction == .right or direction == .bottom;
        var outer: i32 = if (positive_side) std.math.minInt(i32) else std.math.maxInt(i32);
        if (selected != .all) {
            for (zones) |zone| {
                const r = Extent.from(zone, vertical) orelse continue;
                outer = if (positive_side) @max(outer, r.high) else @min(outer, r.low);
            }
        }
        for (zones, 0..) |zone, i| {
            const r = Extent.from(zone, vertical) orelse continue;
            const line = if (positive_side) r.high else r.low;
            if (selected != .all and line != outer) continue;
            var pos = r.start;
            while (pos < r.end) {
                var covered_until = pos;
                var next_start = r.end;
                for (zones, 0..) |candidate, j| {
                    if (i == j) continue;
                    const other = Extent.from(candidate, vertical) orelse continue;
                    // Fractional scaling can leave a one-logical-pixel gap at a shared seam.
                    // A neighbour covers the outward pixel, or an earlier
                    // mirrored/overlapping zone already emits this same edge.
                    const blocks = if (positive_side)
                        (other.low <= line +| 1 and other.high > line) or (j < i and other.high == line)
                    else
                        (other.low < line and other.high >= line -| 1) or (j < i and other.low == line);
                    if (!blocks or other.end <= pos) continue;
                    if (other.start <= pos) {
                        covered_until = @max(covered_until, other.end);
                    } else {
                        next_start = @min(next_start, other.start);
                    }
                }
                if (covered_until > pos) {
                    pos = covered_until;
                    continue;
                }
                if (vertical) {
                    emit(ctx, direction, line, pos, line, next_start - 1);
                } else {
                    emit(ctx, direction, pos, line, next_start - 1, line);
                }
                pos = next_start;
            }
        }
    }
}

test "portrait and landscape seam retains only its exposed tail" {
    const Layout = struct {
        all: usize = 0,
        right: usize = 0,
        tail: usize = 0,
        fn record(ctx: *anyopaque, edge: Edge, x: i32, y: i32, x2: i32, y2: i32) callconv(.c) void {
            const result: *@This() = @ptrCast(@alignCast(ctx));
            result.all += 1;
            if (edge != .right) return;
            result.right += 1;
            if (x == 1600 and y == 2160 and x2 == 1600 and y2 == 2559) result.tail += 1;
        }
    };
    const portrait = Rect{ .x = 0, .y = 0, .width = 1600, .height = 2560 };
    const monitors = [_]Rect{ portrait, .{ .x = 1600, .y = 0, .width = 3840, .height = 2160 }, portrait };
    var edges: Layout = .{};
    barriers(&monitors, monitors.len, .all, &edges, Layout.record);
    try std.testing.expectEqual(@as(usize, 7), edges.all);
    try std.testing.expectEqual(@as(usize, 2), edges.right);
    try std.testing.expectEqual(@as(usize, 1), edges.tail);
    var rounded = monitors;
    rounded[1].x += 1;
    edges = .{};
    barriers(&rounded, rounded.len, .all, &edges, Layout.record);
    try std.testing.expectEqual(@as(usize, 7), edges.all);
    try std.testing.expectEqual(@as(usize, 1), edges.tail);
    edges = .{};
    barriers(&monitors, monitors.len, .right, &edges, Layout.record);
    try std.testing.expectEqual(@as(usize, 1), edges.all);
    try std.testing.expectEqual(@as(usize, 0), edges.tail);
    const displays = [_]Display{ .{ .rect = monitors[1], .id = 1 }, .{ .rect = portrait, .id = 2 } };
    var hit: Crossing = undefined;
    try std.testing.expect(crossing(&displays, displays.len, 1600, 2400, &hit));
    try std.testing.expectEqual(@as(u64, 2), hit.id);
    try std.testing.expectEqual(@as(f32, 1.0), hit.x);
    try std.testing.expectEqual(@as(f32, 0.9375), hit.y);
    try std.testing.expectEqual(@as(f64, 1568), hit.return_x);
    try std.testing.expectEqual(@as(f64, 2400), hit.return_y);
    var pos: [2]f64 = undefined;
    try std.testing.expect(returnPosition(&portrait, hit.x, hit.y, &pos));
    try std.testing.expectEqual([2]f64{ 1576, 2400 }, pos);
}

pub const Display = extern struct { rect: Rect, id: u64 };
pub const Crossing = extern struct {
    id: u64,
    x: f32,
    y: f32,
    return_x: f64,
    return_y: f64,
};

fn insetCoordinate(offset: f64, length: f64, local: f64, margin: f64) f64 {
    const inset = @min(margin, length * 0.25);
    return offset + std.math.clamp(local, inset, length - inset);
}

pub fn returnPosition(r: *const Rect, x: f32, y: f32, out: *[2]f64) callconv(.c) bool {
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or r.width <= 0 or r.height <= 0) return false;
    const w: f64 = @floatFromInt(r.width);
    const h: f64 = @floatFromInt(r.height);
    out.* = .{ insetCoordinate(@floatFromInt(r.x), w, x * w, 24), insetCoordinate(@floatFromInt(r.y), h, y * h, 24) };
    return true;
}

pub fn crossing(displays: [*]const Display, count: usize, x: f64, y: f64, out: *Crossing) callconv(.c) bool {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return false;
    var best = std.math.inf(f64);
    for (displays[0..count]) |display| {
        const r = display.rect;
        if (r.width <= 0 or r.height <= 0) continue;
        const left: f64 = @floatFromInt(r.x);
        const top: f64 = @floatFromInt(r.y);
        const width: f64 = @floatFromInt(r.width);
        const height: f64 = @floatFromInt(r.height);
        const px = std.math.clamp(x - left, 0, width);
        const py = std.math.clamp(y - top, 0, height);
        const dx = x - left - px;
        const dy = y - top - py;
        const distance = dx * dx + dy * dy;
        if (distance >= best) continue;
        best = distance;
        out.* = .{
            .id = display.id,
            .x = @floatCast(px / width),
            .y = @floatCast(py / height),
            .return_x = insetCoordinate(left, width, px, 32),
            .return_y = insetCoordinate(top, height, py, 32),
        };
    }
    return best < std.math.inf(f64);
}
