// SteamVR driver resources, configuration and registration shared by the CLI and host.
const std = @import("std");
const Dir = std.Io.Dir;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const data = ".local/share/pico-connect-linux";
const driver = data ++ "/driver";
const registry = ".config/openvr/openvrpaths.vrpath";
const manifest = ".local/share/vulkan/implicit_layer.d/VkLayer_pico_connect.json";
const library = data ++ "/libpico_vulkan_layer.so";
const inputs = [_][]const u8{ "pico_controller_profile.json", "pico_hand_profile.json", "vrcompositor_bindings_pico_hand.json", "pico_hand_remapping.json" };

const Operation = enum(u8) { configure, profiles, install, unregister, registered };
const Text = extern struct {
    ptr: [*]const u8,
    len: usize,
    fn bytes(self: Text) []const u8 {
        return self.ptr[0..self.len];
    }
};
pub const Config = extern struct { width: u32, height: u32, fps: u32, dp_mode: u32, dp_rotation: u32 };

fn write(dir: Dir, io: std.Io, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn writeProfiles(dir: Dir, io: std.Io) !void {
    inline for (inputs) |name| try write(dir, io, driver ++ "/resources/input/" ++ name, @embedFile("driver_assets/" ++ name));
}

fn removeManifest(dir: Dir, io: std.Io) !void {
    dir.deleteFile(io, manifest) catch |err| if (err != error.FileNotFound) return err;
}

fn updateRegistry(gpa: Allocator, dir: Dir, io: std.Io, home: []const u8, op: Operation) !bool {
    const driver_path = try std.fs.path.join(gpa, &.{ home, driver });
    const original = dir.readFileAlloc(io, registry, gpa, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (original == null and op != .install) return false;
    const bytes = original orelse try std.json.Stringify.valueAlloc(gpa, .{
        .config = .{try std.fs.path.join(gpa, &.{ home, ".local/share/Steam/config" })},
        .external_drivers = [0][]const u8{},
        .jsonid = "vrpathreg",
        .log = .{try std.fs.path.join(gpa, &.{ home, ".local/share/Steam/logs" })},
        .runtime = .{try std.fs.path.join(gpa, &.{ home, ".local/share/Steam/steamapps/common/SteamVR" })},
        .version = 1,
    }, .{});
    var root = try std.json.parseFromSliceLeaky(Value, gpa, bytes, .{ .parse_numbers = false });
    if (root != .object) return error.InvalidOpenVrPaths;
    const entry = try root.object.getOrPut(gpa, "external_drivers");
    if (!entry.found_existing or entry.value_ptr.* == .null) entry.value_ptr.* = .{ .array = .init(gpa) };
    if (entry.value_ptr.* != .array) return error.InvalidExternalDrivers;
    const list = &entry.value_ptr.array;
    var found = false;
    var i: usize = 0;
    while (i < list.items.len) {
        const item = list.items[i];
        if (item == .string and std.mem.eql(u8, item.string, driver_path)) {
            found = true;
            if (op == .unregister) {
                _ = list.orderedRemove(i);
                continue;
            }
        }
        i += 1;
    }
    if (op == .registered) return found;
    if (op == .install and original != null) {
        dir.copyFile(registry, dir, registry ++ ".pico-backup", io, .{ .replace = false }) catch |err| if (err != error.PathAlreadyExists) return err;
    }
    if ((op == .install) == found) return found;
    if (op == .install) try list.append(.{ .string = driver_path });
    try write(dir, io, registry, try std.json.Stringify.valueAlloc(gpa, root, .{ .whitespace = .indent_2 }));
    return op == .install;
}

fn install(gpa: Allocator, dir: Dir, io: std.Io, home: []const u8, source: []const u8, layer: []const u8, legacy: bool) !void {
    // A malformed existing registry must leave the working driver and layer intact.
    _ = try updateRegistry(gpa, dir, io, home, .registered);
    const copy: Dir.CopyFileOptions = .{ .permissions = .fromMode(0o755), .make_path = true };
    try Dir.cwd().copyFile(source, dir, driver ++ "/bin/linux64/driver_pico_linux.so", io, copy);
    try write(dir, io, driver ++ "/driver.vrdrivermanifest", @embedFile("driver_assets/driver.vrdrivermanifest"));
    try write(dir, io, driver ++ "/resources/settings/default.vrsettings", @embedFile("driver_assets/default.vrsettings"));
    try writeProfiles(dir, io);
    if (layer.len != 0) {
        try Dir.cwd().copyFile(layer, dir, library, io, copy);
        const contents = .{ .file_format_version = "1.0.0", .layer = .{
            .name = "VK_LAYER_PICO_CONNECT_capture",
            .type = "GLOBAL",
            .library_path = try std.fs.path.join(gpa, &.{ home, library }),
            .api_version = "1.3.261",
            .implementation_version = "1",
            .description = "PICO Connect Linux SteamVR vrcompositor fallback capture layer",
            .disable_environment = .{ .DISABLE_PICO_VK_CAPTURE = "1" },
        } };
        try write(dir, io, manifest, try std.json.Stringify.valueAlloc(gpa, contents, .{ .whitespace = .indent_2 }));
    } else if (!legacy) try removeManifest(dir, io);
    _ = try updateRegistry(gpa, dir, io, home, .install);
}

fn configure(dir: Dir, io: std.Io, cfg: *const Config) !void {
    var buf: [128]u8 = undefined;
    const body = try std.fmt.bufPrint(&buf, "width={d}\nheight={d}\nfps={d}\ndp_mode={d}\ndp_rotation={d}\n", .{
        std.math.clamp(cfg.width, 320, 8192) & ~@as(u32, 1),
        std.math.clamp(cfg.height, 320, 8192) & ~@as(u32, 1),
        std.math.clamp(cfg.fps, 30, 144),
        @min(cfg.dp_mode, 3),
        @min(cfg.dp_rotation, 3),
    });
    try write(dir, io, data ++ "/driver-config.txt", body);
}

fn run(gpa: Allocator, io: std.Io, op: Operation, home: []const u8, source: []const u8, layer: []const u8, legacy: bool, cfg: *const Config) !bool {
    const dir = try Dir.cwd().openDir(io, home, .{});
    defer dir.close(io);
    switch (op) {
        .configure => try configure(dir, io, cfg),
        .profiles => try writeProfiles(dir, io),
        .registered => return updateRegistry(gpa, dir, io, home, op),
        .unregister, .install => {
            try dir.createDirPath(io, data);
            const lock = try dir.createFile(io, data ++ "/install.lock", .{ .truncate = false, .lock = .exclusive });
            defer lock.close(io);
            if (op == .install) {
                try install(gpa, dir, io, home, source, layer, legacy);
                if (cfg.width != 0) try configure(dir, io, cfg);
            } else {
                _ = try updateRegistry(gpa, dir, io, home, op);
                try removeManifest(dir, io);
            }
        },
    }
    return true;
}

pub fn invoke(raw: u8, home: Text, source: Text, layer: Text, legacy: bool, cfg: *const Config, result: *bool) callconv(.c) ?[*:0]const u8 {
    const op = std.enums.fromInt(Operation, raw) orelse return "UnknownOperation";
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    result.* = run(arena.allocator(), threaded.io(), op, home.bytes(), source.bytes(), layer.bytes(), legacy, cfg) catch |err| return @errorName(err);
    return null;
}

fn candidate(arena: Allocator, io: std.Io, parts: []const []const u8) !?[]const u8 {
    const path = try std.fs.path.join(arena, parts);
    Dir.cwd().access(io, path, .{}) catch return null;
    return path;
}

fn findAsset(arena: Allocator, io: std.Io, home: []const u8, name: []const u8) !?[]const u8 {
    if (std.c.getenv("PICO_CONNECT_DRIVER_DIR")) |env| {
        const dir = std.mem.span(env);
        if (dir.len != 0) if (try candidate(arena, io, &.{ dir, name })) |path| return path;
    }
    if (std.process.executablePathAlloc(io, arena)) |exe| {
        if (std.fs.path.dirname(exe)) |dir| {
            for ([_][]const u8{ "", "../share/pico-connect-linux", "../lib/pico-connect-linux", "../lib", "../steamvr-driver/build", "../../steamvr-driver/build" }) |relative| {
                if (try candidate(arena, io, &.{ dir, relative, name })) |path| return path;
            }
        }
    } else |_| {}
    if (try candidate(arena, io, &.{ "steamvr-driver/build", name })) |path| return path;
    return candidate(arena, io, &.{ home, data, name });
}

pub fn locate(name: Text, home: Text, ctx: *anyopaque, emit: *const fn (*anyopaque, [*]const u8, usize) callconv(.c) void) callconv(.c) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const found = (findAsset(arena.allocator(), threaded.io(), home.bytes(), name.bytes()) catch return false) orelse return false;
    emit(ctx, found.ptr, found.len);
    return true;
}

pub fn manage(install_driver: bool, legacy: bool, cfg: Config, comptime print: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    const home = if (std.c.getenv("HOME")) |value| std.mem.span(value) else "/tmp";
    if (!install_driver) {
        _ = try run(a, io, .unregister, home, "", "", false, &cfg);
        print(1, "Unregistered SteamVR driver and Vulkan capture layer\n");
        return;
    }
    const source = try findAsset(a, io, home, "driver_pico_linux.so") orelse return error.DriverLibraryNotFound;
    const layer = if (legacy) (try findAsset(a, io, home, "libpico_vulkan_layer.so") orelse "") else "";
    _ = try run(a, io, .install, home, source, layer, legacy, &cfg);
    const registered = try run(a, io, .registered, home, "", "", false, &cfg);
    const note = if (layer.len != 0) " + optional fallback Vulkan capture layer installed" else " (native Direct Mode API built-in)";
    print(1, try std.fmt.allocPrint(a, "SteamVR driver installed and registered{s}\nDriver dir: {s}\nRegistered: {}\n", .{ note, try std.fs.path.join(a, &.{ home, driver }), registered }));
}
