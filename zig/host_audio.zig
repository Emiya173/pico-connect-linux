const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const host = @import("host.zig");
const a = host.alloc;
const pcm = [_][]const u8{ "--raw", "--format=s16", "--rate=48000", "--channels=2", "--latency=10ms" };
const Route = struct {
    mem: std.mem.Allocator,
    io: std.Io,
    original: []const u8 = "",
    sink_id: []const u8 = "",
    previous: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn pactl(r: *Route, args: []const []const u8) ![]const u8 {
        const argv = try std.mem.concat(r.mem, []const u8, &.{ &.{"pactl"}, args });
        const result = try std.process.run(r.mem, r.io, .{ .argv = argv, .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } } });
        if (result.term != .exited or result.term.exited != 0) return error.AudioRoutingFailed;
        return std.mem.trim(u8, result.stdout, " \t\r\n");
    }
    fn save(r: *Route) !void {
        r.original = try r.pactl(&.{"get-default-sink"});
        var devices: std.StringHashMapUnmanaged([]const u8) = .empty;
        var sinks = std.mem.tokenizeScalar(u8, try r.pactl(&.{ "list", "short", "sinks" }), '\n');
        while (sinks.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const id = fields.next() orelse continue;
            const name = fields.next() orelse continue;
            if (std.mem.eql(u8, name, r.original) or std.mem.startsWith(u8, name, "alsa_output.") or std.mem.startsWith(u8, name, "bluez_output.") or std.mem.startsWith(u8, name, "bluez_sink.")) try devices.put(r.mem, id, name);
        }
        var inputs = std.mem.tokenizeScalar(u8, try r.pactl(&.{ "list", "short", "sink-inputs" }), '\n');
        while (inputs.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const id = fields.next() orelse continue;
            const device = devices.get(fields.next() orelse continue) orelse continue;
            try r.previous.put(r.mem, id, device);
        }
    }
    fn activate(r: *Route, name: []const u8, stop: c_int) !void {
        for (0..35) |_| {
            var lines = std.mem.tokenizeScalar(u8, try r.pactl(&.{ "list", "short", "sinks" }), '\n');
            while (lines.next()) |line| {
                var cols = std.mem.tokenizeAny(u8, line, " \t");
                const id = cols.next() orelse continue;
                if (std.mem.eql(u8, cols.next() orelse continue, name)) {
                    r.sink_id = id;
                    break;
                }
            }
            if (r.sink_id.len != 0) break;
            if (host.wait(stop, 30)) return error.Cancelled;
        } else return error.NoHeadsetSink;
        _ = try r.pactl(&.{ "set-default-sink", name });
        var entries = r.previous.keyIterator();
        while (entries.next()) |id| _ = r.pactl(&.{ "move-sink-input", id.*, name }) catch continue;
        std.log.info("desktop audio routed to {s}", .{name});
    }
    fn restore(r: *Route, name: []const u8) void {
        var target = r.pactl(&.{"get-default-sink"}) catch r.original;
        if (std.mem.eql(u8, name, target)) {
            target = r.original;
            _ = r.pactl(&.{ "set-default-sink", target }) catch {};
        }
        var lines = std.mem.tokenizeScalar(u8, r.pactl(&.{ "list", "short", "sink-inputs" }) catch return, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const id = fields.next() orelse continue;
            if (!std.mem.eql(u8, fields.next() orelse continue, r.sink_id)) continue;
            _ = r.pactl(&.{ "move-sink-input", id, r.previous.get(id) orelse target }) catch continue;
        }
        std.log.info("desktop audio returned to {s}", .{target});
    }
};
pub const Audio = struct {
    conn: *host.Connection,
    channel: std.atomic.Value(u8) = .init(0),
    wake: c_int,
    mic: [2]c_int,
    capture_thread: std.Thread = undefined,
    play_thread: std.Thread = undefined,
    pub fn start(conn: *host.Connection) !*Audio {
        const self = try a.create(Audio);
        errdefer a.destroy(self);
        self.* = .{ .conn = conn, .wake = try host.eventfd(), .mic = undefined };
        errdefer _ = c.close(self.wake);
        if (c.socketpair(c.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &self.mic) < 0) return error.Socket;
        errdefer for (self.mic) |fd| {
            _ = c.close(fd);
        };
        self.capture_thread = try std.Thread.spawn(.{}, capture, .{self});
        errdefer {
            host.signal(self.wake);
            self.capture_thread.join();
        }
        self.play_thread = try std.Thread.spawn(.{}, play, .{self});
        return self;
    }
    pub fn stop(self: *Audio) void {
        host.signal(self.wake);
        self.capture_thread.join();
        self.play_thread.join();
        for (self.mic) |fd| {
            _ = c.close(fd);
        }
        _ = c.close(self.wake);
        a.destroy(self);
    }
    pub fn microphone(self: *Audio, data: []const u8) void {
        // Drop a full PCM block if playback cannot keep up. Keep writes sample-aligned.
        if (data.len % 4 != 0) return;
        _ = c.send(self.mic[0], data.ptr, data.len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
    }
    fn ioContext() std.Io.Threaded {
        return .init(a, .{ .environ = .{ .block = .{ .slice = std.mem.span(c.environ) } } });
    }
    fn capture(self: *Audio) void {
        var threaded = ioContext();
        defer threaded.deinit();
        const io = threaded.io();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var route = Route{ .mem = arena.allocator(), .io = io };
        route.save() catch |err| {
            std.log.warn("read playback route: {s}", .{@errorName(err)});
            return;
        };
        const name = std.fmt.allocPrint(route.mem, "PICO_Headset_Audio_{d}", .{linux.getpid()}) catch return;
        const props = std.fmt.allocPrint(route.mem, "{{ media.class = Audio/Sink node.name = {s} node.description = \"PICO Headset Audio\" node.virtual = true audio.position = [ FL FR ] }}", .{name}) catch return;
        var child = std.process.spawn(io, .{ .argv = &(.{ "pw-cat", "--record" } ++ pcm ++ .{ "--target=0", "-P", props, "-" }), .stdin = .ignore, .stdout = .pipe }) catch return;
        defer @import("ffmpeg.zig").reap(&child, io);
        route.activate(name, self.wake) catch |err| {
            std.log.warn("route desktop audio: {s}", .{@errorName(err)});
            return;
        };
        defer route.restore(name);
        var buf: [1920]u8 = undefined;
        var used: usize = 0;
        var fds = [_]c.pollfd{ .{ .fd = self.wake, .events = c.POLL.IN }, .{ .fd = child.stdout.?.handle, .events = c.POLL.IN } };
        while (c.poll(&fds, 2, -1) > 0 and fds[0].revents == 0) {
            const n = c.read(fds[1].fd, buf[used..].ptr, buf.len - used);
            if (n <= 0) return;
            used += @intCast(n);
            if (used == buf.len) {
                _ = self.conn.sendRouted(&self.channel, "", &buf) catch return;
                used = 0;
            }
        }
    }
    fn play(self: *Audio) void {
        var threaded = ioContext();
        defer threaded.deinit();
        const io = threaded.io();
        // Delay creating a virtual sink until there actually is microphone PCM.
        var fds = [_]c.pollfd{ .{ .fd = self.wake, .events = c.POLL.IN }, .{ .fd = self.mic[1], .events = c.POLL.IN } };
        if (c.poll(&fds, 2, -1) <= 0 or fds[0].revents != 0) return;
        const list = std.process.run(a, io, .{ .argv = &.{ "pactl", "list", "short", "sinks" } }) catch return;
        defer a.free(list.stdout);
        defer a.free(list.stderr);
        if (std.mem.indexOf(u8, list.stdout, "PICO_Headset_Mic") == null) {
            const create = std.process.run(a, io, .{ .argv = &.{ "pactl", "load-module", "module-null-sink", "sink_name=PICO_Headset_Mic", "rate=48000", "channels=2" } }) catch return;
            defer a.free(create.stdout);
            defer a.free(create.stderr);
            if (create.term != .exited or create.term.exited != 0) return;
        }
        var child = std.process.spawn(io, .{ .argv = &(.{ "pw-cat", "--playback" } ++ pcm ++ .{ "--target", "PICO_Headset_Mic", "-P", "node.dont-reconnect=true", "-" }), .stdin = .{ .file = .{ .handle = self.mic[1], .flags = .{ .nonblocking = false } } }, .stdout = .ignore }) catch return;
        defer @import("ffmpeg.zig").reap(&child, io);
        _ = host.wait(self.wake, -1);
    }
};
