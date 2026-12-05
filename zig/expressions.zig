// VRCFaceTracking v2 expression evaluation for PICO Space Pro.
const std = @import("std");
const Eyes = @import("tracking.zig").Eyes;

const Key = enum {
    EyeLeftX,
    EyeLeftY,
    EyeRightX,
    EyeRightY,
    EyeX,
    EyeY,
    PupilDilation,
    EyeDilation,
    PupilDiameterLeft,
    PupilDiameterRight,
    PupilDiameter,
    EyeOpenLeft,
    EyeOpenRight,
    EyeOpen,
    EyeClosedLeft,
    EyeClosedRight,
    EyeClosed,
    EyeWideLeft,
    EyeWideRight,
    EyeWide,
    EyeSquintLeft,
    EyeSquintRight,
    EyeSquint,
    EyesSquint,
    EyeLidLeft,
    EyeLidRight,
    EyeLid,
    EyeLidExpandedLeft,
    EyeLidExpandedRight,
    EyeLidExpanded,
    EyeLidExpandedSqueezeLeft,
    EyeLidExpandedSqueezeRight,
    EyeLidExpandedSqueeze,
    BrowInnerUp,
    BrowInnerUpLeft,
    BrowInnerUpRight,
    BrowOuterUpLeft,
    BrowOuterUpRight,
    BrowOuterUp,
    BrowLowererLeft,
    BrowLowererRight,
    BrowPinchLeft,
    BrowPinchRight,
    BrowDownLeft,
    BrowDownRight,
    BrowDown,
    BrowUpLeft,
    BrowUpRight,
    BrowUp,
    BrowExpressionLeft,
    BrowExpressionRight,
    BrowExpression,
    JawOpen,
    JawLeft,
    JawRight,
    JawX,
    JawForward,
    JawZ,
    MouthClosed,
    MouthUpperLeft,
    MouthLowerLeft,
    MouthUpperRight,
    MouthLowerRight,
    MouthUpperX,
    MouthLowerX,
    MouthX,
    LipFunnel,
    LipFunnelUpper,
    LipFunnelLower,
    LipFunnelUpperLeft,
    LipFunnelUpperRight,
    LipFunnelLowerLeft,
    LipFunnelLowerRight,
    LipPucker,
    LipPuckerUpper,
    LipPuckerLower,
    LipPuckerLeft,
    LipPuckerRight,
    LipPuckerUpperLeft,
    LipPuckerUpperRight,
    LipPuckerLowerLeft,
    LipPuckerLowerRight,
    LipSuck,
    LipSuckUpper,
    LipSuckLower,
    LipSuckUpperLeft,
    LipSuckUpperRight,
    LipSuckLowerLeft,
    LipSuckLowerRight,
    LipSuckFunnelUpper,
    LipSuckFunnelLower,
    MouthRaiserUpper,
    MouthRaiserLower,
    MouthCornerPullLeft,
    MouthCornerPullRight,
    MouthCornerSlantLeft,
    MouthCornerSlantRight,
    MouthSmileLeft,
    MouthSmileRight,
    MouthSmile,
    MouthFrownLeft,
    MouthFrownRight,
    MouthFrown,
    MouthSadLeft,
    MouthSadRight,
    MouthSad,
    SmileFrownLeft,
    SmileFrownRight,
    SmileFrown,
    MouthCornerYLeft,
    MouthCornerYRight,
    MouthCornerY,
    SmileSadLeft,
    SmileSadRight,
    SmileSad,
    MouthUpperUpLeft,
    MouthUpperUpRight,
    MouthUpperUp,
    MouthLowerDownLeft,
    MouthLowerDownRight,
    MouthLowerDown,
    MouthStretchLeft,
    MouthStretchRight,
    MouthStretch,
    MouthDimpleLeft,
    MouthDimpleRight,
    MouthDimple,
    MouthPressLeft,
    MouthPressRight,
    MouthPress,
    MouthTightenerLeft,
    MouthTightenerRight,
    MouthTightener,
    CheekPuffLeft,
    CheekPuffRight,
    CheekPuff,
    CheekPuffSuckLeft,
    CheekPuffSuckRight,
    CheekPuffSuck,
    CheekSquintLeft,
    CheekSquintRight,
    CheekSquint,
    NoseSneerLeft,
    NoseSneerRight,
    NoseSneer,
    TongueOut,
    TongueX,
    TongueY,
};
const eye_count = @backingInt(Key.BrowInnerUp);
pub const count = @typeInfo(Key).@"enum".field_names.len;

