const std = @import("std");
const messages = @import("messages.zig");

fn roundTrip(comptime T: type, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try messages.decode(T, arena.allocator(), expected);
    try std.testing.expectEqual(expected.len, try messages.encodedSize(&value));
    const buffer = try arena.allocator().alloc(u8, expected.len);
    var writer = std.Io.Writer.fixed(buffer);
    try messages.encode(&writer, &value);
    try std.testing.expectEqualSlices(u8, expected, writer.buffered());
}

test "all message types round trip independent protoc fixtures byte for byte" {
    @setEvalBranchQuota(500000);
    inline for (@import("golden").cases) |fixture| {
        roundTrip(fixture[0], fixture[1]) catch |err| {
            std.debug.print("fixture {s}\n", .{@typeName(fixture[0])});
            return err;
        };
    }
}
