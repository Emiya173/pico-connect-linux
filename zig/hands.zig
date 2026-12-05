const std = @import("std");
const m = @import("messages.zig");
const pb = @import("protobuf.zig");
const s = m.schema;
const Locations = s.@"ps_rpc.HandJointLocations";
const JointLocation = s.@"ps_rpc.HandJointLocation";
const count = 26;
const Vec3 = [3]f32;
const Quat = [4]f32;
const identity: Quat = .{ 0, 0, 0, 1 };

const Joint = extern struct { valid: bool = false, pos: Vec3 = @splat(0), rot: Quat = identity, radius: f32 = 0 };
pub const Hand = extern struct {
    active: bool = false,
    timestamp: i64 = 0,
    joints: [count]Joint = @splat(.{}),
    aim_valid: bool = false,
    aim_updated: bool = false,
    aim_pos: Vec3 = @splat(0),
    aim_rot: Quat = identity,
    pinch: [4]f32 = @splat(0),
    click: f32 = 0,
    grasp: f32 = 0,
    poke: bool = false,
    menu: bool = false,
};

fn finite(v: f32) f32 {
    return if (std.math.isFinite(v)) v else 0;
}
fn unit(v: f32) f32 {
    return std.math.clamp(finite(v), 0, 1);
}
fn pos(v: ?*s.@"ps_rpc.Vector") Vec3 {
    return if (v) |a| .{ finite(a.x), finite(a.y), finite(a.z) } else @splat(0);
}
fn nonzero(v: Vec3) bool {
    return @abs(v[0]) + @abs(v[1]) + @abs(v[2]) > 1e-6;
}
fn rot(v: ?*s.@"ps_rpc.Quaternion") Quat {
    const a = v orelse return identity;
    var q = Quat{ finite(a.x), finite(a.y), finite(a.z), finite(a.w) };
    var sum: f32 = 0;
    for (q) |x| sum += x * x;
    if (!std.math.isFinite(sum) or sum < 1e-8) return identity;
    const inv = 1 / @sqrt(sum);
    for (&q) |*x| x.* *= inv;
    return q;
}

fn aim(hand: *Hand, pose: ?*s.@"ps_rpc.Pose", require_nonzero: bool) void {
    const p = pose orelse return;
    if (p.position == null) return;
    const xyz = pos(p.position);
    if (require_nonzero and !nonzero(xyz)) return;
    hand.aim_valid = true;
    hand.aim_updated = true;
    hand.aim_pos = xyz;
    hand.aim_rot = rot(p.orientation);
}

fn inputs(hand: *Hand, h: Locations) void {
    if (h.aim_state) |a| {
        hand.pinch = .{ unit(a.pinch_strength_index), unit(a.pinch_strength_middle), unit(a.pinch_strength_ring), unit(a.pinch_strength_little) };
        hand.click = unit(a.click_strength);
        for (&hand.pinch, [_]u64{ 4, 8, 16, 32 }) |*strength, flag| if (a.status & flag != 0) {
            strength.* = 1;
        };
        if (a.status & 4 != 0) hand.click = 1;
        hand.menu = a.status & 0x100 != 0;
        if (a.status == 0 or a.status & 2 != 0) aim(hand, a.aim_pose, true);
    }
    if (h.interaction_state) |actions| {
        if (actions.pinch) |a| {
            if (a.active or a.value > 0.01) hand.pinch[0] = @max(hand.pinch[0], unit(a.value));
            if (!hand.aim_valid and a.pose_valid) aim(hand, a.pose, false);
        }
        if (actions.aim_activate) |a| {
            if (a.active or a.value > 0.01) hand.click = @max(hand.click, unit(a.value));
            if (!hand.aim_valid and a.pose_valid) aim(hand, a.pose, false);
        }
        if (actions.grasp) |a| {
            if (a.active or a.value > 0.01) hand.grasp = unit(a.value);
        }
        if (actions.poke) |a| hand.poke = a.active and a.value > 0.5;
    }
}

