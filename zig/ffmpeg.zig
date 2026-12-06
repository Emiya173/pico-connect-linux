//! FFmpeg subprocess capture, raw-frame encoding and access-unit delivery for desktop and VR.
const std = @import("std");
const Z = [*:0]const u8;
const Profile = extern struct { name: Z, format: Z, flags: [*]const Z, count: usize };
const nv = [_]Z{ "-preset", "p1", "-tune", "ull", "-zerolatency", "1", "-rc", "cbr", "-forced-idr", "1", "-bf", "0" };
const nv_av1 = [_]Z{ "-preset", "p1", "-tune", "ull", "-rc", "cbr", "-bf", "0" };
const va = [_]Z{ "-rc_mode", "CBR", "-bf", "0", "-async_depth", "1" };
const x264 = [_]Z{ "-preset", "ultrafast", "-tune", "zerolatency", "-profile:v", "baseline", "-x264-params", "repeat-headers=1:bframes=0:scenecut=0" };
const x265 = [_]Z{ "-preset", "ultrafast", "-tune", "zerolatency", "-x265-params", "repeat-headers=1:bframes=0" };
const svt = [_]Z{ "-preset", "10", "-svtav1-params", "pred-struct=1:low-delay=1" };
pub fn profile(codec: i32, backend: u8) callconv(.c) Profile {
    const format: Z = switch (codec) {
        2 => "hevc",
        3 => "ivf",
        else => "h264",
    };
    const name: Z = switch (backend) {
        1 => switch (codec) {
            1 => "h264_nvenc",
            2 => "hevc_nvenc",
            3 => "av1_nvenc",
            else => "libx264",
        },
        2 => switch (codec) {
            1 => "h264_vaapi",
            2 => "hevc_vaapi",
            3 => "av1_vaapi",
            else => "libx264",
        },
        else => switch (codec) {
            2 => "libx265",
            3 => "libsvtav1",
            else => "libx264",
        },
    };
    const flags: []const Z = if (codec < 1 or codec > 3) &x264 else switch (backend) {
        1 => if (codec == 3) &nv_av1 else &nv,
        2 => &va,
        else => switch (codec) {
            2 => &x265,
            3 => &svt,
            else => &x264,
        },
    };
    return .{ .name = name, .format = format, .flags = flags.ptr, .count = flags.len };
}
const View = extern struct {
    ptr: [*]const u8,
    len: usize,
    fn bytes(v: View) []const u8 {
        return v.ptr[0..v.len];
    }
    fn from(b: []const u8) View {
        return .{ .ptr = b.ptr, .len = b.len };
    }
};
const Emit = *const fn (*anyopaque, bool, View, View) callconv(.c) void;
const Args = struct {
    ctx: *anyopaque,
    emit: Emit,
    fn arg(out: Args, pre: bool, one: []const u8, two: []const u8) void {
        out.emit(out.ctx, pre, .from(one), .from(two));
    }
    fn post(out: Args, value: []const u8) void {
        out.arg(false, value, "");
    }
};
pub fn arguments(codec: i32, backend: u8, bitrate: u32, gop: u32, ten: bool, rgb: bool, filter: View, node: View, ctx: *anyopaque, emit: Emit) callconv(.c) Z {
    const spec = profile(codec, backend);
    const is_va = backend == 2 and codec >= 1 and codec <= 3;
    const is_nv = backend == 1 and codec >= 1 and codec <= 3;
    const ten_bit = ten and codec == 2;
    const args: Args = .{ .ctx = ctx, .emit = emit };
    if (is_va and node.len != 0) {
        args.arg(true, "-vaapi_device", "");
        args.arg(true, node.bytes(), "");
    }
    if (is_va) {
        args.post("-vf");
        if (filter.len != 0) {
            args.arg(false, filter.bytes(), if (ten_bit) ",format=p010,hwupload" else ",format=nv12,hwupload");
        } else args.post(if (ten_bit) "format=p010,hwupload" else "format=nv12,hwupload");
    } else {
        if (filter.len != 0) {
            args.post("-vf");
            args.post(filter.bytes());
        }
        args.post("-pix_fmt");
        args.post(if (ten_bit) (if (is_nv) "p010le" else "yuv420p10le") else if (is_nv and rgb) "rgb0" else "yuv420p");
    }
    args.post("-c:v");
    args.post(std.mem.span(spec.name));
    var buf: [32]u8 = undefined;
    const br = std.fmt.bufPrint(&buf, "{d}k", .{@max(bitrate, 500)}) catch unreachable;
    args.post("-b:v");
    args.post(br);
    args.post("-maxrate");
    args.post(br);
    args.post("-bufsize");
    args.post(std.fmt.bufPrint(&buf, "{d}k", .{@max(bitrate / 2, 1000)}) catch unreachable);
    args.post("-g");
    args.post(std.fmt.bufPrint(&buf, "{d}", .{@max(gop, 1)}) catch unreachable);
    if (ten_bit and !is_va) {
        args.post("-profile:v");
        args.post("main10");
    }
    for (spec.flags[0..spec.count]) |flag| args.post(std.mem.span(flag));
    args.post("-f");
    args.post(std.mem.span(spec.format));
    args.post("pipe:1");
    return spec.name;
}

