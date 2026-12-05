//! Fan out newline-delimited tracking snapshots over local stream sockets.
//! Each subscriber retains its current snapshot until its final byte is sent.
const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const alloc = std.heap.c_allocator;
const View = @import("service.zig").View;
const Subscribe = *const fn (*anyopaque) callconv(.c) ?*anyopaque;
const Read = *const fn (*anyopaque, *View) callconv(.c) bool;
const Release = *const fn (*anyopaque) callconv(.c) void;
const Client = struct {
    fd: c_int,
    subscription: *anyopaque,
    data: []const u8 = "",
    fn close(self: Client, release: Release) void {
        _ = c.close(self.fd);
        release(self.subscription);
    }
    fn pending(self: *Client, read: Read) bool {
        if (self.data.len == 0) {
            var view: View = undefined;
            if (read(self.subscription, &view)) self.data = view.slice();
        }
        return self.data.len > 0;
    }
    fn send(self: *Client) bool {
        const n = c.send(self.fd, self.data.ptr, self.data.len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        if (n < 0) return c.errno(n) == .AGAIN or c.errno(n) == .INTR;
        if (n == 0) return false;
        self.data = self.data[@intCast(n)..];
        return true;
    }
};
fn run(listener: c_int, wake: c_int, ctx: *anyopaque, subscribe: Subscribe, read: Read, release: Release) !void {
    var clients: std.ArrayList(Client) = .empty;
    defer {
        for (clients.items) |client| client.close(release);
        clients.deinit(alloc);
    }
    var fds: std.ArrayList(c.pollfd) = .empty;
    defer fds.deinit(alloc);
    const broken = c.POLL.HUP | c.POLL.ERR | c.POLL.NVAL;
    while (true) {
        fds.clearRetainingCapacity();
        try fds.ensureTotalCapacity(alloc, clients.items.len + 2);
        fds.appendAssumeCapacity(.{ .fd = listener, .events = c.POLL.IN });
        fds.appendAssumeCapacity(.{ .fd = wake, .events = c.POLL.IN });
        for (clients.items) |*client| fds.appendAssumeCapacity(.{ .fd = client.fd, .events = if (client.pending(read)) c.POLL.OUT else 0 });
        const n = c.poll(fds.items.ptr, @intCast(fds.items.len), -1);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return error.PollFailed;
        }
        if ((fds.items[0].revents | fds.items[1].revents) & broken != 0) return;
        if (fds.items[1].revents & c.POLL.IN != 0) {
            var buf: [256]u8 = undefined;
            const r = c.recv(wake, &buf, buf.len, 0);
            if (r == 0 or (r < 0 and c.errno(r) != .INTR and c.errno(r) != .AGAIN)) return;
        }
        var i = clients.items.len;
        while (i > 0) {
            i -= 1;
            const flags = fds.items[2 + i].revents;
            if (flags & broken != 0 or (flags & c.POLL.OUT != 0 and !clients.items[i].send())) {
                clients.swapRemove(i).close(release);
            }
        }
        if (fds.items[0].revents & c.POLL.IN != 0) {
            try clients.ensureUnusedCapacity(alloc, 1);
            const fd = c.accept4(listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
            if (fd >= 0) clients.appendAssumeCapacity(.{ .fd = fd, .subscription = subscribe(ctx) orelse {
                _ = c.close(fd);
                continue;
            } }) else switch (c.errno(fd)) {
                .AGAIN, .INTR, .CONNABORTED => {},
                else => return error.AcceptFailed,
            }
        }
    }
}
pub fn serve(listener: c_int, wake: c_int, ctx: *anyopaque, subscribe: Subscribe, read: Read, release: Release) callconv(.c) bool {
    run(listener, wake, ctx, subscribe, read, release) catch return false;
    return true;
}
