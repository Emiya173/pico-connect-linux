// Decode headset input and emit one synchronized Linux input_event batch.
const std = @import("std");
const u = @import("input_abi");
const m = @import("messages.zig");
const s = @import("pico_schema");
const abs_max = 32767;
const Display = @import("portal_layout.zig").Display;

pub fn setup(fd: c_int) callconv(.c) c_int {
    for ([_]c_int{ u.EV_KEY, u.EV_REL, u.EV_ABS, u.EV_SYN }) |v| if (u.ioctl(fd, u.PICO_INPUT_EV, v) < 0) return -1;
    for ([_]c_int{ u.BTN_LEFT, u.BTN_RIGHT, u.BTN_MIDDLE }) |v| if (u.ioctl(fd, u.PICO_INPUT_KEY, v) < 0) return -1;
    for (1..256) |key| if (u.ioctl(fd, u.PICO_INPUT_KEY, @as(c_int, @intCast(key))) < 0) return -1;
    for ([_]c_int{ u.REL_X, u.REL_Y, u.REL_WHEEL }) |v| if (u.ioctl(fd, u.PICO_INPUT_REL, v) < 0) return -1;
    for ([_]c_int{ u.ABS_X, u.ABS_Y }) |v| {
        if (u.ioctl(fd, u.PICO_INPUT_ABS, v) < 0) return -1;
        var setting = std.mem.zeroes(u.struct_uinput_abs_setup);
        setting.code = @intCast(v);
        setting.absinfo.maximum = abs_max;
        if (u.ioctl(fd, u.PICO_INPUT_AXIS_SETUP, &setting) < 0) return -1;
    }
    var device = std.mem.zeroes(u.struct_uinput_setup);
    device.id = .{ .bustype = u.BUS_VIRTUAL, .vendor = 0x2d40, .product = 1, .version = 1 };
    const name = "PICO Connect Virtual Input";
    @memcpy(device.name[0..name.len], name);
    if (u.ioctl(fd, u.PICO_INPUT_SETUP, &device) < 0) return -1;
    return u.ioctl(fd, u.PICO_INPUT_CREATE);
}

pub fn destroy(fd: c_int) callconv(.c) void {
    _ = u.ioctl(fd, u.PICO_INPUT_DESTROY);
}

const Batch = struct {
    events: [8]u.struct_input_event = undefined,
    count: usize = 0,

    fn add(b: *Batch, kind: u16, code: u16, value: i32) void {
        var event = std.mem.zeroes(u.struct_input_event);
        event.type = kind;
        event.code = code;
        event.value = value;
        b.events[b.count] = event;
        b.count += 1;
    }

    fn absolute(b: *Batch, x: f32, y: f32) void {
        b.add(u.EV_ABS, u.ABS_X, axis(x));
        b.add(u.EV_ABS, u.ABS_Y, axis(y));
    }

    fn onDisplay(b: *Batch, displays: []const Display, id: []const u8, x: f32, y: f32) void {
        if (displays.len == 0 or id.len == 0) return b.absolute(x, y);
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;
        const wanted = std.fmt.parseInt(u64, id, 10) catch return;
        var left: i64 = std.math.maxInt(i64);
        var top = left;
        var right: i64 = std.math.minInt(i64);
        var bottom = right;
        var target: ?@import("portal_layout.zig").Rect = null;
        for (displays) |display| {
            const r = display.rect;
            if (r.width <= 0 or r.height <= 0) continue;
            if (display.id == wanted) target = r;
            left = @min(left, r.x);
            top = @min(top, r.y);
            right = @max(right, @as(i64, r.x) + r.width);
            bottom = @max(bottom, @as(i64, r.y) + r.height);
        }
        const r = target orelse return;
        const px = @as(f64, @floatFromInt(r.x - left)) + std.math.clamp(x, 0, 1) * @as(f64, @floatFromInt(r.width - 1));
        const py = @as(f64, @floatFromInt(r.y - top)) + std.math.clamp(y, 0, 1) * @as(f64, @floatFromInt(r.height - 1));
        b.absolute(@floatCast(px / @as(f64, @floatFromInt(@max(1, right - left - 1)))), @floatCast(py / @as(f64, @floatFromInt(@max(1, bottom - top - 1)))));
    }
    fn sync(b: *Batch, fd: c_int) !void {
        b.add(u.EV_SYN, u.SYN_REPORT, 0);
        var bytes: []const u8 = std.mem.sliceAsBytes(b.events[0..b.count]);
        while (bytes.len > 0) {
            const n = std.c.write(fd, bytes.ptr, bytes.len);
            if (n < 0 and std.c.errno(n) == .INTR) continue;
            if (n <= 0) return error.WriteFailed;
            bytes = bytes[@intCast(n)..];
        }
        b.count = 0;
    }
};

