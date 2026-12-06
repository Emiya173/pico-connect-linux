// Headset application handshake and switch-channel control replies.
const std = @import("std");
const m = @import("messages.zig");
const s = m.schema;
const events = @import("events.zig");
const Device = s.@"ps_rpc.DeviceInfo";
const Result = s.@"ps_rpc.Result";
const View = @import("service.zig").View;
pub const Identity = extern struct {
    id: View,
    name: View,
    os: View,
    version: View,
    fn of(d: Device) Identity {
        return .{ .id = .from(d.device_id), .name = .from(d.device_name), .os = .from(d.device_os_type), .version = .from(d.device_version) };
    }
    fn device(d: Identity) Device {
        return .{ .device_id = d.id.slice(), .device_name = d.name.slice(), .device_os_type = d.os.slice(), .device_version = d.version.slice() };
    }
};
pub const App = extern struct { platform: View, cpu: View, memory: View, gpu: View, config: View };
pub const Peer = extern struct { host: Identity, hmd: ?*const Identity, app: ?*const App, connection: i32, accepted: bool };
const Operation = enum(u8) { permission, connect, disconnect, stop_detect, resolution, privacy, get_vr, start_driver, stop_driver };
fn T(comptime name: []const u8) type {
    return @field(s, "ps_rpc.pico_connect." ++ name);
}

// String fields in generated messages are views into the original request bytes.
pub fn readPeer(op: u8, data: View, out: *Identity) callconv(.c) i32 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = switch (std.enums.fromInt(Operation, op) orelse return -1) {
        .permission => (m.decode(T("ApplyConnectPermissionRequest"), a, data.slice()) catch return -1).device_info,
        .connect => (m.decode(T("ConnectToExternalDeviceRequest"), a, data.slice()) catch return -1).hmd_device_info,
        .disconnect => blk: {
            _ = m.decode(T("DisconnectFromPeerDeviceRequest"), a, data.slice()) catch return -1;
            break :blk null;
        },
        else => return -1,
    } orelse return 0;
    out.* = .of(d.*);
    return 1;
}
const Writer = struct {
    wrapped: bool,
    id: u32,
    ctx: *anyopaque,
    reserve: events.Reserve,
    fn send(w: Writer, comptime base: []const u8, body: T(base ++ "Response")) !void {
        try events.write(w.ctx, w.reserve, w.wrapped, w.id, base ++ "Response", &body);
    }
};
fn peerReply(op: Operation, p: *const Peer, w: Writer) !void {
    var local = p.host.device();
    var remote = if (p.hmd) |d| d.device() else null;
    var result: Result = .{ .description = "Success" };
    const conn: s.@"ps_rpc.ConnectionType" = @fromBackingInt(p.connection);
    switch (op) {
        .permission => {
            const app = p.app orelse return error.MissingApp;
            const os = app.platform.slice();
            const platform = if (std.ascii.eqlIgnoreCase(os, "Windows")) "win32" else if (std.ascii.eqlIgnoreCase(os, "macOS") or std.ascii.eqlIgnoreCase(os, "Darwin")) "darwin" else os;
            var info: T("PICOConnectAppInfo") = .{ .app_version_code = 10, .app_version_name = "20.6.7.8", .platform_type = platform, .platform_version_name = local.device_version, .device_id = local.device_id, .cpu_model = app.cpu.slice(), .memory_size = app.memory.slice(), .graphics_card = app.gpu.slice() };
            try w.send("ApplyConnectPermission", .{ .result = &result, .device_info = &local, .connection_type = conn, .state_type = .kPICOConnectStateIdle, .app_info = &info, .config_json_string = app.config.slice() });
        },
        .connect => {
            if (!p.accepted) {
                result = .{ .result_code = -1, .description = "Another headset is connected" };
                return w.send("ConnectToExternalDevice", .{ .result = &result });
            }
            try w.send("ConnectToExternalDevice", .{ .result = &result, .hmd_device_info = if (remote) |*d| d else null, .external_device_info = &local, .connection_type = conn, .state_type = .kPICOConnectStateConnected, .config_json_str = "{\"virtualDisplays\":[]}" });
        },
        .disconnect => try w.send("DisconnectFromPeerDevice", .{ .result = &result, .hmd_device_info = if (remote) |*d| d else null, .external_device_info = &local, .connection_type = conn }),
        else => return error.UnknownRequest,
    }
}
fn control(a: std.mem.Allocator, op: Operation, body: []const u8, vr_state: i32, w: Writer) !void {
    var result: Result = .{ .description = "Success" };
    switch (op) {
        inline .stop_detect, .resolution, .privacy, .get_vr, .start_driver, .stop_driver => |kind| {
            const base = comptime switch (kind) {
                .stop_detect => "StopDisplayDetect",
                .resolution => "SetDisplayResolution",
                .privacy => "SetPrivacyMode",
                .get_vr => "GetSteamVRState",
                .start_driver => "StartSteamVRDriver",
                .stop_driver => "StopSteamVRDriver",
                else => unreachable,
            };
            const req = try m.decode(T(base ++ "Request"), a, body);
            var response: T(base ++ "Response") = .{ .result = &result, .request_id = req.request_id };
            switch (kind) {
                .resolution => {
                    response.display_id = req.display_id;
                    response.resolution = req.resolution;
                },
                .privacy => response.privacy_mode = req.privacy_mode,
                .get_vr => response.state = @fromBackingInt(vr_state),
                else => {},
            }
            try w.send(base, response);
        },
        else => return error.UnknownRequest,
    }
}
pub fn reply(tag: u8, body: View, p: ?*const Peer, state: i32, wrapped: bool, id: u32, ctx: *anyopaque, reserve: events.Reserve) callconv(.c) bool {
    const op = std.enums.fromInt(Operation, tag) orelse return false;
    const w: Writer = .{ .wrapped = wrapped, .id = id, .ctx = ctx, .reserve = reserve };
    if (p) |peer| {
        peerReply(op, peer, w) catch return false;
    } else {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        control(arena.allocator(), op, body.slice(), state, w) catch return false;
    }
    return true;
}

