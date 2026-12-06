const std = @import("std");

const CodecArg = enum(i32) { h264 = 1, h265 = 2, av1 = 3 };
const EncoderArg = enum(u8) { auto, nvenc, vaapi, software };
const CaptureArg = enum(u8) { auto, x11, pipewire, @"test" };
const PackageArg = enum(i32) { dynamic_extension = 4, dynamic = 3, raw = 2 };
const VrSourceArg = enum(u8) { auto, steamvr, @"test" };

// C ABI shared with the host. Text fields borrow NUL-terminated argv or static defaults.
pub const Options = extern struct {
    name: ?[*:0]const u8 = null,
    os_type: [*:0]const u8 = "Windows",
    port: u16 = 56137,
    codec: CodecArg = .h265,
    encoder: EncoderArg = .auto,
    capture: CaptureArg = .auto,
    select_displays: bool = false,
    package: PackageArg = .dynamic_extension,
    desktop_fps: u32 = 60,
    desktop_bitrate: u32 = 25_000,
    vr_width: u32 = 3840,
    vr_height: u32 = 3840,
    vr_fps: u32 = 90,
    vr_bitrate: u32 = 200_000,
    bit_depth_10: bool = false,
    asw: bool = false,
    super_resolution: bool = false,
    sharpen_rate: u32 = 20,
    desktop_sharpen: u32 = 0,
    gamma: f32 = 1.0,
    color_mode: [*:0]const u8 = "default",
    auto_bitrate: bool = false,
    no_frame_buffer: bool = false,
    performance_panel: bool = false,
    no_pch: bool = false,
    vr_source: VrSourceArg = .auto,
    no_face_tracking: bool = false,
    face_mode: i32 = 2,
    no_eye_tracking: bool = false,
    no_hand_tracking: bool = false,
    dpvr: bool = false,
    dpvr_clarity: u32 = 3,
    dpvr_rotation: u32 = 0,
    osc_target: [*:0]const u8 = "127.0.0.1:9000",
    no_osc: bool = false,
    no_usb: bool = false,
    usb_only: bool = false,
    connect: ?[*:0]const u8 = null,
    vr_ipc_socket: ?[*:0]const u8 = null,
    install_steamvr: bool = false,
    with_vk_layer: bool = false,
    unregister_steamvr: bool = false,

    pub fn normalize(opts: *Options) void {
        opts.sharpen_rate = @min(opts.sharpen_rate, 100);
        opts.desktop_sharpen = @min(opts.desktop_sharpen, 100);
        opts.gamma = if (std.math.isFinite(opts.gamma)) std.math.clamp(opts.gamma, 0.5, 1.5) else 1;
        opts.dpvr_clarity = std.math.clamp(opts.dpvr_clarity, 1, 3);
        opts.dpvr_rotation = @min(opts.dpvr_rotation, 3);
        opts.face_mode = switch (opts.face_mode) {
            1, 2, 4, 8 => opts.face_mode,
            else => 2,
        };
    }
};

const initial: Options = .{};
pub fn defaults(size: usize) callconv(.c) ?*const Options {
    return if (size == @sizeOf(Options)) &initial else null;
}
pub fn preset(width: u32) callconv(.c) [*:0]const u8 {
    return switch (width) {
        0...1800 => "smooth",
        1801...2050 => "sd",
        2051...2400 => "hd",
        2401...2850 => "ultra",
        2851...3300 => "uhd",
        3301...3900 => "uhdplus",
        3901...4750 => "legend",
        else => "legendplus",
    };
}