const Name = extern struct { ptr: [*]const u8, len: usize };
const names: [count]Name = blk: {
    var table: [count]Name = undefined;
    for (@typeInfo(Key).@"enum".field_names, &table) |name, *entry| entry.* = .{ .ptr = name.ptr, .len = name.len };
    break :blk table;
};
pub fn namesTable(n: *usize) callconv(.c) [*]const Name {
    n.* = count;
    return &names;
}

fn finite(value: f32, low: f32, high: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, low, high) else 0;
}
fn unit(value: f32) f32 {
    return finite(value, 0, 1);
}
fn signed(value: f32) f32 {
    return finite(value, -1, 1);
}
fn shape(value: f32, floor: f32, gain: f32) f32 {
    return unit((value - floor) * gain);
}

pub const Calibration = extern struct {
    wink_latched: bool = false,
    blink: [2]f32 = @splat(0),
    mouth: [2]f32 = @splat(0),
};
pub fn blinks(cal: *Calibration, left: f32, right: f32, out: *[2]f32) callconv(.c) void {
    const l = unit(left);
    const r = unit(right);
    if ((l >= 0.65 and r <= 0.30) or (r >= 0.65 and l <= 0.30)) {
        cal.wink_latched = true;
        cal.blink = .{ l, r };
    } else if (cal.wink_latched) {
        if (l >= 0.35 and l <= 0.65 and r >= 0.35 and r <= 0.65 and @abs(l - r) <= 0.10) {
            out.* = cal.blink;
            return;
        }
        if ((l < 0.35 and r < 0.35) or (l > 0.65 and r > 0.65)) cal.wink_latched = false;
    }
    out.* = .{ l, r };
}
pub fn mouth(cal: *Calibration, left: f32, right: f32, out: *[2]f32) callconv(.c) void {
    const diff = [2]f32{ @max(0, left - right), @max(0, right - left) };
    for (&cal.mouth, diff, out) |*previous, v, *result| {
        previous.* = previous.* * 0.5 + v * 0.5;
        result.* = unit(previous.*);
    }
}
pub fn gazeX(x: f32) callconv(.c) f32 {
    return signed(x);
}
pub fn gazeY(y: f32) callconv(.c) f32 {
    return signed(if (y >= 0) y * 1.30 else y);
}
pub fn gazeAngles(v: *const [3]f32, out: *[2]f32) callconv(.c) void {
    const n = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    if (!std.math.isFinite(n) or n < 1e-6) {
        out.* = .{ 0, 0 };
        return;
    }
    const inv = 1 / @sqrt(n);
    const pitch = std.math.radiansToDegrees(std.math.asin(std.math.clamp(-v[1] * inv, -1, 1)));
    const yaw = std.math.radiansToDegrees(std.math.atan2(v[0] * inv, -(v[2] * inv)));
    out.* = .{ finite(pitch, -90, 90), finite(yaw, -90, 90) };
}

pub const NativeEye = extern struct {
    angles: [4]f32 = @splat(0),
    closed: f32 = 0,
    eye_active: bool,
    face_active: bool,
};
const Frame = struct {
    values: []f32,
    fn set(out: Frame, k: Key, v: f32) void {
        out.values[@backingInt(k)] = v;
    }
};

