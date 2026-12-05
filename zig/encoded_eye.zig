//! Driver-side NVENC eye records on vr-encoded.sock, ABI shared with OpenVR.
const std = @import("std");
const c = std.c;
const linux = std.os.linux;
pub const Header = extern struct {
    magic: u32,
    eye: u32,
    index: u32,
    codec: u32,
    width: u32,
    height: u32,
    len: u32,
    flags: u32,
    orientation: [4]f32,
    position: [3]f32,
    gaze: [2]f32,
    pad: u32,
    pose_ns: i64,
    capture_ns: i64,
    start_ms: i64,
    finish_ms: i64,
};
comptime {
    if (@sizeOf(Header) != 104) @compileError("encoded driver header layout mismatch");
}
const Allocate = *const fn (*anyopaque, usize) callconv(.c) ?[*]u8;
const Frame = *const fn (*anyopaque, *const Header) callconv(.c) void;
const State = *const fn (*anyopaque, bool) callconv(.c) void;

fn millis() i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

const Reader = struct {
    fd: c_int = -1,
    header: Header = undefined,
    payload: ?[*]u8 = null,
    used: usize = 0,
    last_eye: [2]i64 = .{ 0, 0 },

    fn close(self: *Reader, ctx: *anyopaque, state: State) void {
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            state(ctx, false);
        }
        self.* = .{};
    }
    fn receive(self: *Reader, codec: u32, ctx: *anyopaque, allocate: Allocate, frame: Frame) bool {
        const bytes = if (self.payload) |ptr| ptr[0..self.header.len] else std.mem.asBytes(&self.header);
        const n = c.recv(self.fd, bytes.ptr + self.used, bytes.len - self.used, 0);
        if (n <= 0) return n < 0 and (c.errno(n) == .AGAIN or c.errno(n) == .INTR);
        self.used += @intCast(n);
        if (self.used < bytes.len) return true;
        self.used = 0;
        if (self.payload != null) {
            self.last_eye[self.header.eye] = millis();
            self.payload = null;
            frame(ctx, &self.header);
        } else {
            const hdr = &self.header;
            if (hdr.magic != 0x50454e43 or hdr.len == 0 or hdr.len > 16 * 1024 * 1024 or
                hdr.eye > 1 or hdr.codec != codec or hdr.width == 0 or hdr.height == 0) return false;
            self.payload = allocate(ctx, hdr.len) orelse return false;
        }
        return true;
    }
};
pub fn serve(listener: c_int, cancel: c_int, codec: u32, ctx: *anyopaque, allocate: Allocate, frame: Frame, state: State) callconv(.c) void {
    var reader: Reader = .{};
    defer reader.close(ctx, state);
    while (true) {
        const remaining = @min(reader.last_eye[0], reader.last_eye[1]) + 2500 - millis();
        if (reader.fd >= 0 and remaining <= 0) reader.close(ctx, state);
        var fds = [_]c.pollfd{ .{ .fd = cancel, .events = c.POLL.IN }, .{ .fd = listener, .events = c.POLL.IN }, .{ .fd = reader.fd, .events = c.POLL.IN } };
        const n = c.poll(&fds, fds.len, if (reader.fd < 0) -1 else @intCast(std.math.clamp(remaining, 0, 2500)));
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return;
        }
        if (fds[0].revents != 0 or fds[1].revents & (c.POLL.ERR | c.POLL.NVAL | c.POLL.HUP) != 0) return;
        if (fds[1].revents & c.POLL.IN != 0) {
            const fd = c.accept4(listener, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
            if (fd >= 0) {
                reader.close(ctx, state);
                reader.fd = fd;
                reader.last_eye = @splat(millis());
                state(ctx, true);
                continue;
            }
        }
        if (fds[2].revents & c.POLL.IN != 0) {
            if (!reader.receive(codec, ctx, allocate, frame)) reader.close(ctx, state);
        } else if (fds[2].revents != 0) reader.close(ctx, state);
    }
}
