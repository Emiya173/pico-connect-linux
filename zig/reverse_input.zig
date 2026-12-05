//! Translate compositor/EIS events into PICO reverse-control input.
const std = @import("std");

pub const State = extern struct {
    movement: [2]f32 = .{ 0, 0 },
    wheel: [2]f32 = .{ 0, 0 },
    // Linux evdev keycodes including KEY_MAX (0x2ff).
    keys: [12]u64 = @splat(0),
    buttons: u8 = 0,
};
pub const Kind = enum(u8) { motion, scroll, discrete, button, key };
const Emit = *const fn (*anyopaque, bool, i32, bool, f32, f32) callconv(.c) void;

fn held(s: *const State, key: u32) bool {
    return s.keys[key / 64] & (@as(u64, 1) << @truncate(key)) != 0;
}

fn buttonCode(button: u32) ?u3 {
    return switch (button) {
        272...274 => @intCast(button - 272),
        275, 278 => 3, // BTN_SIDE, BTN_BACK
        276, 277 => 4, // BTN_EXTRA, BTN_FORWARD
        else => null,
    };
}

fn buttonMask(code: u3) u8 {
    return switch (code) {
        3 => 0b1001000,
        4 => 0b0110000,
        else => @as(u8, 1) << code,
    };
}

pub fn update(s: *State, kind: Kind, code: u32, down: bool, x: f32, y: f32, ctx: *anyopaque, emit: Emit) callconv(.c) bool {
    switch (kind) {
        .button => {
            const pico = buttonCode(code) orelse return false;
            const mask = @as(u8, 1) << @as(u3, @intCast(code - 272));
            const group = buttonMask(pico);
            const was_down = s.buttons & group != 0;
            if (down) s.buttons |= mask else s.buttons &= ~mask;
            const is_down = s.buttons & group != 0;
            if (was_down != is_down) emit(ctx, false, pico, is_down, 0, 0);
        },
        .key => {
            if (code >= s.keys.len * 64) return false;
            if (down and code == 1 and (held(s, 29) or held(s, 97)) and (held(s, 56) or held(s, 100))) return true;
            const word = &s.keys[code / 64];
            const mask = @as(u64, 1) << @truncate(code);
            if (down) word.* |= mask else word.* &= ~mask;
            emit(ctx, true, @intCast(code), down, 0, 0);
        },
        .motion, .scroll, .discrete => {
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return false;
            var delta = [2]f32{ x, y };
            if (kind == .discrete) {
                delta = .{ @round(x / 120), -@round(y / 120) };
            } else {
                const remainder = if (kind == .motion) &s.movement else &s.wheel;
                if (kind == .scroll) delta = .{ x / 15, -y / 15 };
                for (&delta, remainder) |*value, *fraction| {
                    const total = value.* + fraction.*;
                    value.* = @trunc(total);
                    fraction.* = total - value.*;
                }
            }
            if (delta[0] != 0 or delta[1] != 0) emit(ctx, false, if (kind == .motion) 100 else 101, false, delta[0], delta[1]);
        },
    }
    return false;
}

pub fn release(s: *State, ctx: *anyopaque, emit: Emit) callconv(.c) void {
    for (0..5) |code| {
        if (s.buttons & buttonMask(@intCast(code)) != 0) emit(ctx, false, @intCast(code), false, 0, 0);
    }
    for (s.keys, 0..) |bits, i| {
        var remaining = bits;
        while (remaining != 0) {
            emit(ctx, true, @intCast(i * 64 + @ctz(remaining)), false, 0, 0);
            remaining &= remaining - 1;
        }
    }
    s.* = .{};
}

test "subpixel movement, aliased side buttons and emergency release" {
    const Events = struct {
        records: [12]struct { key: bool, code: i32, down: bool, x: f32 } = undefined,
        len: usize = 0,
        fn send(ctx: *anyopaque, key: bool, code: i32, down: bool, x: f32, _: f32) callconv(.c) void {
            const e: *@This() = @ptrCast(@alignCast(ctx));
            e.records[e.len] = .{ .key = key, .code = code, .down = down, .x = x };
            e.len += 1;
        }
    };
    var s = State{};
    var log = Events{};
    for (0..2) |_| _ = update(&s, .motion, 0, false, 0.625, 0, &log, Events.send);
    try std.testing.expectEqual(@as(f32, 1), log.records[0].x);
    _ = update(&s, .button, 275, true, 0, 0, &log, Events.send);
    _ = update(&s, .button, 278, true, 0, 0, &log, Events.send);
    _ = update(&s, .button, 275, false, 0, 0, &log, Events.send);
    try std.testing.expectEqual(@as(usize, 2), log.len);
    _ = update(&s, .key, 97, true, 0, 0, &log, Events.send);
    _ = update(&s, .key, 56, true, 0, 0, &log, Events.send);
    try std.testing.expect(update(&s, .key, 1, true, 0, 0, &log, Events.send));
    release(&s, &log, Events.send);
    try std.testing.expectEqual(@as(usize, 7), log.len);
    try std.testing.expect(!log.records[4].key and log.records[4].code == 3 and !log.records[4].down);
    try std.testing.expect(log.records[5].key and !log.records[5].down and !log.records[6].down);
    release(&s, &log, Events.send);
    try std.testing.expectEqual(@as(usize, 7), log.len);
}
