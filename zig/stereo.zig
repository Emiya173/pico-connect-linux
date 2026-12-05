// SteamVR driver shared-memory protocol, little-endian Linux C ABI version 1.
const std = @import("std");
const Header = extern struct {
    magic: u32,
    version: u32,
    seq: u64,
    width: u32,
    height: u32,
    stride: u32,
    format: u32,
    timestamp: i64,
    left: [2]f32,
    right: [2]f32,
    reserved: [72]u8,
};
comptime {
    if (@sizeOf(Header) != 128 or @offsetOf(Header, "seq") != 8) @compileError("SteamVR driver header layout mismatch");
}
pub const Frame = extern struct {
    seq: u64,
    width: usize,
    height: usize,
    stride: usize,
    format: u32,
    timestamp: i64,
    left: [2]f32,
    right: [2]f32,
};
pub fn peek(base: [*]const u8, len: usize, last: u64, out: *Frame) callconv(.c) i32 {
    if (len < @sizeOf(Header)) return 0;
    const hdr: *const Header = @ptrCast(@alignCast(base));
    const seq = @atomicLoad(u64, &hdr.seq, .acquire);
    if (seq == last or seq == 0) return 0;
    if (seq & 1 != 0) return -1;
    const live: *const volatile Header = hdr;
    if (live.magic != 0x50564b46 or live.version != 1) return 0;
    const f: Frame = .{ .seq = seq, .width = live.width, .height = live.height, .stride = live.stride, .format = live.format, .timestamp = live.timestamp, .left = live.left, .right = live.right };
    if (f.width < 4 or f.width > 16384 or f.height < 4 or f.height > 8192 or f.stride < f.width * 4 or
        f.stride > (len - @sizeOf(Header)) / f.height or (f.format != 1 and f.format != 2)) return 0;
    out.* = f;
    return 1;
}

fn split(comptime bytes: usize, pixels: [*]const u8, f: Frame, left: [*]u8, right: [*]u8, w: usize, h: usize) void {
    const eye = f.width / 2;
    const row_bytes = w * bytes;
    for (0..h) |y| {
        const src = pixels + (y * f.height / h) * f.stride;
        const l = left + y * row_bytes;
        const r = right + y * row_bytes;
        if (bytes == 4 and eye == w and f.format == 1) {
            @memcpy(l[0..row_bytes], src[0..row_bytes]);
            @memcpy(r[0..row_bytes], src[row_bytes..][0..row_bytes]);
            continue;
        }
        for (0..w) |x| {
            const offset = (x * eye / w) * 4;
            inline for (.{ l, r }, .{ src, src + eye * 4 }) |dest, origin| {
                const pixel = origin[offset..][0..4].*;
                const rgba: [4]u8 = if (f.format == 2) .{ pixel[2], pixel[1], pixel[0], 255 } else pixel;
                dest[x * bytes ..][0..bytes].* = rgba[0..bytes].*;
            }
        }
    }
}

pub fn copy(base: [*]const u8, frame: *const Frame, bytes: u32, left: [*]u8, right: [*]u8, w: usize, h: usize) callconv(.c) void {
    const pixels = base + @sizeOf(Header);
    if (bytes == 3) split(3, pixels, frame.*, left, right, w, h) else split(4, pixels, frame.*, left, right, w, h);
}

test "validate driver slot before splitting padded BGRA into two RGB eyes" {
    var memory: [128 + 4 * 20]u8 align(8) = @splat(0);
    const hdr: *Header = @ptrCast(&memory);
    hdr.* = .{ .magic = 0x50564b46, .version = 1, .seq = 1, .width = 4, .height = 4, .stride = 20, .format = 2, .timestamp = 77, .left = .{ 0.3, 0.6 }, .right = .{ 0.4, 0.7 }, .reserved = @splat(0) };
    var f: Frame = undefined;
    try std.testing.expectEqual(-1, peek(&memory, memory.len, 0, &f));
    hdr.seq = 2;
    try std.testing.expectEqual(0, peek(&memory, memory.len - 1, 0, &f));
    try std.testing.expectEqual(0, peek(&memory, memory.len, 2, &f));
    try std.testing.expectEqual(1, peek(&memory, memory.len, 0, &f));
    try std.testing.expectEqual(hdr.left, f.left);
    memory[128..132].* = .{ 1, 2, 3, 4 };
    memory[136..140].* = .{ 5, 6, 7, 8 };
    var l: [3]u8 = undefined;
    var r: [3]u8 = undefined;
    copy(&memory, &f, 3, &l, &r, 1, 1);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1 }, &l);
    try std.testing.expectEqualSlices(u8, &.{ 7, 6, 5 }, &r);
}

