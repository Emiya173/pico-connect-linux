// Local OSCQuery HTTP and UDP listeners share a cancellation-aware poll loop.
// A fragmented request or slow client can occupy one slot without blocking discovery.
const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const change_node = "{\"FULL_PATH\":\"/avatar/change\",\"ACCESS\":2,\"TYPE\":\"s\"}";
const avatar_node = "{\"FULL_PATH\":\"/avatar\",\"ACCESS\":0,\"CONTENTS\":{\"change\":" ++ change_node ++ "}}";
const root_node = "{\"FULL_PATH\":\"/\",\"ACCESS\":0,\"CONTENTS\":{\"avatar\":" ++ avatar_node ++ "}}";

const Sockets = extern struct { http: c_int, udp: c_int, http_port: u16, osc_port: u16 };
fn bindSocket(kind: u32, port: *u16) !c_int {
    const fd = c.socket(c.AF.INET, kind | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (fd < 0) return error.Socket;
    errdefer _ = c.close(fd);
    var addr = c.sockaddr.in{ .addr = std.mem.nativeToBig(u32, 0x7f000001), .port = 0 };
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.bind(fd, @ptrCast(&addr), len) < 0 or c.getsockname(fd, @ptrCast(&addr), &len) < 0) return error.Bind;
    if (kind == linux.SOCK.STREAM and c.listen(fd, 32) < 0) return error.Listen;
    port.* = std.mem.bigToNative(u16, addr.port);
    return fd;
}
pub fn open(out: *Sockets) callconv(.c) bool {
    out.http = bindSocket(linux.SOCK.STREAM, &out.http_port) catch return false;
    out.udp = bindSocket(linux.SOCK.DGRAM, &out.osc_port) catch {
        _ = c.close(out.http);
        return false;
    };
    return true;
}

const Client = struct {
    bytes: [4096]u8 = undefined,
    used: usize = 0,
    sent: usize = 0,
    deadline: i64 = 0,

    fn reply(self: *Client, status: []const u8, body: []const u8) void {
        const response = std.fmt.bufPrint(&self.bytes, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body }) catch unreachable;
        self.used = response.len;
        self.sent = 0;
    }
    fn receive(self: *Client, fd: *c.pollfd, info: []const u8) bool {
        const space = self.bytes[self.used..];
        const n = c.recv(fd.fd, space.ptr, space.len, 0);
        if (n < 0) return retry(n);
        if (n == 0) return false;
        self.used += @intCast(n);
        const bytes = self.bytes[0..self.used];
        if (std.mem.find(u8, bytes, "\r\n\r\n") == null and std.mem.find(u8, bytes, "\n\n") == null) {
            if (self.used < self.bytes.len) return true;
            self.reply("431 Request Header Fields Too Large", "{}");
        } else {
            // Parse the request line before reusing the buffer for the response.
            var line = std.mem.tokenizeAny(u8, bytes[0..std.mem.findScalar(u8, bytes, '\n').?], " \t\r");
            const method = line.next() orelse return false;
            const target = line.next() orelse return false;
            if (!std.mem.eql(u8, method, "GET")) {
                self.reply("405 Method Not Allowed", "{}");
            } else {
                const sep = std.mem.findScalar(u8, target, '?') orelse target.len;
                const path = target[0..sep];
                const body: ?[]const u8 = if (std.mem.find(u8, target[sep..], "HOST_INFO") != null) info else if (std.mem.eql(u8, path, "/")) root_node else if (std.mem.eql(u8, path, "/avatar")) avatar_node else if (std.mem.eql(u8, path, "/avatar/change")) change_node else null;
                if (body) |json| self.reply("200 OK", json) else self.reply("404 Not Found", "{}");
            }
        }
        fd.events = c.POLL.OUT;
        return true;
    }
    fn send(self: *Client, fd: c_int) bool {
        const remaining = self.bytes[self.sent..self.used];
        const n = c.send(fd, remaining.ptr, remaining.len, linux.MSG.NOSIGNAL);
        if (n < 0) return retry(n);
        self.sent += @intCast(n);
        return n != 0 and self.sent < self.used;
    }
};
fn retry(n: isize) bool {
    return switch (c.errno(n)) {
        .AGAIN, .INTR => true,
        else => false,
    };
}
fn millis() i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC, &ts) < 0) return 0;
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1000000);
}
const Notify = *const fn (*anyopaque) callconv(.c) void;
pub fn serve(sock: *const Sockets, cancel: c_int, ctx: *anyopaque, notify: Notify) callconv(.c) void {
    var info_buf: [384]u8 = undefined;
    const info = std.fmt.bufPrint(&info_buf, "{{\"NAME\":\"PICO-Connect-Linux-VRCFT\",\"OSC_IP\":\"127.0.0.1\",\"OSC_PORT\":{d},\"OSC_TRANSPORT\":\"UDP\",\"EXTENSIONS\":{{\"ACCESS\":true,\"CLIPMODE\":false,\"RANGE\":true,\"TYPE\":true,\"VALUE\":true}}}}", .{sock.osc_port}) catch unreachable;
    var clients: [32]Client = @splat(.{});
    var fds: [3 + clients.len]c.pollfd = @splat(.{ .fd = -1, .events = c.POLL.IN });
    fds[0].fd = cancel;
    fds[1].fd = sock.http;
    fds[2].fd = sock.udp;
    defer for (fds[3..]) |p| {
        if (p.fd >= 0) _ = c.close(p.fd);
    };
    while (true) {
        var timeout: c_int = -1;
        const start = millis();
        for (fds[3..], &clients) |p, *client| {
            if (p.fd < 0) continue;
            const remaining: c_int = @intCast(std.math.clamp(client.deadline - start, 0, 5000));
            if (timeout < 0 or remaining < timeout) timeout = remaining;
        }
        const rc = c.poll(&fds, fds.len, timeout);
        if (rc < 0) {
            if (c.errno(rc) == .INTR) continue;
            return;
        }
        if (fds[0].revents != 0) return;
        if (fds[2].revents & c.POLL.IN != 0) {
            var packet: [2048]u8 = undefined;
            const n = c.recv(sock.udp, &packet, packet.len, 0);
            if (n > 0 and std.mem.startsWith(u8, packet[0..@intCast(n)], "/avatar/change\x00")) notify(ctx);
        }
        const now = millis();
        for (fds[3..], &clients) |*p, *client| {
            if (p.fd < 0) continue;
            const keep = now < client.deadline and if (p.revents & c.POLL.IN != 0) client.receive(p, info) else if (p.revents & c.POLL.OUT != 0) client.send(p.fd) else p.revents == 0;
            if (!keep) {
                _ = c.close(p.fd);
                p.fd = -1;
            }
        }
        if (fds[1].revents & c.POLL.IN != 0) {
            const fd = c.accept4(sock.http, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
            if (fd < 0) continue;
            for (fds[3..], &clients) |*p, *client| {
                if (p.fd >= 0) continue;
                p.* = .{ .fd = fd, .events = c.POLL.IN };
                client.* = .{ .deadline = now + 5000 };
                break;
            } else _ = c.close(fd);
        }
    }
}