fn eyeValues(out: Frame, native: *NativeEye, w: *const [52]f32, e: *const Eyes, cal: *Calibration) void {
    var blink: [2]f32 = undefined;
    if (native.face_active) blinks(cal, w[28], w[38], &blink) else blink = .{ 1 - unit(e.left_open), 1 - unit(e.right_open) };
    const open_l = if (!native.face_active) unit(e.left_open) else @min(if (e.active) unit(e.left_open) else 1, 1 - blink[0]);
    const open_r = if (!native.face_active) unit(e.right_open) else @min(if (e.active) unit(e.right_open) else 1, 1 - blink[1]);
    const open_avg = 0.5 * (open_l + open_r);
    const closed_l = 1 - open_l;
    const closed_r = 1 - open_r;
    const closed_avg = 1 - open_avg;
    const wide_l = w[47];
    const wide_r = w[46];
    const squint_l = w[26];
    const squint_r = w[41];
    var lx = gazeX(w[2] - w[44]);
    var ly = gazeY(w[31] - w[0]);
    var rx = gazeX(w[45] - w[11]);
    var ry = gazeY(w[35] - w[12]);
    if (e.active) {
        gazeAngles(&e.left, native.angles[0..2]);
        gazeAngles(&e.right, native.angles[2..4]);
        if (!native.face_active or @abs(lx) + @abs(ly) + @abs(rx) + @abs(ry) <= 1e-4) {
            lx = gazeX(native.angles[1] / 45);
            ly = gazeY(-native.angles[0] / 35);
            rx = gazeX(native.angles[3] / 45);
            ry = gazeY(-native.angles[2] / 35);
        }
    } else native.angles = .{ -ly * 35, lx * 45, -ry * 35, rx * 45 };
    native.closed = closed_avg;
    out.set(.EyeLeftX, lx);
    out.set(.EyeLeftY, ly);
    out.set(.EyeRightX, rx);
    out.set(.EyeRightY, ry);
    out.set(.EyeX, 0.5 * (lx + rx));
    out.set(.EyeY, 0.5 * (ly + ry));

    const pupil_l = if (e.active) unit(e.left_pupil) else 0.5;
    const pupil_r = if (e.active) unit(e.right_pupil) else 0.5;
    const pupil_avg = 0.5 * (pupil_l + pupil_r);
    out.set(.PupilDilation, pupil_avg);
    out.set(.EyeDilation, pupil_avg);
    out.set(.PupilDiameterLeft, pupil_l);
    out.set(.PupilDiameterRight, pupil_r);
    out.set(.PupilDiameter, pupil_avg);

    // Official VRCFT EyeLid formula: Openness * 0.75 + EyeWide * 0.25
    // (0.0 = closed, 0.75 = neutral open, 1.0 = wide open)
    const lid_l = unit((open_l * 0.75 + wide_l * 0.25));
    const lid_r = unit((open_r * 0.75 + wide_r * 0.25));
    const lid_avg = 0.5 * (lid_l + lid_r);

    out.set(.EyeOpenLeft, open_l);
    out.set(.EyeOpenRight, open_r);
    out.set(.EyeOpen, open_avg);
    out.set(.EyeClosedLeft, closed_l);
    out.set(.EyeClosedRight, closed_r);
    out.set(.EyeClosed, closed_avg);
    out.set(.EyeWideLeft, wide_l);
    out.set(.EyeWideRight, wide_r);
    out.set(.EyeWide, @max(wide_l, wide_r));
    out.set(.EyeSquintLeft, squint_l);
    out.set(.EyeSquintRight, squint_r);
    out.set(.EyeSquint, @max(squint_l, squint_r));
    out.set(.EyesSquint, @max(squint_l, squint_r));

    out.set(.EyeLidLeft, lid_l);
    out.set(.EyeLidRight, lid_r);
    out.set(.EyeLid, lid_avg);
    out.set(.EyeLidExpandedLeft, lid_l);
    out.set(.EyeLidExpandedRight, lid_r);
    out.set(.EyeLidExpanded, lid_avg);

    const exp_sq_l = if (open_l < 0.05) -squint_l else lid_l;
    const exp_sq_r = if (open_r < 0.05) -squint_r else lid_r;
    out.set(.EyeLidExpandedSqueezeLeft, exp_sq_l);
    out.set(.EyeLidExpandedSqueezeRight, exp_sq_r);
    out.set(.EyeLidExpandedSqueeze, 0.5 * (exp_sq_l + exp_sq_r));
}

