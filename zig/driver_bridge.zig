//! One active SteamVR driver owns the tracking and haptic connection.
//! Partial records stay with their socket. Pose notifications coalesce under backpressure.
const std = @import("std");
const c = std.c;
const linux = std.os.linux;
pub const Haptic = extern struct { magic: u32, side: u32, amplitude: f32, duration: f32, frequency: f32 };
const Tracking = [1896]u8;
const Snapshot = *const fn (*anyopaque, *align(8) Tracking) callconv(.c) void;
const Vibrate = *const fn (*anyopaque, *const Haptic) callconv(.c) void;
const Notify = *const fn (*anyopaque, bool) callconv(.c) void;
const broken = c.POLL.HUP | c.POLL.ERR | c.POLL.NVAL;

fn retry(n: isize) bool {
    return switch (c.errno(n)) {
        .INTR, .AGAIN => true,
        else => false,
    };
}

fn nowMs() i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC, &ts) < 0) return 0;
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

const Client = struct {
    fd: c_int = -1,
    haptic: Haptic = undefined,
    received: usize = 0,
    packet: Tracking align(8) = undefined,
    sent: usize = 1896,
    dirty: bool = true,
    deadline: i64 = 0,

    fn close(self: *Client) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.* = .{};
    }

    fn receive(self: *Client, ctx: *anyopaque, vibrate: Vibrate) bool {
        const rest = std.mem.asBytes(&self.haptic)[self.received..];
        const n = c.recv(self.fd, rest.ptr, rest.len, 0);
        if (n <= 0) return n < 0 and retry(n);
        self.received += @intCast(n);
        if (self.received == @sizeOf(Haptic)) {
            self.received = 0;
            if (self.haptic.magic == 0x5049434f) vibrate(ctx, &self.haptic);
        }
        return true;
    }

    fn transmit(self: *Client, ctx: *anyopaque, snapshot: Snapshot) bool {
        if (self.sent == self.packet.len) {
            snapshot(ctx, &self.packet);
            self.dirty = false;
            self.sent = 0;
        }
        const rest = self.packet[self.sent..];
        const n = c.send(self.fd, rest.ptr, rest.len, linux.MSG.NOSIGNAL);
        if (n <= 0) return n < 0 and retry(n);
        self.sent += @intCast(n);
        if (self.sent == self.packet.len) self.deadline = nowMs() + 50;
        return true;
    }
};

pub fn serve(listener: c_int, wake: c_int, ctx: *anyopaque, snapshot: Snapshot, vibrate: Vibrate, state: Notify) callconv(.c) void {
    var client: Client = .{};
    defer if (client.fd >= 0) {
        client.close();
        state(ctx, false);
    };
    while (true) {
        const delay = client.deadline - nowMs();
        if (delay <= 0) client.dirty = true;
        const pending = client.sent < client.packet.len or client.dirty;
        const timeout: c_int = if (client.fd < 0 or pending) -1 else @intCast(std.math.clamp(delay, 0, 50));
        var fds = [_]c.pollfd{
            .{ .fd = wake, .events = c.POLL.IN },
            .{ .fd = listener, .events = c.POLL.IN },
            .{ .fd = client.fd, .events = if (pending) c.POLL.IN | c.POLL.OUT else c.POLL.IN },
        };
        const n = c.poll(&fds, fds.len, timeout);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return;
        }
        if (fds[0].revents & broken != 0 or fds[1].revents & broken != 0) return;
        if (fds[0].revents & c.POLL.IN != 0) {
            var buffer: [512]u8 = undefined;
            const count = c.recv(wake, &buffer, buffer.len, 0);
            if (count == 0 or (count < 0 and !retry(count))) return;
            client.dirty = true;
        }
        if (fds[1].revents & c.POLL.IN != 0) {
            const fd = c.accept4(listener, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
            if (fd >= 0) {
                const replacing = client.fd >= 0;
                client.close();
                client.fd = fd;
                if (!replacing) state(ctx, true);
                continue;
            }
            if (!retry(fd)) return;
        }
        const events = fds[2].revents;
        if (events == 0) continue;
        const read_ok = events & c.POLL.IN == 0 or client.receive(ctx, vibrate);
        const write_ok = events & c.POLL.OUT == 0 or client.transmit(ctx, snapshot);
        if (!read_ok or !write_ok or events & broken != 0) {
            client.close();
            state(ctx, false);
        }
    }
}
