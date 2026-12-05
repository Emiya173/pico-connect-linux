// OSC strings and type tags include a terminating NUL and four-byte padding.
// Values and packet lengths use network byte order.
const std = @import("std");

const Text = extern struct {
    ptr: [*]const u8,
    len: usize,
    fn slice(self: Text) []const u8 {
        return self.ptr[0..self.len];
    }
};
const Kind = enum(u8) { float, true_value, false_value, angles };
const Entry = extern struct {
    prefix: Text,
    address: Text,
    kind: Kind,
    values: [4]f32,

    fn args(self: Entry) usize {
        return switch (self.kind) {
            .float => 1,
            .angles => 4,
            .true_value, .false_value => 0,
        };
    }

    fn size(self: Entry) usize {
        const addr_size = std.mem.alignForward(usize, self.prefix.len + self.address.len + 1, 4);
        return addr_size + (if (self.kind == .angles) @as(usize, 8) else 4) + 4 * self.args();
    }

    fn write(self: Entry, out: []u8) void {
        const prefix = self.prefix.slice();
        const addr = self.address.slice();
        const end = prefix.len + addr.len;
        const tag_start = std.mem.alignForward(usize, end + 1, 4);
        @memcpy(out[0..prefix.len], prefix);
        @memcpy(out[prefix.len..end], addr);
        @memset(out[end..tag_start], 0);
        const tag: []const u8 = switch (self.kind) {
            .float => ",f\x00\x00",
            .true_value => ",T\x00\x00",
            .false_value => ",F\x00\x00",
            .angles => ",ffff\x00\x00\x00",
        };
        @memcpy(out[tag_start..][0..tag.len], tag);
        const data = out[tag_start + tag.len ..];
        for (self.values[0..self.args()], 0..) |v, i| std.mem.writeInt(u32, data[i * 4 ..][0..4], @bitCast(v), .big);
    }
};

const bundle_header = "#bundle\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x01";
const packet_limit = 1150;
const Reserve = *const fn (*anyopaque, usize) callconv(.c) [*]u8;

pub fn message(entry: *const Entry, ctx: *anyopaque, reserve: Reserve) callconv(.c) void {
    const n = entry.size();
    entry.write(reserve(ctx, n)[0..n]);
}

fn emit(entries: []const Entry, size: usize, ctx: *anyopaque, reserve: Reserve) void {
    const buf = reserve(ctx, size)[0..size];
    @memcpy(buf[0..bundle_header.len], bundle_header);
    var offset: usize = bundle_header.len;
    for (entries) |e| {
        const n = e.size();
        std.mem.writeInt(u32, buf[offset..][0..4], @intCast(n), .big);
        e.write(buf[offset + 4 ..][0..n]);
        offset += 4 + n;
    }
}

pub fn externalFace(face: [*]const f32, count: usize, lips: [*]const f32, lip_count: usize, out: *[288]u8) callconv(.c) void {
    inline for (.{ face[0..count], lips[0..lip_count] }, .{ out[0..208], out[208..288] }) |input, dst| {
        @memset(dst, 0);
        for (input[0..@min(input.len, dst.len / 4)], 0..) |raw, i| {
            const v: f32 = if (std.math.isFinite(raw)) std.math.clamp(raw, 0, 1) else 0;
            std.mem.writeInt(u32, dst[i * 4 ..][0..4], @bitCast(v), .little);
        }
    }
}

// Compiled avatar addresses and history slots are reused until OSCQuery
// supplies a new avatar generation. A complete UDP packet fits on the stack.
const Parameter = enum(u8) { float, status, negative, bit, angles };
pub const Binding = extern struct {
    start: usize,
    len: usize,
    slot: usize,
    bit_count: usize,
    shift: u32,
    value: f32,
    kind: Parameter,
    signed: bool,
    present: bool,
};
pub const Previous = extern struct { value: f32 = 0, valid: bool = false };
const PendingBundle = struct {
    buf: [packet_limit]u8 = undefined,
    size: usize = bundle_header.len,
    ctx: *anyopaque,
    reserve: Reserve,
    fn flush(self: *@This()) void {
        if (self.size == bundle_header.len) return;
        const dst = self.reserve(self.ctx, self.size)[0..self.size];
        @memcpy(dst[0..bundle_header.len], bundle_header);
        @memcpy(dst[bundle_header.len..], self.buf[bundle_header.len..self.size]);
        self.size = bundle_header.len;
    }
    fn add(self: *@This(), entry: Entry) void {
        const n = entry.size();
        if (self.size + 4 + n > packet_limit) self.flush();
        if (bundle_header.len + 4 + n > packet_limit) {
            emit(&.{entry}, bundle_header.len + 4 + n, self.ctx, self.reserve);
            return;
        }
        std.mem.writeInt(u32, self.buf[self.size..][0..4], @intCast(n), .big);
        entry.write(self.buf[self.size + 4 ..][0..n]);
        self.size += 4 + n;
    }
};
pub fn avatarFrame(paths: [*]const u8, params: [*]const Binding, count: usize, history: [*]Previous, angles: *const [4]f32, force: bool, ctx: *anyopaque, reserve: Reserve) callconv(.c) void {
    var bundle: PendingBundle = .{ .ctx = ctx, .reserve = reserve };
    for (params[0..count]) |p| {
        if (!p.present) continue;
        var e: Entry = .{
            .prefix = .{ .ptr = "", .len = 0 },
            .address = .{ .ptr = paths + p.start, .len = p.len },
            .kind = .float,
            .values = .{ p.value, 0, 0, 0 },
        };
        if (p.kind == .angles) {
            e.kind = .angles;
            e.values = angles.*;
        } else {
            const previous = &history[p.slot];
            const val = switch (p.kind) {
                .float => p.value,
                .status, .negative, .bit => blk: {
                    const on = switch (p.kind) {
                        .status => p.value != 0,
                        .negative => p.value < 0,
                        .bit => @import("expressions.zig").binaryBit(p.value, p.signed, p.bit_count, p.shift),
                        else => unreachable,
                    };
                    e.kind = if (on) .true_value else .false_value;
                    break :blk @as(f32, @floatFromInt(@intFromBool(on)));
                },
                .angles => unreachable,
            };
            if (!force and previous.valid and !(@abs(previous.value - val) > 0.0001)) continue;
            previous.* = .{ .value = val, .valid = true };
        }
        bundle.add(e);
    }
    bundle.flush();
}
