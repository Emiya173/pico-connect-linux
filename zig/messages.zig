// Typed proto3 codec. Strings and byte fields borrow the input. Callers use a
// message-scoped arena for repeated fields and present nested messages.
const std = @import("std");
const pb = @import("protobuf.zig");
pub const schema = @import("pico_schema");
const Allocator = std.mem.Allocator;
const Kind = schema.Kind;
const Field = schema.Field;

pub fn fieldNumber(comptime T: type, comptime name: []const u8) u29 {
    inline for (T.fields) |f| {
        if (comptime std.mem.eql(u8, f.name, name)) return f.number;
    }
    @compileError("unknown field " ++ @typeName(T) ++ "." ++ name);
}

fn wireType(comptime kind: Kind) u3 {
    return switch (kind) {
        .float => 5,
        .double => 1,
        .string, .bytes, .message => 2,
        else => 0,
    };
}

fn scalar(comptime T: type, comptime kind: Kind, value: pb.Value) !T {
    switch (kind) {
        .string, .bytes => {
            if (value != .bytes) return error.InvalidType;
            if (kind == .string and !std.unicode.utf8ValidateSlice(value.bytes)) return error.InvalidUtf8;
            return value.bytes;
        },
        .float => return if (value == .fixed32) @bitCast(value.fixed32) else error.InvalidType,
        .double => return if (value == .fixed64) @bitCast(value.fixed64) else error.InvalidType,
        .message => unreachable,
        else => {
            if (value != .integer) return error.InvalidType;
            const v = value.integer;
            return switch (kind) {
                .bool => v != 0,
                .@"enum" => @fromBackingInt(@intCast(@as(i32, @bitCast(@as(u32, @truncate(v)))))),
                .int32 => @bitCast(@as(u32, @truncate(v))),
                .int64 => @bitCast(v),
                .uint32, .uint64 => @truncate(v),
                else => unreachable,
            };
        },
    }
}

const DecodeError = pb.Error || Allocator.Error || error{ InvalidUtf8, TooDeep };

fn merge(allocator: Allocator, msg: anytype, data: []const u8, depth: u8) DecodeError!void {
    if (depth > 64) return error.TooDeep;
    var reader: pb.Reader = .{ .remaining = data };
    while (try reader.next()) |wire| try mergeField(allocator, msg, wire, depth);
}

// Streaming consumers can fold selected repeated fields into bounded storage
// and use the same typed decoding rules for the remaining fields.
pub fn mergeField(allocator: Allocator, msg: anytype, wire: pb.Field, depth: u8) DecodeError!void {
    const T = @TypeOf(msg.*);
    inline for (T.fields) |f| {
        if (wire.number == f.number) {
            const dst = &@field(msg, f.name);
            if (comptime f.group != null) {
                inline for (T.fields) |other| {
                    if (comptime other.group == f.group and other.number != f.number) @field(msg, other.name) = null;
                }
            }
            if (comptime f.repeated) {
                const E = @typeInfo(@TypeOf(dst.items)).pointer.child;
                if (comptime f.kind == .message) {
                    if (wire.value != .bytes) return error.InvalidType;
                    var sub: E = .{};
                    try merge(allocator, &sub, wire.value.bytes, depth + 1);
                    try dst.append(allocator, sub);
                } else if (wire.value == .bytes and comptime wireType(f.kind) != 2) {
                    var packed_fields: pb.Reader = .{ .remaining = wire.value.bytes };
                    while (packed_fields.remaining.len != 0) {
                        try dst.append(allocator, try scalar(E, f.kind, try packed_fields.packedScalar(wireType(f.kind))));
                    }
                } else try dst.append(allocator, try scalar(E, f.kind, wire.value));
            } else if (comptime f.kind == .message) {
                if (wire.value != .bytes) return error.InvalidType;
                if (dst.* == null) {
                    const E = @typeInfo(@typeInfo(@TypeOf(dst.*)).optional.child).pointer.child;
                    dst.* = try allocator.create(E);
                    dst.*.?.* = .{};
                }
                try merge(allocator, dst.*.?, wire.value.bytes, depth + 1);
            } else {
                const E = if (f.optional) @typeInfo(@TypeOf(dst.*)).optional.child else @TypeOf(dst.*);
                dst.* = try scalar(E, f.kind, wire.value);
            }
            break;
        }
    }
}

pub fn decode(comptime T: type, arena: Allocator, data: []const u8) DecodeError!T {
    var out: T = .{};
    try merge(arena, &out, data, 0);
    return out;
}

fn integer(comptime kind: Kind, value: anytype) u64 {
    return switch (kind) {
        .int32, .int64 => @bitCast(@as(i64, value)),
        .uint32, .uint64 => value,
        .@"enum" => @bitCast(@as(i64, @backingInt(value))),
        .bool => @intFromBool(value),
        else => unreachable,
    };
}

fn nonDefault(comptime kind: Kind, value: anytype) bool {
    return switch (kind) {
        .bytes, .string => value.len != 0,
        .float, .double => value != 0,
        else => integer(kind, value) != 0,
    };
}

