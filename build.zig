const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.resolveTargetQuery(.{});
    const native = b.step("native", "Build the native host libraries");
    const root = b.createModule(.{ .root_source_file = b.path("zig/cli.zig"), .target = target, .optimize = optimize, .link_libc = true, .pic = true });
    const schema = b.createModule(.{ .root_source_file = generateSchema(b, false) });
    root.addImport("pico_schema", schema);
    root.linkSystemLibrary("libdrm_amdgpu", .{ .use_pkg_config = .force });
    const gst = b.addTranslateC(.{ .root_source_file = b.path("zig/capture.h"), .target = target, .optimize = optimize });
    for ([_][]const u8{ "gstreamer-app-1.0", "gstreamer-video-1.0" }) |name| {
        gst.linkSystemLibrary(name, .{ .use_pkg_config = .force });
        root.linkSystemLibrary(name, .{ .use_pkg_config = .force });
    }
    root.addImport("gst_abi", gst.createModule());
    const bus = b.addTranslateC(.{ .root_source_file = b.path("zig/portal.h"), .target = target, .optimize = optimize });
    bus.linkSystemLibrary("libsystemd", .{ .use_pkg_config = .force });
    root.linkSystemLibrary("libsystemd", .{ .use_pkg_config = .force });
    root.addImport("portal_abi", bus.createModule());
    const ei = b.addTranslateC(.{ .root_source_file = b.path("zig/eis.h"), .target = target, .optimize = optimize });
    ei.linkSystemLibrary("libei-1.0", .{ .use_pkg_config = .force });
    root.linkSystemLibrary("libei-1.0", .{ .use_pkg_config = .force });
    root.addImport("ei_abi", ei.createModule());
    const tcp = b.addTranslateC(.{ .root_source_file = b.path("zig/tcp.h"), .target = target, .optimize = optimize });
    root.addImport("tcp_abi", tcp.createModule());
    const input = b.addTranslateC(.{ .root_source_file = b.path("zig/input.h"), .target = target, .optimize = optimize });
    root.addImport("input_abi", input.createModule());
    const avahi = b.addTranslateC(.{ .root_source_file = b.path("zig/mdns.h"), .target = target, .optimize = optimize });
    avahi.linkSystemLibrary("avahi-core", .{ .use_pkg_config = .force });
    avahi.linkSystemLibrary("avahi-client", .{ .use_pkg_config = .force });
    root.linkSystemLibrary("avahi-client", .{ .use_pkg_config = .force });
    root.addImport("avahi_abi", avahi.createModule());
    const curl = b.addTranslateC(.{ .root_source_file = b.path("zig/curl.h"), .target = target, .optimize = optimize });
    curl.linkSystemLibrary("libcurl", .{ .use_pkg_config = .force });
    root.addImport("curl_abi", curl.createModule());
    root.linkSystemLibrary("libcurl", .{ .use_pkg_config = .force });
    const headers = b.addTranslateC(.{ .root_source_file = b.path("zig/libusb.h"), .target = target, .optimize = optimize });
    headers.linkSystemLibrary("usb-1.0", .{ .use_pkg_config = .force });
    const usb = b.createModule(.{ .root_source_file = b.path("zig/usb.zig"), .target = target, .optimize = optimize, .link_libc = true, .pic = true });
    usb.addImport("usb_abi", headers.createModule());
    usb.linkSystemLibrary("usb-1.0", .{ .use_pkg_config = .force });
    root.addImport("usb_abi", headers.createModule());
    root.linkSystemLibrary("usb-1.0", .{ .use_pkg_config = .force });
    root.linkSystemLibrary("avahi-common", .{});
    const exe = b.addExecutable(.{ .name = "pico-connect-linux", .root_module = root });
    b.installArtifact(exe);
    b.installFile("completions/pico-connect-linux.fish", "share/fish/vendor_completions.d/pico-connect-linux.fish");
    const binary = exe.getEmittedBin();

    const drivers = b.step("drivers", "Build the SteamVR driver and Vulkan capture layer");
    const plugins = .{
        .{ .name = "driver_pico_linux", .source = "driver_pico_linux.cpp", .filename = "driver_pico_linux.so", .openvr = true },
        .{ .name = "pico_vulkan_layer", .source = "vk_capture_layer.cpp", .filename = "libpico_vulkan_layer.so", .openvr = false },
    };
    inline for (plugins) |plugin| {
        const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libcpp = true, .link_libc = true, .pic = true });
        if (b.graph.environ_map.get("VULKAN_INCLUDE")) |dir| mod.addSystemIncludePath(.{ .cwd_relative = dir });
        if (plugin.openvr) {
            if (b.graph.environ_map.get("OPENVR_INCLUDE")) |dir| mod.addSystemIncludePath(.{ .cwd_relative = dir });
            mod.linkSystemLibrary("dl", .{});
        }
        mod.linkSystemLibrary("pthread", .{});
        mod.addCSourceFile(.{
            .file = b.path("steamvr-driver/" ++ plugin.source),
            .flags = &.{ "-std=c++20", "-fvisibility=hidden" },
        });
        const lib = b.addLibrary(.{ .name = plugin.name, .linkage = .dynamic, .root_module = mod });
        const installed = b.addInstallArtifact(lib, .{ .dest_sub_path = plugin.filename });
        drivers.dependOn(&installed.step);
    }
    b.getInstallStep().dependOn(drivers);

    // Export the native C ABI for library consumers.
    const stream = b.createModule(.{ .root_source_file = b.path("zig/stream.zig"), .target = target, .optimize = optimize, .link_libc = true, .pic = true });
    for ([_][]const u8{ "gstreamer-app-1.0", "gstreamer-video-1.0", "libdrm_amdgpu", "libsystemd", "libei-1.0", "avahi-client", "libcurl" }) |lib| stream.linkSystemLibrary(lib, .{ .use_pkg_config = .force });
    stream.linkSystemLibrary("avahi-common", .{});
    var imports = root.import_table.iterator();
    while (imports.next()) |entry| stream.addImport(entry.key_ptr.*, entry.value_ptr.*);
    for ([_]*std.Build.Module{ stream, usb }, [_][]const u8{ "pico_stream", "pico_usb" }) |module, name| {
        const lib = b.addLibrary(.{ .name = name, .linkage = .static, .root_module = module });
        lib.bundle_compiler_rt = true;
        native.dependOn(&b.addInstallArtifact(lib, .{}).step);
    }

    const cli_tests = b.step("test-cli", "Exercise the headless host, both encoder paths and SteamVR installer");
    for ([_]bool{ false, true }) |fallback| {
        for ([_]bool{ false, true }) |stereo| {
            const smoke = b.addSystemCommand(&.{"python3"});
            smoke.addFileArg(b.path("tests/headless_cli.py"));
            smoke.addFileArg(binary);
            if (stereo) smoke.addArg("--stereo");
            if (fallback) smoke.addArg("--ffmpeg");
            smoke.has_side_effects = true;
            cli_tests.dependOn(&smoke.step);
        }
    }
    const driver_test = b.addSystemCommand(&.{"python3"});
    driver_test.addFileArg(b.path("tests/driver_install.py"));
    driver_test.addFileArg(binary);
    driver_test.has_side_effects = true;
    cli_tests.dependOn(&driver_test.step);

    const discovery_tests = b.step("test-discovery", "Check multicast DNS-SD interoperability on a private interface");
    const discovery_lib = b.addLibrary(.{ .name = "pico_discovery_test", .linkage = .dynamic, .root_module = stream });
    const multicast = b.addSystemCommand(&.{
        "unshare",   "-Urn", "sh", "-ec",
        \\ip link set lo up
        \\ip link add pico0 type dummy
        \\ip addr add 10.42.0.1/24 dev pico0
        \\ip link set pico0 multicast on up
        \\exec python3 "$@"
        ,
        "discovery",
    });
    multicast.addFileArg(b.path("tests/discovery.py"));
    multicast.addArtifactArg(discovery_lib);
    multicast.setEnvironmentVariable("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/nonexistent/pico-test-bus");
    multicast.has_side_effects = true;
    discovery_tests.dependOn(&multicast.step);

    const tests = b.step("test", "Run native Zig and protocol tests");
    const native_tests = b.step("test-native", "Run native Zig unit tests");
    for ([_]*std.Build.Module{ root, stream, usb }) |module| {
        native_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
    const golden = b.createModule(.{ .root_source_file = generateSchema(b, true) });
    golden.addImport("pico_schema", schema);
    const protocol_test = b.createModule(.{ .root_source_file = b.path("zig/schema_test.zig"), .target = target, .optimize = optimize });
    protocol_test.addImport("pico_schema", schema);
    protocol_test.addImport("golden", golden);
    const protocol = b.step("test-protocol", "Check the headset protocol wire fixtures");
    protocol.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = protocol_test })).step);
    native_tests.dependOn(protocol);
    tests.dependOn(native_tests);
}

fn generateSchema(b: *std.Build, golden: bool) std.Build.LazyPath {
    const generator = b.addSystemCommand(&.{"python3"});
    generator.addFileArg(b.path("tools/proto_zig.py"));
    generator.addDirectoryArg(b.path("proto"));
    const output = generator.addOutputFileArg(if (golden) "golden.zig" else "schema.zig");
    _ = generator.addDepFileOutputArg2("protocol.d", .{});
    if (golden) generator.addArg("--golden");
    return output;
}
