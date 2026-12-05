// Linux socket policy and a resumable two-slice write for the framed transport.
const std = @import("std");
const linux = std.os.linux;
const c = std.c;
const abi = @import("tcp_abi");

const Snapshot = extern struct { rtt_us: u32, unacked: u32, snd_cwnd: u32, total_retrans: u32 };

pub fn sample(fd: c_int, out: *Snapshot) callconv(.c) bool {
    var info: [abi.PICO_TCP_INFO_LEN]u8 = undefined;
    var len: c.socklen_t = info.len;
    if (c.getsockopt(fd, linux.IPPROTO.TCP, linux.TCP.INFO, &info, &len) != 0 or
        len < abi.PICO_TCP_RETRANS + @sizeOf(u32)) return false;
    const endian = @import("builtin").cpu.arch.endian();
    out.* = .{
        .rtt_us = std.mem.readInt(u32, info[abi.PICO_TCP_RTT..][0..4], endian),
        .unacked = std.mem.readInt(u32, info[abi.PICO_TCP_UNACKED..][0..4], endian),
        .snd_cwnd = std.mem.readInt(u32, info[abi.PICO_TCP_CWND..][0..4], endian),
        .total_retrans = std.mem.readInt(u32, info[abi.PICO_TCP_RETRANS..][0..4], endian),
    };
    return true;
}

pub fn congested(previous_retrans: u32, cur: *const Snapshot) callconv(.c) bool {
    return cur.total_retrans -| previous_retrans >= 8 or
        (cur.rtt_us >= 45_000 and cur.snd_cwnd >= 4 and @as(u64, cur.unacked) * 100 >= @as(u64, cur.snd_cwnd) * 85);
}

fn option(fd: c_int, level: u32, name: u32, value: c_int) void {
    _ = c.setsockopt(fd, @intCast(level), name, @ptrCast(&value), @sizeOf(c_int));
}

pub fn configure(fd: c_int, ipv4: bool, ipv6: bool) callconv(.c) void {
    option(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, 1);
    option(fd, linux.SOL.SOCKET, linux.SO.SNDBUF, 4 * 1024 * 1024);
    option(fd, linux.SOL.SOCKET, linux.SO.RCVBUF, 4 * 1024 * 1024);
    option(fd, linux.SOL.SOCKET, linux.SO.KEEPALIVE, 1);
    option(fd, linux.IPPROTO.TCP, linux.TCP.KEEPIDLE, 5);
    option(fd, linux.IPPROTO.TCP, linux.TCP.KEEPINTVL, 2);
    option(fd, linux.IPPROTO.TCP, linux.TCP.KEEPCNT, 3);
    if (ipv4) option(fd, linux.IPPROTO.IP, linux.IP.TOS, 0x88);
    if (ipv6) option(fd, linux.IPPROTO.IPV6, linux.IPV6.TCLASS, 0x88);
    option(fd, linux.SOL.SOCKET, linux.SO.PRIORITY, 5);
}

// Keep the offset in the caller's future across writable notifications. Only the
// writer owning this socket issues sends, so frames cannot be interleaved.
pub fn sendFrame(fd: c_int, header: *const [5]u8, payload: [*]const u8, len: usize, offset: *usize) callconv(.c) c_int {
    while (offset.* < header.len + len) {
        const head = header[@min(offset.*, header.len)..];
        const body = payload[offset.* -| header.len..len];
        const parts = [2]c.iovec_const{ .{ .base = head.ptr, .len = head.len }, .{ .base = body.ptr, .len = body.len } };
        const active = if (head.len == 0) parts[1..] else parts[0..];
        const msg: c.msghdr_const = .{ .iov = active.ptr, .iovlen = active.len, .name = null, .namelen = 0, .control = null, .controllen = 0, .flags = 0 };
        const n = c.sendmsg(fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        if (n < 0) {
            const err = c.errno(n);
            if (err == .INTR) continue;
            return @backingInt(err);
        }
        if (n == 0) return @backingInt(linux.E.PIPE);
        offset.* += @intCast(n);
    }
    return 0;
}

test "short sends resume exactly at the header or payload offset under backpressure" {
    var pair: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK, 0, &pair));
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    option(pair[0], linux.SOL.SOCKET, linux.SO.SNDBUF, 4096);
    const payload = try std.testing.allocator.alloc(u8, 96 * 1024);
    defer std.testing.allocator.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i / 251 + i);
    const header = [5]u8{ 3, 0, 1, 128, 0 };
    // A previous send wrote two header bytes before the writable notification.
    var offset: usize = 2;
    var received: usize = 2;
    var stalls: usize = 0;
    while (received < header.len + payload.len) {
        const result = sendFrame(pair[0], &header, payload.ptr, payload.len, &offset);
        if (result != 0) {
            try std.testing.expectEqual(@as(c_int, @backingInt(linux.E.AGAIN)), result);
            stalls += 1;
        }
        var bytes: [4096]u8 = undefined;
        const n = c.recv(pair[1], &bytes, bytes.len, 0);
        try std.testing.expect(n > 0);
        for (bytes[0..@intCast(n)]) |byte| {
            const expected = if (received < header.len) header[received] else payload[received - header.len];
            try std.testing.expectEqual(expected, byte);
            received += 1;
        }
    }
    try std.testing.expect(stalls > 0);
    try std.testing.expectEqual(received, offset);
    offset = 0;
    const empty = [5]u8{ 7, 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(c_int, 0), sendFrame(pair[0], &empty, payload.ptr, 0, &offset));
    var bytes: [5]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 5), c.recv(pair[1], &bytes, bytes.len, 0));
    try std.testing.expectEqual(empty, bytes);
}

