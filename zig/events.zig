// Event stream messages may travel directly on a switch channel or inside an RPC envelope.
const std = @import("std");
const m = @import("messages.zig");
const pb = @import("protobuf.zig");
const rpc = @import("rpc.zig");
const Event = m.schema.@"ps_rpc.EventMessage";
const maximum = 32 * 1024 * 1024;

pub const Span = extern struct {
    offset: usize,
    length: usize,

    pub fn within(data: []const u8, value: []const u8) Span {
        return .{ .offset = if (value.len == 0) 0 else @intFromPtr(value.ptr) - @intFromPtr(data.ptr), .length = value.len };
    }
};

pub const Parts = extern struct { name: Span, contents: Span };

pub fn read(ptr: [*]const u8, len: usize, compatible: bool, out: *Parts) callconv(.c) i32 {
    const data = ptr[0..len];
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const event = if (compatible) blk: {
        const notify = m.decode(m.schema.@"ps_rpc.CompatibleServiceEventNotify", arena.allocator(), data) catch return -1;
        break :blk (notify.event orelse return 0).*;
    } else m.decode(Event, arena.allocator(), data) catch return -1;
    out.* = .{ .name = .within(data, event.event_type), .contents = .within(data, event.contents) };
    return 1;
}

// Produce both prefixes directly into the caller's outgoing allocation. The
// typed event contents can then be encoded in place by either language.
pub fn header(ptr: [*]u8, capacity: usize, kind: u8, cmd: u32, id: u32, name: [*]const u8, name_len: usize, body_len: usize) callconv(.c) usize {
    if (body_len > maximum or name_len > maximum) return 0;
    const event: Event = .{ .event_type = name[0..name_len] };
    var contents_header: [16]u8 = undefined;
    var prefix = std.Io.Writer.fixed(&contents_header);
    if (body_len != 0) pb.bytesHeader(&prefix, m.fieldNumber(Event, "contents"), body_len) catch unreachable;
    const event_size = (m.encodedSize(&event) catch return 0) + prefix.end + body_len;
    if (event_size > maximum) return 0;
    var writer = std.Io.Writer.fixed(ptr[0..capacity]);
    if (kind != 0) {
        const rpc_kind = std.enums.fromInt(rpc.Kind, kind) orelse return 0;
        rpc.header(&writer, rpc_kind, cmd, id, 0, event_size) catch return 0;
    }
    m.encode(&writer, &event) catch return 0;
    writer.writeAll(prefix.buffered()) catch return 0;
    if (writer.end + body_len > maximum) return 0;
    return writer.end;
}

pub const Reserve = *const fn (*anyopaque, usize) callconv(.c) ?[*]u8;
// Encode directly into the transport allocation for either switch envelope.
pub fn write(ctx: *anyopaque, reserve: Reserve, wrapped: bool, id: u32, comptime name: []const u8, body: anytype) !void {
    return writeEnvelope(ctx, reserve, if (wrapped) 4 else 0, 0, id, name, body);
}

pub fn writeEnvelope(ctx: *anyopaque, reserve: Reserve, kind: u8, cmd: u32, id: u32, comptime name: []const u8, body: anytype) !void {
    const size = try m.encodedSize(body);
    var prefix: [name.len + 64]u8 = undefined;
    const n = header(&prefix, prefix.len, kind, cmd, id, name.ptr, name.len, size);
    if (n == 0) return error.TooLarge;
    const packet = (reserve(ctx, n + size) orelse return error.OutOfMemory)[0 .. n + size];
    @memcpy(packet[0..n], prefix[0..n]);
    var writer = std.Io.Writer.fixed(packet[n..]);
    try m.encode(&writer, body);
    std.debug.assert(writer.end == size);
}

const HostOp = enum(u8) { face, eyes, hands, half, pch, focus, config, steamvr, haptic };
const HostNotice = extern struct {
    text: @import("service.zig").View,
    display: u64,
    values: [3]f32,
    number: i32,
    flag: bool,
    op: HostOp,
};
pub fn hostNotice(msg: *const HostNotice, ctx: *anyopaque, reserve: Reserve) callconv(.c) bool {
    const s = m.schema;
    (switch (msg.op) {
        .face => write(ctx, reserve, false, 0, "ChangeFaceTrackingStateEvent", &s.@"ps_rpc.ChangeFaceTrackingStateEvent"{ .enable_flag = msg.flag, .facial_simulation_mode = if (msg.flag) msg.number else 0 }),
        .eyes => write(ctx, reserve, false, 0, "ChangeEyeTrackingStateEvent", &s.@"ps_rpc.ChangeEyeTrackingStateEvent"{ .enable_flag = msg.flag }),
        .hands => write(ctx, reserve, false, 0, "ChangeHandTrackingStateEvent", &s.@"ps_rpc.ChangeHandTrackingStateEvent"{ .enable_flag = msg.flag }),
        .half => write(ctx, reserve, false, 0, "ChangeHalfFrameRateFlagEvent", &s.@"ps_rpc.pico_connect.ChangeHalfFrameRateFlagEvent"{ .half_frame_rate_flag = msg.flag }),
        .pch => write(ctx, reserve, false, 0, "PCHEnableEvent", &s.@"ps_rpc.pico_connect.PCHEnableEvent"{ .enable = msg.flag }),
        .focus => write(ctx, reserve, false, 0, "PCHRequestEvent", &s.@"ps_rpc.pico_connect.PCHRequestEvent"{ .active = msg.flag, .cursor_screen_object_id = msg.display, .mouse_position_x = msg.values[0], .mouse_position_y = msg.values[1] }),
        .config => write(ctx, reserve, false, 0, "ChangeConfigEvent", &s.@"ps_rpc.pico_connect.ChangeConfigEvent"{ .contents = msg.text.slice() }),
        .steamvr => write(ctx, reserve, false, 0, "UpdateSteamVRStateEvent", &s.@"ps_rpc.pico_connect.UpdateSteamVRStateEvent"{ .steamvr_state = @fromBackingInt(msg.number) }),
        .haptic => writeEnvelope(ctx, reserve, 2, 201, 0, "ControllerVibrationEvent", &s.@"ps_rpc.ControllerVibrationEvent"{ .side_type = @fromBackingInt(msg.number), .amplitude = msg.values[0], .duration = msg.values[1], .frequency = msg.values[2] }),
    }) catch return false;
    return true;
}
