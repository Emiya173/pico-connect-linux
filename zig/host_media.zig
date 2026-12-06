// Media workers borrow one connection until stop() joins them. Stereo capture
// publishes both eyes together, with at most one waiting pair per encoder.
const std = @import("std");
const host = @import("host.zig");
const capture = @import("capture.zig");
const stereo = @import("stereo.zig");
const portal = @import("screencast.zig");
const encoded = @import("encoded_eye.zig");
const sock = @import("local_socket.zig");
const ffmpeg = @import("ffmpeg.zig");
const wire = @import("video_packet.zig");
const Options = @import("options.zig").Options;
const a = host.alloc;
extern "c" fn malloc(usize) ?*anyopaque;
extern "c" fn free(?*anyopaque) void;
const Route = std.atomic.Value(u8);

// PICO's desktop decoder identifies a keyframe from the leading Annex B NAL.
// h264parse and h265parse can insert an optional AUD before the parameter sets.
fn desktopAccessUnit(codec: u32, data: []const u8) []const u8 {
    const start = [_]u8{ 0, 0, 1 };
    const prefix: usize = if (std.mem.startsWith(u8, data, &.{ 0, 0, 0, 1 })) 4 else if (std.mem.startsWith(u8, data, &start)) 3 else return data;
    if (data.len <= prefix) return data;
    const aud = switch (codec) {
        1 => (data[prefix] & 31) == 9,
        2 => ((data[prefix] >> 1) & 63) == 35,
        else => false,
    };
    if (!aud) return data;
    const next = std.mem.indexOfPos(u8, data, prefix + 1, &start) orelse return &.{};
    return data[if (data[next - 1] == 0) next - 1 else next..];
}
pub fn env(name: [*:0]const u8) []const u8 {
    return if (std.c.getenv(name)) |v| std.mem.span(v) else "";
}
pub fn dataPath(file: []const u8) ![:0]u8 {
    const home = env("HOME");
    if (home.len == 0) return error.MissingHome;
    var io = std.Io.Threaded.init(a, .{});
    defer io.deinit();
    const dir = try std.fmt.allocPrint(a, "{s}/.local/share/pico-connect-linux", .{home});
    defer a.free(dir);
    try std.Io.Dir.cwd().createDirPath(io.io(), dir);
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, file }, 0);
}
pub const Media = struct {
    opts: *const Options,
    conn: *host.Connection,
    config: capture.Config,
    vr: bool,
    display_index: usize,
    monitors: ?*@import("host_display.zig").Monitors,
    virtual: ?*const @import("host_display.zig").Virtual,
    stop_fd: c_int,
    channels: [2]Route = @splat(.init(0)),
    requests: [2]std.atomic.Value(bool) = @splat(.init(false)),
    thread: ?std.Thread = null,
    direct: std.atomic.Value(bool) = .init(false),
    mutex: host.Mutex = .{},
    eyes: [2]Eye = undefined,
    buffers: [2]?*anyopaque = .{ null, null },
    pose: stereo.Sample = .{ .pose = .{ .orientation = .{ 0, 0, 0, 1 }, .position = @splat(0) }, .left = @splat(0.5), .right = @splat(0.5), .eye_active = false, .timestamp = 0 },
    payload: std.ArrayList(u8) = .empty,
    index: u32 = 0,
    first_sent: std.atomic.Value(bool) = .init(false),
    pub fn start(conn: *host.Connection, opts: *const Options, fmt: @import("session_params.zig").Format, vr: bool, backend: u32, display_index: usize, monitors: ?*@import("host_display.zig").Monitors, virtual: ?*const @import("host_display.zig").Virtual) !*Media {
        const m = try a.create(Media);
        errdefer a.destroy(m);
        const stop_fd = try host.eventfd();
        errdefer _ = std.c.close(stop_fd);
        m.* = .{ .opts = opts, .conn = conn, .display_index = display_index, .monitors = monitors, .virtual = virtual, .vr = vr, .stop_fd = stop_fd, .config = .{ .source = if (vr) 6 else switch (opts.capture) {
            .auto => if (env("WAYLAND_DISPLAY").len > 0) 1 else 2,
            .pipewire => 1,
            .x11 => 2,
            .@"test" => 3,
        }, .backend = backend, .codec = @intCast(fmt.codec), .width = @intCast(fmt.width), .height = @intCast(fmt.height), .fps = @intCast(fmt.fps), .bitrate = @intCast(fmt.bitrate), .gop = @intCast(fmt.fps), .ten_bit = fmt.bit_depth != 0, .node = 0, .remote = -1, .crop = @splat(0) } };
        for (&m.eyes, 0..) |*e, i| e.* = .{ .m = m, .side = i };
        m.thread = try std.Thread.spawn(.{}, worker, .{m});
        return m;
    }
    pub fn stop(m: *Media) void {
        host.signal(m.stop_fd);
        if (m.thread) |t| t.join();
        _ = std.c.close(m.stop_fd);
        for (m.buffers) |p| free(p);
        for (m.eyes) |e| free(e.pending);
        m.payload.deinit(a);
        a.destroy(m);
    }
    pub fn keyframe(m: *Media) void {
        for (&m.requests) |*r| r.store(true, .release);
    }
    fn control(m: *Media, i: usize) u8 {
        return if (host.wait(m.stop_fd, 0)) 1 else if (m.requests[i].swap(false, .acq_rel)) 2 else 0;
    }
    fn desktopPoll(p: *anyopaque) callconv(.c) u8 {
        const m: *Media = @ptrCast(@alignCast(p));
        return m.control(0);
    }
    fn send(m: *Media, eye: usize, h: wire.Header, t: wire.Timing, data: []const u8) void {
        var prefix: [105]u8 = undefined;
        const n = wire.frame(@backingInt(m.opts.package), m.vr, &h, &t, &prefix);
        const au = if (m.vr) desktopAccessUnit(m.config.codec, data) else data;
        if (au.len == 0) return;
        const channel = m.conn.sendRouted(&m.channels[eye], prefix[0..n], au) catch return;
        if (channel == 0) return;
        if (!m.first_sent.load(.monotonic) and !m.first_sent.swap(true, .monotonic)) std.log.info("first encoded {s} frame sent on channel {d} ({d} bytes)", .{ if (m.vr) "VR" else "desktop", channel, data.len });
    }
    fn desktopFrame(p: *anyopaque, data: [*]const u8, len: usize) callconv(.c) void {
        const m: *Media = @ptrCast(@alignCast(p));
        const au = desktopAccessUnit(m.config.codec, data[0..len]);
        if (au.len == 0) return;
        defer m.index +%= 1;
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &ts);
        const ns = ts.sec * 1_000_000_000 + ts.nsec;
        const ms = @divTrunc(ns, 1_000_000);
        m.send(0, .{ .frame_index = m.index, .pose = .{ .orientation = .{ 0, 0, 0, 1 }, .position = @splat(0) }, .gaze_x = 0.5, .gaze_y = 0.5, .timestamp_ns = ns, .stat_encode_start = @truncate(@as(u64, @intCast(ms))), .stat_encode_finish = @truncate(@as(u64, @intCast(ms))), .stat_present_cost = 0 }, .{ .capture = ns, .start_ms = ms, .finish_ms = ms }, au);
    }
    // Only an output created and owned by this session can take this path.
    fn virtualOutput(m: *Media, v: *const @import("host_display.zig").Virtual) !void {
        var threaded = std.Io.Threaded.init(a, .{ .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
        defer threaded.deinit();
        const io = threaded.io();
        var rate_buf: [16]u8 = undefined;
        const rate = try std.fmt.bufPrint(&rate_buf, "{d}", .{m.config.fps});
        var recorder = try std.process.spawn(io, .{ .argv = &.{ "wf-recorder", "-o", v.name, "-D", "-r", rate, "-x", "nv12", "-c", "rawvideo", "-m", "rawvideo", "-f", "pipe:1" }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
        // After the encoder stops reading, a recorder flushing its raw-video
        // pipe on SIGTERM can block forever. Reap it before joining this worker.
        defer ffmpeg.reap(&recorder, io);
        m.config.source = 7;
        m.config.remote = recorder.stdout.?.handle;
        var why: [512]u8 = @splat(0);
        if (!capture.runOutput(&m.config, .{ v.width, v.height }, m, desktopPoll, desktopFrame, &why)) {
            std.log.warn("virtual output {s}: {s}", .{ v.name, std.mem.sliceTo(&why, 0) });
            return error.VirtualCaptureFailed;
        }
    }
    fn desktop(m: *Media) !void {
        var session: ?*portal.Session = null;

        if (m.virtual) |v| {
            if (v.owned) return m.virtualOutput(v);
            session = v.session;
            m.config.node = v.node;
            m.config.source = 1;
        } else if (m.config.source == 1) {
            const monitors = m.monitors orelse return error.NoScreenCast;
            const grant = try monitors.source(m.display_index);
            std.log.info("display {d} uses PipeWire node {d}", .{ m.display_index, grant.node });
            m.config.node = grant.node;
            m.config.crop = grant.crop;
        }
        var last: i64 = -1000;
        for ([_]bool{ true, false }) |gst| {
            while (!host.wait(m.stop_fd, 0)) {
                var why: [512]u8 = @splat(0);
                if (m.config.source == 1) {
                    m.config.remote = if (session) |s| portal.remote(s) else m.monitors.?.remote();
                    if (m.config.remote < 0) return error.PipeWireRemote;
                }
                defer if (m.config.remote >= 0) {
                    _ = std.c.close(m.config.remote);
                };
                if (gst) {
                    const before = m.index;
                    if (capture.run(&m.config, m, desktopPoll, desktopFrame, &why)) return;
                    if (m.config.source == 1 and m.index -% before >= m.config.fps) {
                        std.log.warn("reopening display {d} PipeWire node {d}: {s}", .{ m.display_index, m.config.node, std.mem.sliceTo(&why, 0) });
                        continue;
                    }
                } else {
                    switch (ffmpeg.desktop(&m.config, m, desktopPoll, desktopFrame, &last, &why)) {
                        0 => return,
                        1 => continue,
                        else => {},
                    }
                }
                std.log.warn("display {d} desktop encoder: {s}", .{ m.display_index, std.mem.sliceTo(&why, 0) });
                if (!gst and m.config.backend != 3) {
                    m.config.backend = 3;
                    continue;
                }
                break;
            }
        }
    }
    fn worker(m: *Media) void {
        (if (m.vr) m.stereoWorker() else m.desktop()) catch |e| std.log.warn("capture: {s}", .{@errorName(e)});
    }
    fn stereoWorker(m: *Media) !void {
        const path = try dataPath("vr-frames.shm");
        defer a.free(path);
        const direct_thread = if (m.opts.vr_source != .@"test" and m.config.backend == 2) try std.Thread.spawn(.{}, directWorker, .{m}) else null;
        defer if (direct_thread) |t| {
            host.signal(m.stop_fd);
            t.join();
        };
        const left = try std.Thread.spawn(.{}, Eye.encode, .{&m.eyes[0]});
        defer {
            host.signal(m.stop_fd);
            left.join();
        }
        const right = try std.Thread.spawn(.{}, Eye.encode, .{&m.eyes[1]});
        defer {
            host.signal(m.stop_fd);
            right.join();
        }
        stereo.capture(path, @backingInt(m.opts.vr_source), m.config.width, m.config.height, m.config.fps, m, sample, reserve, publish);
    }
    fn sample(p: *anyopaque, out: *stereo.Sample) callconv(.c) i32 {
        const m: *Media = @ptrCast(@alignCast(p));
        if (host.wait(m.stop_fd, 0)) return -1;
        m.mutex.lock();
        defer m.mutex.unlock();
        out.* = m.pose;
        return @intFromBool(!m.direct.load(.acquire) and m.eyes[0].pending == null and m.eyes[1].pending == null);
    }
    fn reserve(p: *anyopaque, n: usize, out: *stereo.Buffers) callconv(.c) bool {
        const m: *Media = @ptrCast(@alignCast(p));
        for (&m.buffers) |*buf| if (buf.* == null) {
            buf.* = malloc(n) orelse return false;
        };
        out.* = .{ .left = @ptrCast(m.buffers[0].?), .right = @ptrCast(m.buffers[1].?) };
        return true;
    }
    fn publish(p: *anyopaque, pair: *const stereo.Pair, _: usize) callconv(.c) bool {
        const m: *Media = @ptrCast(@alignCast(p));
        m.mutex.lock();
        defer m.mutex.unlock();
        for (&m.eyes, &m.buffers) |*e, *b| {
            e.pending = b.*;
            b.* = null;
            e.meta = pair.*;
        }
        return true;
    }
    fn directWorker(m: *Media) void {
        const path = dataPath("vr-encoded.sock") catch return;
        defer a.free(path);
        var lease: sock.Lease = undefined;
        const fd = sock.listen(path, &lease);
        if (fd < 0) return;
        defer {
            _ = std.c.close(fd);
            sock.release(path, &lease);
        }
        encoded.serve(fd, m.stop_fd, m.config.codec, m, reserveDirect, directFrame, state);
    }
    fn reserveDirect(p: *anyopaque, n: usize) callconv(.c) ?[*]u8 {
        const m: *Media = @ptrCast(@alignCast(p));
        m.payload.resize(a, n) catch return null;
        return m.payload.items.ptr;
    }
    fn state(p: *anyopaque, active: bool) callconv(.c) void {
        const m: *Media = @ptrCast(@alignCast(p));
        m.direct.store(active, .release);
        if (!active) m.keyframe();
    }
    fn directFrame(p: *anyopaque, h: *const encoded.Header) callconv(.c) void {
        const m: *Media = @ptrCast(@alignCast(p));
        m.send(h.eye, .{ .frame_index = h.index, .pose = .{ .orientation = h.orientation, .position = h.position }, .gaze_x = h.gaze[0], .gaze_y = h.gaze[1], .timestamp_ns = h.pose_ns, .stat_encode_start = @truncate(@as(u64, @bitCast(h.start_ms))), .stat_encode_finish = @truncate(@as(u64, @bitCast(h.finish_ms))), .stat_present_cost = 0 }, .{ .capture = h.capture_ns, .start_ms = h.start_ms, .finish_ms = h.finish_ms }, m.payload.items);
    }
};
const Eye = struct {
    m: *Media,
    side: usize,
    pending: ?*anyopaque = null,
    meta: stereo.Pair = undefined,
    history: [64]stereo.Pair = undefined,
    fn encode(e: *Eye) void {
        var why: [512]u8 = @splat(0);
        if (!capture.runRaw(&e.m.config, e, poll, next, release, out, &why)) {
            std.log.warn("stereo encoder: {s}", .{std.mem.sliceTo(&why, 0)});
            if (!ffmpeg.raw(&e.m.config, .{ .ptr = "rgba", .len = 4 }, e, poll, next, release, out, reset, &why))
                std.log.warn("stereo FFmpeg: {s}", .{std.mem.sliceTo(&why, 0)});
        }
    }
    fn reset(_: *anyopaque) callconv(.c) void {}
    fn release(p: ?*anyopaque) callconv(.c) void {
        free(p);
    }
    fn poll(p: *anyopaque) callconv(.c) u8 {
        const e: *Eye = @ptrCast(@alignCast(p));
        return e.m.control(e.side);
    }
    fn next(p: *anyopaque, index: u64, _: bool, raw: *capture.RawFrame) callconv(.c) u8 {
        const e: *Eye = @ptrCast(@alignCast(p));
        e.m.mutex.lock();
        defer e.m.mutex.unlock();
        const buf = e.pending orelse return 0;
        e.pending = null;
        raw.* = .{ .pixels = @ptrCast(buf), .owner = buf, .len = @as(usize, e.m.config.width) * e.m.config.height * 4 };
        e.history[index % e.history.len] = e.meta;
        return 1;
    }
    fn out(p: *anyopaque, index: u64, data: [*]const u8, n: usize) callconv(.c) void {
        const e: *Eye = @ptrCast(@alignCast(p));
        if (e.m.direct.load(.acquire)) return;
        const pair = e.history[index % e.history.len];
        const gaze = if (e.side == 0) pair.left else pair.right;
        const ms = @divTrunc(pair.capture_ts, 1_000_000);
        e.m.send(e.side, .{ .frame_index = pair.index, .pose = .{ .orientation = pair.pose.orientation, .position = pair.pose.position }, .gaze_x = gaze[0], .gaze_y = gaze[1], .timestamp_ns = pair.pose_ts, .stat_encode_start = @truncate(@as(u64, @bitCast(ms))), .stat_encode_finish = @truncate(@as(u64, @bitCast(ms))), .stat_present_cost = 0 }, .{ .capture = pair.capture_ts, .start_ms = ms, .finish_ms = ms }, data[0..n]);
    }
};
