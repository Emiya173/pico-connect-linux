// Wire primitives shared by discovery and the PICO multiplexed RPC channels.
const std = @import("std");

pub const Error = error{ Truncated, InvalidVarint, InvalidTag, InvalidType, InvalidGroup };
pub const Value = union(enum) { integer: u64, bytes: []const u8, fixed32: u32, fixed64: u64, group };
pub const Field = struct { number: u29, value: Value };

pub const Reader = struct {
    remaining: []const u8,

    fn take(self: *Reader, count: u64) Error![]const u8 {
        if (count > self.remaining.len) return error.Truncated;
        const slice = self.remaining[0..@intCast(count)];
        self.remaining = self.remaining[slice.len..];
        return slice;
    }

    fn varint(self: *Reader) Error!u64 {
        var value: u64 = 0;
        for (0..10) |index| {
            const byte = (try self.take(1))[0];
            if (index == 9 and byte > 1) return error.InvalidVarint;
            value |= @as(u64, byte & 0x7f) << @intCast(index * 7);
            if (byte < 128) return value;
        }
        return error.InvalidVarint;
    }

    pub fn packedScalar(self: *Reader, wire: u3) Error!Value {
        return switch (wire) {
            0 => .{ .integer = try self.varint() },
            1 => .{ .fixed64 = std.mem.readInt(u64, (try self.take(8))[0..8], .little) },
            5 => .{ .fixed32 = std.mem.readInt(u32, (try self.take(4))[0..4], .little) },
            else => error.InvalidType,
        };
    }

    fn tag(self: *Reader) Error!u32 {
        const key = try self.varint();
        if (key < 8 or key > std.math.maxInt(u32)) return error.InvalidTag;
        return @intCast(key);
    }

    fn readField(self: *Reader, key: u32, depth: usize) Error!Field {
        const number: u29 = @intCast(key >> 3);
        const value: Value = switch (@as(u3, @truncate(key))) {
            0, 1, 5 => try self.packedScalar(@truncate(key)),
            2 => .{ .bytes = try self.take(try self.varint()) },
            3 => group: {
                if (depth >= 64) return error.InvalidGroup;
                while (true) {
                    const inner = try self.tag();
                    if (inner & 7 == 4) {
                        if (inner >> 3 != number) return error.InvalidGroup;
                        break :group .group;
                    }
                    _ = try self.readField(inner, depth + 1);
                }
            },
            else => return error.InvalidType,
        };
        return .{ .number = number, .value = value };
    }

    pub fn next(self: *Reader) Error!?Field {
        if (self.remaining.len == 0) return null;
        return try self.readField(try self.tag(), 0);
    }
};

pub fn varint(out: *std.Io.Writer, value: u64) !void {
    var n = value;
    while (n >= 128) : (n >>= 7) try out.writeByte(@as(u8, @truncate(n)) | 0x80);
    try out.writeByte(@intCast(n));
}

pub fn uint(out: *std.Io.Writer, field: u29, value: u64) !void {
    if (value == 0) return;
    try varint(out, @as(u32, field) << 3);
    try varint(out, value);
}

pub fn bytesHeader(out: *std.Io.Writer, field: u29, size: usize) !void {
    try varint(out, @as(u32, field) << 3 | 2);
    try varint(out, size);
}

pub fn bytes(out: *std.Io.Writer, field: u29, value: []const u8) !void {
    if (value.len == 0) return;
    try bytesHeader(out, field, value.len);
    try out.writeAll(value);
}

test "reader skips a nested unknown group and detects incomplete fields" {
    var input: Reader = .{ .remaining = &.{ 0x33, 0x3b, 8, 1, 0x3c, 0x34, 8, 42 } };
    try std.testing.expect((try input.next()).?.value == .group);
    try std.testing.expectEqual(@as(u64, 42), (try input.next()).?.value.integer);
    input.remaining = &.{ 0x1a, 3, 0 };
    try std.testing.expectError(error.Truncated, input.next());
    input.remaining = &.{ 0x33, 0x3c };
    try std.testing.expectError(error.InvalidGroup, input.next());
}
