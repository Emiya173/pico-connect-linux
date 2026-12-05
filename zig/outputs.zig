const std = @import("std");

const Mode = struct {
    width: u32,
    height: u32,
    refresh: f64,
    current: bool = false,
};
const Position = struct { x: i32, y: i32 };
const Output = struct {
    name: []const u8,
    enabled: bool,
    primary: bool = false,
    position: ?Position = null,
    modes: []const Mode = &.{},
    scale: f64 = 1,
    transform: []const u8 = "normal",
};
const Geometry = extern struct {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    scale: f64,
    refresh_mhz: i32,
    clockwise: i32,
    primary: bool = false,
};

fn geometry(output: Output) ?Geometry {
    if (!output.enabled or output.name.len == 0 or !std.math.isFinite(output.scale) or output.scale < 0.25) return null;
    const pos = output.position orelse return null;
    const rotation = if (std.mem.startsWith(u8, output.transform, "flipped-")) output.transform[8..] else output.transform;
    const ccw: i32 = if (std.mem.eql(u8, rotation, "normal") or std.mem.eql(u8, rotation, "flipped"))
        0
    else
        std.fmt.parseInt(i32, rotation, 10) catch return null;
    if (ccw != 0 and ccw != 90 and ccw != 180 and ccw != 270) return null;
    const transpose = ccw == 90 or ccw == 270;
    for (output.modes) |mode| {
        if (!mode.current or mode.width == 0 or mode.height == 0) continue;
        if (!std.math.isFinite(mode.refresh) or mode.refresh <= 0 or mode.refresh > 10000) return null;
        return .{
            .primary = output.primary,
            .x = pos.x,
            .y = pos.y,
            .width = if (transpose) mode.height else mode.width,
            .height = if (transpose) mode.width else mode.height,
            .scale = output.scale,
            .refresh_mhz = @intFromFloat(@round(mode.refresh * 1000)),
            .clockwise = @mod(360 - ccw, 360),
        };
    }
    return null;
}

const Emit = *const fn (*anyopaque, [*]const u8, usize, *const Geometry) callconv(.c) void;

pub fn parse(data: [*]const u8, len: usize, context: *anyopaque, emit: Emit) callconv(.c) bool {
    const parsed = std.json.parseFromSlice([]const Output, std.heap.c_allocator, data[0..len], .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    for (parsed.value) |output| {
        const g = geometry(output) orelse continue;
        emit(context, output.name.ptr, output.name.len, &g);
    }
    return true;
}

test "portrait monitor reports transformed physical size and original logical origin" {
    const g = geometry(.{ .name = "DP-2", .enabled = true, .position = .{ .x = -1067, .y = 0 }, .scale = 1.5, .transform = "90", .modes = &.{.{ .width = 2560, .height = 1600, .refresh = 160, .current = true }} }).?;
    try std.testing.expectEqual(@as(u32, 1600), g.width);
    try std.testing.expectEqual(@as(u32, 2560), g.height);
    try std.testing.expectEqual(@as(i32, -1067), g.x);
    try std.testing.expectEqual(@as(i32, 270), g.clockwise);
}

const Value = std.json.Value;
fn get(obj: Value, key: []const u8) Value {
    return if (obj == .object) obj.object.get(key) orelse .null else .null;
}
fn number(v: Value, fallback: f64) f64 {
    return switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => if (std.math.isFinite(v.float)) v.float else fallback,
        else => fallback,
    };
}
fn string(v: Value) []const u8 {
    return if (v == .string) v.string else "";
}