const linux = std.os.linux;
const mapping_size = @sizeOf(Header) + 256 * 1024 * 1024;
pub const Mapping = extern struct {
    base: [*]const u8,
    last_seq: u64 = 0,
    barrier: u32 = 0,
};
pub const Buffers = extern struct { left: [*]u8, right: [*]u8 };
pub const Reserve = *const fn (*anyopaque, usize, *Buffers) callconv(.c) bool;
fn negative(errno: linux.E) c_int {
    return -@as(c_int, @backingInt(errno));
}
pub fn open(path: [*:0]const u8, out: *Mapping) callconv(.c) c_int {
    const raw = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0o600);
    if (linux.errno(raw) != .SUCCESS) return negative(linux.errno(raw));
    const fd: c_int = @intCast(raw);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    const status = linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st));
    if (status != .SUCCESS) return negative(status);
    if (st.mode & linux.S.IFMT != linux.S.IFREG) return negative(.INVAL);
    if (st.size < mapping_size) {
        const resize = linux.errno(linux.ftruncate(fd, mapping_size));
        if (resize != .SUCCESS) return negative(resize);
    }
    const addr = linux.mmap(null, mapping_size, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (linux.errno(addr) != .SUCCESS) return negative(linux.errno(addr));
    out.* = .{ .base = @ptrFromInt(addr) };
    return 0;
}
pub fn close(map: *const Mapping) callconv(.c) void {
    _ = linux.munmap(map.base, mapping_size);
}
pub fn read(map: *Mapping, width: usize, height: usize, bytes: u32, ctx: *anyopaque, reserve: Reserve, out: *Frame) callconv(.c) usize {
    if (width == 0 or width > 8192 or height == 0 or height > 8192 or (bytes != 3 and bytes != 4)) return 0;
    const n = width * height * bytes;
    const tries: usize = if (bytes == 4) 8 else 1;
    for (0..tries) |i| {
        var frame: Frame = undefined;
        switch (peek(map.base, mapping_size, map.last_seq, &frame)) {
            -1 => {
                if (i + 1 < tries) _ = linux.nanosleep(&.{ .sec = 0, .nsec = 500_000 }, null);
                continue;
            },
            1 => {},
            else => return 0,
        }
        var eyes: Buffers = undefined;
        if (!reserve(ctx, n, &eyes)) return 0;
        copy(map.base, &frame, bytes, eyes.left, eyes.right, width, height);
        // Order the pixel reads before the sequence recheck on weakly ordered
        // CPUs. The barrier word is reader-owned; the driver mapping is read-only.
        _ = @atomicRmw(u32, &map.barrier, .Add, 1, .acq_rel);
        const header: *const Header = @ptrCast(@alignCast(map.base));
        if (@atomicLoad(u64, &header.seq, .acquire) == frame.seq) {
            map.last_seq = frame.seq;
            out.* = frame;
            return n;
        }
    }
    return 0;
}

const Pose = extern struct { orientation: [4]f32, position: [3]f32 };
pub const Sample = extern struct { pose: Pose, timestamp: i64, left: [2]f32, right: [2]f32, eye_active: bool };
pub const Pair = extern struct { pose: Pose, pose_ts: i64, capture_ts: i64, left: [2]f32, right: [2]f32, index: u32, measured: bool };
const SampleFn = *const fn (*anyopaque, *Sample) callconv(.c) i32;
const Publish = *const fn (*anyopaque, *const Pair, usize) callconv(.c) bool;

fn nanos(clock: std.c.clockid_t) i64 {
    var t: std.c.timespec = undefined;
    if (std.c.clock_gettime(clock, &t) != 0) return 0;
    return t.sec * 1_000_000_000 + t.nsec;
}

fn gaze(value: [2]f32, fallback: [2]f32, captured: bool) [2]f32 {
    const min: f32 = if (captured) 0.0001 else 0;
    if (!std.math.isFinite(value[0]) or !std.math.isFinite(value[1]) or
        (@abs(value[0]) <= min and @abs(value[1]) <= min)) return fallback;
    return if (captured) .{ std.math.clamp(value[0], 0.1875, 0.8125), std.math.clamp(value[1], 0.1875, 0.8125) } else value;
}