const capture = @import("capture.zig");
const access = @import("access_unit.zig");
const hw = @import("hardware.zig");
const linux = std.os.linux;
const c = std.c;
const Builder = struct {
    a: std.mem.Allocator,
    pre: std.ArrayList([]const u8) = .empty,
    post: std.ArrayList([]const u8) = .empty,
    failed: bool = false,
    fn collect(ctx: *anyopaque, pre: bool, first: View, second: View) callconv(.c) void {
        const self: *Builder = @ptrCast(@alignCast(ctx));
        const list = if (pre) &self.pre else &self.post;
        const value = std.mem.concat(self.a, u8, &.{ first.bytes(), second.bytes() }) catch {
            self.failed = true;
            return;
        };
        list.append(self.a, value) catch {
            self.failed = true;
        };
    }
};
fn rawArgs(a: std.mem.Allocator, cfg: *const capture.Config, fmt: []const u8, b: u8) ![]const []const u8 {
    var builder: Builder = .{ .a = a };
    var hardware: hw.Hardware = undefined;
    const node = if (b == 2) blk: {
        hw.detect(false, &hardware);
        break :blk std.mem.sliceTo(&hardware.render_node, 0);
    } else "";
    _ = arguments(@intCast(cfg.codec), b, cfg.bitrate, cfg.gop, cfg.ten_bit, std.mem.eql(u8, fmt, "rgb0") or std.mem.eql(u8, fmt, "rgba"), .from(""), .from(node), &builder, Builder.collect);
    if (builder.failed) return error.OutOfMemory;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "ffmpeg", "-hide_banner", "-loglevel", "warning" });
    try argv.appendSlice(a, builder.pre.items);
    try argv.appendSlice(a, &.{ "-probesize", "32", "-analyzeduration", "0", "-f", "rawvideo", "-pix_fmt", fmt, "-video_size", try std.fmt.allocPrint(a, "{d}x{d}", .{ cfg.width, cfg.height }), "-framerate", try std.fmt.allocPrint(a, "{d}", .{@max(1, cfg.fps)}), "-i", "pipe:0" });
    try argv.appendSlice(a, builder.post.items);
    return argv.items;
}
const Pipe = struct {
    ctx: *anyopaque,
    control: capture.Poll,
    next: capture.Next,
    release: capture.Release,
    output: capture.Output,
};
const Units = struct {
    a: std.mem.Allocator,
    codec: u8,
    bytes: std.ArrayList(u8) = .empty,
    split: access.State = .{},
    fn read(p: *Units, fd: c_int, sink: anytype, flush: bool) !bool {
        var buffer: [65536]u8 = undefined;
        const n = c.read(fd, &buffer, buffer.len);
        if (n < 0) return if (c.errno(n) == .INTR) true else error.EncoderReadFailed;
        if (n == 0) {
            if (!flush) return error.EncoderOutputClosed;
            if (p.codec != 3 and p.split.has_vcl) try sink.emit(p.bytes.items);
            return false;
        }
        try p.bytes.appendSlice(p.a, buffer[0..@intCast(n)]);
        var offset: usize = 0;
        while (offset < p.bytes.items.len) {
            const remaining = p.bytes.items[offset..];
            var span: access.Span = .{};
            access.next(&p.split, p.codec, remaining.ptr, remaining.len, &span);
            if (span.size == 0 and span.skip == 0) break;
            if (span.size != 0) try sink.emit(remaining[span.skip..][0..span.size]);
            offset += span.skip + span.size;
        }
        if (offset != 0) {
            const rest = p.bytes.items[offset..];
            @memmove(p.bytes.items[0..rest.len], rest);
            p.bytes.shrinkRetainingCapacity(rest.len);
        }
        return true;
    }
};
const Pump = struct {
    pipe: Pipe,
    pending: ?capture.RawFrame = null,
    offset: usize = 0,
    sent: u64 = 0,
    received: u64 = 0,
    eos: bool = false,
    deadline: i64 = 0,
    units: Units,
    fn releaseFrame(p: *Pump) void {
        if (p.pending) |frame| p.pipe.release(frame.owner);
        p.pending = null;
        p.offset = 0;
    }
    fn acquire(p: *Pump, fd: c_int) !bool {
        if (p.eos or p.pending != null or p.sent - p.received >= 16) return true;
        var frame: capture.RawFrame = undefined;
        switch (p.pipe.next(p.pipe.ctx, p.sent, p.sent == p.received, &frame)) {
            0 => {},
            1 => p.pending = frame,
            2 => {
                p.eos = true;
                p.deadline = capture.millis() + 5000;
                _ = c.shutdown(fd, 1);
            },
            3 => return false,
            else => return error.InvalidRawFrame,
        }
        return true;
    }
    fn write(p: *Pump, fd: c_int) !void {
        const frame = p.pending orelse return;
        const n = c.send(fd, frame.pixels + p.offset, frame.len - p.offset, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        if (n < 0) {
            switch (c.errno(n)) {
                .AGAIN, .INTR => return,
                else => return error.EncoderInputClosed,
            }
        }
        if (n == 0) return error.EncoderInputClosed;
        p.offset += @intCast(n);
        if (p.offset == frame.len) {
            p.releaseFrame();
            p.sent += 1;
        }
    }
    fn emit(p: *Pump, bytes: []const u8) !void {
        if (p.received >= p.sent) return error.UnmatchedEncodedFrame;
        p.pipe.output(p.pipe.ctx, p.received, bytes.ptr, bytes.len);
        p.received += 1;
    }
};
fn setReason(out: *[512]u8, msg: []const u8) void {
    const text = std.mem.trim(u8, msg, " \t\r\n");
    if (text.len == 0) return;
    const n = @min(out.len - 1, text.len);
    @memcpy(out[0..n], text[text.len - n ..]);
    out[n] = 0;
}
const Done = enum { finished, restart };
// FFmpeg can handle SIGTERM by draining into a pipe the caller has stopped
// reading. On a keyframe restart or cancellation, discard that generation
// and reap our own child before opening its replacement.
pub fn reap(child: *std.process.Child, io: std.Io) void {
    if (child.id) |pid| {
        _ = std.c.kill(pid, .KILL);
        _ = child.wait(io) catch {
            child.kill(io);
            return;
        };
    }
}
fn runChild(io: std.Io, args: []const []const u8, p: *Pump, last_restart: *i64, reason: *[512]u8) !Done {
    var pair: [2]c_int = undefined;
    if (c.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPairFailed;
    defer _ = c.close(pair[0]);
    // A socket send with MSG_NOSIGNAL lets a failed encoder exit without sending SIGPIPE to the host.
    var child = blk: {
        defer _ = c.close(pair[1]);
        break :blk try std.process.spawn(io, .{ .argv = args, .stdin = .{ .file = .{ .handle = pair[1], .flags = .{ .nonblocking = false } } }, .stdout = .pipe, .stderr = .pipe });
    };
    defer reap(&child, io);
    defer p.releaseFrame();
    var stderr_fd = child.stderr.?.handle;
    while (true) {
        switch (p.pipe.control(p.pipe.ctx)) {
            1 => return .finished,
            2 => {
                const now = capture.millis();
                if (!p.eos and now - last_restart.* >= 250) {
                    last_restart.* = now;
                    return .restart;
                }
            },
            else => {},
        }
        if (!try p.acquire(pair[0])) return .finished;
        if (p.eos and capture.millis() > p.deadline) return error.EncoderDrainTimeout;
        var fds = [_]c.pollfd{ .{ .fd = child.stdout.?.handle, .events = linux.POLL.IN, .revents = 0 }, .{ .fd = if (p.pending != null) pair[0] else -1, .events = linux.POLL.OUT, .revents = 0 }, .{ .fd = stderr_fd, .events = linux.POLL.IN, .revents = 0 } };
        const ready = c.poll(&fds, fds.len, 4);
        if (ready < 0) {
            if (c.errno(ready) == .INTR) continue;
            return error.EncoderPollFailed;
        }
        if (fds[2].revents != 0) {
            var buf: [512]u8 = undefined;
            const n = c.read(stderr_fd, &buf, buf.len);
            if (n > 0) setReason(reason, buf[0..@intCast(n)]) else if (n == 0) stderr_fd = -1;
        }
        if (fds[1].revents != 0) try p.write(pair[0]);
        if (fds[0].revents != 0 and !try p.units.read(fds[0].fd, p, p.eos)) return .finished;
    }
}
pub fn raw(cfg: *const capture.Config, fmt: View, ctx: *anyopaque, control: capture.Poll, next: capture.Next, release: capture.Release, output: capture.Output, reset: *const fn (*anyopaque) callconv(.c) void, reason: *[512]u8) callconv(.c) bool {
    var threaded = std.Io.Threaded.init(std.heap.c_allocator, .{ .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const pipe: Pipe = .{ .ctx = ctx, .control = control, .next = next, .release = release, .output = output };
    var b: u8 = switch (cfg.backend) {
        1 => 2,
        2 => 1,
        else => 3,
    };
    var last: i64 = -1000;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        reset(ctx);
        reason[0] = 0;
        const args = rawArgs(a, cfg, fmt.bytes(), b) catch |err| {
            setReason(reason, @errorName(err));
            return false;
        };
        var pump: Pump = .{ .units = .{ .a = std.heap.c_allocator, .codec = @intCast(cfg.codec) }, .pipe = pipe };
        defer pump.units.bytes.deinit(pump.units.a);
        const result = runChild(threaded.io(), args, &pump, &last, reason) catch |err| {
            if (b != 3 and pump.received == 0 and !pump.eos) {
                b = 3;
                continue;
            }
            if (reason[0] == 0) setReason(reason, @errorName(err));
            return false;
        };
        if (result == .finished) return true;
    }
}

fn desktopArgs(a: std.mem.Allocator, cfg: *const capture.Config) ![]const []const u8 {
    const backend: u8 = switch (cfg.backend) {
        1 => 2,
        2 => 1,
        else => 3,
    };
    var hardware: hw.Hardware = undefined;
    const node = if (backend == 2) blk: {
        hw.detect(false, &hardware);
        break :blk std.mem.sliceTo(&hardware.render_node, 0);
    } else "";
    const size = try std.fmt.allocPrint(a, "{d}x{d}", .{ cfg.width, cfg.height });
    const fps = try std.fmt.allocPrint(a, "{d}", .{@max(1, cfg.fps)});
    const filter = if (cfg.source == 1) "" else try std.fmt.allocPrint(a, "scale={d}:{d}", .{ cfg.width, cfg.height });
    var builder: Builder = .{ .a = a };
    _ = arguments(@intCast(cfg.codec), backend, cfg.bitrate, cfg.gop, cfg.ten_bit, false, .from(filter), .from(node), &builder, Builder.collect);
    if (builder.failed) return error.OutOfMemory;
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin" });
    if (cfg.source == 1) try args.appendSlice(a, &.{ "-fflags", "nobuffer", "-flags", "low_delay", "-probesize", "32", "-analyzeduration", "0" });
    try args.appendSlice(a, builder.pre.items);
    switch (cfg.source) {
        1 => {
            const stride = std.mem.alignForward(u32, cfg.width, 4);
            if (stride != cfg.width) try args.appendSlice(a, &.{ "-stride", try std.fmt.allocPrint(a, "{d},{d}", .{ stride, stride }) });
            try args.appendSlice(a, &.{ "-f", "rawvideo", "-pix_fmt", "nv12", "-s", size, "-framerate", fps, "-i", "pipe:0" });
        },
        2 => try args.appendSlice(a, &.{ "-f", "x11grab", "-framerate", fps, "-video_size", size, "-i", if (c.getenv("DISPLAY")) |val| std.mem.span(val) else ":0" }),
        else => try args.appendSlice(a, &.{ "-re", "-f", "lavfi", "-i", try std.fmt.allocPrint(a, "testsrc2=size={s}:rate={s}", .{ size, fps }) }),
    }
    try args.appendSlice(a, builder.post.items);
    return args.items;
}
fn pipewireSource(a: std.mem.Allocator, io: std.Io, cfg: *const capture.Config) !std.process.Child {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "gst-launch-1.0", "-q", "pipewiresrc" });
    var files: [1]std.Io.File = undefined;
    if (cfg.remote >= 0) {
        files[0] = .{ .handle = cfg.remote, .flags = .{ .nonblocking = false } };
        try args.append(a, try std.fmt.allocPrint(a, "fd={d}", .{cfg.remote}));
    }
    try args.appendSlice(a, &.{ try std.fmt.allocPrint(a, "path={d}", .{cfg.node}), "do-timestamp=true", "keepalive-time=16", capture.pipewire_buffers, "!", "queue", "max-size-buffers=2", "leaky=downstream" });
    if (!std.mem.eql(i32, &cfg.crop, &.{ 0, 0, 0, 0 })) {
        try args.appendSlice(a, &.{ "!", "videocrop" });
        for ([_][]const u8{ "left", "top", "right", "bottom" }, cfg.crop) |key, val| try args.append(a, try std.fmt.allocPrint(a, "{s}={d}", .{ key, val }));
    }
    try args.appendSlice(a, &.{ "!", "videoconvert", "n-threads=4", "!", "videoscale", "n-threads=4", "add-borders=false", "!", try std.fmt.allocPrint(a, "video/x-raw,format=NV12,width={d},height={d}", .{ cfg.width, cfg.height }), "!", "fdsink", "fd=1" });
    return std.process.spawn(io, .{ .argv = args.items, .inherit_files = if (cfg.remote >= 0) &files else &.{}, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit });
}
const Frame = *const fn (*anyopaque, [*]const u8, usize) callconv(.c) void;
const Desktop = struct {
    ctx: *anyopaque,
    frame: Frame,
    produced: bool = false,
    last_frame: i64,
    fn emit(d: *Desktop, data: []const u8) !void {
        d.frame(d.ctx, data.ptr, data.len);
        d.produced = true;
        d.last_frame = capture.millis();
    }
};
fn desktopChild(a: std.mem.Allocator, io: std.Io, cfg: *const capture.Config, d: *Desktop, control: capture.Poll, last: *i64, reason: *[512]u8) !Done {
    var source = if (cfg.source == 1) try pipewireSource(a, io, cfg) else null;
    defer if (source) |*raw_child| reap(raw_child, io);
    var encoder = try std.process.spawn(io, .{ .argv = try desktopArgs(a, cfg), .stdin = if (source) |p| .{ .file = p.stdout.? } else .ignore, .stdout = .pipe, .stderr = .pipe });
    defer reap(&encoder, io);
    if (source) |*p| {
        p.stdout.?.close(io);
        p.stdout = null;
    }
    var units: Units = .{ .a = std.heap.c_allocator, .codec = @intCast(cfg.codec) };
    defer units.bytes.deinit(units.a);
    var errfd = encoder.stderr.?.handle;
    while (true) {
        const now = capture.millis();
        switch (control(d.ctx)) {
            1 => return .finished,
            2 => if (d.produced and now - last.* >= 250) {
                last.* = now;
                return .restart;
            },
            else => {},
        }
        if (now - d.last_frame > 5000) return error.NoEncodedFrames;
        var fds = [_]c.pollfd{ .{ .fd = encoder.stdout.?.handle, .events = linux.POLL.IN, .revents = 0 }, .{ .fd = errfd, .events = linux.POLL.IN, .revents = 0 } };
        const ready = c.poll(&fds, fds.len, 20);
        if (ready < 0) {
            if (c.errno(ready) == .INTR) continue;
            return error.EncoderPollFailed;
        }
        if (fds[1].revents != 0) {
            var msg: [512]u8 = undefined;
            const n = c.read(errfd, &msg, msg.len);
            if (n > 0) setReason(reason, msg[0..@intCast(n)]) else if (n == 0) errfd = -1;
        }
        if (fds[0].revents != 0 and !try units.read(fds[0].fd, d, true)) return error.EncoderOutputClosed;
    }
}
// A keyframe restart requires a fresh portal FD from the session owner.
pub fn desktop(cfg: *const capture.Config, ctx: *anyopaque, control: capture.Poll, frame: Frame, last: *i64, reason: *[512]u8) callconv(.c) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.c_allocator, .{ .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    var d: Desktop = .{ .ctx = ctx, .frame = frame, .last_frame = capture.millis() };
    const result = desktopChild(arena.allocator(), threaded.io(), cfg, &d, control, last, reason) catch |err| {
        if (reason[0] == 0) setReason(reason, @errorName(err));
        return if (d.produced) 3 else 2;
    };
    return if (result == .restart) 1 else 0;
}