pub fn kscreen(data: [*]const u8, len: usize, ctx: *anyopaque, emit: Emit) callconv(.c) bool {
    const parsed = std.json.parseFromSlice(Value, std.heap.c_allocator, data[0..len], .{}) catch return false;
    defer parsed.deinit();
    const outputs = get(parsed.value, "outputs");
    if (outputs != .array) return false;
    for (outputs.array.items) |out| {
        const connected = get(out, "connected");
        const enabled = get(out, "enabled");
        const name = string(get(out, "name"));
        if (connected != .bool or !connected.bool or enabled != .bool or !enabled.bool or name.len == 0) continue;
        const pos = get(out, "pos");
        const size = get(out, "size");
        const w = number(get(size, "width"), 1920);
        const h = number(get(size, "height"), 1080);
        if (w < 1 or h < 1 or w > 65535 or h > 65535) continue;
        const modes = get(out, "modes");
        const current = get(out, "currentModeId");
        var refresh: f64 = 60;
        if (modes == .array) for (modes.array.items) |mode| {
            const id = get(mode, "id");
            const matched = switch (current) {
                .string => id == .string and std.mem.eql(u8, id.string, current.string),
                .integer => id == .integer and id.integer == current.integer,
                else => false,
            };
            if (matched) {
                const hz = number(get(mode, "refreshRate"), 60);
                if (hz > 0 and hz < 10000) refresh = hz;
                break;
            }
        };
        const rotation = get(out, "rotation");
        const g: Geometry = .{ .x = std.math.lossyCast(i32, @round(number(get(pos, "x"), 0))), .y = std.math.lossyCast(i32, @round(number(get(pos, "y"), 0))), .width = @intFromFloat(w), .height = @intFromFloat(h), .scale = @max(0.25, number(get(out, "scale"), 1)), .refresh_mhz = @intFromFloat(@round(refresh * 1000)), .primary = number(get(out, "priority"), 99) == 1, .clockwise = if (rotation == .integer) switch (rotation.integer) {
            2 => 270,
            4 => 180,
            8 => 90,
            else => 0,
        } else 0 };
        emit(ctx, name.ptr, name.len, &g);
    }
    return true;
}

fn x11Geometry(token: []const u8) ?Geometry {
    const x = std.mem.findScalar(u8, token, 'x') orelse return null;
    const a = std.mem.findAny(u8, token[x + 1 ..], "+-") orelse return null;
    const y = x + 1 + a;
    const b = std.mem.findAny(u8, token[y + 1 ..], "+-") orelse return null;
    const z = y + 1 + b;
    const width = std.fmt.parseInt(u32, token[0..x], 10) catch return null;
    const height = std.fmt.parseInt(u32, token[x + 1 .. y], 10) catch return null;
    if (width == 0 or height == 0) return null;
    return .{ .x = std.fmt.parseInt(i32, token[y..z], 10) catch return null, .y = std.fmt.parseInt(i32, token[z..], 10) catch return null, .width = width, .height = height, .scale = 1, .refresh_mhz = 60000, .clockwise = 0 };
}

pub fn xrandr(data: [*]const u8, len: usize, ctx: *anyopaque, emit: Emit) callconv(.c) bool {
    var lines = std.mem.tokenizeScalar(u8, data[0..len], '\n');
    var name: []const u8 = "";
    var current: ?Geometry = null;
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const first = words.next() orelse continue;
        if (line[0] == ' ' or line[0] == '\t') {
            if (current) |*g| while (words.next()) |rate| {
                const star = std.mem.findScalar(u8, rate, '*') orelse continue;
                const hz = std.fmt.parseFloat(f64, rate[0..star]) catch continue;
                if (std.math.isFinite(hz) and hz > 0 and hz < 10000) g.refresh_mhz = @intFromFloat(@round(hz * 1000));
            };
            continue;
        }
        if (current) |*g| emit(ctx, name.ptr, name.len, g);
        current = null;
        if (!std.mem.eql(u8, words.next() orelse continue, "connected")) continue;
        name = first;
        var primary = false;
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "primary")) primary = true;
            if (x11Geometry(word)) |g| {
                current = g;
                current.?.primary = primary;
                const rotate = words.next() orelse break;
                current.?.clockwise = if (std.mem.eql(u8, rotate, "left")) 270 else if (std.mem.eql(u8, rotate, "right")) 90 else if (std.mem.eql(u8, rotate, "inverted")) 180 else 0;
                break;
            }
        }
    }
    if (current) |*g| emit(ctx, name.ptr, name.len, g);
    return true;
}