fn distance(a: Vec3, b: Vec3) f32 {
    var sum: f32 = 0;
    for (a, b) |x, y| sum += (x - y) * (x - y);
    return @sqrt(sum);
}
fn radius(j: Joint, fallback: f32) f32 {
    return if (j.radius > 0.003 and j.radius < 0.025) j.radius else fallback;
}
fn gestures(hand: *Hand) void {
    const thumb = hand.joints[5];
    if (!thumb.valid) return;
    for ([_]usize{ 10, 15, 20, 25 }, [_]f32{ 0.0065, 0.0065, 0.0060, 0.0050 }, &hand.pinch) |index, fallback, *strength| {
        const tip = hand.joints[index];
        if (!tip.valid) continue;
        const gap = @max(0, distance(thumb.pos, tip.pos) - (radius(thumb, 0.0075) + radius(tip, fallback)));
        strength.* = @max(strength.*, std.math.clamp((0.028 - gap) / (0.028 - 0.005), 0, 1));
    }
    const palm = hand.joints[0];
    if (palm.valid and hand.joints[15].valid and hand.joints[20].valid) {
        const d = 0.5 * (distance(palm.pos, hand.joints[15].pos) + distance(palm.pos, hand.joints[20].pos));
        hand.grasp = @max(hand.grasp, std.math.clamp((0.095 - d) / (0.095 - 0.055), 0, 1));
    }
}

const Parsed = struct { side: s.@"ps_rpc.SideType", hand: Hand };
fn parse(data: []const u8) !Parsed {
    var scratch: [4096]u8 = undefined;
    var allocator = std.heap.FixedBufferAllocator.init(&scratch);
    var h: Locations = .{};
    var hand: Hand = .{};
    var known_flags = false;
    var valid_with_flags: [count]bool = @splat(false);
    var index: usize = 0;
    var reader: pb.Reader = .{ .remaining = data };
    while (try reader.next()) |f| {
        var slot: [512]u8 = undefined;
        var tmp = std.heap.FixedBufferAllocator.init(&slot);
        switch (f.number) {
            m.fieldNumber(Locations, "joint_locations") => {
                if (f.value != .bytes) return error.InvalidType;
                const j = try m.decode(JointLocation, tmp.allocator(), f.value.bytes);
                known_flags = known_flags or j.location_flags != 0;
                if (index < count) {
                    if (j.pose) |p| {
                        const xyz = pos(p.position);
                        valid_with_flags[index] = j.location_flags & 3 == 3;
                        hand.joints[index] = .{ .valid = nonzero(xyz), .pos = xyz, .rot = rot(p.orientation), .radius = @max(0, finite(j.radius)) };
                    }
                    index += 1;
                }
            },
            m.fieldNumber(Locations, "joint_velocities") => {
                if (f.value != .bytes) return error.InvalidType;
                _ = try m.decode(s.@"ps_rpc.HandJointVelocity", tmp.allocator(), f.value.bytes);
            },
            else => try m.mergeField(allocator.allocator(), &h, f, 0),
        }
    }
    if (!h.is_active) return .{ .side = h.side_type, .hand = .{ .timestamp = h.timestamp_ns } };
    hand.active = true;
    hand.timestamp = h.timestamp_ns;
    if (known_flags) for (&hand.joints, valid_with_flags) |*j, valid| {
        j.valid = valid;
    };
    inputs(&hand, h);
    gestures(&hand);
    return .{ .side = h.side_type, .hand = hand };
}

pub fn single(ptr: [*]const u8, len: usize, out: *Hand) callconv(.c) bool {
    const p = parse(ptr[0..len]) catch return false;
    out.* = p.hand;
    return true;
}

pub const Batch = extern struct { present: u8 = 0, hands: [2]Hand = @splat(.{}) };
pub fn batch(ptr: [*]const u8, len: usize, out: *Batch) callconv(.c) bool {
    var result: Batch = .{};
    var reader: pb.Reader = .{ .remaining = ptr[0..len] };
    while (reader.next() catch return false) |f| {
        if (f.number != m.fieldNumber(s.@"ps_rpc.HandJointLocationsEvent", "hand_joints")) continue;
        if (f.value != .bytes) return false;
        var p = parse(f.value.bytes) catch return false;
        const side: u1 = switch (p.side) {
            .kSideLeft => 0,
            .kSideRight => 1,
            else => continue,
        };
        const previous = &result.hands[side];
        if (!p.hand.aim_updated and previous.aim_updated) {
            p.hand.aim_updated = true;
            p.hand.aim_pos = previous.aim_pos;
            p.hand.aim_rot = previous.aim_rot;
        }
        previous.* = p.hand;
        result.present |= @as(u8, 1) << side;
    }
    out.* = result;
    return true;
}
