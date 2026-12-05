//! Channel-zero protocol state and switch-channel envelopes for one peer.
//! The transport queues the returned reply before committing its host effects.
const std = @import("std");
const service = @import("service.zig");
const rpc = @import("rpc.zig");
const events = @import("events.zig");
const m = @import("messages.zig");
const schema = m.schema;
const View = service.View;
const Host = service.Host;
const Reserve = events.Reserve;

pub const Link = extern struct {
    t1: i64,
    deadlines: [3]u64,
    requests: [16]u32,
    last_id: u32,
    sequence: u32,
    clock_id: u32,
    count: u8,
    clock_pending: bool,

    fn next(self: *Link) u32 {
        self.last_id +%= 1;
        return self.last_id;
    }
    fn remember(self: *Link, id: u32) void {
        if (self.count == self.requests.len) {
            const n = self.requests.len - 1;
            @memmove(self.requests[0..n], self.requests[1..]);
            self.count -= 1;
        }
        self.requests[self.count] = id;
        self.count += 1;
    }
    fn consume(self: *Link, id: u32) bool {
        const pos = std.mem.indexOfScalar(u32, self.requests[0..self.count], id) orelse return false;
        self.count -= 1;
        @memmove(self.requests[pos..self.count], self.requests[pos + 1 ..][0 .. self.count - pos]);
        return true;
    }
};

fn micros() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return ts.sec * 1_000_000 + @divTrunc(ts.nsec, 1000);
}

pub const Send = enum(u8) { connect, keepalive, clock, announce, reset };
pub fn init(link: *Link) callconv(.c) void {
    link.* = std.mem.zeroes(Link);
    link.deadlines = .{ 400, 5000, 3000 };
}

pub const Timer = extern struct { due_ms: u64, op: Send };
pub fn timer(link: *const Link, retry_usb: bool, connected: bool, out: *Timer) callconv(.c) bool {
    if (!connected and !retry_usb) return false;
    const op: Send = if (!connected) .connect else if (link.deadlines[2] <= link.deadlines[1]) .clock else .keepalive;
    out.* = .{ .due_ms = link.deadlines[@backingInt(op)], .op = op };
    return true;
}

pub fn advance(link: *Link, op: Send, elapsed_ms: u64) callconv(.c) void {
    const period: u64 = switch (op) {
        .connect => 800,
        .keepalive => 5000,
        .clock => 3000,
        else => return,
    };
    const due = &link.deadlines[@backingInt(op)];
    // Preserve the original cadence but send a single probe after a stall.
    due.* +|= (1 + (elapsed_ms -| due.*) / period) *| period;
}

pub fn emit(link: *Link, host: *const Host, op: Send, channel: u8, trace: View, ctx: *anyopaque, reserve: Reserve) callconv(.c) bool {
    switch (op) {
        .connect => {
            const id = link.next();
            if (!service.outbound(host, 101, id, trace, 0, ctx, reserve)) return false;
            link.remember(id);
        },
        .keepalive => return service.outbound(host, 3001, link.next(), trace, @divTrunc(micros(), 1000), ctx, reserve),
        .clock => {
            const out = service.Output{ .id = link.next(), .ctx = ctx, .reserve = reserve };
            const seq = link.sequence +% 1;
            const t1 = micros();
            out.packet(.request, 3002, schema.@"ps_rpc.ClockSyncReq"{ .sequence = seq, .t1_us = t1 }) catch return false;
            link.sequence = seq;
            link.clock_pending = true;
            link.clock_id = out.id;
            link.t1 = t1;
        },
        .announce => {
            const msg: schema.@"ps_rpc.AllocateSwitchChannelEvent" = .{ .switch_type = "PICOConnect", .channel_id = channel };
            events.writeEnvelope(ctx, reserve, 3, 201, link.next(), "AllocateSwitchChannelEvent", &msg) catch return false;
        },
        .reset => {
            var reason: schema.@"ps_rpc.Result" = .{ .result_code = 0x100003fd, .description = "Init Connect Permission" };
            const msg: schema.@"ps_rpc.pico_connect.ResetConnectPermissionEvent" = .{ .reason = &reason, .state_type = .kPICOConnectStateIdle };
            events.write(ctx, reserve, false, 0, "ResetConnectPermissionEvent", &msg) catch return false;
        },
    }
    return true;
}

pub const Update = extern struct {
    effect: service.Effect = .{},
    offset: i64 = 0,
    event: events.Parts = std.mem.zeroes(events.Parts),
    has_offset: bool = false,
    has_event: bool = false,
    allocate: u8 = 0,
    release: u8 = 0,
};

