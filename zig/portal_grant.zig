const std = @import("std");
const a = std.heap.c_allocator;

pub const Device = [32]u8;
pub fn device(id: []const u8) ?Device {
    if (id.len == 0) return null;
    var digest: Device = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &digest, .{});
    return digest;
}

pub const Grant = struct {
    peer: ?Device = null,
    kind: enum { screens, input },

    fn path(g: Grant, mem: std.mem.Allocator) ![]u8 {
        const hex = if (g.peer) |key| std.fmt.bytesToHex(key, .lower) else undefined;
        const suffix: []const u8 = if (g.kind == .screens) "host" else if (g.peer != null) &hex else return error.UnknownHeadset;
        if (std.c.getenv("XDG_DATA_HOME")) |dir| {
            if (std.fs.path.isAbsolute(std.mem.span(dir)))
                return std.fs.path.join(mem, &.{ std.mem.span(dir), "pico-connect-linux", "grants", suffix, @tagName(g.kind) });
        }
        const home = std.c.getenv("HOME") orelse return error.NoHome;
        return std.fs.path.join(mem, &.{ std.mem.span(home), ".local/share/pico-connect-linux/grants", suffix, @tagName(g.kind) });
    }

    pub fn load(g: Grant, mem: std.mem.Allocator) ?[:0]const u8 {
        const filename = g.path(a) catch return null;
        defer a.free(filename);
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const raw = std.Io.Dir.cwd().readFileAlloc(threaded.io(), filename, a, .limited(4096)) catch return null;
        defer a.free(raw);
        if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null) return null;
        return mem.dupeSentinel(u8, raw, 0) catch null;
    }

    pub fn save(g: Grant, token: [*:0]const u8) void {
        if ((g.kind == .input and g.peer == null) or token[0] == 0) return;
        g.write(std.mem.span(token)) catch |err| {
            std.log.warn("could not remember {s} permission: {s}", .{ @tagName(g.kind), @errorName(err) });
            return;
        };
        std.log.info("remembered {s} permission", .{@tagName(g.kind)});
    }

    fn write(g: Grant, token: []const u8) !void {
        const filename = try g.path(a);
        defer a.free(filename);
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const io = threaded.io();
        var file = try std.Io.Dir.cwd().createFileAtomic(io, filename, .{ .make_path = true, .replace = true, .permissions = .fromMode(0o600) });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, token);
        try file.replace(io);
    }
};
