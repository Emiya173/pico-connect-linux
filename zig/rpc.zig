const std = @import("std");
const pb = @import("protobuf.zig");

pub const Kind = enum(u8) { raw = 1, notify = 2, request = 3, response = 4 };

pub const Message = struct {
    kind: Kind,
    command: u32 = 0,
    id: u32 = 0,
    code: i32 = 0,
    body: []const u8,
};

pub fn decode(packet: []const u8) !Message {
    if (packet.len == 0) return error.Empty;
    const kind = std.enums.fromInt(Kind, packet[0] >> 4) orelse return error.UnknownKind;
    var msg: Message = .{ .kind = kind, .body = packet[packet.len..] };
    switch (kind) {
        .raw => msg.body = packet[1..],
        .notify => {
            if (packet.len < 2) return error.Truncated;
            msg.command = std.mem.readInt(u16, packet[0..2], .big) & 0xfff;
            msg.body = packet[2..];
        },
        .request, .response => {
            var reader: pb.Reader = .{ .remaining = packet[1..] };
            while (try reader.next()) |f| {
                switch (f.number) {
                    1, 2 => {
                        if (f.value != .integer) return error.InvalidType;
                        const n: u32 = @truncate(f.value.integer);
                        if (kind == .request and f.number == 1) {
                            msg.command = n;
                        } else if (kind == .response and f.number == 2) {
                            msg.code = @bitCast(n);
                        } else msg.id = n;
                    },
                    3 => {
                        if (f.value != .bytes) return error.InvalidType;
                        msg.body = f.value.bytes;
                    },
                    else => {},
                }
            }
        },
    }
    return msg;
}

pub fn header(out: *std.Io.Writer, kind: Kind, command: u32, id: u32, code: i32, body_len: usize) !void {
    switch (kind) {
        .raw => try out.writeByte(0x10),
        .notify => try out.writeInt(u16, 0x2000 | @as(u16, @intCast(command & 0xfff)), .big),
        .request, .response => {
            try out.writeByte(if (kind == .request) 0x30 else 0x40);
            if (kind == .request) {
                try pb.uint(out, 1, command);
                try pb.uint(out, 2, id);
            } else {
                try pb.uint(out, 1, id);
                try pb.uint(out, 2, @bitCast(@as(i64, code)));
            }
            if (body_len > 0) try pb.bytesHeader(out, 3, body_len);
        },
    }
}

pub const Fields = extern struct { command: u32, id: u32, code: i32, offset: usize, length: usize };
pub fn parsePacket(packet: [*]const u8, len: usize, fields: *Fields) callconv(.c) bool {
    const msg = decode(packet[0..len]) catch return false;
    fields.* = .{ .command = msg.command, .id = msg.id, .code = msg.code, .offset = @intFromPtr(msg.body.ptr) - @intFromPtr(packet), .length = msg.body.len };
    return true;
}

pub fn encodeHeader(dst: *[32]u8, kind: Kind, command: u32, id: u32, code: i32, size: usize) callconv(.c) usize {
    var out = std.Io.Writer.fixed(dst);
    header(&out, kind, command, id, code, size) catch unreachable;
    return out.end;
}

test "negative response codes and reordered/duplicate fields" {
    var buffer: [32]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try header(&out, .response, 0, 27, -1, 0);
    try std.testing.expectEqual(@as(usize, 14), out.end);
    try std.testing.expectEqual(@as(i32, -1), (try decode(out.buffered())).code);
    const req = try decode(&.{ 0x30, 0x1a, 1, 'a', 0x08, 0x65, 0x10, 7, 0x1a, 1, 'b' });
    try std.testing.expectEqualStrings("b", req.body);
    try std.testing.expectEqual(@as(u32, 101), req.command);
    try std.testing.expectEqual(@as(u32, 7), req.id);
}

pub const Clock = extern struct {
    sequence: u32 = 0,
    t1: i64 = 0,
    t2: i64 = 0,
    t3: i64 = 0,
};

pub fn readClock(src: [*]const u8, len: usize, response: bool, clock: *Clock) callconv(.c) bool {
    const m = @import("messages.zig");
    const buf = src[0..len];
    if (response) {
        const msg = m.decode(m.schema.@"ps_rpc.ClockSyncResp", std.heap.c_allocator, buf) catch return false;
        clock.* = .{ .sequence = msg.sequence, .t1 = msg.t1_us, .t2 = msg.t2_us, .t3 = msg.t3_us };
    } else {
        const msg = m.decode(m.schema.@"ps_rpc.ClockSyncReq", std.heap.c_allocator, buf) catch return false;
        clock.* = .{ .sequence = msg.sequence, .t1 = msg.t1_us };
    }
    return true;
}

pub fn writeClock(dest: *[40]u8, clock: *const Clock) callconv(.c) usize {
    const m = @import("messages.zig");
    var writer = std.Io.Writer.fixed(dest);
    const msg: m.schema.@"ps_rpc.ClockSyncResp" = .{ .sequence = clock.sequence, .t1_us = clock.t1, .t2_us = clock.t2, .t3_us = clock.t3 };
    m.encode(&writer, &msg) catch unreachable;
    return writer.end;
}

pub fn clockOffset(reply: *const Clock, sequence: u32, t1: i64, t4: i64, result: *i64) callconv(.c) bool {
    if (reply.sequence != sequence or reply.t1 != t1 or reply.t2 == 0 or reply.t3 < reply.t2 or t4 < t1) return false;
    const offset = @divTrunc((@as(i128, reply.t2) - t1) + (@as(i128, reply.t3) - t4), 2);
    result.* = std.math.cast(i64, offset) orelse return false;
    return true;
}

test "clock sync validates echoed probe and signed microsecond offset" {
    const sample: Clock = .{ .sequence = 4, .t1 = 100, .t2 = -50, .t3 = -30 };
    var buf: [40]u8 = undefined;
    var decoded: Clock = .{};
    try std.testing.expect(readClock(&buf, writeClock(&buf, &sample), true, &decoded));
    try std.testing.expectEqual(sample, decoded);
    var offset: i64 = undefined;
    try std.testing.expect(clockOffset(&decoded, 4, 100, 160, &offset));
    try std.testing.expectEqual(@as(i64, -170), offset);
    try std.testing.expect(!clockOffset(&decoded, 3, 100, 160, &offset));
}