fn horizon(dest: [*]u8, width: usize, height: usize, orientation: [4]f32, eye: f32, tick: u32) void {
    const x, const y, const z, const w = orientation;
    const pitch = std.math.asin(std.math.clamp(2 * (w * x - y * z), -1.0, 1.0));
    const yaw = std.math.atan2(2 * (w * y + x * z), 1 - 2 * (x * x + y * y));
    const h: i32 = if (std.math.isFinite(pitch)) @intFromFloat((0.5 + pitch * 0.45) * @as(f32, @floatFromInt(height))) else @intCast(height / 2);
    const shift = if (std.math.isFinite(yaw)) @mod(@as(i32, @intFromFloat(yaw * 220 + eye * 40)), 128) else 0;
    const pulse: u8 = @intCast(@abs(@as(i32, @intCast(tick % 120)) - 60));
    for (0..height) |row| {
        const dy: i32 = @as(i32, @intCast(row)) - h;
        const g: u8 = @intCast(row * 120 / height);
        for (0..width) |col| {
            const rgba: [4]u8 = if (@abs(dy) <= 2) .{ 255, 210, 60, 255 } else if (dy < 0) .{ 18, 40 + g / 2, 90 + g, 255 } else if (((@as(i32, @intCast(col)) + shift) & 63) < 3 or ((dy * 2) & 63) < 3) .{ 40 + pulse, 200, 180, 255 } else .{ 22, 28, 36, 255 };
            dest[(row * width + col) * 4 ..][0..4].* = rgba;
        }
    }
}

// Source 0 uses the test horizon after 500 ms without a driver frame. Source 1
// waits for SteamVR; source 2 always renders the test horizon.
pub fn capture(path: ?[*:0]const u8, source: u8, w: usize, h: usize, fps: u32, ctx: *anyopaque, sample: SampleFn, reserve: Reserve, publish: Publish) callconv(.c) void {
    if (w == 0 or w > 8192 or h == 0 or h > 8192 or fps == 0) return;
    var map: Mapping = undefined;
    var mapped = false;
    defer if (mapped) close(&map);
    const every: i64 = @intCast(1_000_000_000 / fps);
    var next = nanos(.MONOTONIC);
    var reopen = next;
    var last_real = next - 1_000_000_000;
    var tick: u32 = 0;
    var index: u32 = 1;
    while (true) : (tick +%= 1) {
        var pose: Sample = undefined;
        const ready = sample(ctx, &pose);
        if (ready < 0) return;
        if (ready > 0) {
            const now = nanos(.MONOTONIC);
            if (!mapped and source != 2 and path != null and now >= reopen) {
                mapped = open(path.?, &map) == 0;
                reopen = now + 1_000_000_000;
            }
            const stamp = nanos(.REALTIME);
            const center = [2]f32{ 0.5, 0.5 };
            var pair: Pair = .{ .pose = pose.pose, .pose_ts = if (pose.timestamp > 0) pose.timestamp else stamp, .capture_ts = stamp, .left = if (pose.eye_active) gaze(pose.left, center, false) else center, .right = if (pose.eye_active) gaze(pose.right, center, false) else center, .index = index, .measured = false };
            var frame: Frame = undefined;
            var len = if (mapped) read(&map, w, h, 4, ctx, reserve, &frame) else 0;
            if (len > 0) {
                last_real = now;
                pair.measured = true;
                if (frame.timestamp > 0) pair.capture_ts = frame.timestamp;
                pair.left = gaze(frame.left, pair.left, true);
                pair.right = gaze(frame.right, pair.right, true);
            } else if (source != 1 and now - last_real > 500_000_000) {
                var eyes: Buffers = undefined;
                len = w * h * 4;
                if (reserve(ctx, len, &eyes)) {
                    horizon(eyes.left, w, h, pose.pose.orientation, -0.5, tick);
                    horizon(eyes.right, w, h, pose.pose.orientation, 0.5, tick);
                } else len = 0;
            }
            if (len != 0 and publish(ctx, &pair, len)) index = @max(1, index +% 1);
        }
        next += every;
        const now = nanos(.MONOTONIC);
        if (now >= next) {
            next = now;
        } else {
            const delay = next - now;
            _ = linux.nanosleep(&.{ .sec = @divTrunc(delay, 1_000_000_000), .nsec = @mod(delay, 1_000_000_000) }, null);
        }
    }
}