fn facialValues(out: Frame, w: *const [52]f32, cal: *Calibration) void {
    // Brows
    const brow_in = w[3];
    const brow_out_l = w[30];
    const brow_out_r = w[36];
    const brow_dn_l = w[16];
    const brow_dn_r = w[4];
    const brow_up_l = brow_out_l * 0.60 + brow_in * 0.40;
    const brow_up_r = brow_out_r * 0.60 + brow_in * 0.40;
    const brow_expr_l = signed(@min(brow_in * 0.5 + brow_out_l * 0.5, 1.0) - brow_dn_l);
    const brow_expr_r = signed(@min(brow_in * 0.5 + brow_out_r * 0.5, 1.0) - brow_dn_r);

    out.set(.BrowInnerUp, brow_in);
    out.set(.BrowInnerUpLeft, brow_in);
    out.set(.BrowInnerUpRight, brow_in);
    out.set(.BrowOuterUpLeft, brow_out_l);
    out.set(.BrowOuterUpRight, brow_out_r);
    out.set(.BrowOuterUp, 0.5 * (brow_out_l + brow_out_r));
    out.set(.BrowLowererLeft, brow_dn_l);
    out.set(.BrowLowererRight, brow_dn_r);
    out.set(.BrowPinchLeft, brow_dn_l);
    out.set(.BrowPinchRight, brow_dn_r);
    out.set(.BrowDownLeft, brow_dn_l);
    out.set(.BrowDownRight, brow_dn_r);
    out.set(.BrowDown, 0.5 * (brow_dn_l + brow_dn_r));
    out.set(.BrowUpLeft, brow_up_l);
    out.set(.BrowUpRight, brow_up_r);
    out.set(.BrowUp, 0.5 * (brow_up_l + brow_up_r));
    out.set(.BrowExpressionLeft, brow_expr_l);
    out.set(.BrowExpressionRight, brow_expr_r);
    out.set(.BrowExpression, 0.5 * (brow_expr_l + brow_expr_r));

    // Jaw & Mouth Core
    const jaw_open = shape(w[7], 0.05, 1.0);
    const jaw_l = w[32];
    const jaw_r = w[15];
    const jaw_x = signed((jaw_r - jaw_l));
    const jaw_fwd = w[25];
    const mouth_closed = w[5];
    var shift: [2]f32 = undefined;
    mouth(cal, w[24], w[48], &shift);
    const mouth_l, const mouth_r = shift;
    const mouth_x = signed((mouth_r - mouth_l));

    out.set(.JawOpen, jaw_open);
    out.set(.JawLeft, jaw_l);
    out.set(.JawRight, jaw_r);
    out.set(.JawX, jaw_x);
    out.set(.JawForward, jaw_fwd);
    out.set(.JawZ, jaw_fwd);
    out.set(.MouthClosed, mouth_closed);
    out.set(.MouthUpperLeft, mouth_l);
    out.set(.MouthLowerLeft, mouth_l);
    out.set(.MouthUpperRight, mouth_r);
    out.set(.MouthLowerRight, mouth_r);
    out.set(.MouthUpperX, mouth_x);
    out.set(.MouthLowerX, mouth_x);
    out.set(.MouthX, mouth_x);

    // Lips (Funnel, Pucker, Suck, Raiser)
    const funnel = shape(w[10], 0.05, 1.0);
    const pucker = shape(w[34], 0.10, 1.0);
    const roll_up = shape(w[14], 0.05, 1.0);
    const roll_lo = shape(w[18], 0.16, 1.0);
    const shrug_up = w[9];
    const shrug_lo = w[17];

    out.set(.LipFunnel, funnel);
    out.set(.LipFunnelUpper, funnel);
    out.set(.LipFunnelLower, funnel);
    out.set(.LipFunnelUpperLeft, funnel);
    out.set(.LipFunnelUpperRight, funnel);
    out.set(.LipFunnelLowerLeft, funnel);
    out.set(.LipFunnelLowerRight, funnel);

    out.set(.LipPucker, pucker);
    out.set(.LipPuckerUpper, pucker);
    out.set(.LipPuckerLower, pucker);
    out.set(.LipPuckerLeft, pucker);
    out.set(.LipPuckerRight, pucker);
    out.set(.LipPuckerUpperLeft, pucker);
    out.set(.LipPuckerUpperRight, pucker);
    out.set(.LipPuckerLowerLeft, pucker);
    out.set(.LipPuckerLowerRight, pucker);

    out.set(.LipSuck, 0.5 * (roll_up + roll_lo));
    out.set(.LipSuckUpper, roll_up);
    out.set(.LipSuckLower, roll_lo);
    out.set(.LipSuckUpperLeft, roll_up);
    out.set(.LipSuckUpperRight, roll_up);
    out.set(.LipSuckLowerLeft, roll_lo);
    out.set(.LipSuckLowerRight, roll_lo);
    out.set(.LipSuckFunnelUpper, signed((roll_up - funnel)));
    out.set(.LipSuckFunnelLower, signed((roll_lo - funnel)));

    out.set(.MouthRaiserUpper, shrug_up);
    out.set(.MouthRaiserLower, shrug_lo);

    // Mouth Expressions & Combined VRCFT v2 Parameters
    const smile_l = shape(w[19], 0.0, 1.50);
    const smile_r = shape(w[21], 0.0, 1.50);
    const frown_l = shape(w[27], 0.14, 3.30);
    const frown_r = shape(w[40], 0.14, 3.30);
    const stretch_l = w[33];
    const stretch_r = w[42];
    const sad_l = @max(frown_l, stretch_l);
    const sad_r = @max(frown_r, stretch_r);
    const up_l = w[39];
    const up_r = w[8];
    const lo_l = w[50];
    const lo_r = w[6];
    const dimple_l = w[49];
    const dimple_r = w[23];
    const press_l = w[20];
    const press_r = w[22];

    out.set(.MouthCornerPullLeft, smile_l);
    out.set(.MouthCornerPullRight, smile_r);
    out.set(.MouthCornerSlantLeft, smile_l);
    out.set(.MouthCornerSlantRight, smile_r);
    out.set(.MouthSmileLeft, smile_l);
    out.set(.MouthSmileRight, smile_r);
    out.set(.MouthSmile, 0.5 * (smile_l + smile_r));

    out.set(.MouthFrownLeft, frown_l);
    out.set(.MouthFrownRight, frown_r);
    out.set(.MouthFrown, 0.5 * (frown_l + frown_r));
    out.set(.MouthSadLeft, sad_l);
    out.set(.MouthSadRight, sad_r);
    out.set(.MouthSad, 0.5 * (sad_l + sad_r));

    const smile_frown_l = signed((smile_l - frown_l));
    const smile_frown_r = signed((smile_r - frown_r));
    out.set(.SmileFrownLeft, smile_frown_l);
    out.set(.SmileFrownRight, smile_frown_r);
    out.set(.SmileFrown, 0.5 * (smile_frown_l + smile_frown_r));
    out.set(.MouthCornerYLeft, smile_frown_l);
    out.set(.MouthCornerYRight, smile_frown_r);
    out.set(.MouthCornerY, 0.5 * (smile_frown_l + smile_frown_r));

    const smile_sad_l = signed((smile_l - sad_l));
    const smile_sad_r = signed((smile_r - sad_r));
    out.set(.SmileSadLeft, smile_sad_l);
    out.set(.SmileSadRight, smile_sad_r);
    out.set(.SmileSad, 0.5 * (smile_sad_l + smile_sad_r));

    out.set(.MouthUpperUpLeft, up_l);
    out.set(.MouthUpperUpRight, up_r);
    out.set(.MouthUpperUp, 0.5 * (up_l + up_r));
    out.set(.MouthLowerDownLeft, lo_l);
    out.set(.MouthLowerDownRight, lo_r);
    out.set(.MouthLowerDown, 0.5 * (lo_l + lo_r));

    out.set(.MouthStretchLeft, stretch_l);
    out.set(.MouthStretchRight, stretch_r);
    out.set(.MouthStretch, 0.5 * (stretch_l + stretch_r));

    out.set(.MouthDimpleLeft, dimple_l);
    out.set(.MouthDimpleRight, dimple_r);
    out.set(.MouthDimple, 0.5 * (dimple_l + dimple_r));

    out.set(.MouthPressLeft, press_l);
    out.set(.MouthPressRight, press_r);
    out.set(.MouthPress, 0.5 * (press_l + press_r));
    out.set(.MouthTightenerLeft, press_l);
    out.set(.MouthTightenerRight, press_r);
    out.set(.MouthTightener, 0.5 * (press_l + press_r));

    // Cheeks (PICO Space Pro cross-cheek heuristic when mouth shifts during puff)
    const puff_raw = shape(w[43], 0.14, 2.50);
    const puff_l: f32 = if (puff_raw > 0.25 and mouth_l > mouth_r + 0.10) 0 else puff_raw;
    const puff_r: f32 = if (puff_raw > 0.25 and mouth_r > mouth_l + 0.10) 0 else puff_raw;
    const cheek_sq_l = w[29];
    const cheek_sq_r = w[37];
    const sneer_l = w[1];
    const sneer_r = w[13];

    out.set(.CheekPuffLeft, puff_l);
    out.set(.CheekPuffRight, puff_r);
    out.set(.CheekPuff, 0.5 * (puff_l + puff_r));
    out.set(.CheekPuffSuckLeft, puff_l);
    out.set(.CheekPuffSuckRight, puff_r);
    out.set(.CheekPuffSuck, 0.5 * (puff_l + puff_r));
    out.set(.CheekSquintLeft, cheek_sq_l);
    out.set(.CheekSquintRight, cheek_sq_r);
    out.set(.CheekSquint, 0.5 * (cheek_sq_l + cheek_sq_r));
    out.set(.NoseSneerLeft, sneer_l);
    out.set(.NoseSneerRight, sneer_r);
    out.set(.NoseSneer, 0.5 * (sneer_l + sneer_r));

    // Tongue (PICO 52-blendshape provides TongueOut; TongueX/Y default 0)
    out.set(.TongueOut, w[51]);
    out.set(.TongueX, 0.0);
    out.set(.TongueY, 0.0);
}

