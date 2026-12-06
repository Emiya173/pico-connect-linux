// A single owner reads and dispatches headset packets. Encoders share only the
// serialized output and negotiated routes. Eventfd wakes the host and discovery.
const std = @import("std");
const c = std.c;
const os = std.os.linux;
const sys = @import("tcp_abi");
const usb = @import("usb.zig");
const dialing = @import("tcp_connect.zig");
const frame = @import("framing.zig");
const Session = @import("host_session.zig").Session;
const Options = @import("options.zig").Options;
pub const alloc = std.heap.c_allocator;

pub const Mutex = struct {
    value: sys.pthread_mutex_t = std.mem.zeroes(sys.pthread_mutex_t),
    pub fn lock(m: *Mutex) void {
        _ = sys.pthread_mutex_lock(&m.value);
    }
    pub fn unlock(m: *Mutex) void {
        _ = sys.pthread_mutex_unlock(&m.value);
    }
};
pub fn wait(fd: c_int, ms: c_int) bool {
    var p = c.pollfd{ .fd = fd, .events = c.POLL.IN };
    return c.poll(@ptrCast(&p), 1, ms) > 0;
}
pub fn signal(fd: c_int) void {
    const v: u64 = 1;
    _ = c.write(fd, std.mem.asBytes(&v), 8);
}
pub fn eventfd() !c_int {
    const fd = os.eventfd(0, os.EFD.CLOEXEC | os.EFD.NONBLOCK);
    if (os.errno(fd) != .SUCCESS) return error.EventFd;
    return @intCast(fd);
}
pub const Connection = struct {
    fd: c_int = -1,
    device: ?usb.Opened = null,
    wake: c_int,
    mutex: Mutex = .{},
    failed: std.atomic.Value(bool) = .init(false),

    fn write(self: *Connection, bytes: []const u8, more: bool) !void {
        var pos: usize = 0;
        const deadline = @import("capture.zig").millis() + 2000;
        while (pos < bytes.len) {
            if (wait(self.wake, 0) or @import("capture.zig").millis() >= deadline) return error.WriteTimeout;
            if (self.device) |*u| {
                const n = usb.pico_usb_write(u, bytes[pos..].ptr, bytes.len - pos);
                if (n < 0) return error.Disconnected;
                pos += @intCast(n);
            } else {
                const n = c.send(self.fd, bytes[pos..].ptr, bytes.len - pos, os.MSG.NOSIGNAL | if (more) @as(u32, os.MSG.MORE) else 0);
                if (n > 0) {
                    pos += @intCast(n);
                    continue;
                }
                if (n < 0 and c.errno(n) == .INTR) continue;
                if (n < 0 and c.errno(n) == .AGAIN) {
                    var p = c.pollfd{ .fd = self.fd, .events = c.POLL.OUT };
                    _ = c.poll(@ptrCast(&p), 1, 50);
                    continue;
                }
                return error.Disconnected;
            }
        }
    }
    pub fn send(self: *Connection, channel: u8, prefix: []const u8, data: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sendLocked(channel, prefix, data);
    }
    pub fn sendRouted(self: *Connection, route: *const std.atomic.Value(u8), prefix: []const u8, data: []const u8) !u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const channel = route.load(.acquire);
        if (channel != 0) try self.sendLocked(channel, prefix, data);
        return channel;
    }
    fn sendLocked(self: *Connection, channel: u8, prefix: []const u8, data: []const u8) !void {
        var hdr: [5]u8 = undefined;
        if (!frame.pico_frame_header(&hdr, channel, prefix.len + data.len)) return error.TooLarge;
        if (self.failed.load(.acquire)) return error.Disconnected;
        errdefer self.failed.store(true, .release);
        if (self.device != null) {
            const packet = try alloc.alloc(u8, hdr.len + prefix.len + data.len);
            defer alloc.free(packet);
            @memcpy(packet[0..hdr.len], &hdr);
            @memcpy(packet[hdr.len..][0..prefix.len], prefix);
            @memcpy(packet[hdr.len + prefix.len ..], data);
            return self.write(packet, false);
        }
        try self.write(&hdr, prefix.len + data.len != 0);
        try self.write(prefix, data.len != 0);
        try self.write(data, false);
    }
};

