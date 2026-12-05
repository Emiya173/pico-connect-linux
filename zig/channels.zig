//! The session owns 240 dynamic receive channels. Select a whole stream group
//! before publishing any assignment, including when the cursor wraps to 1.
const std = @import("std");
const Table = extern struct { roles: [256]u8, next: u8 };

pub fn reserve(table: *Table, roles: [*]const u8, count: usize, ids: [*]u8) callconv(.c) bool {
    if (count > 240) return false;
    var cursor = table.next;
    var found: usize = 0;
    for (0..240) |_| {
        if (found == count) break;
        const ch = cursor;
        cursor = if (cursor == 240) 1 else cursor + 1;
        if (table.roles[ch] != 0) continue;
        ids[found] = ch;
        found += 1;
    }
    if (found != count) return false;
    for (ids[0..count], roles[0..count]) |ch, role| table.roles[ch] = role;
    table.next = cursor;
    return true;
}

test "failed pair reservation leaves the remaining slot and cursor intact" {
    var table = Table{ .roles = @splat(1), .next = 240 };
    table.roles[240] = 0;
    var pair: [2]u8 = undefined;
    try std.testing.expect(!reserve(&table, &.{ 2, 3 }, 2, &pair));
    try std.testing.expectEqual(@as(u8, 0), table.roles[240]);
    try std.testing.expectEqual(@as(u8, 240), table.next);
    table.roles[1] = 0;
    try std.testing.expect(reserve(&table, &.{ 2, 3 }, 2, &pair));
    try std.testing.expectEqual([2]u8{ 240, 1 }, pair);
    try std.testing.expectEqual(@as(u8, 3), table.roles[1]);
}
