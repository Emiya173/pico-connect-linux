//! Desktop switch requests and responses. Nested display records already
//! serialized by the host can be copied directly into the final packet.
const std = @import("std");
const m = @import("messages.zig");
const pb = @import("protobuf.zig");
const events = @import("events.zig");
const View = @import("service.zig").View;
const Op = enum(u8) { detect, launch, add, close, start, change, stop };
pub const base = [_][]const u8{ "StartDisplayDetect", "LaunchDisplay", "AddVirtualDisplay", "CloseDisplay", "StartDisplayStreaming", "ChangeDisplayStreamingParam", "StopDisplayStreaming" };
fn message(comptime op: Op, comptime suffix: []const u8) type {
    return @field(m.schema, "ps_rpc.pico_connect." ++ base[@backingInt(op)] ++ suffix);
}
pub const Request = extern struct { id: View, display: View, fps: u32, all: bool, op: Op };
const Append = *const fn (*anyopaque, View) callconv(.c) bool;

fn read(comptime op: Op, data: []const u8, ctx: *anyopaque, append: Append) !Request {
    const T = message(op, "Request");
    var req = Request{ .id = .from(""), .display = .from(""), .fps = 60, .all = false, .op = op };
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    if (op == .start or op == .change) {
        // Pass each original nested record to the graph owner without re-encoding it.
        var reader = pb.Reader{ .remaining = data };
        var value: T = .{};
        while (try reader.next()) |field| {
            if (field.number == m.fieldNumber(T, "streaming_params")) {
                if (field.value != .bytes or !append(ctx, .from(field.value.bytes))) return error.InvalidStream;
            } else try m.mergeField(arena.allocator(), &value, field, 0);
        }
        req.id = .from(value.request_id);
    } else {
        const value = try m.decode(T, arena.allocator(), data);
        req.id = .from(value.request_id);
        switch (op) {
            .launch => req.display = .from(value.display_id),
            .add => {
                const rate: i64 = value.frame_rate;
                req.fps = @intCast(std.math.clamp(if (rate > 1000) @divTrunc(rate + 500, 1000) else rate, 60, 240));
            },
            .close, .stop => {
                const ids = if (op == .stop) value.display_ids.items else value.display_id.items;
                for (ids) |id| if (!append(ctx, .from(id))) return error.InvalidDisplay;
                if (op == .stop) req.all = value.stop_all_flag or ids.len == 0;
            },
            else => {},
        }
    }
    return req;
}
pub fn parse(name: View, data: View, out: *Request, ctx: *anyopaque, append: Append) callconv(.c) i32 {
    inline for (base, 0..) |item, i| {
        if (std.mem.eql(u8, name.slice(), item ++ "Request")) {
            out.* = read(@as(Op, @fromBackingInt(i)), data.slice(), ctx, append) catch return -1;
            return 1;
        }
    }
    return 0;
}

fn write(comptime op: Op, request: View, items: []const View, failure: ?*const View, wrapped: bool, id: u32, ctx: *anyopaque, reserve: events.Reserve) !void {
    const T = message(op, "Response");
    const name = base[@backingInt(op)] ++ "Response";
    var status: m.schema.@"ps_rpc.Result" = if (failure) |e| .{ .result_code = -1, .description = e.slice() } else .{ .description = "Success" };
    const body: T = .{ .request_id = request.slice(), .result = &status };
    const extra = comptime switch (op) {
        .detect => m.fieldNumber(T, "display_infos"),
        .launch, .add => m.fieldNumber(T, "display_info"),
        .close => m.fieldNumber(T, "display_id"),
        .start, .change => m.fieldNumber(T, "streaming_params"),
        .stop => 0,
    };
    if (op == .stop and items.len != 0 or (op == .launch or op == .add) and items.len > 1) return error.InvalidCount;
    return writeRecords(name, body, extra, items, wrapped, id, ctx, reserve);
}
// Reuse serialized child records while encoding the parent directly to the wire buffer.
fn writeRecords(comptime name: []const u8, body: anytype, comptime extra: u29, items: []const View, wrapped: bool, id: u32, ctx: *anyopaque, reserve: events.Reserve) !void {
    var size = try m.encodedSize(&body);
    if (extra != 0) for (items) |item| {
        var tmp: [16]u8 = undefined;
        var tag = std.Io.Writer.fixed(&tmp);
        try pb.bytesHeader(&tag, extra, item.len);
        size = try std.math.add(usize, size, try std.math.add(usize, tag.end, item.len));
    };
    var prefix: [name.len + 64]u8 = undefined;
    const n = events.header(&prefix, prefix.len, if (wrapped) 4 else 0, 0, id, name.ptr, name.len, size);
    if (n == 0) return error.TooLarge;
    const packet = (reserve(ctx, n + size) orelse return error.OutOfMemory)[0 .. n + size];
    @memcpy(packet[0..n], prefix[0..n]);
    var writer = std.Io.Writer.fixed(packet[n..]);
    try m.encode(&writer, &body);
    if (extra != 0) for (items) |item| {
        try pb.bytesHeader(&writer, extra, item.len);
        try writer.writeAll(item.slice());
    };
}
pub fn finish(op: Op, request: View, items: [*]const View, count: usize, failure: ?*const View, wrapped: bool, id: u32, ctx: *anyopaque, reserve: events.Reserve) callconv(.c) bool {
    switch (op) {
        inline else => |kind| write(kind, request, items[0..count], failure, wrapped, id, ctx, reserve) catch return false,
    }
    return true;
}