pub fn address(spec: [*:0]const u8) !dialing.Address {
    const text = std.mem.span(spec);
    const sep = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.ExpectedHostAndPort;
    const port = try std.fmt.parseInt(u16, text[sep + 1 ..], 10);
    const name = try alloc.dupeSentinel(u8, std.mem.trim(u8, text[0..sep], "[]"), 0);
    defer alloc.free(name);
    var hints = std.mem.zeroes(sys.struct_addrinfo);
    hints.ai_socktype = os.SOCK.STREAM;
    var list: [*c]sys.struct_addrinfo = null;
    if (sys.getaddrinfo(name.ptr, null, &hints, &list) != 0) return error.UnknownHost;
    defer sys.freeaddrinfo(list);
    var it = list;
    while (it != null) : (it = it.*.ai_next) {
        var addr: dialing.Address = .{ .bytes = @splat(0), .port = port, .scope = 0, .flow = 0, .ipv6 = false };
        if (it.*.ai_family == c.AF.INET) {
            const v: *const c.sockaddr.in = @ptrCast(@alignCast(it.*.ai_addr));
            addr.bytes[0..4].* = @bitCast(v.addr);
        } else if (it.*.ai_family == c.AF.INET6) {
            const v: *const c.sockaddr.in6 = @ptrCast(@alignCast(it.*.ai_addr));
            addr.bytes = v.addr;
            addr.scope = v.scope_id;
            addr.ipv6 = true;
        } else continue;
        return addr;
    }
    return error.UnknownHost;
}
fn listener(port: *u16) !c_int {
    const fd = c.socket(c.AF.INET6, os.SOCK.STREAM | os.SOCK.NONBLOCK | os.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.Socket;
    errdefer _ = c.close(fd);
    const yes: c_int = 1;
    const no: c_int = 0;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &yes, 4);
    _ = c.setsockopt(fd, 41, 26, &no, 4);
    var sa: c.sockaddr.in6 = .{ .flowinfo = 0, .scope_id = 0, .addr = @splat(0), .port = std.mem.nativeToBig(u16, port.*) };
    if (c.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) < 0 or c.listen(fd, 8) < 0) return error.ListenFailed;
    var len: c.socklen_t = @sizeOf(@TypeOf(sa));
    if (c.getsockname(fd, @ptrCast(&sa), &len) < 0) return error.Socket;
    port.* = std.mem.bigToNative(u16, sa.port);
    return fd;
}
const Discovery = struct {
    id: [:0]const u8,
    hostname: [*:0]const u8,
    port: u16,
    wake: c_int,
    tx: c_int,
    fn found(ptr: *anyopaque, _: [*]const u8, _: usize, ip: u32, port: u16) callconv(.c) void {
        const d: *Discovery = @ptrCast(@alignCast(ptr));
        var addr = std.mem.zeroes(dialing.Address);
        std.mem.writeInt(u32, addr.bytes[0..4], ip, .big);
        addr.port = port;
        _ = c.send(d.tx, std.mem.asBytes(&addr), @sizeOf(dialing.Address), os.MSG.DONTWAIT | os.MSG.NOSIGNAL);
    }
    fn udp(d: *Discovery) void {
        _ = @import("discovery.zig").run(d.id.ptr, d.id.len, d.port, d.wake, d, found);
    }
    fn mdns(d: *Discovery) void {
        _ = @import("mdns.zig").run(d.id.ptr, d.hostname, d.port, false, d.wake, d, found);
    }
};
fn wanted(ctx: *anyopaque, _: *const usb.Id) callconv(.c) bool {
    const slot: *?usb.Opened = @ptrCast(@alignCast(ctx));
    return slot.* == null;
}
fn opened(ctx: *anyopaque, _: *const usb.Id, _: c_int, dev: ?*const usb.Opened) callconv(.c) void {
    const slot: *?usb.Opened = @ptrCast(@alignCast(ctx));
    if (dev) |v| slot.* = v.*;
}
fn process(conn: *Connection, sess: *Session) !void {
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(alloc);
    var chunk: [65536]u8 = undefined;
    while (!wait(conn.wake, 0) and !conn.failed.load(.acquire)) {
        try sess.tick();
        const n: isize = if (conn.device) |*dev| blk: {
            const count = usb.pico_usb_read(dev, &chunk, chunk.len);
            if (count < 0) return error.Disconnected;
            if (count == 0) continue;
            break :blk count;
        } else blk: {
            var fds = [_]c.pollfd{ .{ .fd = conn.wake, .events = c.POLL.IN }, .{ .fd = conn.fd, .events = c.POLL.IN } };
            const rc = c.poll(&fds, 2, 100);
            if (rc < 0 and c.errno(rc) != .INTR) return error.Poll;
            if (rc <= 0) continue;
            if (fds[0].revents != 0) return;
            const count = c.recv(conn.fd, &chunk, chunk.len, 0);
            if (count < 0 and (c.errno(count) == .AGAIN or c.errno(count) == .INTR)) continue;
            if (count <= 0) return error.Disconnected;
            break :blk count;
        };
        try buffer.appendSlice(alloc, chunk[0..@intCast(n)]);
        var pos: usize = 0;
        while (buffer.items.len - pos >= 5) {
            const data = buffer.items[pos..];
            var len: u32 = 0;
            switch (frame.nextFrame(data.ptr, data.len, &len)) {
                0 => break,
                1 => {},
                else => return error.FrameTooLarge,
            }
            try sess.receive(data[0], data[5..][0..len]);
            pos += 5 + len;
        }
        @memmove(buffer.items[0 .. buffer.items.len - pos], buffer.items[pos..]);
        buffer.items.len -= pos;
    }
}
const Monitors = @import("host_display.zig").Monitors;

