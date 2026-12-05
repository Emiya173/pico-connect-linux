// Channel-zero service negotiation. Transport and host state are committed by
// the caller after it has accepted the encoded reply.
const std = @import("std");
const rpc = @import("rpc.zig");
const codec = @import("messages.zig");
const s = codec.schema;
const Device = s.@"ps_rpc.DeviceInfo";
const Service = s.@"ps_rpc.ServiceInfo";
const Result = s.@"ps_rpc.Result";
const Allocator = std.mem.Allocator;

pub const View = extern struct {
    ptr: [*]const u8,
    len: usize,

    pub fn from(bytes: []const u8) View {
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }
    pub fn slice(self: View) []const u8 {
        return self.ptr[0..self.len];
    }
};

pub const Host = extern struct {
    device_id: View,
    device_name: View,
    os: View,
    service_id: View,
    connection: View,

    fn device(self: Host) Device {
        return .{ .device_id = self.device_id.slice(), .device_name = self.device_name.slice(), .device_os_type = self.os.slice(), .device_version = "10.0.22631" };
    }
    fn service(self: Host) Service {
        return .{ .service_id = self.service_id.slice(), .service_name = "StreamingServiceExternal", .service_version = "2.5.6.7", .service_type = .kStreamingServiceMRExternal };
    }
};

const Action = enum(u8) { none, connected, disconnected, refused };
pub const Effect = extern struct {
    action: Action = .none,
    has_device: bool = false,
    device_id: View = .from(""),
    name: View = .from(""),
    os: View = .from(""),
    version: View = .from(""),
    connection: View = .from(""),

    fn connected(peer: ?Device, connection: []const u8) Effect {
        var effect: Effect = .{ .action = .connected, .connection = .from(connection) };
        if (peer) |device| {
            effect.has_device = true;
            effect.device_id = .from(device.device_id);
            effect.name = .from(device.device_name);
            effect.os = .from(device.device_os_type);
            effect.version = .from(device.device_version);
        }
        return effect;
    }
};

const Reserve = *const fn (*anyopaque, usize) callconv(.c) ?[*]u8;
pub const Output = struct {
    ctx: *anyopaque,
    reserve: Reserve,
    id: u32,

    pub fn packet(self: Output, kind: rpc.Kind, cmd: u32, body: anytype) !void {
        const size = try codec.encodedSize(&body);
        var header_buf: [32]u8 = undefined;
        const n = rpc.encodeHeader(&header_buf, kind, cmd, self.id, 0, size);
        if (size + n > 32 * 1024 * 1024) return error.TooLarge;
        const buf = (self.reserve(self.ctx, n + size) orelse return error.OutOfMemory)[0 .. n + size];
        @memcpy(buf[0..n], header_buf[0..n]);
        var w = std.Io.Writer.fixed(buf[n..]);
        try codec.encode(&w, &body);
        std.debug.assert(w.end == size);
    }
};

fn respond(arena: Allocator, host: Host, cmd: u32, data: []const u8, out: Output) !Effect {
    var device = host.device();
    var service = host.service();
    var result: Result = .{ .description = "Success" };
    switch (cmd) {
        101 => {
            const req = try codec.decode(s.@"ps_rpc.ConnectPeerServiceReq", arena, data);
            const rejected = if (req.service_info) |peer| peer.service_type == .kStreamingServiceMRExternal else false;
            if (rejected) result = .{ .result_code = -1, .description = "peer is external PC host" };
            const connection = if (!rejected and req.connection_id.len != 0) req.connection_id else host.connection.slice();
            try out.packet(.response, 0, s.@"ps_rpc.ConnectPeerServiceResp"{ .result = &result, .device_info = &device, .service_info = &service, .connection_id = connection, .telemetry_trace_id = req.telemetry_trace_id });
            return if (rejected) .{ .action = .refused } else .connected(if (req.device_info) |d| d.* else null, req.connection_id);
        },
        1001 => {
            const req = try codec.decode(s.@"ps_rpc.CompatibleConnectPeerServiceReq", arena, data);
            try out.packet(.response, 0, s.@"ps_rpc.CompatibleConnectPeerServiceResp"{ .result = &result, .service_id = service.service_id, .service_version = service.service_version, .service_name = service.service_name, .device_id = device.device_id, .device_name = device.device_name, .device_os_type = device.device_os_type });
            return .connected(.{ .device_id = req.device_id, .device_name = req.device_name, .device_os_type = req.device_os_type, .device_version = req.service_version }, "");
        },
        102 => {
            _ = try codec.decode(s.@"ps_rpc.DisconnectPeerServiceReq", arena, data);
            try out.packet(.response, 0, s.@"ps_rpc.DisconnectPeerServiceResp"{ .result = &result, .service_id = service.service_id, .connection_id = host.connection.slice() });
            return .{ .action = .disconnected };
        },
        3001 => {
            const req = try codec.decode(s.@"ps_rpc.KeepAliveReq", arena, data);
            try out.packet(.response, 0, s.@"ps_rpc.KeepAliveResp"{ .timestamp = req.timestamp, .service_id = service.service_id, .connection_id = host.connection.slice(), .service_version = service.service_version });
        },
        2001, 2002 => {
            const param = if (cmd == 2001) (try codec.decode(s.@"ps_rpc.CreateSessionReq", arena, data)).session_param else (try codec.decode(s.@"ps_rpc.UpdateSessionStateReq", arena, data)).session_param;
            const id = if (param) |p| p.session_id else "";
            if (cmd == 2001) try out.packet(.response, 0, s.@"ps_rpc.CreateSessionResp"{ .result = &result, .session_id = id }) else try out.packet(.response, 0, s.@"ps_rpc.UpdateSessionStateResp"{ .result = &result, .session_id = id });
        },
        else => return error.UnknownCommand,
    }
    return .{};
}

pub fn reply(host: *const Host, cmd: u32, id: u32, data: View, effect: *Effect, ctx: *anyopaque, reserve: Reserve) callconv(.c) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    effect.* = respond(arena.allocator(), host.*, cmd, data.slice(), .{ .id = id, .ctx = ctx, .reserve = reserve }) catch return false;
    return true;
}

pub fn outbound(host: *const Host, cmd: u32, id: u32, trace: View, timestamp: i64, ctx: *anyopaque, reserve: Reserve) callconv(.c) bool {
    var device = host.device();
    var service = host.service();
    const output: Output = .{ .id = id, .ctx = ctx, .reserve = reserve };
    switch (cmd) {
        101 => output.packet(.request, cmd, s.@"ps_rpc.ConnectPeerServiceReq"{ .device_info = &device, .service_info = &service, .connection_id = host.connection.slice(), .telemetry_trace_id = trace.slice() }) catch return false,
        3001 => output.packet(.request, cmd, s.@"ps_rpc.KeepAliveReq"{ .timestamp = timestamp, .service_id = service.service_id, .connection_id = host.connection.slice(), .service_version = service.service_version }) catch return false,
        else => return false,
    }
    return true;
}

pub fn acceptResponse(data: View, effect: *Effect) callconv(.c) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const msg = codec.decode(s.@"ps_rpc.ConnectPeerServiceResp", arena.allocator(), data.slice()) catch return false;
    effect.* = if ((msg.result != null and msg.result.?.result_code != 0) or
        (msg.service_info != null and msg.service_info.?.service_type == .kStreamingServiceMRExternal))
        .{ .action = .refused }
    else if (msg.device_info) |d| .connected(d.*, "") else .{};
    return true;
}
