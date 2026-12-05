// The dynamic video header mixes network-order counters with little-endian
// IEEE-754 pose and gaze values. Its 60 wire bytes include no ABI padding.
const std = @import("std");
const schema = @import("pico_schema");
const Mode = schema.@"ps_rpc.PackageConfig.PackageType";
const Pose = extern struct { orientation: [4]f32, position: [3]f32 };
pub const Header = extern struct {
    frame_index: u32,
    pose: Pose,
    gaze_x: f32,
    gaze_y: f32,
    timestamp_ns: i64,
    stat_encode_start: u32,
    stat_encode_finish: u32,
    stat_present_cost: u32,
};
pub const Timing = extern struct { capture: i64, start_ms: i64, finish_ms: i64 };
fn writeFloats(out: []u8, values: []const f32) void {
    for (values, 0..) |v, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], @bitCast(v), .little);
}
fn readFloats(data: []const u8, out: []f32) void {
    for (out, 0..) |*v, i| v.* = @bitCast(std.mem.readInt(u32, data[i * 4 ..][0..4], .little));
}
fn writePose(out: *[28]u8, p: Pose) void {
    writeFloats(out[0..16], &p.orientation);
    writeFloats(out[16..28], &p.position);
}
fn readPose(in: *const [28]u8) Pose {
    var p: Pose = undefined;
    readFloats(in[0..16], &p.orientation);
    readFloats(in[16..28], &p.position);
    return p;
}
pub fn header(h: *const Header, out: *[60]u8) callconv(.c) void {
    std.mem.writeInt(u32, out[0..4], h.frame_index, .big);
    writePose(out[4..32], h.pose);
    writeFloats(out[32..40], &.{ h.gaze_x, h.gaze_y });
    std.mem.writeInt(i64, out[40..48], h.timestamp_ns, .big);
    std.mem.writeInt(u32, out[48..52], h.stat_encode_start, .big);
    std.mem.writeInt(u32, out[52..56], h.stat_encode_finish, .big);
    std.mem.writeInt(u32, out[56..60], h.stat_present_cost, .big);
}
pub fn parseHeader(data: *const [60]u8, out: *Header) callconv(.c) void {
    var gaze: [2]f32 = undefined;
    readFloats(data[32..40], &gaze);
    out.* = .{ .frame_index = std.mem.readInt(u32, data[0..4], .big), .pose = readPose(data[4..32]), .gaze_x = gaze[0], .gaze_y = gaze[1], .timestamp_ns = std.mem.readInt(i64, data[40..48], .big), .stat_encode_start = std.mem.readInt(u32, data[48..52], .big), .stat_encode_finish = std.mem.readInt(u32, data[52..56], .big), .stat_present_cost = std.mem.readInt(u32, data[56..60], .big) };
}

fn prefix(out: []u8, offset: *usize, comptime tag: u16, comptime size: usize) *[size]u8 {
    const start = offset.*;
    const slice = out[start..];
    std.mem.writeInt(u16, slice[0..2], tag, .big);
    std.mem.writeInt(u32, slice[2..6], size, .big);
    offset.* += 6 + size;
    return slice[6..][0..size];
}

// Both encoded-eye paths and the desktop encoder share this packetizer.
pub fn frame(mode: i32, stereo: bool, h: *const Header, timing: *const Timing, out: *[105]u8) callconv(.c) usize {
    switch (@as(Mode, @fromBackingInt(@intCast(mode)))) {
        .kRaw => return 0,
        .kDynamicExtension => {},
        else => {
            header(h, out[0..60]);
            return 60;
        },
    }
    std.mem.writeInt(u32, out[0..4], h.frame_index, .big);
    out[4] = if (stereo) 4 else 2;
    var offset: usize = 5;
    if (stereo) writePose(prefix(out, &offset, 1, 28), h.pose);
    const stats = prefix(out, &offset, 2, 24);
    std.mem.writeInt(i64, stats[0..8], h.timestamp_ns, .big);
    std.mem.writeInt(i64, stats[8..16], timing.capture, .big);
    std.mem.writeInt(i64, stats[16..24], 0, .big);
    const codec = prefix(out, &offset, 3, 16);
    std.mem.writeInt(i64, codec[0..8], timing.start_ms, .big);
    std.mem.writeInt(i64, codec[8..16], timing.finish_ms, .big);
    if (stereo) writeFloats(prefix(out, &offset, 9, 8), &.{ h.gaze_x, h.gaze_y });
    return offset;
}