// The transport owns packet buffers. The queue returns their fixed slot indices
// so enqueue/dequeue never copy or allocate a video payload.
const Queued = extern struct { size: usize, time_ns: u64 };
const Queue = extern struct {
    entries: [8]Queued,
    bytes: usize,
    head: u8,
    count: u8,
    closed: bool,
};
const max_bytes = 16 * 1024 * 1024;
const Purged = extern struct { count: usize, bytes: usize, age_ns: u64 };

pub fn enqueue(q: *Queue, size: usize, now: u64) callconv(.c) i32 {
    if (q.closed or q.count == q.entries.len or size > max_bytes - q.bytes) return -1;
    const slot = (q.head + q.count) % @as(u8, q.entries.len);
    q.entries[slot] = .{ .size = size, .time_ns = now };
    q.bytes += size;
    q.count += 1;
    return slot;
}
pub fn dequeue(q: *Queue, now: u64, age: *u64) callconv(.c) i32 {
    if (q.count == 0) return if (q.closed) -2 else -1;
    const slot = q.head;
    const first = q.entries[slot];
    q.bytes -= first.size;
    q.head = (slot + 1) % @as(u8, q.entries.len);
    q.count -= 1;
    age.* = now -| first.time_ns;
    return slot;
}
pub fn purge(q: *Queue, now: u64, threshold: u64, force: bool, close: bool) callconv(.c) Purged {
    if (close) q.closed = true;
    const empty: Purged = .{ .count = 0, .bytes = 0, .age_ns = 0 };
    if (q.count == 0) return empty;
    const age = now -| q.entries[q.head].time_ns;
    if (!force and !close and age <= threshold) return empty;
    const result: Purged = .{ .count = q.count, .bytes = q.bytes, .age_ns = age };
    q.head = 0;
    q.count = 0;
    q.bytes = 0;
    return result;
}
test "bounded video queue reuses slots, expires strictly after deadline and rejects pushes after close" {
    var q = std.mem.zeroes(Queue);
    var age: u64 = undefined;
    try std.testing.expectEqual(@as(i32, 0), enqueue(&q, max_bytes, 20));
    try std.testing.expectEqual(@as(i32, -1), enqueue(&q, 1, 20));
    try std.testing.expectEqual(@as(usize, 0), purge(&q, 30, 10, false, false).count);
    try std.testing.expectEqual(@as(usize, max_bytes), purge(&q, 31, 10, false, false).bytes);
    for (0..16) |i| {
        try std.testing.expectEqual(@as(i32, @intCast(i % 8)), enqueue(&q, 100, i));
        try std.testing.expectEqual(@as(i32, @intCast(i % 8)), dequeue(&q, i + 5, &age));
        try std.testing.expectEqual(@as(u64, 5), age);
    }
    for (0..8) |i| _ = enqueue(&q, 0, i);
    try std.testing.expectEqual(@as(i32, -1), enqueue(&q, 0, 100));
    try std.testing.expectEqual(@as(usize, 8), purge(&q, 100, 0, false, true).count);
    try std.testing.expectEqual(@as(i32, -2), dequeue(&q, 100, &age));
    try std.testing.expectEqual(@as(i32, -1), enqueue(&q, 1, 100));
}
