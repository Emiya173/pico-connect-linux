// Fold status events into the current two controller/eye states. Commit only
// after the entire protobuf has been validated, including later repeated items.
const std = @import("std");
const m = @import("messages.zig");
const pb = @import("protobuf.zig");
const s = m.schema;

const Controller = extern struct {
    active: bool,
    buttons: u32,
    x: f32,
    y: f32,
    trigger: f32,
    grip: f32,
    battery: i32,
    fn clear(self: *Controller) void {
        self.* = .{ .active = false, .buttons = 0, .x = 0, .y = 0, .trigger = 0, .grip = 0, .battery = self.battery };
    }
};
const Fov = extern struct { left: f32, right: f32, up: f32, down: f32 };
pub const State = extern struct {
    controllers: [2]Controller,
    fov: [2]Fov,
    ipd: f32,
    battery: i32,
    clear_poses: u8,
    view_count: usize,
    view_time: i64,
};
const Kind = enum(u8) { buttons, state, fov, ipd, battery, views };
fn side(which: s.@"ps_rpc.SideType") ?u1 {
    return switch (which) {
        .kSideLeft => 0,
        .kSideRight => 1,
        else => null,
    };
}

fn apply(comptime kind: Kind, st: *State, data: []const u8) !bool {
    if (kind == .buttons) {
        const e = try m.decode(s.@"ps_rpc.ControllerButtonEvent", std.heap.c_allocator, data);
        const i = side(e.hand_side) orelse return false;
        const c = &st.controllers[i];
        if (e.active) {
            c.* = .{ .active = true, .buttons = e.state, .x = e.joystick_x, .y = e.joystick_y, .trigger = e.trigger_value, .grip = e.grip_value, .battery = c.battery };
        } else {
            c.clear();
            st.clear_poses |= @as(u8, 1) << i;
        }
        return true;
    }
    if (kind == .ipd) {
        const e = try m.decode(s.@"ps_rpc.IpdChangedEvent", std.heap.c_allocator, data);
        st.ipd = e.ipd;
        return true;
    }
    const Event, const name = switch (kind) {
        .state => .{ s.@"ps_rpc.ControllerStateEvent", "states" },
        .fov => .{ s.@"ps_rpc.FovChangedEvent", "fov_infos" },
        .battery => .{ s.@"ps_rpc.DeviceBatteryVolumesEvent", "device_battery_volume" },
        .views => .{ s.@"ps_rpc.ViewLocationsEvent", "pose_arr" },
        else => unreachable,
    };
    const Item = @typeInfo(@TypeOf(@field(@as(Event, .{}), name).items)).pointer.child;
    var header: Event = .{};
    var r: pb.Reader = .{ .remaining = data };
    while (try r.next()) |field| {
        if (field.number != m.fieldNumber(Event, name)) {
            try m.mergeField(std.heap.c_allocator, &header, field, 0);
            continue;
        }
        if (field.value != .bytes) return error.InvalidType;
        var scratch: [1024]u8 = undefined;
        var a = std.heap.FixedBufferAllocator.init(&scratch);
        const e = try m.decode(Item, a.allocator(), field.value.bytes);
        switch (kind) {
            .state => {
                const i = side(e.side_type) orelse continue;
                const c = &st.controllers[i];
                if (!e.active) {
                    c.clear();
                    st.clear_poses |= @as(u8, 1) << i;
                }
                c.active = e.active;
                c.battery = e.battery_percent;
            },
            .fov => {
                const fov = Fov{ .left = e.left, .right = e.right, .up = e.up, .down = e.down };
                if (e.eye_side == .kSideBoth) st.fov = @splat(fov) else if (side(e.eye_side)) |i| {
                    st.fov[i] = fov;
                }
            },
            .battery => if (e.device_type == .kDeviceTypeHead) {
                st.battery = e.battery_percent;
            },
            .views => st.view_count += 1,
            else => unreachable,
        }
    }
    if (kind == .views) st.view_time = header.timestamp_ns;
    return true;
}

pub fn update(tag: u8, data: [*]const u8, len: usize, state: *State) callconv(.c) bool {
    const kind = std.enums.fromInt(Kind, tag) orelse return false;
    var next = state.*;
    const valid = switch (kind) {
        inline else => |k| apply(k, &next, data[0..len]) catch return false,
    };
    if (valid) state.* = next;
    return valid;
}
