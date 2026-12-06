const std = @import("std");

const Options = @import("options.zig").Options;

const help =
    \\Usage: pico-connect-linux [OPTIONS]
    \\  --name <value>  Device name shown inside PICO Connect on the headset (defaults to `<hostname> (Linux)`)
    \\  --os-type <value>  Advertised OS type ("Windows" unlocks BOTH Desktop & VR modes on PICO headsets)
    \\  --port <value>  TCP service port to bind (default 56137 for firewall rules; 0 = OS ephemeral port)
    \\  --codec <value>  Video codec (default H.265 / HEVC for sharp high-resolution VR & Desktop)
    \\  --encoder <value>  Hardware/software encoder backend
    \\  --capture <value>  Desktop capture backend
    \\  --select-displays  Choose Wayland displays at host startup even if a previous selection is saved
    \\  --package <value>  Video packetization mode
    \\  --desktop-fps <value>  Desktop target FPS
    \\  --desktop-bitrate <value>  Desktop target bitrate (kbps)
    \\  --vr-width <value>  VR per-eye width (up to 8192; 3840 -> 1600 ET-AADT native 4K-class fovea sharpness)
    \\  --vr-height <value>  VR per-eye height (up to 8192; 3840 -> 1600 ET-AADT native 4K-class fovea sharpness)
    \\  --vr-fps <value>  VR target FPS (72 / 90 / 120)
    \\  --vr-bitrate <value>  VR total bitrate across both eyes in kbps (H.264 up to 1,000,000; H.265/AV1 up to 600,000)
    \\  --bit-depth-10  Enable 10-bit HEVC encoding (effective when --codec h265)
    \\  --asw  Enable SSW / ASW half-frame-rate interpolation on headset
    \\  --super-resolution  Enable headset-side Super Resolution
    \\  --sharpen-rate <value>  VR sharpening intensity (0..100, default 20 for clean detail without micro-shimmer)
    \\  --desktop-sharpen <value>  Desktop sharpening intensity (0..100, official default 0)
    \\  --gamma <value>  Display gamma (0.5..1.5, official default 1.0)
    \\  --color-mode <value>  Color mode (default, vivid, bright, natural)
    \\  --auto-bitrate  Enable dynamic auto bitrate
    \\  --no-frame-buffer  Disable frame buffering
    \\  --performance-panel  Show headset performance overlay panel
    \\  --no-pch  Disable PC-to-HMD reverse keyboard/mouse sharing (PCH)
    \\  --vr-source <value>  VR frame source (auto = SteamVR Direct-Mode / Vulkan SHM with 6DoF test scene fallback)
    \\  --no-face-tracking  Disable PICO Face Tracking
    \\  --face-mode <value>  PICO Face Tracking mode (1=Face52, 2=HybridFace+Lips+Eye, 4=Face+Lips, 8=LipsOnly)
    \\  --no-eye-tracking  Disable PICO Eye Tracking
    \\  --no-hand-tracking  Disable PICO Hand Tracking passthrough (enabled by default for Space Pro / controller-less mode)
    \\  --dpvr-only  Wired DP-VR: DisplayPort video and USB tracking/control, with LAN connections disabled
    \\  --dpvr  Enable lossless DisplayPort Direct Mode (DP-VR: 5176x2804@90Hz via Vulkan DRM Lease, no video encoding)
    \\  --dpvr-clarity <value>  DP-VR clarity mode (1 = 2800x2588, 2 = 4200x3882 AADT, 3 = 5600x5176 ET-AADT)
    \\  --dpvr-rotation <value>  DP-VR eye panel rotation inside 5176x2800 frame (0 = 90 CW, 1 = 90 CCW, 2 = 0 deg, 3 = 180 deg)
    \\  --osc-target <value>  VRChat OSC UDP target for face & eye tracking
    \\  --no-osc  Disable VRChat OSC forwarding
    \\  --no-usb  Disable automatic USB bulk watcher
    \\  --usb-only  Connect headsets over USB only (disable the headset TCP listener and LAN discovery)
    \\  --connect <value>  Manually connect to a PICO headset TCP address (e.g. 192.168.1.42:54321)
    \\  --vr-ipc-socket <value>  Path for the local Unix socket streaming 6DoF + Face/Eye tracking JSON lines
    \\  --install-steamvr  Install & register SteamVR Linux OpenVR driver and exit
    \\  --with-vk-layer  Also install optional legacy Vulkan implicit capture layer when used with --install-steamvr
    \\  --unregister-steamvr  Unregister SteamVR Linux OpenVR driver and exit
    \\  --list-displays  Print the display layout and exit
    \\  -h, --help  Show this help and exit
;

extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
const linux = std.os.linux;
var wake_fd: c_int = -1;
fn shutdownSignal(_: linux.SIG) callconv(.c) void {
    const one: u64 = 1;
    _ = linux.write(wake_fd, std.mem.asBytes(&one), 8);
}
fn serve(options: *const Options) !void {
    const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(fd) != .SUCCESS) return error.SignalSetupFailed;
    wake_fd = @intCast(fd);
    defer _ = linux.close(wake_fd);
    const action: linux.Sigaction = .{ .handler = .{ .handler = shutdownSignal }, .flags = linux.SA.RESTART, .mask = @splat(0) };
    var interrupt: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(.INT, &action, &interrupt)) != .SUCCESS) return error.SignalSetupFailed;
    defer _ = linux.sigaction(.INT, &interrupt, null);
    var terminate: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(.TERM, &action, &terminate)) != .SUCCESS) return error.SignalSetupFailed;
    defer _ = linux.sigaction(.TERM, &terminate, null);
    try @import("host.zig").run(options, wake_fd);
}

fn print(fd: c_int, message: []const u8) void {
    var rest = message;
    while (rest.len != 0) {
        const n = write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

fn flagName(comptime name: []const u8) [name.len]u8 {
    var result: [name.len]u8 = name[0..name.len].*;
    for (&result) |*ch| {
        if (ch.* == '_') ch.* = '-';
    }
    return result;
}

fn parseValue(comptime T: type, value: [:0]const u8) !T {
    return switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, value, 10),
        .float => blk: {
            const number = try std.fmt.parseFloat(T, value);
            if (!std.math.isFinite(number)) return error.InvalidNumber;
            break :blk number;
        },
        .@"enum" => |e| blk: {
            inline for (e.field_names) |name| {
                if (std.mem.eql(u8, value, &flagName(name))) break :blk @field(T, name);
            }
            return error.InvalidChoice;
        },
        .optional, .pointer => value.ptr,
        else => @compileError("unexpected option type"),
    };
}

fn setOption(opts: *Options, args: []const [*:0]const u8, i: *usize) !void {
    const arg = std.mem.span(args[i.*]);
    const separator = std.mem.findScalar(u8, arg, '=');
    const key = arg[0 .. separator orelse arg.len];
    if (std.mem.eql(u8, key, "--dpvr-only")) {
        if (separator != null) return error.UnexpectedValue;
        opts.dpvr = true;
        opts.usb_only = true;
        return;
    }
    const fields = @typeInfo(Options).@"struct";
    inline for (fields.field_names, fields.field_types) |name, T| {
        if (std.mem.eql(u8, key, "--" ++ flagName(name))) {
            if (T == bool) {
                if (separator != null) return error.UnexpectedValue;
                @field(opts, name) = true;
            } else {
                const value = if (separator) |pos| arg[pos + 1 ..] else value: {
                    if (i.* + 1 >= args.len) return error.MissingValue;
                    const next = std.mem.span(args[i.* + 1]);
                    if (std.mem.startsWith(u8, next, "--")) return error.MissingValue;
                    i.* += 1;
                    break :value next;
                };
                @field(opts, name) = try parseValue(T, value);
            }
            return;
        }
    }
    return error.UnknownOption;
}

fn cli(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    var options = Options{};
    const args = argv[0..@intCast(argc)];
    var list_displays = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = std.mem.span(args[i]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            print(1, help ++ "\n");
            return 0;
        }
        if (std.mem.eql(u8, arg, "--list-displays")) {
            list_displays = true;
            continue;
        }
        setOption(&options, args, &i) catch |err| {
            print(2, arg);
            print(2, ": ");
            print(2, @errorName(err));
            print(2, "\n");
            return 2;
        };
    }
    if (list_displays) return @import("outputs.zig").list(print);
    if (options.usb_only and (options.no_usb or options.connect != null)) {
        print(2, "Wired-only mode (--usb-only or --dpvr-only) conflicts with --no-usb and --connect\n");
        return 2;
    }
    if (options.install_steamvr or options.unregister_steamvr) {
        const codec = @backingInt(options.codec);
        const mode = @import("settings.zig").resolve(options.vr_width, options.vr_height, options.vr_fps, options.dpvr, options.dpvr_clarity, codec, options.bit_depth_10);
        @import("driver_install.zig").manage(options.install_steamvr, options.with_vk_layer, .{
            .width = mode.width,
            .height = mode.height,
            .fps = mode.fps,
            .dp_mode = mode.dp_mode,
            .dp_rotation = options.dpvr_rotation,
        }, print) catch |err| {
            print(2, "SteamVR driver operation failed: ");
            print(2, @errorName(err));
            print(2, "\n");
            return 1;
        };
        return 0;
    }
    options.normalize();
    serve(&options) catch |err| {
        print(2, "pico-connect-linux: ");
        print(2, @errorName(err));
        print(2, "\n");
        return 1;
    };
    return 0;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    return @intCast(cli(@intCast(args.len), args.ptr));
}

test "long options accept separate or attached values and reject overflow" {
    const args = [_][*:0]const u8{ "--package", "dynamic-extension", "--encoder=vaapi", "--port=65536" };
    var options = Options{};
    var i: usize = 0;
    try setOption(&options, &args, &i);
    try std.testing.expectEqual(@as(usize, 1), i);
    i += 1;
    try setOption(&options, &args, &i);
    try std.testing.expectEqual(@as(@TypeOf(options.encoder), .vaapi), options.encoder);
    i += 1;
    try std.testing.expectError(error.Overflow, setOption(&options, &args, &i));
}