fn serve(conn: *Connection, opts: *const Options, name: []const u8, id: []const u8, addr: ?dialing.Address, token: *u64, listen_fd: c_int, monitors: ?*Monitors) !void {
    defer if (conn.fd >= 0) {
        _ = c.close(conn.fd);
    };
    defer if (conn.device) |*dev| usb.pico_usb_close(dev);
    var session = try Session.init(conn, opts, name, id);
    session.monitors = monitors;
    defer session.deinit();
    try session.hello();
    while (true) {
        process(conn, &session) catch |e| if (e != error.Disconnected) return e;
        if (wait(conn.wake, 0) or token.* == 0 and session.token == 0 or conn.device != null) return;
        conn.mutex.lock();
        _ = c.close(conn.fd);
        conn.fd = -1;
        if (addr) |a| conn.fd = dialing.dial(&a, token, conn.wake) else {
            const end = @import("capture.zig").millis() + 5000;
            while (!wait(conn.wake, 0) and @import("capture.zig").millis() < end and conn.fd < 0) {
                if (!wait(listen_fd, 100)) continue;
                const fd = c.accept4(listen_fd, null, null, os.SOCK.CLOEXEC | os.SOCK.NONBLOCK);
                if (fd < 0) continue;
                var bytes: [17]u8 = undefined;
                var off: usize = 0;
                var received: u64 = 0;
                while (wait(fd, 100) and !wait(conn.wake, 0) and @import("capture.zig").millis() < end) {
                    const rc = dialing.readHello(fd, &bytes, &off, &received);
                    if (rc == 0 and received == session.token) conn.fd = fd;
                    if (rc != -@as(i32, @backingInt(os.E.AGAIN))) break;
                }
                if (conn.fd < 0) _ = c.close(fd);
            }
        }
        conn.failed.store(false, .release);
        conn.mutex.unlock();
        if (conn.fd < 0) return;
        session.keyframe();
    }
}
pub fn run(opts: *const Options, wake: c_int) !void {
    var hostbuf: [256]u8 = @splat(0);
    _ = sys.gethostname(&hostbuf, hostbuf.len - 1);
    const hostname = std.mem.sliceTo(&hostbuf, 0);
    const name = try std.fmt.allocPrint(alloc, "{s} (Linux)", .{hostname});
    defer alloc.free(name);
    const id = try std.fmt.allocPrintSentinel(alloc, "xre_{x:0>8}", .{@as(u32, @truncate(std.hash.Wyhash.hash(0, hostname)))}, 0);
    defer alloc.free(id);
    var port = opts.port;
    const fd = if (opts.usb_only) -1 else try listener(&port);
    defer if (fd >= 0) {
        _ = c.close(fd);
    };
    var selection = Monitors{};
    defer selection.close();
    const wayland = opts.capture == .pipewire or (opts.capture == .auto and @import("host_media.zig").env("WAYLAND_DISPLAY").len != 0);
    if (wayland) try selection.select(wake, opts.select_displays);
    if (wait(wake, 0)) return;
    var pair: [2]c_int = undefined;
    if (c.socketpair(c.AF.UNIX, os.SOCK.DGRAM | os.SOCK.CLOEXEC | os.SOCK.NONBLOCK, 0, &pair) < 0) return error.Socket;
    defer {
        _ = c.close(pair[0]);
        _ = c.close(pair[1]);
    }
    var discover: Discovery = .{ .id = id, .hostname = @ptrCast(&hostbuf), .port = port, .wake = wake, .tx = pair[0] };
    const udp = if (fd >= 0) try std.Thread.spawn(.{}, Discovery.udp, .{&discover}) else null;
    defer if (udp) |t| {
        signal(wake);
        t.join();
    };
    const mdns = if (fd >= 0) try std.Thread.spawn(.{}, Discovery.mdns, .{&discover}) else null;
    defer if (mdns) |t| {
        signal(wake);
        t.join();
    };
    const usblib = @import("usb_abi");
    var ctx: ?*usblib.libusb_context = null;
    if (!opts.no_usb and usb.pico_usb_init(&ctx) < 0 and opts.usb_only) return error.UsbInit;
    defer if (ctx) |u| usb.pico_usb_exit(u);
    var pending = if (opts.connect) |s| try address(s) else null;
    var scan_at: i64 = 0;
    std.log.info("PICO host {s}, TCP port {d}", .{ hostname, port });
    while (!wait(wake, 0)) {
        var conn: Connection = .{ .wake = wake };
        if (ctx) |u| if (@import("capture.zig").millis() >= scan_at) {
            _ = usb.pico_usb_scan(u, &conn.device, wanted, opened);
            scan_at = @import("capture.zig").millis() + 1000;
        };
        var token: u64 = 0;
        const outbound = if (conn.device == null) pending else null;
        if (outbound) |a| {
            pending = null;
            conn.fd = dialing.dial(&a, &token, wake);
        }
        if (conn.device == null and conn.fd < 0) {
            var polls = [_]c.pollfd{ .{ .fd = wake, .events = c.POLL.IN }, .{ .fd = fd, .events = c.POLL.IN }, .{ .fd = pair[1], .events = c.POLL.IN } };
            if (c.poll(&polls, 3, 250) <= 0 or polls[0].revents != 0) continue;
            if (polls[1].revents != 0) {
                conn.fd = c.accept4(fd, null, null, os.SOCK.CLOEXEC | os.SOCK.NONBLOCK);
                if (conn.fd >= 0) @import("tcp.zig").configure(conn.fd, true, true);
            } else if (polls[2].revents != 0) {
                var a: dialing.Address = undefined;
                if (c.recv(pair[1], std.mem.asBytes(&a), @sizeOf(dialing.Address), 0) == @sizeOf(dialing.Address)) pending = a;
            }
            if (conn.fd < 0) continue;
            token = 0;
        }
        serve(&conn, opts, if (opts.name) |n| std.mem.span(n) else name, id, if (token != 0) outbound else null, &token, fd, if (wayland) &selection else null) catch |e| std.log.warn("session ended: {s}", .{@errorName(e)});
    }
}
