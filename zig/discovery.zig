// IPv4 discovery for PICO headsets. All discovery sockets are owned by one poll loop.
const std = @import("std");
const pb = @import("protobuf.zig");
const c = std.c;
const linux = std.os.linux;
const ports = [_]u16{ 61375, 61537, 61735 };
const password = "PicoStreamingServiceDiscoveryBroadcast000";

const Peer = struct { id: []const u8, port: u16 };

fn encode(out: *std.Io.Writer, id: []const u8, port: u16) !void {
    try pb.bytes(out, 1, password);
    try pb.bytes(out, 2, id);
    try pb.uint(out, 3, port);
}

fn decode(data: []const u8, local_id: []const u8) !?Peer {
    var reader: pb.Reader = .{ .remaining = data };
    var key: []const u8 = "";
    var id: []const u8 = "";
    var port: u64 = 0;
    while (try reader.next()) |field| {
        switch (field.number) {
            1, 2 => {
                if (field.value != .bytes or !std.unicode.utf8ValidateSlice(field.value.bytes)) return error.InvalidString;
                if (field.number == 1) key = field.value.bytes else id = field.value.bytes;
            },
            3 => {
                if (field.value != .integer) return error.InvalidType;
                port = field.value.integer;
            },
            else => {},
        }
    }
    if (!std.mem.eql(u8, key, password) or std.mem.eql(u8, local_id, id) or
        std.mem.startsWith(u8, id, "xre_") or port == 0 or port > 65535) return null;
    return .{ .id = id, .port = @intCast(port) };
}

fn bindPort(port: u16) !c_int {
    const fd = c.socket(c.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    const yes: c_int = 1;
    for ([_]u32{ c.SO.REUSEADDR, c.SO.BROADCAST }) |option| {
        if (c.setsockopt(fd, c.SOL.SOCKET, option, &yes, @sizeOf(c_int)) < 0) return error.SocketOptionFailed;
    }
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEPORT, &yes, @sizeOf(c_int));
    const addr: c.sockaddr.in = .{ .addr = 0, .port = std.mem.nativeToBig(u16, port) };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) return error.BindFailed;
    return fd;
}

// Linux libc <ifaddrs.h>; address pointers and the list are borrowed until freeifaddrs.
const IfAddrs = extern struct {
    next: ?*IfAddrs,
    name: ?[*:0]u8,
    flags: c_uint,
    addr: ?*c.sockaddr,
    netmask: ?*c.sockaddr,
    destination: ?*c.sockaddr,
    data: ?*anyopaque,
};
extern "c" fn getifaddrs(out: *?*IfAddrs) c_int;
extern "c" fn freeifaddrs(head: ?*IfAddrs) void;

fn broadcast(fds: []const c.pollfd, payload: []const u8) void {
    var list: ?*IfAddrs = null;
    if (getifaddrs(&list) == 0) {
        defer freeifaddrs(list);
        var current = list;
        while (current) |entry| : (current = entry.next) {
            const flags: linux.IFF = @bitCast(@as(u16, @truncate(entry.flags)));
            const dest = entry.destination orelse continue;
            if (!flags.UP or !flags.BROADCAST or flags.LOOPBACK or dest.family != c.AF.INET) continue;
            const addr: *const c.sockaddr.in = @ptrCast(@alignCast(dest));
            if (addr.addr != 0 and addr.addr != 0xffffffff) sendTo(fds, addr.addr, payload);
        }
    }
    sendTo(fds, 0xffffffff, payload);
}

fn sendTo(fds: []const c.pollfd, network_address: u32, payload: []const u8) void {
    for (fds, ports) |p, port| {
        if (p.fd < 0) continue;
        const addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = network_address };
        _ = c.sendto(p.fd, payload.ptr, payload.len, 0, @ptrCast(&addr), @sizeOf(c.sockaddr.in));
    }
}

fn milliseconds() !i64 {
    var time: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC, &time) < 0) return error.ClockFailed;
    return time.sec * 1000 + @divTrunc(time.nsec, 1000000);
}

const Found = *const fn (*anyopaque, [*]const u8, usize, u32, u16) callconv(.c) void;

fn loop(id: []const u8, port: u16, cancel: c_int, ctx: *anyopaque, found: Found) !void {
    var packet: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&packet);
    try encode(&writer, id, port);
    var fds: [ports.len + 1]c.pollfd = undefined;
    fds[0] = .{ .fd = cancel, .events = c.POLL.IN };
    var active: usize = 0;
    for (ports, fds[1..]) |p, *pollfd| {
        const fd = bindPort(p) catch -1;
        if (fd >= 0) active += 1;
        pollfd.* = .{ .fd = fd, .events = c.POLL.IN };
    }
    defer for (fds[1..]) |p| {
        if (p.fd >= 0) _ = c.close(p.fd);
    };
    if (active == 0) return error.NoAvailablePorts;
    var next: i64 = 0;
    while (true) {
        const now = try milliseconds();
        if (now >= next) {
            broadcast(fds[1..], writer.buffered());
            next = now + 2000;
        }
        const n = c.poll(&fds, fds.len, @intCast(next - now));
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return error.PollFailed;
        }
        if (fds[0].revents != 0) return;
        for (fds[1..]) |p| {
            if (p.revents & c.POLL.IN == 0) continue;
            var buf: [4096]u8 = undefined;
            var src: c.sockaddr.in = undefined;
            var len: c.socklen_t = @sizeOf(c.sockaddr.in);
            const size = c.recvfrom(p.fd, &buf, buf.len, linux.MSG.TRUNC, @ptrCast(&src), &len);
            if (size <= 0 or size > buf.len) continue;
            if ((decode(buf[0..@intCast(size)], id) catch null)) |peer| {
                found(ctx, peer.id.ptr, peer.id.len, std.mem.bigToNative(u32, src.addr), peer.port);
            }
        }
    }
}

pub fn run(id: [*]const u8, len: usize, port: u16, cancel: c_int, ctx: *anyopaque, found: Found) callconv(.c) bool {
    loop(id[0..len], port, cancel, ctx, found) catch return false;
    return true;
}

test "headset discovery accepts the advertised service port and ignores host echoes" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try encode(&out, "headset", 56137);
    const peer = (try decode(out.buffered(), "xre_host")).?;
    try std.testing.expectEqual(@as(u16, 56137), peer.port);
    try std.testing.expectEqualStrings("headset", peer.id);
    try std.testing.expect((try decode(out.buffered(), "headset")) == null);
    out.end = 0;
    try encode(&out, "xre_neighbor", 1);
    try std.testing.expect((try decode(out.buffered(), "xre_host")) == null);
}
