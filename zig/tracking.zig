// Native headset telemetry. A pose batch is decoded transactionally with fixed
// scratch space, even if the headset sends many samples for the same device.
const std = @import("std");
const m = @import("messages.zig");
const pb = @import("protobuf.zig");
const s = m.schema;

fn vector(v: ?*s.@"ps_rpc.Vector") [3]f32 {
    return if (v) |p| .{ p.x, p.y, p.z } else .{ 0, 0, 0 };
}
fn rotation(v: ?*s.@"ps_rpc.Quaternion") [4]f32 {
    return if (v) |p| .{ p.x, p.y, p.z, p.w } else .{ 0, 0, 0, 1 };
}

const Pose = extern struct {
    active: bool,
    timestamp: i64,
    position: [3]f32,
    orientation: [4]f32,
    linear: [3]f32,
    angular: [3]f32,
    flags: u64,

    fn from(p: s.@"ps_rpc.DevicePose") Pose {
        return .{ .active = p.active, .timestamp = p.timestamp_ns, .position = vector(p.position), .orientation = rotation(p.rotation), .linear = vector(if (p.linear) |motion| motion.velocity else null), .angular = vector(if (p.angular) |motion| motion.velocity else null), .flags = p.location_flags };
    }
};

pub fn device(ptr: [*]const u8, len: usize, out: *Pose) callconv(.c) bool {
    var scratch: [1024]u8 = undefined;
    var a = std.heap.FixedBufferAllocator.init(&scratch);
    const pose = m.decode(s.@"ps_rpc.DevicePose", a.allocator(), ptr[0..len]) catch return false;
    out.* = .from(pose);
    return true;
}

pub const Poses = extern struct {
    present: u8 = 0,
    clear_controllers: u8 = 0,
    samples: [3]Pose = @splat(std.mem.zeroes(Pose)),
};

pub fn devices(ptr: [*]const u8, len: usize, out: *Poses) callconv(.c) bool {
    const Event = s.@"ps_rpc.DevicePoseEvent";
    var reader: pb.Reader = .{ .remaining = ptr[0..len] };
    var updates: Poses = .{};
    var primary_head = false;
    while (reader.next() catch return false) |f| {
        switch (f.number) {
            m.fieldNumber(Event, "pose_arr") => {
                if (f.value != .bytes) return false;
                var scratch: [1024]u8 = undefined;
                var a = std.heap.FixedBufferAllocator.init(&scratch);
                const p = m.decode(s.@"ps_rpc.DevicePose", a.allocator(), f.value.bytes) catch return false;
                const index: u2 = switch (p.device_type) {
                    .kDeviceTypeHead => blk: {
                        primary_head = true;
                        break :blk 0;
                    },
                    .kDeviceTypeHeadBackup => if (primary_head) continue else 0,
                    .kDeviceTypeHandController => switch (p.hand_side orelse continue) {
                        .kSideLeft => 1,
                        .kSideRight => 2,
                        else => continue,
                    },
                    else => continue,
                };
                const bit = @as(u8, 1) << index;
                updates.present |= bit;
                if (index != 0 and !p.active) updates.clear_controllers |= bit;
                updates.samples[index] = .from(p);
            },
            m.fieldNumber(Event, "timestamp_ns") => if (f.value != .integer) return false,
            else => {},
        }
    }
    out.* = updates;
    return true;
}

pub const Eyes = extern struct {
    active: bool,
    timestamp: i64,
    left: [3]f32,
    right: [3]f32,
    combined: [3]f32,
    left_open: f32,
    right_open: f32,
    left_pupil: f32,
    right_pupil: f32,
    left_uv: [2]f32,
    right_uv: [2]f32,
};

fn finite(v: f32, low: f32, high: f32) f32 {
    return if (std.math.isFinite(v)) std.math.clamp(v, low, high) else 0;
}
fn gaze(v: *s.@"ps_rpc.Vector") [3]f32 {
    return .{ finite(v.x, -10, 10), finite(v.y, -10, 10), finite(v.z, -10, 10) };
}
fn uv(x: f32, y: f32) [2]f32 {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return .{ 0.5, 0.5 };
    return .{ (1 + std.math.clamp(x, -1, 1)) * 0.5, 1 - (1 + std.math.clamp(y, -1, 1)) * 0.5 };
}

pub fn eyes(ptr: [*]const u8, len: usize, out: *Eyes) callconv(.c) bool {
    // All submessages in EyeTrackingDataEvent are singular with scalar fields.
    var scratch: [2048]u8 = undefined;
    var a = std.heap.FixedBufferAllocator.init(&scratch);
    const ev = m.decode(s.@"ps_rpc.EyeTrackingDataEvent", a.allocator(), ptr[0..len]) catch return false;
    out.timestamp = ev.timestamp_ns;
    out.active = ev.et_pico_available and ev.et_pico != null;
    if (out.active) {
        const e = ev.et_pico.?;
        if (e.left_eye_gaze_vector) |v| out.left = gaze(v);
        if (e.right_eye_gaze_vector) |v| out.right = gaze(v);
        if (e.combined_eye_gaze_vector) |v| out.combined = gaze(v);
        out.left_open = finite(e.left_eye_openness, 0, 1);
        out.right_open = finite(e.right_eye_openness, 0, 1);
        out.left_pupil = finite(e.left_eye_pupil_dilation, 0, 1);
        out.right_pupil = finite(e.right_eye_pupil_dilation, 0, 1);
    }
    if (ev.gaze_data) |g| {
        out.left_uv = uv(g.left_eye_gaze_x, g.left_eye_gaze_y);
        out.right_uv = uv(g.right_eye_gaze_x, g.right_eye_gaze_y);
    }
    return true;
}

test "head prediction takes priority and invalid late data leaves the batch unapplied" {
    const primary = [_]u8{ 10, 4, 8, 1, 32, 7 };
    const backup = [_]u8{ 10, 4, 8, 4, 32, 8 };
    const ev = primary ++ backup;
    var out: Poses = .{};
    try std.testing.expect(devices(&ev, ev.len, &out));
    try std.testing.expectEqual(@as(i64, 7), out.samples[0].timestamp);
    const bad = backup ++ [_]u8{10};
    try std.testing.expect(!devices(&bad, bad.len, &out));
    try std.testing.expectEqual(@as(i64, 7), out.samples[0].timestamp);
}

const Face = s.@"ps_rpc.FacialSimulationDataEvent";
pub const FaceSample = extern struct {
    timestamp: i64,
    active: bool,
    upper_valid: bool,
    lower_valid: bool,
    weights: [*]const f32,
    count: usize,
    lips: [*]const f32,
    lip_count: usize,
};
const FaceSink = *const fn (*anyopaque, *const FaceSample) callconv(.c) void;

pub fn face(ptr: [*]const u8, len: usize, ctx: *anyopaque, sink: FaceSink) callconv(.c) bool {
    var scratch: [2048]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    var large = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer large.deinit();
    const data = ptr[0..len];
    const event = m.decode(Face, fixed.allocator(), data) catch |err| switch (err) {
        error.OutOfMemory => m.decode(Face, large.allocator(), data) catch return false,
        else => return false,
    };
    const weights = event.face_expression_weight.items;
    const lips = event.lip_expression_data.items;
    sink(ctx, &.{ .timestamp = event.timestamp_ns, .active = event.is_active, .upper_valid = event.upper_face_data_valid, .lower_valid = event.lower_face_data_valid, .weights = weights.ptr, .count = weights.len, .lips = lips.ptr, .lip_count = lips.len });
    return true;
}
