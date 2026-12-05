// Effective VR format used by the headset, SteamVR driver and encoder.
const std = @import("std");

const Format = extern struct { width: u32, height: u32, fps: u32, dp_mode: u32, bit_depth: u32, max_kbps: u32 };

pub fn resolve(width: u32, height: u32, fps: u32, dp: bool, clarity: u32, codec: i32, ten_bit: bool) callconv(.c) Format {
    const mode = if (dp) std.math.clamp(clarity, 1, 3) else 0;
    const resolution: [2]u32 = switch (mode) {
        1 => .{ 2800, 2588 },
        2 => .{ 4200, 3882 },
        3 => .{ 5600, 5176 },
        else => .{ std.math.clamp(width, 320, 8192) & ~@as(u32, 1), std.math.clamp(height, 320, 8192) & ~@as(u32, 1) },
    };
    return .{
        .width = resolution[0],
        .height = resolution[1],
        .fps = if (dp) 90 else std.math.clamp(fps, 30, 144),
        .dp_mode = mode,
        .bit_depth = if (codec == 2 and ten_bit) 10 else 8,
        .max_kbps = if (codec == 1) 1_000_000 else 600_000,
    };
}

pub const Settings = extern struct {
    format: Format,
    codec: i32,
    bitrate: u32,
    face_mode: i32,
    sharpen: u32,
    desktop_sharpen: u32,
    gamma: f32,
    color: [*]const u8,
    color_len: usize,
    face: bool,
    hands: bool,
    asw: bool,
    auto_bitrate: bool,
    frame_buffer: bool,
    super_resolution: bool,
    panel: bool,
    pch: bool,
};

const Joints = blk: {
    const joint_types = [_]u8{ 0, 1, 2, 4, 5, 9, 10, 11, 16, 17, 18, 19, 20, 21 };
    var joints: [joint_types.len]struct { jointType: u8, enableFlag: bool = false } = undefined;
    for (joint_types, &joints) |jt, *j| j.* = .{ .jointType = jt };
    break :blk joints;
};
const offset = .{ .x = 0, .y = 0, .z = 0, .pitch = 0, .yaw = 0, .roll = 0 };
const Emit = *const fn (*anyopaque, [*]const u8, usize) callconv(.c) void;

pub fn config(s: *const Settings, ctx: *anyopaque, emit: Emit) callconv(.c) bool {
    const dp = s.format.dp_mode != 0;
    const gamma: f64 = if (std.math.isFinite(s.gamma)) std.math.clamp(s.gamma, 0.5, 1.5) else 1.0;
    const codec: []const u8 = switch (s.codec) {
        2 => "hevc",
        3 => "av1",
        else => "avc",
    };
    const value = .{
        .game = .{
            .resolution = .{ .width = s.format.width, .height = s.format.height },
            .bitrateMbps = std.math.clamp(s.bitrate / 1000, 20, s.format.max_kbps / 1000),
            .autoBitrate = s.auto_bitrate,
            .codec = codec,
            .bitDepth = s.format.bit_depth,
            .bright = 1,
            .saturation = @as(f64, 1.2),
            .contrast = 1,
            .sharpenRate = @as(f64, @floatFromInt(@min(s.sharpen, 95))) / 100,
            .colorMode = s.color[0..s.color_len],
            .gamma = if (dp) gamma else 0.9 * gamma,
            .frameBuffer = s.frame_buffer,
            .asw = s.asw and !dp,
            .superResolution = s.super_resolution,
            .dpMode = s.format.dp_mode,
            .faceTrackingMode = if (s.face) s.face_mode else 0,
            .faceTrackingTransferProtocol = @as(u8, if (s.face) 2 else 0),
            .controllerSensitivity = 25,
            .hmdSensitivity = 33,
            .performancePanel = s.panel,
            .handTracking = s.hands,
            .alpha_extension = false,
            .depth_extension = false,
            .vstChromaKey = .{ .enabled = false, .algorithm = 3, .keyColor = [3]f64{ 1, 0.35, 0.37 }, .similarity = @as(f64, 0.1), .smoothness = @as(f64, 0.03), .spill = 0, .saturationGuard = @as(f64, 0.18), .svWeight = @as(f64, 0.25), .transparency = 1, .historyColors = [0]u32{}, .edgeSmoothing = true },
            .bodyTracker = Joints,
            .controllerOffset = .{ .left = offset, .right = offset },
        },
        .desktop = .{ .sharpenRate = @as(f64, @floatFromInt(@min(s.desktop_sharpen, 95))) / 100, .mipmapBias = @as(f64, -0.25), .clipboard = true, .privacyMode = false },
        .connect = .{ .autoConnect = true, .verification = false, .token = @as([]const u8, ""), .confirmWirelessConnect = false, .autoKmReverseControl = s.pch },
        .audio = .{ .mic = true, .micVolume = 50, .output = @as([]const u8, "both"), .changeDefaultMic = true, .micDenoise = true, .desktopSpatialAudioEnabled = false },
    };
    const bytes = std.json.Stringify.valueAlloc(std.heap.c_allocator, value, .{}) catch return false;
    defer std.heap.c_allocator.free(bytes);
    emit(ctx, bytes.ptr, bytes.len);
    return true;
}