const Backend = enum(u8) { wlr, kde, x11, drm };
pub const Record = extern struct {
    geometry: Geometry,
    origin_x: f64 = 0,
    origin_y: f64 = 0,
    logical_width: i32 = 0,
    logical_height: i32 = 0,
    managed: bool = false,
};
const Entry = struct { name: []const u8, record: Record };
const Snapshot = struct {
    a: std.mem.Allocator,
    items: std.ArrayList(Entry) = .empty,
    failed: bool = false,
    fn collect(ctx: *anyopaque, name: [*]const u8, len: usize, g: *const Geometry) callconv(.c) void {
        const self: *Snapshot = @ptrCast(@alignCast(ctx));
        self.add(name[0..len], g.*) catch {
            self.failed = true;
        };
    }
    fn add(self: *Snapshot, name: []const u8, g: Geometry) !void {
        if (!std.unicode.utf8ValidateSlice(name)) return;
        try self.items.append(self.a, .{ .name = try self.a.dupe(u8, name), .record = .{ .geometry = g } });
    }
};

fn isManaged(name: []const u8) bool {
    const prefix = "PICO-Virtual-";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    var id = name[prefix.len..];
    if (id.len == 38 and id[0] == '{' and id[37] == '}') id = id[1..37] else if (id.len == 45 and std.mem.startsWith(u8, id, "urn:uuid:")) id = id[9..];
    if (id.len != 36 and id.len != 32) return false;
    for (id, 0..) |ch, i| {
        if (id.len == 36 and (i == 8 or i == 13 or i == 18 or i == 23)) {
            if (ch != '-') return false;
        } else if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

fn order(backend: Backend, a: Entry, b: Entry) bool {
    if (backend == .wlr) return std.mem.lessThan(u8, a.name, b.name);
    const x = a.record.geometry;
    const y = b.record.geometry;
    return x.x < y.x or (x.x == y.x and x.y < y.y);
}

fn roundEven(v: f64) f64 {
    const low = @floor(v);
    return if (v - low == 0.5 and @mod(low, 2) == 0) low else @round(v - low) + low;
}

fn normalize(entries: []Entry, backend: Backend) void {
    if (entries.len == 0) return;
    if (backend != .wlr) {
        const index = for (entries, 0..) |e, i| {
            if (e.record.geometry.primary) break i;
        } else 0;
        for (entries, 0..) |*e, i| e.record.geometry.primary = i == index;
    }
    if (backend != .drm) std.mem.sort(Entry, entries, backend, order);
    for (entries) |*e| e.record.managed = backend == .wlr and isManaged(e.name);
    var main: usize = 0;
    for (entries, 0..) |e, i| {
        if (e.record.geometry.primary) {
            main = i;
            break;
        }
    } else {
        main = for (entries, 0..) |e, i| {
            if (!e.record.managed) break i;
        } else 0;
    }
    if (std.c.getenv("PICO_PRIMARY_OUTPUT")) |preferred| {
        for (entries, 0..) |e, i| if (!e.record.managed and std.mem.eql(u8, e.name, std.mem.span(preferred))) {
            main = i;
            break;
        };
    }
    const anchor = entries[main].record.geometry;
    for (entries, 0..) |*e, i| {
        const g = e.record.geometry;
        e.record.geometry.primary = i == main;
        const ax: i64 = if (backend == .x11) 0 else anchor.x;
        const ay: i64 = if (backend == .x11) 0 else anchor.y;
        e.record.origin_x = roundEven(@as(f64, @floatFromInt(@as(i64, g.x) - ax)) * anchor.scale);
        e.record.origin_y = roundEven(@as(f64, @floatFromInt(@as(i64, g.y) - ay)) * anchor.scale);
        e.record.logical_width = std.math.lossyCast(i32, @round(@as(f64, @floatFromInt(g.width)) / g.scale));
        e.record.logical_height = std.math.lossyCast(i32, @round(@as(f64, @floatFromInt(g.height)) / g.scale));
    }
}

const EmitRecord = *const fn (*anyopaque, [*]const u8, usize, *const Record) callconv(.c) void;
fn publish(snapshot: *Snapshot, backend: Backend, ctx: *anyopaque, emit: EmitRecord) bool {
    if (snapshot.failed or snapshot.items.items.len == 0) return false;
    normalize(snapshot.items.items, backend);
    for (snapshot.items.items) |*e| emit(ctx, e.name.ptr, e.name.len, &e.record);
    return true;
}

fn decodeSnapshot(backend: Backend, bytes: []const u8, snapshot: *Snapshot) bool {
    const parser = switch (backend) {
        .wlr => &parse,
        .kde => &kscreen,
        .x11 => &xrandr,
        .drm => return false,
    };
    return parser(bytes.ptr, bytes.len, snapshot, Snapshot.collect);
}

pub fn parseLayout(kind: u8, bytes: [*]const u8, len: usize, ctx: *anyopaque, emit: EmitRecord) callconv(.c) bool {
    const backend = std.enums.fromInt(Backend, kind) orelse return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var snapshot: Snapshot = .{ .a = arena.allocator() };
    return decodeSnapshot(backend, bytes[0..len], &snapshot) and publish(&snapshot, backend, ctx, emit);
}

fn drmMode(modes: []const u8) [2]u32 {
    const first = std.mem.trimEnd(u8, std.mem.trim(u8, modes[0 .. std.mem.findScalar(u8, modes, '\n') orelse modes.len], " \r\t"), "ip");
    const split = std.mem.findScalar(u8, first, 'x') orelse return .{ 1920, 1080 };
    const w = std.fmt.parseInt(u32, first[0..split], 10) catch return .{ 1920, 1080 };
    const h = std.fmt.parseInt(u32, first[split + 1 ..], 10) catch return .{ 1920, 1080 };
    return if (w == 0 or h == 0) .{ 1920, 1080 } else .{ w, h };
}

fn drm(io: std.Io, snapshot: *Snapshot) !void {
    const a = snapshot.a;
    const dir = try std.Io.Dir.cwd().openDir(io, "/sys/class/drm", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (try it.next(io)) |e| {
        if (std.mem.startsWith(u8, e.name, "card") and std.mem.findScalar(u8, e.name, '-') != null)
            try names.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, l: []const u8, r: []const u8) bool {
            return std.mem.lessThan(u8, l, r);
        }
    }.less);
    var x: i32 = 0;
    for (names.items) |name| {
        const conn = dir.openDir(io, name, .{}) catch continue;
        defer conn.close(io);
        var buf: [4096]u8 = undefined;
        const state = conn.readFile(io, "status", &buf) catch continue;
        if (!std.mem.eql(u8, "connected", std.mem.trim(u8, state, " \n\r\t"))) continue;
        const mode = drmMode(conn.readFile(io, "modes", &buf) catch "");
        try snapshot.add(try std.fmt.allocPrint(a, "Monitor {d} ({s})", .{ snapshot.items.items.len + 1, name }), .{ .x = x, .y = 0, .width = mode[0], .height = mode[1], .refresh_mhz = 60000, .scale = 1, .clockwise = 0 });
        x +|= std.math.lossyCast(i32, mode[0]);
    }
}

fn newIo() std.Io.Threaded {
    return std.Io.Threaded.init(std.heap.c_allocator, .{ .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
}

fn runCommand(a: std.mem.Allocator, io: std.Io, args: []const []const u8) !std.process.RunResult {
    return std.process.run(a, io, .{ .argv = args, .stdout_limit = .limited(8 * 1024 * 1024), .stderr_limit = .limited(1024 * 1024), .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } } });
}

fn query(mode: u8, io: std.Io, out: *Snapshot) ?Backend {
    const a = out.a;
    for ([_]Backend{ .wlr, .kde, .x11 }) |backend| {
        if (backend == .wlr and std.c.getenv("WAYLAND_DISPLAY") == null) continue;
        if (backend != .wlr and mode == 1) break;
        const args: [2][]const u8 = switch (backend) {
            .wlr => .{ "wlr-randr", "--json" },
            .kde => .{ "kscreen-doctor", "-j" },
            .x11 => .{ "xrandr", "--current" },
            .drm => unreachable,
        };
        const res = runCommand(a, io, &args) catch continue;
        if (res.term != .exited or res.term.exited != 0) continue;
        var snapshot: Snapshot = .{ .a = a };
        if (decodeSnapshot(backend, res.stdout, &snapshot) and !snapshot.failed and snapshot.items.items.len != 0) {
            out.* = snapshot;
            return backend;
        }
    }
    if (mode != 2) return null;
    var snapshot: Snapshot = .{ .a = a };
    drm(io, &snapshot) catch {};
    if (snapshot.items.items.len == 0) snapshot.add("Linux Primary Display", .{ .x = 0, .y = 0, .width = 1920, .height = 1080, .scale = 1, .refresh_mhz = 60000, .clockwise = 0 }) catch return null;
    out.* = snapshot;
    return .drm;
}

// Mode 1 restricts queries to wlroots. Mode 2 includes DRM and the headless default.
pub fn readLayout(mode: u8, ctx: *anyopaque, emit: EmitRecord) callconv(.c) i32 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var threaded = newIo();
    defer threaded.deinit();
    var snapshot: Snapshot = .{ .a = arena.allocator() };
    const backend = query(mode, threaded.io(), &snapshot) orelse return -1;
    return if (publish(&snapshot, backend, ctx, emit)) @backingInt(backend) else -1;
}

