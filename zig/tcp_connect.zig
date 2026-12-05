//! Linux nonblocking dialing and the optional PRC1 preface.
//! The recovery deadline includes connecting, writing the preface, and backoff.
const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const wire = @import("framing.zig");
const tcp = @import("tcp.zig");

pub const Address = extern struct {
    bytes: [16]u8,
    scope: u32,
    flow: u32,
    port: u16,
    ipv6: bool,
};
fn fail(e: linux.E) c_int {
    return -@as(c_int, @backingInt(e));
}
fn now() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}
fn wait(fd: c_int, cancel: c_int, deadline: ?i64) c_int {
    var fds = [_]c.pollfd{ .{ .fd = cancel, .events = c.POLL.IN }, .{ .fd = fd, .events = c.POLL.OUT } };
    while (true) {
        const timeout: c_int = if (deadline) |end| @intCast(std.math.clamp(end - now(), 0, std.math.maxInt(c_int))) else -1;
        if (timeout == 0) return fail(.TIMEDOUT);
        const n = c.poll(&fds, fds.len, timeout);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return fail(c.errno(n));
        }
        if (fds[0].revents != 0) return fail(.CANCELED);
        if (n == 0) return fail(.TIMEDOUT);
        return 0;
    }
}
fn randomToken(out: *u64) c_int {
    const bytes = std.mem.asBytes(out);
    while (true) {
        var n: usize = 0;
        while (n < bytes.len) {
            const rc = linux.getrandom(bytes[n..].ptr, bytes.len - n, 0);
            const e = linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS) return fail(e);
            if (rc == 0) return fail(.IO);
            n += rc;
        }
        if (out.* != 0) return 0;
    }
}
fn attempt(addr: *const Address, hello: *const [17]u8, cancel: c_int, deadline: ?i64) c_int {
    const fd = c.socket(if (addr.ipv6) c.AF.INET6 else c.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (fd < 0) return fail(c.errno(fd));
    var transfer = false;
    defer if (!transfer) {
        _ = c.close(fd);
    };
    const port = std.mem.nativeToBig(u16, addr.port);
    const rc = if (addr.ipv6) blk: {
        const sa: linux.sockaddr.in6 = .{ .addr = addr.bytes, .port = port, .scope_id = addr.scope, .flowinfo = addr.flow };
        break :blk c.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in6));
    } else blk: {
        const sa: linux.sockaddr.in = .{ .addr = @bitCast(addr.bytes[0..4].*), .port = port };
        break :blk c.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in));
    };
    if (rc < 0) {
        const e = c.errno(rc);
        if (e != .INPROGRESS and e != .INTR) return fail(e);
        const ready = wait(fd, cancel, deadline);
        if (ready < 0) return ready;
        var error_code: c_int = 0;
        var size: c.socklen_t = @sizeOf(c_int);
        const opt = c.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&error_code), &size);
        if (opt < 0) return fail(c.errno(opt));
        if (error_code != 0) return -error_code;
    }
    tcp.configure(fd, !addr.ipv6 or std.mem.eql(u8, addr.bytes[0..12], &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255 }), addr.ipv6);
    var sent: usize = 0;
    while (sent < hello.len) {
        const n = c.send(fd, hello[sent..].ptr, hello.len - sent, linux.MSG.NOSIGNAL);
        if (n > 0) {
            sent += @intCast(n);
            continue;
        }
        if (n == 0) return fail(.PIPE);
        const e = c.errno(n);
        if (e == .INTR) continue;
        if (e != .AGAIN) return fail(e);
        const ready = wait(fd, cancel, deadline);
        if (ready < 0) return ready;
    }
    transfer = true;
    return fd;
}
pub fn dial(addr: *const Address, token: *u64, cancel: c_int) callconv(.c) c_int {
    const recover = token.* != 0;
    if (!recover) {
        const status = randomToken(token);
        if (status < 0) return status;
    }
    var hello: [17]u8 = undefined;
    wire.pico_reconnect_hello(&hello, token.*);
    if (!recover) return attempt(addr, &hello, cancel, null);
    const end = now() + 5000;
    while (now() < end) {
        const result = attempt(addr, &hello, cancel, @min(end, now() + 1500));
        if (result >= 0 or result == fail(.CANCELED)) return result;
        const paused = wait(-1, cancel, @min(end, now() + 250));
        if (paused != fail(.TIMEDOUT)) return paused;
    }
    return fail(.TIMEDOUT);
}

pub fn probe(fd: c_int) callconv(.c) c_int {
    var first: u8 = 0;
    while (true) {
        const n = c.recv(fd, @ptrCast(&first), 1, linux.MSG.PEEK | linux.MSG.DONTWAIT);
        if (n > 0) return @intFromBool(first == 0xfe);
        if (n == 0) return fail(.CONNRESET);
        if (c.errno(n) != .INTR) return fail(c.errno(n));
    }
}
pub fn readHello(fd: c_int, buf: *[17]u8, offset: *usize, token: *u64) callconv(.c) c_int {
    while (offset.* < buf.len) {
        const pending = buf[offset.*..];
        const n = c.recv(fd, pending.ptr, pending.len, linux.MSG.DONTWAIT);
        if (n > 0) {
            offset.* += @intCast(n);
            continue;
        }
        if (n == 0) return fail(.CONNRESET);
        if (c.errno(n) != .INTR) return fail(c.errno(n));
    }
    if (!std.mem.eql(u8, buf[0..5], &.{ 0xfe, 0, 0, 0, 12 }) or !wire.pico_reconnect_token(buf[5..].ptr, 12, token)) return fail(.PROTO);
    return 0;
}