fn axis(v: f32) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(v, 0, 1) * abs_max);
}

fn keycode(device: s.@"ps_rpc.pico_connect.InputDeviceType", key: i32) ?u16 {
    const letters = [_]u16{ u.KEY_A, u.KEY_B, u.KEY_C, u.KEY_D, u.KEY_E, u.KEY_F, u.KEY_G, u.KEY_H, u.KEY_I, u.KEY_J, u.KEY_K, u.KEY_L, u.KEY_M, u.KEY_N, u.KEY_O, u.KEY_P, u.KEY_Q, u.KEY_R, u.KEY_S, u.KEY_T, u.KEY_U, u.KEY_V, u.KEY_W, u.KEY_X, u.KEY_Y, u.KEY_Z };
    return switch (device) {
        .kInputDeviceKeyboardUInput => if (key > 0 and key < 256) @intCast(key) else null,
        .kInputDeviceKeyboardAndroid => switch (key) {
            7 => u.KEY_0,
            8...16 => @intCast(key - 6),
            29...54 => letters[@intCast(key - 29)],
            66 => u.KEY_ENTER,
            67 => u.KEY_BACKSPACE,
            62 => u.KEY_SPACE,
            111 => u.KEY_ESC,
            61 => u.KEY_TAB,
            else => null,
        },
        .kInputDeviceKeyboardWindows => switch (key) {
            0x08 => u.KEY_BACKSPACE,
            0x09 => u.KEY_TAB,
            0x0d => u.KEY_ENTER,
            0x1b => u.KEY_ESC,
            0x20 => u.KEY_SPACE,
            else => null,
        },
        else => null,
    };
}

pub fn dispatch(fd: c_int, kind: u8, data: []const u8, displays: []const Display) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = Batch{};
    switch (kind) {
        0 => {
            const ev = try m.decode(s.@"ps_rpc.pico_connect.MotionEvent", a, data);
            if (ev.action_event == 7 or ev.action_event == 9 or ev.action_event == 10) return;
            b.onDisplay(displays, ev.display_id, ev.normalized_x, ev.normalized_y);
            switch (ev.action_event) {
                0, 11 => b.add(u.EV_KEY, u.BTN_LEFT, 1),
                1, 3, 12 => b.add(u.EV_KEY, u.BTN_LEFT, 0),
                8 => if (ev.axis_value != 0) b.add(u.EV_REL, u.REL_WHEEL, ev.axis_value),
                else => {},
            }
            try b.sync(fd);
        },
        1 => {
            const ev = try m.decode(s.@"ps_rpc.pico_connect.MultiMotionEvent", a, data);
            if (ev.pointers.items.len == 0 and ev.action_masked != .kMultiMotionActionUp and ev.action_masked != .kMultiMotionActionButtonRelease and ev.action_masked != .kMultiMotionActionCancel) return;
            switch (ev.action_masked) {
                .kMultiMotionActionHoverMove, .kMultiMotionActionHoverEnter, .kMultiMotionActionHoverExit => return,
                else => {},
            }
            if (ev.pointers.items.len > 0) {
                const p = ev.pointers.items[0];
                b.onDisplay(displays, ev.display_id, p.x_norm, p.y_norm);
            }
            switch (ev.action_masked) {
                .kMultiMotionActionDown, .kMultiMotionActionButtonPress => b.add(u.EV_KEY, switch (ev.buttons orelse 1) {
                    2 => u.BTN_RIGHT,
                    4 => u.BTN_MIDDLE,
                    else => u.BTN_LEFT,
                }, 1),
                .kMultiMotionActionUp, .kMultiMotionActionButtonRelease, .kMultiMotionActionCancel => for ([_]u16{ u.BTN_LEFT, u.BTN_RIGHT, u.BTN_MIDDLE }) |code| b.add(u.EV_KEY, code, 0),
                else => {},
            }
            try b.sync(fd);
        },
        2 => {
            const ev = try m.decode(s.@"ps_rpc.pico_connect.MultipleTouchEvent", a, data);
            for (ev.events.items) |touch| {
                if (touch.event_type == .kTouchEventTypeHover or touch.event_type == .kTouchEventTypeUndef) continue;
                b.onDisplay(displays, ev.display_id, touch.pos_x, touch.pos_y);
                switch (touch.event_type) {
                    .kTouchEventTypeDown, .kTouchEventTypeUp => b.add(u.EV_KEY, u.BTN_LEFT, @intFromBool(touch.event_type == .kTouchEventTypeDown)),
                    else => {},
                }
                try b.sync(fd);
            }
        },
        3 => {
            const ev = try m.decode(s.@"ps_rpc.pico_connect.InputDeviceEvent", a, data);
            if (ev.type == .kInputDeviceMouse) {
                if (ev.relative) |r| {
                    for ([_]f32{ r.x, r.y, r.z }, [_]u16{ u.REL_X, u.REL_Y, u.REL_WHEEL }) |v, code| {
                        if (v != 0) b.add(u.EV_REL, code, std.math.lossyCast(i32, v));
                    }
                }
                if (ev.absolute) |abs| b.absolute(abs.x, abs.y);
                const button: ?u16 = switch (ev.keycode) {
                    0 => if (ev.relative == null and ev.absolute == null) u.BTN_LEFT else null,
                    1, u.BTN_LEFT => u.BTN_LEFT,
                    2, u.BTN_RIGHT => u.BTN_RIGHT,
                    3, u.BTN_MIDDLE => u.BTN_MIDDLE,
                    else => null,
                };
                if (button) |code| b.add(u.EV_KEY, code, @intFromBool(ev.down));
            } else if (keycode(ev.type, ev.keycode)) |code| {
                b.add(u.EV_KEY, code, @intFromBool(ev.down));
            } else return;
            try b.sync(fd);
        },
        else => return error.UnknownEvent,
    }
}
pub fn write(fd: c_int, kind: u8, data: [*]const u8, len: usize) callconv(.c) bool {
    dispatch(fd, kind, data[0..len], &.{}) catch return false;
    return true;
}

