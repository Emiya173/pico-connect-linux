// Linux host identity and encoder device selection for the PICO handshake.
const std = @import("std");
const Dir = std.Io.Dir;
const AmdDevice = opaque {};
extern "c" fn amdgpu_device_initialize(c_int, *u32, *u32, *?*AmdDevice) c_int;
extern "c" fn amdgpu_device_deinitialize(*AmdDevice) c_int;
extern "c" fn amdgpu_get_marketing_name(*AmdDevice) ?[*:0]const u8;

pub const Hardware = extern struct { cpu: [256]u8, memory: [40]u8, gpu: [256]u8, render_node: [64]u8, nvenc: bool };

fn copy(out: []u8, value: []const u8) void {
    const len = @min(out.len - 1, value.len);
    @memcpy(out[0..len], value[0..len]);
    out[len] = 0;
}

fn field(bytes: []const u8, key: []const u8, sep: u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const pos = std.mem.findScalar(u8, line, sep) orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..pos], " \t"), key))
            return std.mem.trim(u8, line[pos + 1 ..], " \t\r");
    }
    return null;
}

fn systemInfo(io: std.Io, out: *Hardware) void {
    var buffer: [8192]u8 = undefined;
    const cpu = Dir.cwd().readFile(io, "/proc/cpuinfo", &buffer) catch "";
    copy(&out.cpu, field(cpu, "model name", ':') orelse field(cpu, "Hardware", ':') orelse @tagName(@import("builtin").cpu.arch));
    const meminfo = Dir.cwd().readFile(io, "/proc/meminfo", &buffer) catch return;
    const total = field(meminfo, "MemTotal", ':') orelse return;
    var parts = std.mem.tokenizeAny(u8, total, " \t");
    const kib = std.fmt.parseInt(u64, parts.next() orelse return, 10) catch return;
    if (!std.mem.eql(u8, parts.next() orelse return, "kB")) return;
    _ = std.fmt.bufPrintSentinel(&out.memory, "{d:.1} GiB", .{@as(f64, @floatFromInt(kib)) / 1048576.0}, 0) catch return;
}

const Node = struct { index: u32, vendor: u16 };
fn prefer(slot: *?Node, node: Node) void {
    if (slot.* == null or node.index < slot.*.?.index) slot.* = node;
}

fn pciValue(io: std.Io, index: u32, name: []const u8, buffer: []u8) ?[]const u8 {
    var path: [128]u8 = undefined;
    const file = std.fmt.bufPrint(&path, "/sys/class/drm/renderD{d}/device/{s}", .{ index, name }) catch return null;
    return std.mem.trim(u8, Dir.cwd().readFile(io, file, buffer) catch return null, "\r\n \t");
}

fn gpuName(io: std.Io, node: Node, out: *[256]u8) void {
    var path: [128]u8 = undefined;
    var buffer: [2048]u8 = undefined;
    if (node.vendor == 0x1002) {
        const dev = std.fmt.bufPrint(&path, "/dev/dri/renderD{d}", .{node.index}) catch return;
        if (Dir.cwd().openFile(io, dev, .{ .mode = .read_write })) |fd| {
            defer fd.close(io);
            var major: u32 = 0;
            var minor: u32 = 0;
            var handle: ?*AmdDevice = null;
            if (amdgpu_device_initialize(fd.handle, &major, &minor, &handle) == 0) {
                defer _ = amdgpu_device_deinitialize(handle.?);
                if (amdgpu_get_marketing_name(handle.?)) |name| {
                    copy(out, std.mem.span(name));
                    return;
                }
            }
        } else |_| {}
    }
    if (node.vendor == 0x10de) {
        if (field(pciValue(io, node.index, "uevent", &buffer) orelse "", "PCI_SLOT_NAME", '=')) |slot| {
            const file = std.fmt.bufPrint(&path, "/proc/driver/nvidia/gpus/{s}/information", .{slot}) catch return;
            if (field(Dir.cwd().readFile(io, file, &buffer) catch "", "Model", ':')) |name| {
                copy(out, name);
                return;
            }
        }
    }
    if (pciValue(io, node.index, "product_name", &buffer)) |name| if (name.len > 0) {
        copy(out, name);
        return;
    };
    const vendor: []const u8 = switch (node.vendor) {
        0x1002 => "AMD",
        0x8086 => "Intel",
        0x10de => "NVIDIA",
        else => "DRM",
    };
    const device = pciValue(io, node.index, "device", &buffer) orelse "";
    _ = std.fmt.bufPrintSentinel(out, "{s} GPU {s}", .{ vendor, device }, 0) catch return;
}

pub fn detect(identity: bool, out: *Hardware) callconv(.c) void {
    out.* = std.mem.zeroes(Hardware);
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    if (identity) systemInfo(io, out);
    const rw = Dir.AccessOptions{ .read = true, .write = true };
    out.nvenc = if (Dir.cwd().access(io, "/dev/nvidiactl", rw)) |_| true else |_| false;
    const dir = Dir.cwd().openDir(io, "/dev/dri", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    var other: ?Node = null;
    var nvidia: ?Node = null;
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "renderD")) continue;
        const index = std.fmt.parseInt(u32, entry.name[7..], 10) catch continue;
        dir.access(io, entry.name, rw) catch continue;
        var buffer: [32]u8 = undefined;
        const vendor = std.fmt.parseInt(u16, pciValue(io, index, "vendor", &buffer) orelse "", 0) catch 0;
        prefer(if (vendor == 0x10de) &nvidia else &other, .{ .index = index, .vendor = vendor });
    }
    if (other orelse nvidia) |node| {
        _ = std.fmt.bufPrintSentinel(&out.render_node, "/dev/dri/renderD{d}", .{node.index}, 0) catch return;
        if (identity) gpuName(io, if (out.nvenc) nvidia orelse node else node, &out.gpu);
    }
}
