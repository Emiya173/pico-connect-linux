const std = @import("std");
const host = @import("host.zig");
const opts_mod = @import("options.zig");
const peer = @import("peer.zig");
const service = @import("service.zig");
const events = @import("events.zig");
const sw = @import("switch.zig");
const vr = @import("steamvr_session.zig");
const desktop = @import("desktop_session.zig");
const input = @import("input.zig");
const params = @import("session_params.zig");
const capture = @import("capture.zig");
const displays = @import("host_display.zig");
const media = @import("host_media.zig");
const hardware = @import("hardware.zig");
const outputs = @import("outputs.zig");
const messages = @import("messages.zig");
const settings = @import("settings.zig");
const View = service.View;
const a = host.alloc;
fn T(comptime name: []const u8) type {
    return @field(messages.schema, "ps_rpc.pico_connect." ++ name);
}
const Batch = struct {
    arena: std.heap.ArenaAllocator,
    packets: std.ArrayList([]u8) = .empty,
    fn init() Batch {
        return .{ .arena = .init(a) };
    }
    fn deinit(b: *Batch) void {
        b.arena.deinit();
    }
    fn reserve(ctx: *anyopaque, n: usize) callconv(.c) ?[*]u8 {
        const b: *Batch = @ptrCast(@alignCast(ctx));
        const mem = b.arena.allocator();
        const bytes = mem.alloc(u8, n) catch return null;
        b.packets.append(mem, bytes) catch return null;
        return bytes.ptr;
    }
    fn flush(b: *Batch, s: *Session, ch: u8) !void {
        for (b.packets.items) |p| try s.conn.send(ch, "", p);
        b.packets.clearRetainingCapacity();
    }
};
const Records = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(View) = .empty,
    filter: []const u8 = "",
    index: usize = 0,
    monitors: ?*const displays.Monitors = null,
    failed: bool = false,
    fn append(ctx: *anyopaque, v: View) callconv(.c) bool {
        const r: *Records = @ptrCast(@alignCast(ctx));
        r.items.append(r.allocator, v) catch return false;
        return true;
    }
    fn encode(r: *Records, v: anytype) !void {
        const bytes = try r.allocator.alloc(u8, try messages.encodedSize(v));
        var w = std.Io.Writer.fixed(bytes);
        try messages.encode(&w, v);
        try r.items.append(r.allocator, .from(bytes));
    }
    fn display(ctx: *anyopaque, name: [*]const u8, n: usize, rec: *const outputs.Record) callconv(.c) void {
        const r: *Records = @ptrCast(@alignCast(ctx));
        if (rec.managed) return;
        r.index += 1;
        const number = if (r.monitors) |m| m.idFor(name[0..n]) orelse return else r.index;
        const id = std.fmt.allocPrint(r.allocator, "{d}", .{number}) catch {
            r.failed = true;
            return;
        };
        if (r.filter.len != 0 and !std.mem.eql(u8, id, r.filter)) return;
        const g = rec.geometry;
        const origin = if (r.monitors) |m| m.origin else [2]f64{ 0, 0 };
        var res: T("Resolution") = .{ .width = @floatFromInt(g.width), .height = @floatFromInt(g.height), .scale = 1 };
        // Desktop capture uses compositor-oriented pixels, as do the dimensions above.
        var info: T("DisplayInfo") = .{ .display_id = id, .display_name = name[0..n], .main_display = if (r.monitors) |m| m.primary == number else g.primary, .connected = true, .capturable = true, .display_type = .kDisplayTypePhysical, .current_resolution = &res, .refresh_rate_khz = g.refresh_mhz, .origin_x = @floatCast(rec.origin_x - origin[0]), .origin_y = @floatCast(rec.origin_y - origin[1]) };
        info.resolution_list.append(r.allocator, res) catch {
            r.failed = true;
            return;
        };
        r.encode(&info) catch {
            r.failed = true;
        };
    }
};
fn configCopy(ctx: *anyopaque, src: [*]const u8, n: usize) callconv(.c) void {
    const dest: *[]u8 = @ptrCast(@alignCast(ctx));
    dest.* = a.dupe(u8, src[0..n]) catch &.{};
}
const Screen = struct {
    display: usize,
    stream_id: [36]u8,
    channel: u8,
    format: params.Format,
    worker: ?*media.Media = null,
};

fn uuid() ![36]u8 {
    var raw: [16]u8 = undefined;
    if (std.os.linux.getrandom(&raw, raw.len, 0) != raw.len) return error.RandomFailed;
    raw[6] = (raw[6] & 15) | 64;
    raw[8] = (raw[8] & 63) | 128;
    const hex = "0123456789abcdef";
    var id: [36]u8 = undefined;
    var at: usize = 0;
    for (raw, 0..) |byte, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            id[at] = '-';
            at += 1;
        }
        id[at..][0..2].* = .{ hex[byte >> 4], hex[byte & 15] };
        at += 2;
    }
    return id;
}

