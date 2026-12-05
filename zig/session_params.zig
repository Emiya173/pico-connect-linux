// A headset confirms the advertised session by returning its receiving channels.
const std = @import("std");
const m = @import("messages.zig");
const s = m.schema;
const View = @import("service.zig").View;
pub const Expected = extern struct { request: View, session: View, event: View, content: i32 };
const Route = *const fn (*anyopaque, u8, [*]const u8, usize, u8) callconv(.c) void;

fn matches(expected: View, received: []const u8) bool {
    // Some firmware omits the correlation fields in an otherwise valid reply.
    return received.len == 0 or std.mem.eql(u8, expected.slice(), received);
}

pub fn confirm(expected: *const Expected, body: [*]const u8, len: usize, ctx: *anyopaque, route: Route) callconv(.c) i32 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const ack = m.decode(s.@"ps_rpc.pico_connect.SetStreamingSessionParamResponse", arena.allocator(), body[0..len]) catch return -1;
    if (!matches(expected.request, ack.request_id)) return 0;
    if (ack.result) |res| if (res.result_code != 0) return 0;
    const param = ack.session_param orelse return 0;
    if (!matches(expected.session, param.session_id)) return 0;
    const content = @backingInt(ack.content_type);
    if (content != 0 and content != expected.content) return 0;

    // Validate every channel before publishing any remap. 0 denotes no
    // channel in this direction. 254 belongs to the PRC1 transport handshake.
    inline for (.{ param.video_streams.items, param.audio_streams.items, param.event_streams.items }) |streams| {
        for (streams) |stream| {
            const conn = stream.connection_config orelse continue;
            if (conn.channel > 255 or conn.channel == 254) return -1;
        }
    }
    inline for (.{ param.video_streams.items, param.audio_streams.items, param.event_streams.items }, 0..) |streams, kind| {
        for (streams) |stream| {
            const conn = stream.connection_config orelse continue;
            if (conn.channel == 0 or conn.direction == .kSend) continue;
            if (kind == 2 and (expected.event.len == 0 or !std.mem.eql(u8, expected.event.slice(), stream.stream_id))) continue;
            route(ctx, kind, stream.stream_id.ptr, stream.stream_id.len, @intCast(conn.channel));
        }
    }
    return switch (expected.content) {
        2, 3 => 2,
        else => 1,
    };
}

pub const Format = extern struct {
    codec: i32,
    packet: i32,
    width: i32,
    height: i32,
    render_width: i32,
    render_height: i32,
    bitrate: i32,
    fps: i32,
    bit_depth: i32,
};
// ET-AADT uses the same horizontal/vertical scale selected by the render width.
// The Linux driver and the headset round each encoded dimension to a 64-pixel block.
fn encodedDimension(dim: u32, large: bool) i32 {
    const scaled = if (large) dim * 5 / 12 else dim / 2;
    return @intCast(@max(320, (scaled + 31) & ~@as(u32, 63)));
}

pub fn stereoFormat(width: u32, height: u32, fps: u32, bitrate: u32, codec: i32, packet: i32, asw: bool, ten_bit: bool) callconv(.c) Format {
    const effective = @import("settings.zig").resolve(width, height, fps, false, 0, codec, ten_bit);
    const large = effective.width >= 3000;
    return .{
        .codec = codec,
        .packet = packet,
        .width = encodedDimension(effective.width, large),
        .height = encodedDimension(effective.height, large),
        .render_width = @intCast(effective.width),
        .render_height = @intCast(effective.height),
        .bitrate = @intCast(@max(5000, @min(bitrate, effective.max_kbps) / 2)),
        .fps = @intCast(if (asw) @max(36, effective.fps / 2) else effective.fps),
        .bit_depth = @intFromBool(effective.bit_depth == 10),
    };
}

test "ET-AADT boundary, per-eye bitrate and ASW cadence" {
    const small = stereoFormat(2999, 2592, 90, 2000, 1, 3, true, true);
    try std.testing.expectEqual(@as(i32, 1472), small.width);
    try std.testing.expectEqual(@as(i32, 1280), small.height);
    try std.testing.expectEqual(@as(i32, 5000), small.bitrate);
    try std.testing.expectEqual(@as(i32, 45), small.fps);
    try std.testing.expectEqual(@as(i32, 0), small.bit_depth);
    const large = stereoFormat(3000, 2592, 72, 1000000, 2, 4, false, true);
    try std.testing.expectEqual(@as(i32, 1280), large.width);
    try std.testing.expectEqual(@as(i32, 1088), large.height);
    try std.testing.expectEqual(@as(i32, 300000), large.bitrate);
    try std.testing.expectEqual(@as(i32, 72), large.fps);
    try std.testing.expectEqual(@as(i32, 1), large.bit_depth);
}

