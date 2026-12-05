//! SteamVR switch requests, display-mode negotiation, and ordered replies.
const std = @import("std");
const m = @import("messages.zig");
const events = @import("events.zig");
const View = @import("service.zig").View;
const Result = m.schema.@"ps_rpc.Result";

fn T(comptime name: []const u8) type {
    return @field(m.schema, "ps_rpc.pico_connect." ++ name);
}
const Op = enum(u8) { environment, launch, initialize, start, stop, rate, half };
pub const names = std.StaticStringMap(Op).initComptime(.{
    .{ "OperateGameEnvCheckEvent", .environment },      .{ "LaunchSteamVRRequest", .launch },
    .{ "InitializeSteamVRDriverRequest", .initialize }, .{ "StartSteamVRStreamingRequest", .start },
    .{ "StopSteamVRStreamingRequest", .stop },          .{ "ChangeFrameRateEvent", .rate },
    .{ "ChangeHalfFrameRateFlagEvent", .half },
});
pub const Mode = extern struct { width: u32, height: u32, fps: u32, dp: bool, half: bool };
pub const Request = extern struct { id: View, mode: Mode, op: Op };
pub const Features = extern struct { face_mode: i32, face: bool, eye: bool, hand: bool, connected: bool };
fn dimension(requested: i32, fallback: u32) u32 {
    return if (requested > 0) @intCast(std.math.clamp(requested, 320, 8192) & ~@as(i32, 1)) else fallback;
}
fn read(op: Op, bytes: []const u8, mode: Mode, allocator: std.mem.Allocator) !Request {
    var req: Request = .{ .op = op, .id = .from(""), .mode = mode };
    switch (op) {
        .environment => {}, // Report the current environment even to older clients with an empty body.
        inline .launch, .start, .stop => |kind| {
            const base = comptime switch (kind) {
                .launch => "LaunchSteamVR",
                .start => "StartSteamVRStreaming",
                .stop => "StopSteamVRStreaming",
                else => unreachable,
            };
            req.id = .from((try m.decode(T(base ++ "Request"), allocator, bytes)).request_id);
        },
        .initialize => {
            const v = try m.decode(T("InitializeSteamVRDriverRequest"), allocator, bytes);
            req.id = .from(v.request_id);
            req.mode.width = if (mode.dp) mode.width else dimension(v.width, mode.width);
            req.mode.height = if (mode.dp) mode.height else dimension(v.height, mode.height);
            req.mode.fps = if (mode.dp) 90 else if (v.frame_rate > 0) @intCast(std.math.clamp(v.frame_rate, 30, 144)) else mode.fps;
            req.mode.half = !mode.dp and (mode.half or v.half_frame_rate_flag);
        },
        .rate => {
            const v = try m.decode(T("ChangeFrameRateEvent"), allocator, bytes);
            req.mode.fps = if (mode.dp) 90 else if (v.frame_rate > 0) @intCast(std.math.clamp(v.frame_rate, 30, 144)) else return error.Ignored;
        },
        .half => req.mode.half = (try m.decode(T("ChangeHalfFrameRateFlagEvent"), allocator, bytes)).half_frame_rate_flag,
    }
    return req;
}

pub fn parse(name: View, body: View, mode: Mode, out: *Request) callconv(.c) i32 {
    const op = names.get(name.slice()) orelse return 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    out.* = read(op, body.slice(), mode, arena.allocator()) catch return switch (op) {
        .rate, .half => 2, // Malformed one-way notifications have no reply.
        else => -1,
    };
    return 1;
}

const Batch = struct {
    ctx: *anyopaque,
    add: events.Reserve,
    wrapped: bool,
    id: u32,

    fn notify(self: Batch, comptime name: []const u8, body: anytype) !void {
        try events.write(self.ctx, self.add, false, 0, name, &body);
    }
    fn reply(self: Batch, comptime name: []const u8, body: T(name ++ "Response")) !void {
        try events.write(self.ctx, self.add, self.wrapped, self.id, name ++ "Response", &body);
    }
    fn tracking(self: Batch, f: Features) !void {
        if (f.face) try self.notify("ChangeFaceTrackingStateEvent", m.schema.@"ps_rpc.ChangeFaceTrackingStateEvent"{ .enable_flag = true, .facial_simulation_mode = f.face_mode });
        if (f.eye) try self.notify("ChangeEyeTrackingStateEvent", m.schema.@"ps_rpc.ChangeEyeTrackingStateEvent"{ .enable_flag = true });
        if (f.hand) try self.notify("ChangeHandTrackingStateEvent", m.schema.@"ps_rpc.ChangeHandTrackingStateEvent"{ .enable_flag = true });
    }
    fn state(self: Batch, value: @FieldType(T("UpdateSteamVRStateEvent"), "steamvr_state")) !void {
        try self.notify("UpdateSteamVRStateEvent", T("UpdateSteamVRStateEvent"){ .steamvr_state = value });
    }
    fn complete(self: Batch, r: Request, f: Features, failure: ?*const View) !void {
        var status: Result = if (failure) |err| .{ .result_code = -1, .description = err.slice() } else .{ .description = "Success" };
        switch (r.op) {
            .environment => try self.notify("UpdateGameEnvStateEvent", T("UpdateGameEnvStateEvent"){ .result = &status }),
            .launch => {
                try self.reply("LaunchSteamVR", .{ .request_id = r.id.slice(), .result = &status });
                if (f.connected) try self.state(.kSteamVRStateConnected);
            },
            .initialize => try self.reply("InitializeSteamVRDriver", .{ .request_id = r.id.slice(), .result = &status, .width = @intCast(r.mode.width), .height = @intCast(r.mode.height), .frame_rate = @intCast(r.mode.fps), .half_frame_rate_flag = r.mode.half }),
            .start => {
                try self.reply("StartSteamVRStreaming", .{ .request_id = r.id.slice(), .result = &status });
                if (failure != null) return;
                try self.state(.kSteamVRStateStreaming);
                if (r.mode.half and !r.mode.dp) try self.notify("ChangeHalfFrameRateFlagEvent", T("ChangeHalfFrameRateFlagEvent"){ .half_frame_rate_flag = true });
                try self.tracking(f);
            },
            .stop => {
                try self.reply("StopSteamVRStreaming", .{ .request_id = r.id.slice(), .result = &status });
                try self.state(if (f.connected) .kSteamVRStateConnected else .kSteamVRStateInstalled);
            },
            .rate, .half => {},
        }
    }
};
pub fn finish(req: *const Request, features: Features, failure: ?*const View, wrapped: bool, id: u32, ctx: *anyopaque, add: events.Reserve) callconv(.c) bool {
    const b: Batch = .{ .ctx = ctx, .add = add, .wrapped = wrapped, .id = id };
    b.complete(req.*, features, failure) catch return false;
    return true;
}
pub fn confirm(features: Features, ctx: *anyopaque, add: events.Reserve) callconv(.c) bool {
    const b: Batch = .{ .ctx = ctx, .add = add, .wrapped = false, .id = 0 };
    b.tracking(features) catch return false;
    return true;
}