fn serviceEvent(bytes: []const u8, result: *Update, alloc: std.mem.Allocator) !void {
    const event = try m.decode(schema.@"ps_rpc.EventMessage", alloc, bytes);
    var parts = std.mem.splitBackwardsScalar(u8, event.event_type, '.');
    const name = parts.first();
    if (std.mem.eql(u8, name, "AllocateSwitchChannelEvent")) {
        const req = try m.decode(schema.@"ps_rpc.AllocateSwitchChannelEvent", alloc, event.contents);
        if (!std.ascii.eqlIgnoreCase(req.switch_type, "PICOConnect") and !std.ascii.eqlIgnoreCase(req.switch_type, "pico_connect")) return;
        if (req.channel_id > 0 and req.channel_id < 254) result.allocate = @intCast(req.channel_id);
    } else if (std.mem.eql(u8, name, "ReleaseSwitchChannelEvent")) {
        const req = try m.decode(schema.@"ps_rpc.ReleaseSwitchChannelEvent", alloc, event.contents);
        if (req.channel_id > 0 and req.channel_id < 254) result.release = @intCast(req.channel_id);
    }
}

fn partsWithin(bytes: []const u8, event: schema.@"ps_rpc.EventMessage") events.Parts {
    return .{ .name = .within(bytes, event.event_type), .contents = .within(bytes, event.contents) };
}

fn mainPacket(link: *Link, host: *const Host, connected: bool, bytes: []const u8, result: *Update, ctx: *anyopaque, reserve: Reserve) !void {
    const msg = try rpc.decode(bytes);
    const body = msg.body;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    switch (msg.kind) {
        .request => switch (msg.command) {
            101, 1001, 102, 3001, 2001, 2002 => {
                if (!service.reply(host, msg.command, msg.id, .from(body), &result.effect, ctx, reserve)) return error.InvalidService;
            },
            3002 => {
                const t2 = micros();
                const clock = try m.decode(schema.@"ps_rpc.ClockSyncReq", arena.allocator(), body);
                const output: service.Output = .{ .id = msg.id, .ctx = ctx, .reserve = reserve };
                try output.packet(.response, 0, schema.@"ps_rpc.ClockSyncResp"{ .sequence = clock.sequence, .t1_us = clock.t1_us, .t2_us = t2, .t3_us = micros() });
            },
            201 => {
                try serviceEvent(body, result, arena.allocator());
                const success: schema.@"ps_rpc.Result" = .{ .description = "Success" };
                try events.write(ctx, reserve, true, msg.id, "", &success);
            },
            else => {
                var header: [32]u8 = undefined;
                const n = rpc.encodeHeader(&header, .response, 0, msg.id, -1, 0);
                const buf = reserve(ctx, n) orelse return error.OutOfMemory;
                @memcpy(buf[0..n], header[0..n]);
            },
        },
        .response => {
            const connect_reply = link.consume(msg.id);
            const clock_reply = link.clock_pending and link.clock_id == msg.id;
            if (clock_reply) link.clock_pending = false;
            if (msg.code != 0) return;
            if (connect_reply and !connected) {
                if (!service.acceptResponse(.from(body), &result.effect)) return error.InvalidService;
            }
            if (clock_reply) {
                var clock: rpc.Clock = undefined;
                if (!rpc.readClock(body.ptr, body.len, true, &clock)) return error.InvalidClock;
                result.has_offset = rpc.clockOffset(&clock, link.sequence, link.t1, micros(), &result.offset);
            }
        },
        .notify => switch (msg.command) {
            202 => try serviceEvent(body, result, arena.allocator()),
            2004 => {
                const notice = try m.decode(schema.@"ps_rpc.CompatibleServiceEventNotify", arena.allocator(), body);
                const event = notice.event orelse return;
                result.event = partsWithin(bytes, event.*);
                result.has_event = true;
            },
            else => {},
        },
        .raw => {},
    }
}

pub fn receive(link: *Link, host: *const Host, connected: bool, data: View, result: *Update, ctx: *anyopaque, reserve: Reserve) callconv(.c) bool {
    result.* = .{};
    mainPacket(link, host, connected, data.slice(), result, ctx, reserve) catch return false;
    return true;
}

pub const Routed = extern struct { event: events.Parts, request_id: u32, is_request: bool, best_effort: bool };

pub fn switchPacket(data: View, tracking: bool, out: *Routed) callconv(.c) i32 {
    const bytes = data.slice();
    if (bytes.len == 0) return -1;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    if (!tracking and (bytes[0] == 0x08 or bytes[0] == 0x12 or bytes[0] == 0x1a)) {
        if (m.decode(schema.@"ps_rpc.EventMessage", alloc, bytes)) |event| {
            const valid = for (event.event_type) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_') break false;
            } else event.event_type.len != 0;
            if (valid) {
                out.* = .{ .event = partsWithin(bytes, event), .request_id = 0, .is_request = false, .best_effort = false };
                return 1;
            }
        } else |_| {}
    }
    const msg = rpc.decode(bytes) catch return -1;
    switch (msg.kind) {
        .raw => return 0,
        .response => if (tracking) return 0,
        .notify => if (!tracking and msg.command != 201) return 0,
        .request => if (!tracking and msg.command != 101) return 0,
    }
    const event = m.decode(schema.@"ps_rpc.EventMessage", alloc, msg.body) catch return if (msg.kind == .response) 0 else -1;
    if (msg.kind == .response and event.event_type.len == 0) return 0;
    out.* = .{ .event = partsWithin(bytes, event), .request_id = msg.id, .is_request = !tracking and msg.kind == .request, .best_effort = msg.kind == .response };
    return 1;
}