pub fn evaluate(cal: *Calibration, active: bool, weights: [*]const f32, len: usize, e: *const Eyes, values: [*]f32, capacity: usize, native: *NativeEye) callconv(.c) usize {
    const has_face = active and len >= 52;
    native.* = .{ .face_active = has_face, .eye_active = e.active or has_face };
    if (!native.eye_active) return 0;
    const n = if (has_face) count else eye_count;
    if (n > capacity) return 0;
    var w: [52]f32 = @splat(0);
    if (has_face) for (&w, weights[0..52]) |*value, raw| {
        value.* = unit(raw);
    };
    const out: Frame = .{ .values = values[0..n] };
    eyeValues(out, native, &w, e, cal);
    if (has_face) facialValues(out, &w, cal);
    return n;
}

const Parameter = extern struct {
    prefix_len: usize,
    index: u16,
    kind: enum(u8) { float, status, negative, bit },
    shift: u8 = 0,
    controls_gaze: bool = false,
    controls_lid: bool = false,
};

fn leafName(path: []const u8) []const u8 {
    const prefix = "/avatar/parameters/";
    const tail = if (std.mem.startsWith(u8, path, prefix)) path[prefix.len..] else path;
    if (std.mem.findLast(u8, tail, "/v2/")) |i| return tail[i + 4 ..];
    if (std.mem.startsWith(u8, tail, "v2/")) return tail[3..];
    if (std.mem.findScalarLast(u8, tail, '/')) |i| return tail[i + 1 ..];
    return tail;
}

