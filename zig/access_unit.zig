const std = @import("std");
const max_frame = 32 * 1024 * 1024;

pub const State = extern struct {
    scan: usize = 0,
    has_vcl: bool = false,
    aligned: bool = false,
    ivf_header: bool = false,
};

// For a complete frame, skip + size bytes are consumed. With size zero only
// the indicated prefix is discarded. With both zero the caller appends data.
pub const Span = extern struct { skip: usize = 0, size: usize = 0 };

fn ivf(state: *State, data: []const u8) Span {
    if (!state.ivf_header) {
        if (data.len < 4) return .{};
        if (std.mem.eql(u8, data[0..4], "DKIF")) {
            if (data.len < 32) return .{};
            const n = @max(32, std.mem.readInt(u16, data[6..8], .little));
            if (data.len < n) return .{};
            state.ivf_header = true;
            return .{ .skip = n };
        }
        state.ivf_header = true;
    }
    if (data.len < 12) return .{};
    const len = std.mem.readInt(u32, data[0..4], .little);
    if (len > max_frame) {
        state.* = .{};
        return .{ .skip = data.len };
    }
    if (data.len - 12 < len) return .{};
    return .{ .skip = 12, .size = len };
}

const Prefix = struct { pos: usize, size: usize };
fn startCode(data: []const u8, from: usize) ?Prefix {
    var i = from;
    while (i + 3 <= data.len) : (i += 1) {
        if (data[i] != 0 or data[i + 1] != 0) continue;
        if (data[i + 2] == 1) return .{ .pos = i, .size = 3 };
        if (data[i + 2] == 0 and i + 3 < data.len and data[i + 3] == 1) return .{ .pos = i, .size = 4 };
    }
    return null;
}

fn annexB(state: *State, hevc: bool, data: []const u8) Span {
    const min_header: usize = if (hevc) 3 else 2;
    while (startCode(data, state.scan)) |sc| {
        if (!state.aligned and sc.pos != 0) {
            state.scan = 0;
            return .{ .skip = sc.pos };
        }
        state.aligned = true;
        const offset = sc.pos + sc.size;
        if (data.len - offset < min_header) {
            state.scan = sc.pos;
            return .{};
        }
        const nal = data[offset..];
        const kind: u8 = if (hevc) (nal[0] >> 1) & 63 else nal[0] & 31;
        const vcl = if (hevc) kind <= 31 else kind >= 1 and kind <= 5;
        const begins = if (vcl) nal[min_header - 1] & 0x80 != 0 else if (hevc) kind >= 32 and kind <= 35 else kind >= 7 and kind <= 9;
        if (state.has_vcl and begins) {
            state.* = .{};
            return .{ .size = sc.pos };
        }
        state.has_vcl = state.has_vcl or vcl;
        state.scan = offset;
    }
    if (!state.aligned or data.len > max_frame) {
        state.* = .{};
        return .{ .skip = data.len -| 3 };
    }
    // Retain three undecided bytes for a prefix split across two pipe reads.
    state.scan = @max(state.scan, data.len -| 3);
    return .{};
}

pub fn next(state: *State, codec: u8, ptr: [*]const u8, len: usize, result: *Span) callconv(.c) void {
    const data = ptr[0..len];
    result.* = if (codec == 3) ivf(state, data) else annexB(state, codec == 2, data);
}

test "Annex B across single-byte reads keeps two HEVC slices in the same frame" {
    const data = [_]u8{ 0, 0, 0, 1, 0x40, 1, 2, 0, 0, 1, 0x26, 1, 0x80, 0, 0, 1, 0x26, 1, 0x20, 0, 0, 0, 1, 2, 1, 0x80 };
    var state: State = .{};
    for (0..data.len) |n| {
        const span = annexB(&state, true, data[0..n]);
        try std.testing.expectEqual(Span{}, span);
    }
    try std.testing.expectEqual(@as(usize, 19), annexB(&state, true, &data).size);
}

test "IVF consumes extended header and tolerates zero-length frames" {
    var data: [68]u8 = @splat(0);
    data[0..4].* = "DKIF".*;
    std.mem.writeInt(u16, data[6..8], 40, .little);
    std.mem.writeInt(u32, data[52..56], 4, .little);
    var state: State = .{};
    try std.testing.expectEqual(Span{}, ivf(&state, data[0..39]));
    try std.testing.expectEqual(Span{ .skip = 40 }, ivf(&state, &data));
    try std.testing.expectEqual(Span{ .skip = 12 }, ivf(&state, data[40..]));
    try std.testing.expectEqual(Span{ .skip = 12, .size = 4 }, ivf(&state, data[52..]));
}