pub const Video = extern struct { id: View, description: View, format: Format, channel: u8 };
pub const Endpoint = extern struct { id: View, channel: u8, direction: i32 };
pub const Plan = extern struct {
    request: View,
    session: View,
    description: View,
    config: View,
    connection: i32,
    content: i32,
    video: [*]const Video,
    video_count: usize,
    audio: [*]const Endpoint,
    audio_count: usize,
    events: [*]const Endpoint,
    event_count: usize,
    channels: u32,
    depth: u32,
    rate: u32,
};
const Reserve = *const fn (*anyopaque, usize) callconv(.c) ?[*]u8;
fn box(a: std.mem.Allocator, value: anytype) !*@TypeOf(value) {
    const p = try a.create(@TypeOf(value));
    p.* = value;
    return p;
}

fn connection(a: std.mem.Allocator, plan: *const Plan, channel: u8, direction: s.@"ps_rpc.Direction") !*s.@"ps_rpc.ConnectionConfig" {
    return box(a, s.@"ps_rpc.ConnectionConfig"{ .connection_type = @fromBackingInt(plan.connection), .channel = channel, .direction = direction });
}

fn build(a: std.mem.Allocator, p: *const Plan, ctx: *anyopaque, reserve: Reserve) !void {
    var session: s.@"ps_rpc.SessionParam" = .{ .session_id = p.session.slice(), .description = p.description.slice(), .connection_type = @fromBackingInt(p.connection) };
    for (p.video[0..p.video_count]) |v| {
        const f = v.format;
        try session.video_streams.append(a, .{
            .stream_id = v.id.slice(),
            .description = v.description.slice(),
            .video_codec_config = try box(a, s.@"ps_rpc.VideoCodecConfig"{
                .video_codec_type = @fromBackingInt(f.codec),
                .width = f.width,
                .height = f.height,
                .bitrate_kbps = f.bitrate,
                .fps = f.fps,
                .gop = @intCast(f.fps),
                .bit_depth = @fromBackingInt(f.bit_depth),
            }),
            .connection_config = try connection(a, p, v.channel, .kSend),
            .package_config = try box(a, s.@"ps_rpc.PackageConfig"{ .packet_type = @fromBackingInt(f.packet) }),
            .render_width = f.render_width,
            .render_height = f.render_height,
            .effective_width = f.width,
            .effective_height = f.height,
        });
    }
    var audio_codec: s.@"ps_rpc.AudioCodecConfig" = .{ .audio_codec_type = .kPcm, .channels = p.channels, .sample_depth = p.depth, .sample_rate = p.rate };
    var audio_packet: s.@"ps_rpc.PackageConfig" = .{ .packet_type = .kDynamic };
    for (p.audio[0..p.audio_count]) |audio| {
        try session.audio_streams.append(a, .{ .stream_id = audio.id.slice(), .connection_config = try connection(a, p, audio.channel, @fromBackingInt(audio.direction)), .audio_codec_config = &audio_codec, .package_config = &audio_packet });
    }
    for (p.events[0..p.event_count]) |event| {
        try session.event_streams.append(a, .{ .stream_id = event.id.slice(), .connection_config = try connection(a, p, event.channel, @fromBackingInt(event.direction)) });
    }
    const request: s.@"ps_rpc.pico_connect.SetStreamingSessionParamRequest" = .{ .request_id = p.request.slice(), .session_param = &session, .config_json = p.config.slice(), .content_type = @fromBackingInt(p.content) };
    try @import("events.zig").write(ctx, reserve, false, 0, "SetStreamingSessionParamRequest", &request);
}

pub fn encode(plan: *const Plan, ctx: *anyopaque, reserve: Reserve) callconv(.c) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    build(arena.allocator(), plan, ctx, reserve) catch return false;
    return true;
}