const status_names = [_][]const u8{ "EyeTrackingActive", "LipTrackingActive", "ExpressionTrackingActive" };

pub fn classify(path_ptr: [*]const u8, path_len: usize, type_ptr: [*]const u8, type_len: usize, out: *Parameter) callconv(.c) bool {
    const leaf = leafName(path_ptr[0..path_len]);
    const ty = type_ptr[0..type_len];
    const is_bool = std.mem.findScalar(u8, ty, 'T') != null or std.mem.findScalar(u8, ty, 'F') != null or std.mem.eql(u8, ty, "b");
    var param = Parameter{ .kind = .float, .prefix_len = path_len - leaf.len, .index = 0 };
    var base = leaf;
    if (is_bool) {
        for (status_names, 0..) |name, i| {
            if (std.mem.eql(u8, leaf, name)) {
                param.kind = .status;
                param.index = @intCast(i);
                out.* = param;
                return true;
            }
        }
        if (std.mem.endsWith(u8, leaf, "Negative")) {
            param.kind = .negative;
            base = leaf[0 .. leaf.len - "Negative".len];
        } else {
            var end = leaf.len;
            while (end > 0 and std.ascii.isDigit(leaf[end - 1])) end -= 1;
            if (end > 0 and end < leaf.len) {
                const step = std.fmt.parseInt(u8, leaf[end..], 10) catch return false;
                if (step == 0 or @popCount(step) != 1) return false;
                param.kind = .bit;
                param.shift = @ctz(step);
                base = leaf[0..end];
            }
        }
    }
    if (param.kind == .float and std.mem.findScalar(u8, ty, 'f') == null) return false;
    const key = std.meta.stringToEnum(Key, base) orelse return false;
    param.index = @backingInt(key);
    param.controls_gaze = switch (key) {
        .EyeLeftX, .EyeLeftY, .EyeRightX, .EyeRightY, .EyeX, .EyeY => true,
        else => false,
    };
    param.controls_lid = switch (key) {
        .EyeLidLeft, .EyeLidRight, .EyeLid, .EyeLidExpandedLeft, .EyeLidExpandedRight, .EyeLidExpanded, .EyeLidExpandedSqueezeLeft, .EyeLidExpandedSqueezeRight, .EyeLidExpandedSqueeze, .EyeOpenLeft, .EyeOpenRight, .EyeOpen => true,
        else => false,
    };
    out.* = param;
    return true;
}

pub fn binaryBit(value: f32, negative: bool, bits: usize, shift: u32) callconv(.c) bool {
    if (!negative and value < 0) return false;
    const magnitude = unit(@abs(value));
    if (magnitude > 0.99999) return true;
    const levels: u32 = @as(u32, 1) << @intCast(@min(bits, 16));
    const index: u32 = @intFromFloat(magnitude * @as(f32, @floatFromInt(levels)));
    return shift < 32 and ((index >> @intCast(shift)) & 1) != 0;
}

test "avatar parameter names, numeric steps and absent sensors" {
    const path = "/avatar/parameters/FT/v2/EyeLidLeft128";
    var p: Parameter = undefined;
    try std.testing.expect(classify(path, path.len, "F", 1, &p));
    try std.testing.expectEqual(@as(u8, 7), p.shift);
    try std.testing.expect(p.controls_lid and !p.controls_gaze);
    try std.testing.expectEqualStrings("/avatar/parameters/FT/v2/", path[0..p.prefix_len]);
    try std.testing.expect(!classify("MouthX3", 7, "T", 1, &p));
    try std.testing.expect(!binaryBit(0.5, true, 8, 32));
}
