//! Receive compositor input on the descriptor granted by InputCapture.
const ei = @import("ei_abi");
const c = @import("std").c;
const Context = ei.struct_ei;
const Kind = enum(u8) { connected, motion, scroll, discrete, button, key };
pub const Event = extern struct { x: f32 = 0, y: f32 = 0, code: u32 = 0, down: bool = false, kind: Kind };

pub fn init(fd: c_int, poll_fd: *c_int) callconv(.c) ?*Context {
    const ctx = ei.ei_new_receiver(null) orelse {
        _ = c.close(fd);
        return null;
    };
    ei.ei_configure_name(ctx, "pico-connect-linux");
    // libei takes ownership of fd, including on setup failure.
    if (ei.ei_setup_backend_fd(ctx, fd) != 0) {
        _ = ei.ei_unref(ctx);
        return null;
    }
    poll_fd.* = ei.ei_get_fd(ctx);
    return ctx;
}
pub fn destroy(ctx: *Context) callconv(.c) void {
    _ = ei.ei_unref(ctx);
}
pub fn next(ctx: *Context, readable: bool, out: *Event) callconv(.c) c_int {
    if (readable) ei.ei_dispatch(ctx);
    while (ei.ei_get_event(ctx)) |event| {
        defer _ = ei.ei_event_unref(event);
        out.* = switch (ei.ei_event_get_type(event)) {
            ei.EI_EVENT_CONNECT => .{ .kind = .connected },
            ei.EI_EVENT_DISCONNECT => return -1,
            ei.EI_EVENT_SEAT_ADDED => {
                ei.ei_seat_bind_capabilities(ei.ei_event_get_seat(event), @as(c_int, ei.EI_DEVICE_CAP_POINTER), @as(c_int, ei.EI_DEVICE_CAP_POINTER_ABSOLUTE), @as(c_int, ei.EI_DEVICE_CAP_BUTTON), @as(c_int, ei.EI_DEVICE_CAP_SCROLL), @as(c_int, ei.EI_DEVICE_CAP_KEYBOARD), @as(?*anyopaque, null));
                continue;
            },
            ei.EI_EVENT_POINTER_MOTION => .{ .kind = .motion, .x = @floatCast(ei.ei_event_pointer_get_dx(event)), .y = @floatCast(ei.ei_event_pointer_get_dy(event)) },
            ei.EI_EVENT_SCROLL_DELTA => .{ .kind = .scroll, .x = @floatCast(ei.ei_event_scroll_get_dx(event)), .y = @floatCast(ei.ei_event_scroll_get_dy(event)) },
            ei.EI_EVENT_SCROLL_DISCRETE => .{ .kind = .discrete, .x = @floatFromInt(ei.ei_event_scroll_get_discrete_dx(event)), .y = @floatFromInt(ei.ei_event_scroll_get_discrete_dy(event)) },
            ei.EI_EVENT_BUTTON_BUTTON => .{ .kind = .button, .code = ei.ei_event_button_get_button(event), .down = ei.ei_event_button_get_is_press(event) },
            ei.EI_EVENT_KEYBOARD_KEY => .{ .kind = .key, .code = ei.ei_event_keyboard_get_key(event), .down = ei.ei_event_keyboard_get_key_is_press(event) },
            else => continue,
        };
        return 1;
    }
    return 0;
}