const Requested = extern struct {
    ptr: [*]const u8,
    len: usize,
    x: f32,
    y: f32,
    fn name(r: Requested) []const u8 {
        return r.ptr[0..r.len];
    }
};
fn arrangeArgs(a: std.mem.Allocator, backend: Backend, entries: []const Entry, requested: []const Requested) ![]const []const u8 {
    const command: []const u8 = switch (backend) {
        .wlr => "wlr-randr",
        .kde => "kscreen-doctor",
        .x11 => "xrandr",
        .drm => return error.ReadOnlyLayout,
    };
    const anchor = for (entries) |e| {
        if (e.record.geometry.primary) break e.record.geometry;
    } else return error.MissingPrimary;
    const Point = struct { x: i64, y: i64 };
    const points = try a.alloc(Point, requested.len);
    var min: Point = .{ .x = std.math.maxInt(i64), .y = std.math.maxInt(i64) };
    for (requested, points) |r, *pt| {
        for (entries) |e| {
            if (std.mem.eql(u8, e.name, r.name())) break;
        } else return error.UnknownOutput;
        if (!std.math.isFinite(r.x) or !std.math.isFinite(r.y)) return error.InvalidCoordinates;
        pt.* = .{ .x = std.math.lossyCast(i64, @round(@as(f64, r.x) / anchor.scale)), .y = std.math.lossyCast(i64, @round(@as(f64, r.y) / anchor.scale)) };
        min.x = @min(min.x, pt.x);
        min.y = @min(min.y, pt.y);
    }
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, command);
    for (requested, points) |r, pt| switch (backend) {
        .wlr => try args.appendSlice(a, &.{ "--output", r.name(), "--pos", try std.fmt.allocPrint(a, "{d},{d}", .{ pt.x +| anchor.x, pt.y +| anchor.y }) }),
        .x11 => try args.appendSlice(a, &.{ "--output", r.name(), "--pos", try std.fmt.allocPrint(a, "{d}x{d}", .{ pt.x, pt.y }) }),
        .kde => try args.append(a, try std.fmt.allocPrint(a, "output.{s}.position.{d},{d}", .{ r.name(), pt.x -| min.x, pt.y -| min.y })),
        .drm => unreachable,
    };
    return args.items;
}
const Message = *const fn (*anyopaque, [*]const u8, usize) callconv(.c) void;
fn arrange(a: std.mem.Allocator, io: std.Io, requested: []const Requested, ctx: *anyopaque, message: Message) !bool {
    var snapshot: Snapshot = .{ .a = a };
    const backend = query(0, io, &snapshot) orelse return error.NoActiveCompositor;
    normalize(snapshot.items.items, backend);
    const args = try arrangeArgs(a, backend, snapshot.items.items, requested);
    const res = try runCommand(a, io, args);
    const ok = res.term == .exited and res.term.exited == 0;
    const text = if (ok) try std.fmt.allocPrint(a, "Synced {d} displays via {s}", .{ requested.len, args[0] }) else try std.fmt.allocPrint(a, "{s}: {s}", .{ args[0], res.stderr });
    message(ctx, text.ptr, text.len);
    return ok;
}
pub fn applyLayout(requested: [*]const Requested, len: usize, ctx: *anyopaque, message: Message) callconv(.c) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var threaded = newIo();
    defer threaded.deinit();
    return arrange(arena.allocator(), threaded.io(), requested[0..len], ctx, message) catch |err| {
        const name = @errorName(err);
        message(ctx, name.ptr, name.len);
        return false;
    };
}