pub fn windowMap(display: View, x: f32, y: f32, size: ?*const [2]f32, ctx: *anyopaque, reserve: events.Reserve) callconv(.c) bool {
    const dimensions = if (size) |s| s.* else [2]f32{ 1920, 1080 };
    const event = m.schema.@"ps_rpc.pico_connect.PCHWindowMapEvent"{
        .container_id = display.slice(),
        .display_id = display.slice(),
        .desktop_origin_x = x,
        .desktop_origin_y = y,
        .desktop_width = dimensions[0],
        .desktop_height = dimensions[1],
    };
    events.write(ctx, reserve, false, 0, "PCHWindowMapEvent", &event) catch return false;
    return true;
}

const ReportKind = enum(u8) { clipboard, window, config, command, wireless, statistics, desktop_stats };
const Report = extern struct {
    a: View = .from(""),
    b: View = .from(""),
    c: View = .from(""),
    n: i64 = 0,
    m: i64 = 0,
    k: i64 = 0,
    kind: ReportKind,
};
const reports = std.StaticStringMap(ReportKind).initComptime(.{
    .{ "ClipboardUpdateEvent", .clipboard },                      .{ "PCHWindowMapEvent", .window },          .{ "ChangeConfigEvent", .config },
    .{ "DynamicCommandEvent", .command },                         .{ "DesktopStreamingHmdEvent", .wireless }, .{ "UpdateStreamingStatisticsEvent", .statistics },
    .{ "UpdateDesktopStreamingStatisticsEvent", .desktop_stats },
});
pub fn report(name: View, data: View, out: *Report) callconv(.c) i32 {
    const kind = reports.get(name.slice()) orelse return 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    out.* = .{ .kind = kind };
    inline for (comptime reports.keys()) |key| {
        if (kind == comptime reports.get(key).?) {
            const T = @field(m.schema, "ps_rpc.pico_connect." ++ key);
            const ev = m.decode(T, arena.allocator(), data.slice()) catch return -1;
            switch (comptime reports.get(key).?) {
                .clipboard => {
                    out.a = .from(ev.mime_type);
                    out.n = @intCast(ev.text.len);
                },
                .window => {
                    out.a = .from(ev.display_id);
                    out.n = @intFromBool(ev.delete);
                },
                .config => out.a = .from(ev.contents),
                .command => out.a = .from(ev.command),
                .wireless => {
                    out.a = .from(ev.wireless_channel);
                    out.b = .from(ev.wireless_rssi);
                    out.c = .from(ev.wireless_speed);
                },
                .statistics => out.n = ev.timestamp_ms,
                .desktop_stats => {
                    out.n = ev.frame_rate;
                    out.m = ev.bitrate_kbps;
                    out.k = ev.total_delay;
                },
            }
            return 1;
        }
    }
    unreachable;
}
pub fn layout(data: View, ctx: *anyopaque, move: *const fn (*anyopaque, View, f32, f32) callconv(.c) void) callconv(.c) isize {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const ev = m.decode(m.schema.@"ps_rpc.pico_connect.ChangeDisplayWindowLayoutEvent", arena.allocator(), data.slice()) catch return -1;
    for (ev.window_layouts.items) |item| move(ctx, .from(item.display_id), item.origin_x, item.origin_y);
    return @intCast(ev.window_layouts.items.len);
}

pub fn updateLayout(items: [*]const View, len: usize, ctx: *anyopaque, reserve: events.Reserve) callconv(.c) bool {
    const Event = m.schema.@"ps_rpc.pico_connect.UpdateDisplayLayoutEvent";
    writeRecords("UpdateDisplayLayoutEvent", Event{}, m.fieldNumber(Event, "display_info"), items[0..len], false, 0, ctx, reserve) catch return false;
    return true;
}
pub fn inputDevice(kind: i32, key: i32, down: bool, relative: ?*const [3]f32, absolute: ?*const [3]f32, ctx: *anyopaque, reserve: events.Reserve) callconv(.c) bool {
    const Vector = m.schema.@"ps_rpc.Vector";
    var rel: Vector = if (relative) |r| .{ .x = r[0], .y = r[1], .z = r[2] } else .{};
    var abs: Vector = if (absolute) |r| .{ .x = r[0], .y = r[1], .z = r[2] } else .{};
    const event = m.schema.@"ps_rpc.pico_connect.InputDeviceEvent"{ .type = @fromBackingInt(kind), .keycode = key, .down = down, .relative = if (relative != null) &rel else null, .absolute = if (absolute != null) &abs else null };
    events.write(ctx, reserve, false, 0, "InputDeviceEvent", &event) catch return false;
    return true;
}