const EncodeError = std.Io.Writer.Error || error{ TooDeep, ConflictingOneof };
const Writer = std.Io.Writer;

// A null writer computes lengths without emitting. Length-delimited messages
// are measured once at each enclosing level, including when encoding to a fixed buffer.
fn intSize(n: u64) usize {
    return @max(1, (@as(usize, 64) - @clz(n) + 6) / 7);
}
fn putInt(out: ?*Writer, n: u64) EncodeError!usize {
    if (out) |w| try pb.varint(w, n);
    return intSize(n);
}
fn payload(out: ?*Writer, comptime kind: Kind, value: anytype, depth: u8) EncodeError!usize {
    switch (kind) {
        .bytes, .string => {
            const n = try putInt(out, value.len);
            if (out) |w| try w.writeAll(value);
            return n + value.len;
        },
        .message => {
            const size = try message(null, value, depth + 1);
            const prefix = try putInt(out, size);
            if (out != null) _ = try message(out, value, depth + 1);
            return prefix + size;
        },
        .float, .double => {
            const Bits = if (kind == .float) u32 else u64;
            if (out) |w| try w.writeInt(Bits, @bitCast(value), .little);
            return @sizeOf(Bits);
        },
        else => return putInt(out, integer(kind, value)),
    }
}
fn key(comptime f: Field, wire: u3) u32 {
    return @as(u32, f.number) << 3 | wire;
}
fn message(out: ?*Writer, value: anytype, depth: u8) EncodeError!usize {
    if (depth > 64) return error.TooDeep;
    const T = @TypeOf(value.*);
    var size: usize = 0;
    inline for (T.fields, 0..) |f, index| {
        const field = @field(value, f.name);
        if (comptime f.repeated) {
            if (comptime f.is_packed) {
                if (field.items.len > 0) {
                    var len: usize = 0;
                    for (field.items) |item| len += try payload(null, f.kind, item, depth);
                    size += try putInt(out, key(f, 2));
                    size += try putInt(out, len);
                    size += len;
                    if (out != null) for (field.items) |item| {
                        _ = try payload(out, f.kind, item, depth);
                    };
                }
            } else {
                for (field.items) |*item| {
                    size += try putInt(out, key(f, wireType(f.kind)));
                    size += try payload(out, f.kind, if (f.kind == .message) item else item.*, depth);
                }
            }
        } else if (comptime f.optional) {
            if (field) |item| {
                if (comptime f.group != null) {
                    inline for (T.fields[0..index]) |earlier| {
                        if (comptime earlier.group == f.group) {
                            if (@field(value, earlier.name) != null) return error.ConflictingOneof;
                        }
                    }
                }
                size += try putInt(out, key(f, wireType(f.kind)));
                size += try payload(out, f.kind, item, depth);
            }
        } else if (nonDefault(f.kind, field)) {
            size += try putInt(out, key(f, wireType(f.kind)));
            size += try payload(out, f.kind, field, depth);
        }
    }
    return size;
}

pub fn encodedSize(value: anytype) EncodeError!usize {
    return message(null, value, 0);
}

pub fn encode(out: *Writer, value: anytype) EncodeError!void {
    _ = try message(out, value, 0);
}

test "packed and unpacked tracking weights, optional zero, and duplicate nested messages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const weights = try decode(schema.@"ps_rpc.FacialSimulationDataEvent", arena.allocator(), &.{
        0x22, 4, 0, 0, 0x80, 0x3f, 0x25, 0, 0, 0, 0x40,
    });
    try std.testing.expectEqualSlices(f32, &.{ 1, 2 }, weights.face_expression_weight.items);
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try encode(&w, &weights);
    try std.testing.expectEqualSlices(u8, &.{ 0x22, 8, 0, 0, 0x80, 0x3f, 0, 0, 0, 0x40 }, w.buffered());
    try std.testing.expectEqual(w.end, try encodedSize(&weights));
    const connect = try decode(schema.@"ps_rpc.ConnectPeerServiceReq", arena.allocator(), &.{ 0x0a, 3, 0x0a, 1, 'a', 0x0a, 3, 0x12, 1, 'b' });
    try std.testing.expectEqualStrings("a", connect.device_info.?.device_id);
    try std.testing.expectEqualStrings("b", connect.device_info.?.device_name);
    const image = schema.@"ps_rpc.GraphicsImage"{ .d3d11_texture = 0 };
    w.end = 0;
    try encode(&w, &image);
    try std.testing.expect(w.end > 0);
    const second = schema.@"ps_rpc.GraphicsImage"{ .d3d11_shared_handle = -2 };
    try encode(&w, &second);
    const merged = try decode(@TypeOf(image), arena.allocator(), w.buffered());
    try std.testing.expect(merged.d3d11_texture == null);
    try std.testing.expectEqual(second.d3d11_shared_handle, merged.d3d11_shared_handle);
}