pub fn list(comptime print: anytype) c_int {
    const State = struct {
        index: usize = 0,
        failed: bool = false,
        fn line(ctx: *anyopaque, ptr: [*]const u8, len: usize, rec: *const Record) callconv(.c) void {
            if (rec.managed) return;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.index += 1;
            const g = rec.geometry;
            const msg = std.fmt.allocPrint(std.heap.c_allocator, "{d} {s} {d}x{d} @ {d:.3} Hz, origin ({d}, {d}), rotation {d}°\n", .{ self.index, ptr[0..len], g.width, g.height, @as(f64, @floatFromInt(g.refresh_mhz)) / 1000, rec.origin_x, rec.origin_y, g.clockwise }) catch {
                self.failed = true;
                return;
            };
            defer std.heap.c_allocator.free(msg);
            print(1, msg);
        }
    };
    var state: State = .{};
    return if (readLayout(2, &state, State.line) < 0 or state.failed) 1 else 0;
}

test "layout changes use the same anchor and scale as advertised coordinates" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const g: Geometry = .{ .x = 100, .y = 2, .width = 2000, .height = 1000, .scale = 1.5, .refresh_mhz = 90000, .clockwise = 0, .primary = true };
    const entries = [_]Entry{ .{ .name = "DP-1", .record = .{ .geometry = g } }, .{ .name = "DP-2", .record = .{ .geometry = g } } };
    var positions = [_]Requested{ .{ .ptr = "DP-1", .len = 4, .x = 0, .y = 0 }, .{ .ptr = "DP-2", .len = 4, .x = -150, .y = 9 } };
    const ga = arena.allocator();
    const wlr = try arrangeArgs(ga, .wlr, &entries, &positions);
    try std.testing.expectEqualStrings("100,2", wlr[4]);
    try std.testing.expectEqualStrings("0,8", wlr[8]);
    const kde = try arrangeArgs(ga, .kde, &entries, &positions);
    try std.testing.expectEqualStrings("output.DP-1.position.100,0", kde[1]);
    try std.testing.expectEqualStrings("output.DP-2.position.0,6", kde[2]);
    const x11 = try arrangeArgs(ga, .x11, &entries, &positions);
    try std.testing.expectEqualStrings("-100x6", x11[8]);
    positions[1].ptr = "fake";
    try std.testing.expectError(error.UnknownOutput, arrangeArgs(ga, .wlr, &entries, &positions));
    positions[1].ptr = "DP-2";
    positions[1].x = std.math.nan(f32);
    try std.testing.expectError(error.InvalidCoordinates, arrangeArgs(ga, .wlr, &entries, &positions));
    try std.testing.expect(isManaged("PICO-Virtual-8ff45de5-af5f-4fdc-a035-98b2db8e32e1"));
    try std.testing.expect(!isManaged("PICO-Virtual-projector"));
    try std.testing.expectEqual([2]u32{ 1920, 1080 }, drmMode(""));
    try std.testing.expectEqual([2]u32{ 2560, 1440 }, drmMode("2560x1440i\n1920x1080\n"));
    try std.testing.expectEqual(@as(f64, -2), roundEven(-1.5));
}