// Legacy clients can request streaming immediately after service discovery.
// Only the operations marked claim may acquire the shared headset resources.
const Group = enum(u8) { other, app, vr, desktop, focus };
const Access = enum(u8) { owner, public, claim };
const Route = extern struct { group: Group = .other, access: Access = .owner, op: Operation = .permission };
const apps = [_]struct { []const u8, Operation, Access }{
    .{ "ApplyConnectPermissionRequest", .permission, .public },
    .{ "ConnectToExternalDeviceRequest", .connect, .public },
    .{ "DisconnectFromPeerDeviceRequest", .disconnect, .public },
    .{ "StopDisplayDetectRequest", .stop_detect, .public },
    .{ "SetDisplayResolutionRequest", .resolution, .owner },
    .{ "SetPrivacyModeRequest", .privacy, .owner },
    .{ "GetSteamVRStateRequest", .get_vr, .public },
    .{ "StartSteamVRDriverRequest", .start_driver, .owner },
    .{ "StopSteamVRDriverRequest", .stop_driver, .owner },
};
const routes = blk: {
    @setEvalBranchQuota(12000);
    const vr = @import("steamvr_session.zig").names;
    const desktops = @import("desktop_session.zig").base;
    const focus = @import("input.zig").pch_events;
    var entries: [apps.len + vr.keys().len + desktops.len + focus.keys().len]struct { []const u8, Route } = undefined;
    var i = 0;
    for (apps) |item| {
        entries[i] = .{ item[0], .{ .group = .app, .op = item[1], .access = item[2] } };
        i += 1;
    }
    for (vr.keys()) |key| {
        const access: Access = switch (vr.get(key).?) {
            .start, .initialize => .claim,
            else => .owner,
        };
        entries[i] = .{ key, .{ .group = .vr, .access = access } };
        i += 1;
    }
    for (desktops) |key| {
        const access: Access = if (std.mem.eql(u8, key, "StartDisplayDetect")) .public else if (std.mem.eql(u8, key, "StartDisplayStreaming")) .claim else .owner;
        entries[i] = .{ key ++ "Request", .{ .group = .desktop, .access = access } };
        i += 1;
    }
    for (focus.keys()) |key| {
        entries[i] = .{ key, .{ .group = .focus } };
        i += 1;
    }
    break :blk std.StaticStringMap(Route).initComptime(entries);
};
pub fn dispatch(name: View) callconv(.c) Route {
    return routes.get(name.slice()) orelse .{};
}
