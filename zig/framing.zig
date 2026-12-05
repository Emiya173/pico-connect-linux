//! PICO transport frame and PRC1 handshake wire format.
const std = @import("std");

pub const max_packet_size = 32 * 1024 * 1024;

pub fn pico_frame_header(out: *[5]u8, channel: u8, length: usize) callconv(.c) bool {
    if (length > max_packet_size) return false;
    out[0] = channel;
    std.mem.writeInt(u32, out[1..5], @intCast(length), .big);
    return true;
}

pub fn pico_read_frame_header(header: *const [5]u8, length: *u32) callconv(.c) bool {
    length.* = std.mem.readInt(u32, header[1..5], .big);
    return length.* <= max_packet_size;
}

pub fn pico_reconnect_hello(out: *[17]u8, token: u64) callconv(.c) void {
    _ = pico_frame_header(out[0..5], 0xfe, 12);
    out[5..9].* = "PRC1".*;
    std.mem.writeInt(u64, out[9..17], token, .big);
}

pub fn pico_reconnect_token(data: [*]const u8, len: usize, token: *u64) callconv(.c) bool {
    if (len != 12 or !std.mem.eql(u8, data[0..4], "PRC1")) return false;
    token.* = std.mem.readInt(u64, data[4..12], .big);
    return true;
}

test "wire limit and reconnect byte order" {
    var buf: [17]u8 = undefined;
    try std.testing.expect(!pico_frame_header(buf[0..5], 0, max_packet_size + 1));
    pico_reconnect_hello(&buf, 0x0102030405060708);
    try std.testing.expectEqualSlices(u8, "\xfe\x00\x00\x00\x0cPRC1\x01\x02\x03\x04\x05\x06\x07\x08", &buf);
}

pub fn nextFrame(bytes: [*]const u8, available: usize, len: *u32) callconv(.c) i32 {
    if (available < 5) return 0;
    if (!pico_read_frame_header(bytes[0..5], len)) return -1;
    return @intFromBool(available - 5 >= len.*);
}