pub const Handover = extern struct { ready_ms: i64, active: bool, left_display: bool };
pub const Cursor = extern struct { display: [*]const u8, length: usize, x: f32, y: f32 };

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

pub fn setHandover(state: *Handover, active: bool) callconv(.c) void {
    state.* = .{ .ready_ms = if (active) monotonicMs() + 250 else 0, .active = active, .left_display = false };
}

// During reverse control, motion is used only to detect re-entry. Forwarding
// it to uinput would feed the same event back into the compositor's EIS socket.
pub fn handoverMotion(state: *Handover, bytes: [*]const u8, length: usize, out: *Cursor) callconv(.c) bool {
    if (!state.active) return false;
    const ev = m.decode(s.@"ps_rpc.pico_connect.MotionEvent", std.heap.c_allocator, bytes[0..length]) catch return false;
    if (ev.action_event == 10) {
        state.left_display = true;
        return false;
    }
    if (!state.left_display or (ev.action_event != 9 and ev.action_event != 7)) return false;
    const x = ev.normalized_x;
    const y = ev.normalized_y;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return false;
    if (monotonicMs() < state.ready_ms) return false;
    out.* = .{ .display = ev.display_id.ptr, .length = ev.display_id.len, .x = x, .y = y };
    return true;
}

// Only a press targeting a streamed desktop can take focus away from the headset.
pub fn desktopPress(kind: u8, bytes: []const u8, arena: std.mem.Allocator) !?Cursor {
    var id: []const u8 = undefined;
    var x: f32 = undefined;
    var y: f32 = undefined;
    switch (kind) {
        0 => {
            const ev = try m.decode(s.@"ps_rpc.pico_connect.MotionEvent", arena, bytes);
            if (ev.action_event != 0 and ev.action_event != 11) return null;
            id, x, y = .{ ev.display_id, ev.normalized_x, ev.normalized_y };
        },
        1 => {
            const ev = try m.decode(s.@"ps_rpc.pico_connect.MultiMotionEvent", arena, bytes);
            if (ev.action_masked != .kMultiMotionActionDown and ev.action_masked != .kMultiMotionActionButtonPress) return null;
            if (ev.pointers.items.len == 0) return null;
            const p = ev.pointers.items[0];
            id, x, y = .{ ev.display_id, p.x_norm, p.y_norm };
        },
        2 => {
            const ev = try m.decode(s.@"ps_rpc.pico_connect.MultipleTouchEvent", arena, bytes);
            for (ev.events.items) |touch| {
                if (touch.event_type == .kTouchEventTypeDown) {
                    id, x, y = .{ ev.display_id, touch.pos_x, touch.pos_y };
                    break;
                }
            } else return null;
        },
        else => return null,
    }
    if (id.len == 0 or !std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    return .{ .display = id.ptr, .length = id.len, .x = x, .y = y };
}

const events = @import("events.zig");
const View = @import("service.zig").View;
const Pch = enum { enable, active, request, boundary };
pub const pch_events = std.StaticStringMap(Pch).initComptime(.{
    .{ "PCHEnableEvent", .enable },   .{ "PCHActiveEvent", .active },
    .{ "PCHRequestEvent", .request }, .{ "XRShellInputButtonEvent", .boundary },
});
// The caller applies the returned status and releases the compositor after
// deactivation. Only an outstanding host request can confirm the third leg.
pub const PchEffect = enum(u8) { none, enabled, disabled, focused, unfocused, release };
pub fn peerHandover(state: *Handover, name: View, data: View, effect: *PchEffect, ctx: *anyopaque, reserve: events.Reserve) callconv(.c) i32 {
    const kind = pch_events.get(name.slice()) orelse return 0;
    effect.* = .none;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    switch (kind) {
        .enable => {
            const ev = m.decode(s.@"ps_rpc.pico_connect.PCHEnableEvent", a, data.slice()) catch return 1;
            effect.* = if (ev.enable) .enabled else .disabled;
        },
        .request => {
            const ev = m.decode(s.@"ps_rpc.pico_connect.PCHRequestEvent", a, data.slice()) catch return 1;
            effect.* = if (ev.active) .focused else .unfocused;
        },
        .boundary => {
            const ev = m.decode(s.@"ps_rpc.pico_connect.XRShellInputButtonEvent", a, data.slice()) catch return 1;
            if (state.active and ev.source_type == 99 and !ev.active) state.left_display = true;
        },
        .active => {
            const ev = m.decode(s.@"ps_rpc.pico_connect.PCHActiveEvent", a, data.slice()) catch return 1;
            if (!ev.active) {
                setHandover(state, false);
                effect.* = .release;
            } else if (state.active) {
                const confirm = s.@"ps_rpc.pico_connect.PCHActiveEvent"{ .active = true };
                events.write(ctx, reserve, false, 0, "PCHActiveEvent", &confirm) catch return -1;
                effect.* = .focused;
            } else {
                const reset = s.@"ps_rpc.pico_connect.PCHRequestEvent"{ .cursor_screen_object_id = 1, .mouse_position_x = 0.5, .mouse_position_y = 0.5 };
                events.write(ctx, reserve, false, 0, "PCHRequestEvent", &reset) catch return -1;
            }
        },
    }
    return 1;
}

test "desktop hover handoff and native pointer buttons" {
    var state = Handover{ .ready_ms = 0, .active = true, .left_display = false };
    var buf: [128]u8 = undefined;
    var out: Cursor = undefined;
    var ev = s.@"ps_rpc.pico_connect.MotionEvent"{ .action_event = 7, .display_id = "2", .normalized_x = 0.5, .normalized_y = 0.5 };
    for ([_]i32{ 7, 9, 10, 7 }, [_]bool{ false, false, false, true }) |action, expected| {
        ev.action_event = action;
        var w = std.Io.Writer.fixed(&buf);
        try m.encode(&w, &ev);
        try std.testing.expectEqual(expected, handoverMotion(&state, buf[0..].ptr, w.end, &out));
    }
    ev.action_event = 11;
    var w = std.Io.Writer.fixed(&buf);
    try m.encode(&w, &ev);
    const target = (try desktopPress(0, w.buffered(), std.testing.allocator)).?;
    try std.testing.expectEqualStrings("2", target.display[0..target.length]);
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe2(&fds, .{}));
    defer for (fds) |fd| {
        _ = std.c.close(fd);
    };
    for ([_]i32{ 11, 12 }, [_]i32{ 1, 0 }) |action, expected| {
        ev.action_event = 7;
        w = std.Io.Writer.fixed(&buf);
        try m.encode(&w, &ev);
        try dispatch(fds[1], 0, w.buffered(), &.{});
        ev.action_event = action;
        w = std.Io.Writer.fixed(&buf);
        try m.encode(&w, &ev);
        try dispatch(fds[1], 0, w.buffered(), &.{});
        var emitted: [4]u.struct_input_event = undefined;
        try std.testing.expectEqual(@as(isize, @sizeOf(@TypeOf(emitted))), std.c.read(fds[0], @ptrCast(&emitted), @sizeOf(@TypeOf(emitted))));
        try std.testing.expect(emitted[2].type == u.EV_KEY and emitted[2].code == u.BTN_LEFT and emitted[2].value == expected);
        try std.testing.expect(emitted[3].type == u.EV_SYN);
    }
}
