// OpenVR wire layout shared with steamvr-driver/driver_pico_linux.cpp.
const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const host = @import("host.zig");
const bridge = @import("driver_bridge.zig");
const media = @import("host_media.zig");
const sock = @import("local_socket.zig");
const tracking = @import("tracking.zig");
const controls = @import("controls.zig");
const hands = @import("hands.zig");
const expressions = @import("expressions.zig");
const osc = @import("osc.zig");
const Options = @import("options.zig").Options;
const a = host.alloc;
const Pose = extern struct { active: u32 = 0, pos: [3]f32 = @splat(0), rot: [4]f32 = .{ 0, 0, 0, 1 }, linear: [3]f32 = @splat(0), angular: [3]f32 = @splat(0) };
const Controller = extern struct { pose: Pose = .{}, buttons: u32 = 0, x: f32 = 0, y: f32 = 0, trigger: f32 = 0, grip: f32 = 0 };
const Hand = extern struct {
    active: u32 = 0,
    aim: u32 = 0,
    pos: [3]f32 = @splat(0),
    rot: [4]f32 = .{ 0, 0, 0, 1 },
    pinch: [4]f32 = @splat(0),
    grasp: f32 = 0,
    click: f32 = 0,
    mask: u32 = 0,
    joints: [26][3]f32 = @splat(@splat(0)),
    rotations: [26][4]f32 = @splat(.{ 0, 0, 0, 1 }),
};
const Packet = extern struct {
    magic: u32 = 0x5049434f,
    version: u32 = 5,
    timestamp: i64 = 0,
    hmd: Pose = .{},
    ipd: f32 = 0.064,
    rate: f32 = 90,
    width: u32 = 3840,
    height: u32 = 3840,
    dp: u32 = 0,
    rotation: u32 = 0,
    codec: u32 = 0,
    bitrate: u32 = 0,
    keyframe: u32 = 0,
    pad: u32 = 0,
    gaze: [2][2]f32 = @splat(@splat(0.5)),
    fov: [2][4]f32 = @splat(.{ -0.9, 0.9, 0.9, -0.9 }),
    controllers: [2]Controller = @splat(.{}),
    hand: [2]Hand = @splat(.{}),
};
comptime {
    if (@sizeOf(Packet) != 1896) @compileError("OpenVR tracking layout");
}
const controlNames = std.StaticStringMap(u8).initComptime(.{ .{ "ControllerButtonEvent", 0 }, .{ "ControllerStateEvent", 1 }, .{ "FovChangedEvent", 2 }, .{ "IpdChangedEvent", 3 }, .{ "DeviceBatteryVolumesEvent", 4 }, .{ "ViewLocationsEvent", 5 } });
fn pair() ![2]c_int {
    var f: [2]c_int = undefined;
    if (c.socketpair(c.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &f) < 0) return error.Socket;
    return f;
}
fn close(f: [2]c_int) void {
    for (f) |fd| {
        _ = c.close(fd);
    }
}
fn wake(fd: c_int) void {
    _ = c.send(fd, "x", 1, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL);
}
pub const Driver = struct {
    conn: *host.Connection,
    opts: *const Options,
    mutex: host.Mutex = .{},
    packet: Packet = .{},
    controls: controls.State = std.mem.zeroes(controls.State),
    eyes: tracking.Eyes = std.mem.zeroes(tracking.Eyes),
    face: [52]f32 = @splat(0),
    active: bool = false,
    generation: u64 = 0,
    calibration: expressions.Calibration = .{},
    history: [256]osc.Previous = @splat(.{}),
    last: i64 = 0,
    last_refresh: i64 = 0,
    event_channel: std.atomic.Value(u8) = .init(0),
    connected: std.atomic.Value(bool) = .init(false),
    bridge_wake: [2]c_int,
    ipc_wake: [2]c_int,
    thread: std.Thread = undefined,
    ipc_thread: ?std.Thread = null,
    osc_fd: c_int = -1,
    pub fn start(conn: *host.Connection, o: *const Options) !*Driver {
        const d = try a.create(Driver);
        errdefer a.destroy(d);
        const b = try pair();
        errdefer close(b);
        const i = try pair();
        errdefer close(i);
        d.* = .{ .conn = conn, .opts = o, .bridge_wake = b, .ipc_wake = i };
        d.packet.width = o.vr_width;
        d.packet.height = o.vr_height;
        d.packet.rate = @floatFromInt(o.vr_fps);
        d.packet.dp = if (o.dpvr) o.dpvr_clarity else 0;
        d.packet.rotation = o.dpvr_rotation;
        d.controls.ipd = d.packet.ipd;
        d.thread = try std.Thread.spawn(.{}, run, .{d});
        errdefer {
            _ = c.shutdown(b[0], c.SHUT.RDWR);
            d.thread.join();
        }
        if (o.vr_ipc_socket != null) d.ipc_thread = try std.Thread.spawn(.{}, ipc, .{d});
        if (!o.no_osc) d.osc_fd = oscSocket(o.osc_target) catch -1;
        return d;
    }
    pub fn stop(d: *Driver) void {
        _ = c.shutdown(d.bridge_wake[0], c.SHUT.RDWR);
        _ = c.shutdown(d.ipc_wake[0], c.SHUT.RDWR);
        d.thread.join();
        if (d.ipc_thread) |t| t.join();
        close(d.bridge_wake);
        close(d.ipc_wake);
        if (d.osc_fd >= 0) _ = c.close(d.osc_fd);
        a.destroy(d);
    }
    pub fn setMode(d: *Driver, mode: @import("steamvr_session.zig").Mode, fmt: @import("session_params.zig").Format, backend: u32) void {
        d.mutex.lock();
        defer d.mutex.unlock();
        d.packet.width = mode.width;
        d.packet.height = mode.height;
        d.packet.rate = @floatFromInt(mode.fps);
        d.packet.codec = if (mode.dp) 0 else if (backend == 2) @intCast(fmt.codec) else 4;
        d.packet.bitrate = @intCast(fmt.bitrate);
        d.packet.keyframe +%= 1;
        wake(d.bridge_wake[0]);
    }
    pub fn idle(d: *Driver) void {
        d.mutex.lock();
        defer d.mutex.unlock();
        d.packet.codec = 0;
        wake(d.bridge_wake[0]);
    }
    pub fn requestKeyframe(d: *Driver) void {
        d.mutex.lock();
        defer d.mutex.unlock();
        d.packet.keyframe +%= 1;
        wake(d.bridge_wake[0]);
    }
    fn snapshot(ctx: *anyopaque, out: *align(8) [1896]u8) callconv(.c) void {
        const d: *Driver = @ptrCast(@alignCast(ctx));
        d.mutex.lock();
        defer d.mutex.unlock();
        out.* = std.mem.asBytes(&d.packet).*;
    }
    fn state(ctx: *anyopaque, on: bool) callconv(.c) void {
        const d: *Driver = @ptrCast(@alignCast(ctx));
        d.connected.store(on, .release);
    }
    const Buffer = struct {
        buf: [512]u8 = undefined,
        len: usize = 0,
        fn reserve(ctx: *anyopaque, n: usize) callconv(.c) ?[*]u8 {
            const b: *Buffer = @ptrCast(@alignCast(ctx));
            if (n > b.buf.len) return null;
            b.len = n;
            return &b.buf;
        }
    };
    fn vibrate(ctx: *anyopaque, h: *const bridge.Haptic) callconv(.c) void {
        const d: *Driver = @ptrCast(@alignCast(ctx));
        var b = Buffer{};
        if (@import("events.zig").hostNotice(&.{ .op = .haptic, .number = if (h.side == 1) 1 else 2, .values = .{ h.amplitude, h.duration, h.frequency }, .display = 0, .flag = true, .text = .from("") }, &b, Buffer.reserve)) {
            _ = d.conn.sendRouted(&d.event_channel, "", b.buf[0..b.len]) catch {};
        }
    }
    fn run(d: *Driver) void {
        const path = media.dataPath("vr-bridge.sock") catch return;
        defer a.free(path);
        var lease: sock.Lease = undefined;
        const fd = sock.listen(path, &lease);
        if (fd < 0) return;
        defer {
            _ = c.close(fd);
            sock.release(path, &lease);
        }
        bridge.serve(fd, d.bridge_wake[1], d, snapshot, vibrate, state);
    }
    fn setFace(ctx: *anyopaque, f: *const tracking.FaceSample) callconv(.c) void {
        const d: *Driver = @ptrCast(@alignCast(ctx));
        d.active = f.active and f.count >= 52;
        if (d.active) @memcpy(&d.face, f.weights[0..52]);
    }
    pub fn update(d: *Driver, name: []const u8, body: []const u8, worker: ?*media.Media) void {
        d.mutex.lock();
        defer d.mutex.unlock();
        if (std.mem.eql(u8, name, "DevicePoseEvent")) {
            var poses: tracking.Poses = undefined;
            if (!tracking.devices(body.ptr, body.len, &poses)) return;
            for (poses.samples, 0..) |p, i| {
                if (poses.present & (@as(u8, 1) << @intCast(i)) == 0) continue;
                const dst = if (i == 0) &d.packet.hmd else &d.packet.controllers[i - 1].pose;
                dst.* = .{ .active = @intFromBool(p.active), .pos = p.position, .rot = p.orientation, .linear = p.linear, .angular = p.angular };
                if (i == 0) d.packet.timestamp = p.timestamp;
            }
        } else if (std.mem.eql(u8, name, "EyeTrackingDataEvent") and !d.opts.no_eye_tracking) {
            if (!tracking.eyes(body.ptr, body.len, &d.eyes)) return;
            d.packet.gaze = .{ d.eyes.left_uv, d.eyes.right_uv };
            d.oscFrame();
        } else if (std.mem.eql(u8, name, "FacialSimulationDataEvent") and !d.opts.no_face_tracking) {
            if (!tracking.face(body.ptr, body.len, d, setFace)) return;
            d.oscFrame();
        } else if (std.mem.eql(u8, name, "HandJointLocationsEvent") and !d.opts.no_hand_tracking) {
            var batch: hands.Batch = undefined;
            if (!hands.batch(body.ptr, body.len, &batch)) return;
            for (batch.hands, 0..) |h, i| {
                if (batch.present & (@as(u8, 1) << @intCast(i)) == 0) continue;
                const dest = &d.packet.hand[i];
                const aim_flags = @as(u32, @intFromBool(h.aim_valid)) | (@as(u32, @intFromBool(h.menu)) << 1);
                dest.* = .{ .active = @intFromBool(h.active), .aim = aim_flags, .pos = h.aim_pos, .rot = h.aim_rot, .pinch = h.pinch, .grasp = h.grasp, .click = h.click };
                for (h.joints, 0..) |j, k| {
                    if (j.valid) dest.mask |= @as(u32, 1) << @intCast(k);
                    dest.joints[k] = j.pos;
                    dest.rotations[k] = j.rot;
                }
            }
        } else if (controlNames.get(name)) |k| {
            if (!controls.update(k, body.ptr, body.len, &d.controls)) return;
            for (d.controls.controllers, 0..) |v, i| {
                const dst = &d.packet.controllers[i];
                dst.buttons = v.buttons;
                dst.x = v.x;
                dst.y = v.y;
                dst.trigger = v.trigger;
                dst.grip = v.grip;
                if (d.controls.clear_poses & (@as(u8, 1) << @intCast(i)) != 0) dst.pose.active = 0;
            }
            d.controls.clear_poses = 0;
            d.packet.ipd = d.controls.ipd;
            if (k == 2) for (d.controls.fov, 0..) |f, i| {
                d.packet.fov[i] = .{ f.left, f.right, f.up, f.down };
            };
        } else return;
        if (worker) |m| {
            m.mutex.lock();
            m.pose = .{ .pose = .{ .position = d.packet.hmd.pos, .orientation = d.packet.hmd.rot }, .timestamp = d.packet.timestamp, .eye_active = d.eyes.active, .left = d.packet.gaze[0], .right = d.packet.gaze[1] };
            m.mutex.unlock();
        }
        d.generation +%= 1;
        wake(d.bridge_wake[0]);
        if (d.ipc_thread != null) wake(d.ipc_wake[0]);
    }
    fn oscSocket(spec: [*:0]const u8) !c_int {
        const addr = try host.address(spec);
        const fd = c.socket(if (addr.ipv6) c.AF.INET6 else c.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (fd < 0) return error.Socket;
        errdefer _ = c.close(fd);
        const port = std.mem.nativeToBig(u16, addr.port);
        const rc = if (addr.ipv6) blk: {
            const sa: c.sockaddr.in6 = .{ .port = port, .addr = addr.bytes, .scope_id = addr.scope, .flowinfo = 0 };
            break :blk c.connect(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa)));
        } else blk: {
            const sa: c.sockaddr.in = .{ .port = port, .addr = @bitCast(addr.bytes[0..4].*) };
            break :blk c.connect(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa)));
        };
        if (rc < 0) return error.Connect;
        return fd;
    }
    const Udp = struct {
        fd: c_int,
        buf: [1200]u8 = undefined,
        n: usize = 0,
        fn flush(u: *Udp) void {
            if (u.n > 0) _ = c.send(u.fd, &u.buf, u.n, linux.MSG.NOSIGNAL);
            u.n = 0;
        }
        fn reserve(ctx: *anyopaque, n: usize) callconv(.c) [*]u8 {
            const u: *Udp = @ptrCast(@alignCast(ctx));
            u.flush();
            u.n = n;
            return &u.buf;
        }
    };
    fn oscFrame(d: *Driver) void {
        const now = @import("capture.zig").millis();
        if (d.osc_fd < 0 or now - d.last < 16) return;
        d.last = now;
        var values: [256]f32 = undefined;
        var eye: expressions.NativeEye = undefined;
        const count = expressions.evaluate(&d.calibration, d.active, &d.face, 52, &d.eyes, &values, values.len, &eye);
        if (count == 0) return;
        var n: usize = 0;
        const names = expressions.namesTable(&n);
        var paths: [16384]u8 = undefined;
        var bindings: [256]osc.Binding = undefined;
        var writer = std.Io.Writer.fixed(&paths);
        for (0..count + 2) |i| {
            const offset = writer.end;
            if (i < count) {
                writer.writeAll("/avatar/parameters/FT/v2/") catch return;
                writer.writeAll(names[i].ptr[0..names[i].len]) catch return;
            } else writer.writeAll(if (i == count) "/tracking/eye/LeftRightPitchYaw" else "/tracking/eye/EyesClosedAmount") catch return;
            bindings[i] = .{ .start = offset, .len = writer.end - offset, .slot = i, .bit_count = 0, .shift = 0, .value = if (i < count) values[i] else eye.closed, .kind = if (i == count) .angles else .float, .signed = false, .present = true };
        }
        var udp: Udp = .{ .fd = d.osc_fd };
        const force = now - d.last_refresh >= 2000;
        if (force) d.last_refresh = now;
        osc.avatarFrame(&paths, &bindings, count + 2, &d.history, &eye.angles, force, &udp, Udp.reserve);
        udp.flush();
    }
    fn ipc(d: *Driver) void {
        const path = d.opts.vr_ipc_socket.?;
        var lease: sock.Lease = undefined;
        const fd = sock.listen(path, &lease);
        if (fd < 0) return;
        defer {
            _ = c.close(fd);
            sock.release(path, &lease);
        }
        _ = @import("tracking_ipc.zig").serve(fd, d.ipc_wake[1], d, subscribe, readLine, release);
    }
    const Subscriber = struct { d: *Driver, gen: u64 = 0, line: std.ArrayList(u8) = .empty };
    fn subscribe(ctx: *anyopaque) callconv(.c) ?*anyopaque {
        const s = a.create(Subscriber) catch return null;
        s.* = .{ .d = @ptrCast(@alignCast(ctx)) };
        return s;
    }
    fn readLine(ctx: *anyopaque, dest: *@import("service.zig").View) callconv(.c) bool {
        const s: *Subscriber = @ptrCast(@alignCast(ctx));
        const d = s.d;
        d.mutex.lock();
        defer d.mutex.unlock();
        if (s.gen == d.generation) return false;
        s.gen = d.generation;
        const raw = std.json.Stringify.valueAlloc(a, .{ .hmd = d.packet.hmd, .timestamp_ns = d.packet.timestamp, .controllers = d.packet.controllers, .hands = d.packet.hand, .eye = d.eyes, .face = d.face }, .{}) catch return false;
        defer a.free(raw);
        s.line.clearRetainingCapacity();
        s.line.appendSlice(a, raw) catch return false;
        s.line.append(a, '\n') catch return false;
        dest.* = .from(s.line.items);
        return true;
    }
    fn release(ctx: *anyopaque) callconv(.c) void {
        const s: *Subscriber = @ptrCast(@alignCast(ctx));
        s.line.deinit(a);
        a.destroy(s);
    }
};