pub const Session = struct {
    conn: *host.Connection,
    opts: *const opts_mod.Options,
    info: service.Host,
    link: peer.Link = undefined,
    connected: bool = false,
    grant_peer: ?@import("portal_grant.zig").Device = null,
    last_stats: i64 = -30000,
    remote: u8 = 1,
    token: u64 = 0,
    started: i64,
    hw: hardware.Hardware,
    config: []u8,
    mode: vr.Mode,
    media_worker: ?*media.Media = null,
    handover: input.Handover = std.mem.zeroes(input.Handover),
    screens: std.ArrayList(Screen) = .empty,
    monitors: ?*displays.Monitors = null,
    session_id: [36]u8 = undefined,
    offer_id: [36]u8 = undefined,
    offer_len: usize = 0,
    content: i32 = 0,
    offered_vr: bool = false,
    virtuals: std.ArrayList(*displays.Virtual) = .empty,
    next_virtual: usize = 10001,
    vr_requested: bool = false,
    driver_seen: bool = false,
    input_fd: c_int = -1,
    input_retry_at: i64 = 0,
    start_pch: bool = false,
    pointer_layout: std.ArrayList(@import("portal_layout.zig").Display) = .empty,
    physical_count: usize = 0,
    pch: ?*@import("host_pch.zig").Pch = null,
    driver: ?*@import("host_tracking.zig").Driver = null,
    audio_worker: ?*@import("host_audio.zig").Audio = null,
    fn connType(s: *Session) i32 {
        return if (s.conn.device != null) 3 else 2;
    }
    pub fn init(conn: *host.Connection, o: *const opts_mod.Options, name: []const u8, id: []const u8) !Session {
        const mode = settings.resolve(o.vr_width, o.vr_height, o.vr_fps, o.dpvr, o.dpvr_clarity, @backingInt(o.codec), o.bit_depth_10);
        const session_id = try uuid();
        var cfg: []u8 = &.{};
        const color = std.mem.span(o.color_mode);
        if (!settings.config(&.{ .format = mode, .codec = @backingInt(o.codec), .bitrate = o.vr_bitrate, .face_mode = o.face_mode, .sharpen = o.sharpen_rate, .desktop_sharpen = o.desktop_sharpen, .gamma = o.gamma, .color = color.ptr, .color_len = color.len, .face = !o.no_face_tracking, .hands = !o.no_hand_tracking, .asw = o.asw, .auto_bitrate = o.auto_bitrate, .frame_buffer = !o.no_frame_buffer, .super_resolution = o.super_resolution, .panel = o.performance_panel, .pch = !o.no_pch }, @ptrCast(&cfg), configCopy) or cfg.len == 0) return error.Config;
        var s: Session = .{ .session_id = session_id, .conn = conn, .opts = o, .info = .{ .device_name = .from(name), .device_id = .from(id), .os = .from(std.mem.span(o.os_type)), .service_id = .from(id), .connection = .from(id) }, .started = capture.millis(), .hw = undefined, .config = cfg, .mode = .{ .width = mode.width, .height = mode.height, .fps = mode.fps, .dp = o.dpvr, .half = o.asw } };
        hardware.detect(true, &s.hw);
        peer.init(&s.link);
        return s;
    }
    pub fn deinit(s: *Session) void {
        s.stopMedia();
        s.screens.deinit(a);
        s.pointer_layout.deinit(a);
        for (s.virtuals.items) |v| {
            v.destroy();
            a.destroy(v);
        }
        s.virtuals.deinit(a);
        if (s.driver) |d| d.stop();
        if (s.input_fd >= 0) {
            input.destroy(s.input_fd);
            _ = std.c.close(s.input_fd);
        }
        a.free(s.config);
    }
    fn stopMedia(s: *Session) void {
        s.stopVideo();
        if (s.audio_worker) |v| v.stop();
        s.audio_worker = null;
    }
    fn stopVideo(s: *Session) void {
        for (s.screens.items) |screen| if (screen.worker) |worker| worker.stop();
        s.screens.clearRetainingCapacity();
        if (s.pch) |p| p.stop();
        s.pch = null;
        s.start_pch = false;
        input.setHandover(&s.handover, false);
        if (s.driver) |d| d.idle();
        if (s.media_worker) |m| m.stop();
        s.media_worker = null;
        s.offer_len = 0;
    }
    fn sendLink(s: *Session, op: peer.Send, ch: u8) !void {
        var b = Batch.init();
        defer b.deinit();
        if (!peer.emit(&s.link, &s.info, op, 1, .from(""), &b, Batch.reserve)) return error.Protocol;
        try b.flush(s, ch);
    }
    pub fn hello(s: *Session) !void {
        try s.sendLink(.connect, 0);
    }
    pub fn tick(s: *Session) !void {
        if (s.start_pch) {
            s.start_pch = false;
            if (s.pch) |p| p.stop();
            s.pch = null;
            s.refreshPointerLayout();
            s.pch = @import("host_pch.zig").Pch.start(s.conn, s.remote, s.grant_peer, s.pointer_layout.items) catch |err| blk: {
                std.log.warn("could not start desktop edge capture: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        if (s.pch) |p| if (p.layout_changed.swap(false, .acq_rel)) s.refreshPointerLayout();
        const driver_connected = s.features().connected;
        if (s.connected and driver_connected != s.driver_seen) {
            var batch = Batch.init();
            defer batch.deinit();
            const state: i32 = if (driver_connected) (if (s.offered_vr and s.offer_len > 0) @as(i32, 3) else 2) else 1;
            if (!events.hostNotice(&.{ .op = .steamvr, .number = state, .flag = false, .display = 0, .values = @splat(0), .text = .from("") }, &batch, Batch.reserve)) return error.Encode;
            try batch.flush(s, s.remote);
            s.driver_seen = driver_connected;
            std.log.info("headset SteamVR session connected={}", .{driver_connected});
        }
        var due: peer.Timer = undefined;
        const elapsed: u64 = @intCast(capture.millis() - s.started);
        if (peer.timer(&s.link, s.conn.device != null, s.connected, &due) and elapsed >= due.due_ms) {
            try s.sendLink(due.op, 0);
            peer.advance(&s.link, due.op, elapsed);
        }
    }
    pub fn keyframe(s: *Session) void {
        for (s.screens.items) |screen| if (screen.worker) |worker| worker.keyframe();
        if (s.media_worker) |m| m.keyframe();
        if (s.driver) |d| d.requestKeyframe();
    }
    pub fn receive(s: *Session, ch: u8, bytes: []const u8) !void {
        if (ch == 254) {
            _ = @import("framing.zig").pico_reconnect_token(bytes.ptr, bytes.len, &s.token);
            return;
        }
        var b = Batch.init();
        defer b.deinit();
        if (ch == 0) {
            var u: peer.Update = undefined;
            if (!peer.receive(&s.link, &s.info, s.connected, .from(bytes), &u, &b, Batch.reserve)) return;
            try b.flush(s, 0);
            switch (u.effect.action) {
                .connected => {
                    if (u.effect.has_device and s.grant_peer == null)
                        s.grant_peer = @import("portal_grant.zig").device(u.effect.device_id.slice());
                    if (!s.connected) {
                        try s.sendLink(.announce, 0);
                        std.log.info("headset service handshake complete", .{});
                    }
                    s.connected = true;
                },
                .disconnected, .refused => return error.PeerClosed,
                else => {},
            }
            if (u.release != 0 and u.release == s.remote) {
                s.remote = 1;
                if (s.pch) |p| p.channel.store(s.remote, .release);
            }
            if (u.allocate != 0) {
                s.remote = u.allocate;
                if (s.pch) |p| p.channel.store(s.remote, .release);
                try s.sendLink(.reset, s.remote);
            }
            if (u.has_event) try s.event(bytes, u.event, false, 0, &b);
        } else if (s.connected) {
            if (ch == 6) {
                if (s.audio_worker) |audio| audio.microphone(bytes);
                return;
            }
            if (ch != 1 and ch != 7) {
                if (bytes.len == 2 and bytes[0] == 0xbd and bytes[1] == 1) s.keyframe();
                return;
            }
            var r: peer.Routed = undefined;
            if (peer.switchPacket(.from(bytes), ch == 7, &r) == 1) try s.event(bytes, r.event, r.is_request, r.request_id, &b);
        }
    }
    fn features(s: *Session) vr.Features {
        // A background vrserver can reconnect while the headset is restoring its desktops.
        // PICO switches to XR as soon as this session reports Connected.
        return .{ .face_mode = s.opts.face_mode, .face = !s.opts.no_face_tracking, .hand = !s.opts.no_hand_tracking, .eye = !s.opts.no_eye_tracking, .connected = s.vr_requested and s.driver != null and s.driver.?.connected.load(.acquire) };
    }
    fn backend(s: *Session) u32 {
        return switch (s.opts.encoder) {
            .nvenc => 2,
            .vaapi => 1,
            .software => 3,
            .auto => if (s.hw.nvenc) 2 else if (s.hw.render_node[0] != 0) 1 else 3,
        };
    }
    fn route(ctx: *anyopaque, k: u8, ptr: [*]const u8, n: usize, ch: u8) callconv(.c) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        const id = ptr[0..n];
        if (k == 1 and std.mem.eql(u8, id, "speaker")) {
            if (s.audio_worker) |audio| audio.channel.store(ch, .release);
            return;
        }
        if (k == 2) {
            if (s.driver) |d| d.event_channel.store(ch, .release);
            return;
        }
        if (k != 0) return;
        for (s.screens.items) |*screen| {
            if (!std.mem.eql(u8, id, &screen.stream_id)) continue;
            if (screen.worker) |worker| {
                if (worker.channels[0].swap(ch, .acq_rel) != ch) worker.keyframe();
            }
            std.log.info("headset assigned display {d} to channel {d}", .{ screen.display, ch });
            return;
        }
        if (s.media_worker) |m| {
            const i: usize = if (std.mem.eql(u8, id, "left_eye")) 0 else if (m.vr and std.mem.eql(u8, id, "right_eye")) 1 else return;
            std.log.info("headset assigned video channel {d}", .{ch});
            if (m.channels[i].swap(ch, .acq_rel) != ch) m.keyframe();
        }
    }
    fn publish(s: *Session, content: i32, video: []const params.Video, b: *Batch) !void {
        // Receiver channel numbers belong to this offer. The headset may reuse an
        // old speaker channel for video before its acknowledgement reaches us.
        if (s.audio_worker) |audio| audio.channel.store(0, .release);
        if (s.driver) |d| d.event_channel.store(0, .release);
        if (s.media_worker) |m| for (&m.channels) |*ch| ch.store(0, .release);
        for (s.screens.items) |screen| {
            if (screen.worker) |worker| worker.channels[0].store(0, .release);
        }
        s.offer_id = try uuid();
        s.offer_len = s.offer_id.len;
        s.content = content;
        s.offered_vr = content == 2;
        const audio = [_]params.Endpoint{ .{ .id = .from("speaker"), .channel = 5, .direction = 1 }, .{ .id = .from("microphone"), .channel = 6, .direction = 2 } };
        const event_stream = [_]params.Endpoint{.{ .id = .from("tracking"), .channel = 7, .direction = 3 }};
        if (!params.encode(&.{ .request = .from(&s.offer_id), .session = .from(&s.session_id), .description = .from(if (s.offered_vr) "steamvr" else "desktop"), .config = .from(s.config), .connection = s.connType(), .content = content, .video = video.ptr, .video_count = video.len, .audio = &audio, .audio_count = audio.len, .events = &event_stream, .event_count = event_stream.len, .channels = 2, .depth = 16, .rate = 48000 }, b, Batch.reserve)) return error.Encode;
        try b.flush(s, s.remote);
    }
    fn offerVr(s: *Session, fmt: params.Format, b: *Batch) !void {
        s.stopVideo();
        const video = [_]params.Video{ .{ .id = .from("left_eye"), .description = .from("left_eye"), .format = fmt, .channel = 2 }, .{ .id = .from("right_eye"), .description = .from("right_eye"), .format = fmt, .channel = 3 } };
        try s.publish(2, if (s.mode.dp) &.{} else &video, b);
        if (!s.mode.dp) s.media_worker = try media.Media.start(s.conn, s.opts, fmt, true, s.backend(), 0, null, null);
        if (s.audio_worker == null) s.audio_worker = @import("host_audio.zig").Audio.start(s.conn) catch null;
        if (s.driver) |d| d.setMode(s.mode, fmt, s.backend());
    }
    fn addScreen(s: *Session, display: usize, fmt: params.Format) !void {
        for (s.screens.items) |*screen| {
            if (screen.display != display) continue;
            if (!std.meta.eql(screen.format, fmt)) {
                if (screen.worker) |worker| worker.stop();
                screen.worker = null;
                screen.format = fmt;
            }
            return;
        }
        for (2..254) |ch| {
            if (ch >= 5 and ch <= 7) continue;
            for (s.screens.items) |screen| {
                if (screen.channel == ch) break;
            } else {
                try s.screens.append(a, .{ .display = display, .stream_id = try uuid(), .channel = @intCast(ch), .format = fmt });
                return;
            }
        }
        return error.NoVideoChannel;
    }
    fn removeScreen(s: *Session, display: usize) bool {
        for (s.screens.items, 0..) |screen, i| {
            if (screen.display != display) continue;
            if (screen.worker) |worker| worker.stop();
            _ = s.screens.orderedRemove(i);
            return true;
        }
        return false;
    }
    fn offerScreens(s: *Session, b: *Batch) !void {
        const mem = b.arena.allocator();
        const video = try mem.alloc(params.Video, s.screens.items.len);
        for (s.screens.items, video) |*screen, *v| {
            v.* = .{ .id = .from(&screen.stream_id), .description = .from(try std.fmt.allocPrint(mem, "{d}", .{screen.display})), .channel = screen.channel, .format = screen.format };
        }
        std.log.info("publishing desktop session with {d} video streams", .{video.len});
        if (video.len == 0) s.stopVideo();
        try s.publish(if (video.len == 0) 0 else 1, video, b);
        if (video.len == 0) return;
        for (s.screens.items) |*screen| {
            if (screen.worker != null) continue;
            const virt: ?*displays.Virtual = for (s.virtuals.items) |v| {
                if (v.id == screen.display) break v;
            } else null;
            if (virt == null and screen.display >= 10001) return error.UnknownVirtualDisplay;
            screen.worker = try media.Media.start(s.conn, s.opts, screen.format, false, s.backend(), screen.display, s.monitors, virt);
        }
        s.prepareInput();
        if (!s.opts.no_pch and s.pch == null and media.env("WAYLAND_DISPLAY").len > 0) s.start_pch = true;
        if (s.audio_worker == null) s.audio_worker = @import("host_audio.zig").Audio.start(s.conn) catch null;
    }
    fn event(s: *Session, bytes: []const u8, parts: events.Parts, wrapped: bool, id: u32, b: *Batch) !void {
        var it = std.mem.splitBackwardsScalar(u8, bytes[parts.name.offset..][0..parts.name.length], '.');
        const name = View.from(it.first());
        const body = View.from(bytes[parts.contents.offset..][0..parts.contents.length]);
        const action = sw.dispatch(name);
        if (std.mem.endsWith(u8, name.slice(), "Request") and action.group != .other) std.log.info("headset request {s}", .{name.slice()});
        switch (action.group) {
            .app => {
                if (action.op == .get_vr and s.driver == null) s.driver = @import("host_tracking.zig").Driver.start(s.conn, s.opts) catch null;
                const info = sw.Identity{ .id = s.info.device_id, .name = s.info.device_name, .os = s.info.os, .version = .from("10.0.22631") };
                const app = sw.App{ .platform = s.info.os, .gpu = .from(std.mem.sliceTo(&s.hw.gpu, 0)), .cpu = .from(std.mem.sliceTo(&s.hw.cpu, 0)), .memory = .from(std.mem.sliceTo(&s.hw.memory, 0)), .config = .from(s.config) };
                const tag = @backingInt(action.op);
                var hmd: sw.Identity = undefined;
                const got = sw.readPeer(tag, body, &hmd);
                if ((action.op == .permission or action.op == .connect) and got == 1) {
                    if (@import("portal_grant.zig").device(hmd.id.slice())) |id_hash| s.grant_peer = id_hash;
                }
                const p = sw.Peer{ .host = info, .app = &app, .hmd = if (got == 1) &hmd else null, .connection = s.connType(), .accepted = true };
                if (!sw.reply(tag, body, if (tag < 3) &p else null, if (s.offered_vr and s.offer_len > 0) 3 else if (s.features().connected) 2 else 1, wrapped, id, b, Batch.reserve)) return;
                if (action.op == .disconnect or action.op == .stop_driver) {
                    s.vr_requested = false;
                    s.stopMedia();
                }
            },
            .desktop => try s.desktopEvent(name, body, wrapped, id, b),
            .vr => {
                if (s.driver == null) s.driver = @import("host_tracking.zig").Driver.start(s.conn, s.opts) catch null;
                var req: vr.Request = undefined;
                if (vr.parse(name, body, s.mode, &req) != 1) return;
                s.mode = req.mode;
                switch (req.op) {
                    .launch, .initialize, .start => s.vr_requested = true,
                    .stop => s.vr_requested = false,
                    else => {},
                }
                if (req.op == .launch and !s.features().connected) displays.command(&.{ "xdg-open", "steam://rungameid/250820" }) catch |e| {
                    s.vr_requested = false;
                    const failure = View.from(@errorName(e));
                    _ = vr.finish(&req, s.features(), &failure, wrapped, id, b, Batch.reserve);
                    return b.flush(s, if (wrapped) 1 else s.remote);
                };
                if (req.op == .start or ((req.op == .rate or req.op == .half) and s.offer_len > 0 and s.offered_vr)) {
                    const fmt = params.stereoFormat(s.mode.width, s.mode.height, s.mode.fps, s.opts.vr_bitrate, @backingInt(s.opts.codec), @backingInt(s.opts.package), s.mode.half, s.opts.bit_depth_10);
                    try s.offerVr(fmt, b);
                }
                if (req.op == .stop) {
                    s.stopVideo();
                    try s.publish(0, &.{}, b);
                }
                const vr_features = s.features();
                if (!vr.finish(&req, vr_features, null, wrapped, id, b, Batch.reserve)) return;
                if (req.op == .launch or req.op == .stop) s.driver_seen = vr_features.connected;
            },
            .focus => {
                if (s.pch) |p| {
                    if (s.handover.active != p.active.load(.acquire)) input.setHandover(&s.handover, p.active.load(.acquire));
                }
                var effect: input.PchEffect = undefined;
                _ = input.peerHandover(&s.handover, name, body, &effect, b, Batch.reserve);
                if (effect == .enabled and s.screens.items.len != 0 and !s.opts.no_pch and media.env("WAYLAND_DISPLAY").len > 0) {
                    if (s.pch == null or s.pch.?.finished.load(.acquire)) s.start_pch = true;
                }
                if (s.pch) |p| switch (effect) {
                    .unfocused => {
                        const req = try messages.decode(T("PCHRequestEvent"), b.arena.allocator(), body.slice());
                        if (!p.giveBackAt(req.cursor_screen_object_id, req.mouse_position_x, req.mouse_position_y, s.pointer_layout.items, false)) p.giveBack();
                    },
                    .release, .disabled => p.giveBack(),
                    else => {},
                };
            },
            .other => {
                if (std.mem.eql(u8, name.slice(), "SetStreamingSessionParamResponse") and s.offer_len > 0) {
                    const key = View.from(s.offer_id[0..s.offer_len]);
                    const done = params.confirm(&.{ .request = key, .session = .from(&s.session_id), .event = .from("tracking"), .content = s.content }, body.ptr, body.len, s, route);
                    std.log.info("session offer confirmation {d}", .{done});
                    if (done == 2) _ = vr.confirm(s.features(), b, Batch.reserve);
                } else if (std.mem.eql(u8, name.slice(), "UpdateDesktopStreamingStatisticsEvent")) {
                    const now = capture.millis();
                    if (now - s.last_stats >= 30000) {
                        const stats = try messages.decode(T("UpdateDesktopStreamingStatisticsEvent"), b.arena.allocator(), body.slice());
                        std.log.info("headset desktop stats fps={d} bitrate={d} kbps delay={d}", .{ stats.frame_rate, stats.bitrate_kbps, stats.total_delay });
                        for (stats.video_stream_stats.items) |stream| {
                            std.log.info("headset desktop stream {d}x{d} fps={d} bitrate={d} kbps", .{ stream.width, stream.height, stream.frame_rate, stream.bitrate_kbps });
                        }
                        s.last_stats = now;
                    }
                } else if (inputKinds.get(name.slice())) |kind| {
                    if (s.screens.items.len == 0 or s.offered_vr) return;
                    if (s.pch) |p| {
                        const active = p.active.load(.acquire);
                        if (s.handover.active != active) input.setHandover(&s.handover, active);
                        if (active) {
                            var cursor: input.Cursor = undefined;
                            if (try input.desktopPress(kind, body.slice(), b.arena.allocator())) |press| {
                                if (!p.giveBackTo(press, s.pointer_layout.items, true)) return;
                            } else {
                                if (kind == 0 and input.handoverMotion(&s.handover, body.ptr, body.len, &cursor)) _ = p.giveBackTo(cursor, s.pointer_layout.items, false);
                                return;
                            }
                        }
                    }
                    s.prepareInput();
                    if (s.input_fd >= 0) input.dispatch(s.input_fd, kind, body.slice(), s.pointer_layout.items) catch |err| {
                        std.log.warn("desktop input {s}: {s}", .{ name.slice(), @errorName(err) });
                    };
                } else if (s.driver) |d| d.update(name.slice(), body.slice(), s.media_worker);
            },
        }
        try b.flush(s, if (wrapped) 1 else s.remote);
    }
    fn prepareInput(s: *Session) void {
        if (s.input_fd >= 0) return;
        const now = capture.millis();
        if (now < s.input_retry_at) return;
        s.input_retry_at = now + 5000;
        const linux = std.os.linux;
        const fd = linux.openat(linux.AT.FDCWD, "/dev/uinput", .{ .ACCMODE = .WRONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
        if (linux.errno(fd) != .SUCCESS) {
            std.log.warn("cannot open /dev/uinput for headset input: {t}", .{linux.errno(fd)});
            return;
        }
        const rc = input.setup(@intCast(fd));
        if (rc < 0) {
            std.log.warn("cannot create headset input device: {t}", .{std.c.errno(rc)});
            _ = std.c.close(@intCast(fd));
            return;
        }
        s.input_fd = @intCast(fd);
        std.log.info("headset desktop input device ready", .{});
    }
    fn pointerOutput(ctx: *anyopaque, name: [*]const u8, len: usize, r: *const outputs.Record) callconv(.c) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        const display = if (r.managed) for (s.virtuals.items) |v| {
            if (std.mem.eql(u8, v.name, name[0..len])) break v.id;
        } else return else blk: {
            if (s.monitors) |m| break :blk m.idFor(name[0..len]) orelse 0;
            s.physical_count += 1;
            break :blk s.physical_count;
        };
        s.pointer_layout.append(a, .{ .id = display, .rect = .{ .x = r.geometry.x, .y = r.geometry.y, .width = r.logical_width, .height = r.logical_height } }) catch {};
    }
    fn refreshPointerLayout(s: *Session) void {
        s.physical_count = 0;
        s.pointer_layout.clearRetainingCapacity();
        _ = outputs.readLayout(2, s, pointerOutput);
        if (s.pch) |p| p.setDisplays(s.pointer_layout.items) catch std.log.warn("could not update pointer capture layout", .{});
    }
    fn canStream(s: *Session, display: usize) bool {
        if (display >= 10001) {
            for (s.virtuals.items) |v| if (v.id == display) return true;
            return false;
        }
        if (s.monitors) |m| _ = m.source(display) catch return false;
        return display != 0;
    }
    fn virtualRecord(r: *Records, v: *displays.Virtual) !void {
        const id = try std.fmt.allocPrint(r.allocator, "{d}", .{v.id});
        if (r.filter.len != 0 and !std.mem.eql(u8, r.filter, id)) return;
        var res: T("Resolution") = .{ .width = @floatFromInt(v.width), .height = @floatFromInt(v.height), .scale = 1 };
        const origin = if (r.monitors) |m| m.origin else [2]f64{ 0, 0 };
        var info: T("DisplayInfo") = .{ .display_id = id, .origin_x = v.origin_x - @as(f32, @floatCast(origin[0])), .origin_y = v.origin_y - @as(f32, @floatCast(origin[1])), .display_name = v.name, .display_type = .kDisplayTypePICOVirtual, .connected = true, .capturable = true, .current_resolution = &res, .refresh_rate_khz = @intCast(v.fps * 1000) };
        try info.resolution_list.append(r.allocator, res);
        try r.encode(&info);
    }
    fn desktopEvent(s: *Session, name: View, body: View, wrapped: bool, id: u32, b: *Batch) !void {
        const mem = b.arena.allocator();
        var args: Records = .{ .allocator = mem };
        var result: Records = .{ .allocator = mem, .monitors = s.monitors };
        var req: desktop.Request = undefined;
        if (desktop.parse(name, body, &req, &args, Records.append) != 1) return;
        var failure: ?View = null;
        switch (req.op) {
            .detect, .launch => {
                result.filter = req.display.slice();
                _ = outputs.readLayout(2, &result, Records.display);
                for (s.virtuals.items) |v| try virtualRecord(&result, v);
                if (result.failed or (req.op == .launch and result.items.items.len == 0)) failure = .from("Display unavailable");
            },
            .add => {
                try s.virtuals.ensureUnusedCapacity(a, 1);
                const v = try a.create(displays.Virtual);
                if (displays.Virtual.create(s.next_virtual, req.fps, s.conn.wake)) |out| {
                    v.* = out;
                    s.next_virtual += 1;
                    s.virtuals.appendAssumeCapacity(v);
                    v.refreshOrigin();
                    try virtualRecord(&result, v);
                } else |err| {
                    a.destroy(v);
                    std.log.warn("add virtual screen failed: {s}", .{@errorName(err)});
                    failure = .from(@errorName(err));
                }
            },
            .close => {
                for (args.items.items) |item| {
                    const display = std.fmt.parseInt(usize, item.slice(), 10) catch continue;
                    for (s.virtuals.items, 0..) |v, i| {
                        if (v.id != display) continue;
                        if (s.removeScreen(display)) try s.offerScreens(b);
                        _ = s.virtuals.orderedRemove(i);
                        v.destroy();
                        a.destroy(v);
                        try result.items.append(mem, item);
                        break;
                    }
                }
            },
            .stop => {
                if (!s.offered_vr and s.screens.items.len > 0) {
                    if (req.all) {
                        while (s.screens.items.len > 0) _ = s.removeScreen(s.screens.items[s.screens.items.len - 1].display);
                    } else for (args.items.items) |item| {
                        _ = s.removeScreen(std.fmt.parseInt(usize, item.slice(), 10) catch continue);
                    }
                    try s.offerScreens(b);
                }
            },
            .start, .change => {
                const Param = T("DisplayStreamingParam");
                var accepted: usize = 0;
                const default_id = if (s.monitors) |m| m.primary else 1;
                for (0..@max(1, args.items.items.len)) |i| {
                    var param = if (args.items.items.len == 0) Param{ .display_id = try std.fmt.allocPrint(mem, "{d}", .{default_id}) } else try messages.decode(Param, mem, args.items.items[i].slice());
                    const display = std.fmt.parseInt(usize, param.display_id, 10) catch {
                        failure = .from("Invalid display ID");
                        continue;
                    };
                    if (!s.canStream(display)) {
                        var reason = messages.schema.@"ps_rpc.Result"{ .result_code = -1, .description = "Display is not shared" };
                        param.reason = &reason;
                        try result.encode(&param);
                        continue;
                    }
                    if (accepted == 0 and s.offered_vr) {
                        s.vr_requested = false;
                        s.stopVideo();
                    }
                    accepted += 1;
                    const res = param.resolution orelse &T("Resolution"){};
                    var fmt: capture.Format = undefined;
                    capture.negotiate(res.width, res.height, 0, 0, param.frame_rate, param.bitrate_kbps, s.opts.desktop_fps, s.opts.desktop_bitrate, &fmt);
                    var normalized: T("Resolution") = .{ .width = @floatFromInt(fmt.width), .height = @floatFromInt(fmt.height), .scale = 1 };
                    param.resolution = &normalized;
                    param.rotation_clockwise_degree = 0;
                    param.frame_rate = @intCast(if (param.frame_rate > 1000) fmt.fps * 1000 else fmt.fps);
                    param.bitrate_kbps = @intCast(fmt.bitrate);
                    var success = messages.schema.@"ps_rpc.Result"{ .description = "Success" };
                    param.reason = &success;
                    try result.encode(&param);
                    try s.addScreen(display, .{ .codec = @backingInt(s.opts.codec), .packet = @backingInt(s.opts.package), .width = @intCast(fmt.width), .height = @intCast(fmt.height), .render_width = @intCast(fmt.width), .render_height = @intCast(fmt.height), .bitrate = @intCast(fmt.bitrate), .fps = @intCast(fmt.fps), .bit_depth = 0 });
                }
                if (accepted > 0) {
                    try s.offerScreens(b);
                } else if (failure == null) failure = .from("No requested display is shared");
            },
        }
        if ((req.op == .detect or req.op == .add or req.op == .close) and failure == null) s.refreshPointerLayout();
        if (req.op == .detect and failure == null) {
            const infos = try mem.alloc(T("DisplayInfo"), result.items.items.len);
            for (infos, result.items.items) |*info, item| info.* = try messages.decode(T("DisplayInfo"), mem, item.slice());
            std.mem.sort(T("DisplayInfo"), infos, {}, struct {
                fn less(_: void, l: T("DisplayInfo"), r: T("DisplayInfo")) bool {
                    return l.origin_x < r.origin_x or (l.origin_x == r.origin_x and l.origin_y < r.origin_y);
                }
            }.less);
            result.items.clearRetainingCapacity();
            for (infos) |*info| try result.encode(info);
            if (!desktop.finish(req.op, req.id, result.items.items.ptr, result.items.items.len, null, wrapped, id, b, Batch.reserve)) return error.Encode;
            try b.flush(s, if (wrapped) 1 else s.remote);
            if (!desktop.updateLayout(result.items.items.ptr, result.items.items.len, b, Batch.reserve)) return error.Encode;
            for (infos) |info| {
                const res = info.current_resolution orelse continue;
                if (!desktop.windowMap(.from(info.display_id), info.origin_x, info.origin_y, &.{ res.width, res.height }, b, Batch.reserve)) return error.Encode;
            }
            return b.flush(s, s.remote);
        }
        if (!desktop.finish(req.op, req.id, result.items.items.ptr, result.items.items.len, if (failure) |*v| v else null, wrapped, id, b, Batch.reserve)) return error.Encode;
    }
};
const inputKinds = std.StaticStringMap(u8).initComptime(.{ .{ "MotionEvent", 0 }, .{ "MultiMotionEvent", 1 }, .{ "MultipleTouchEvent", 2 }, .{ "InputDeviceEvent", 3 } });
