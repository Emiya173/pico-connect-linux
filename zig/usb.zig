// PICO CSP device discovery and bulk I/O through libusb's public C ABI.
const std = @import("std");
const usb = @import("usb_abi");

pub export fn pico_usb_supported(vid: u16, pid: u16) bool {
    return switch (vid) {
        0x2d40 => switch (pid) {
            0xb4...0xb7, 0xc0...0xcb, 0xcd...0xd8 => true,
            else => false,
        },
        0x05c6 => pid == 0x9101 or pid == 0x9102,
        else => false,
    };
}

pub const Id = extern struct { vendor: u16, product: u16, bus: u8, address: u8 };
const Endpoints = extern struct { number: u8, alternate: u8, input: u8, output: u8 };

fn endpoints(config: *const usb.struct_libusb_config_descriptor) ?Endpoints {
    var legacy: ?Endpoints = null;
    for (config.interface[0..config.bNumInterfaces]) |iface| {
        if (iface.num_altsetting <= 0) continue;
        for (iface.altsetting[0..@intCast(iface.num_altsetting)]) |alt| {
            if (alt.bInterfaceClass != 255 or alt.bInterfaceSubClass != 255 or
                (alt.bInterfaceProtocol != 0 and alt.bInterfaceProtocol != 255)) continue;
            var ep: Endpoints = .{ .number = alt.bInterfaceNumber, .alternate = alt.bAlternateSetting, .input = 0, .output = 0 };
            for (alt.endpoint[0..alt.bNumEndpoints]) |desc| {
                if (desc.bmAttributes & usb.LIBUSB_TRANSFER_TYPE_MASK != usb.LIBUSB_TRANSFER_TYPE_BULK) continue;
                const addr = desc.bEndpointAddress;
                if (addr & 15 == 0) continue;
                if (addr & 128 != 0) ep.input = addr else ep.output = addr;
            }
            if (ep.input != 0 and ep.output != 0) {
                if (alt.bInterfaceProtocol == 0) return ep;
                if (legacy == null) legacy = ep;
            }
        }
    }
    return legacy;
}

pub const Opened = extern struct { handle: *usb.libusb_device_handle, ep: Endpoints };
fn open(dev: *usb.libusb_device, out: *Opened) c_int {
    var config: [*c]usb.struct_libusb_config_descriptor = null;
    var rc = usb.libusb_get_active_config_descriptor(dev, &config);
    if (rc < 0) return rc;
    defer usb.libusb_free_config_descriptor(config);
    const ep = endpoints(config) orelse return usb.LIBUSB_ERROR_NOT_FOUND;
    var handle: ?*usb.libusb_device_handle = null;
    rc = usb.libusb_open(dev, &handle);
    if (rc < 0) return rc;
    rc = usb.libusb_claim_interface(handle, ep.number);
    if (rc >= 0 and ep.alternate != 0) {
        rc = usb.libusb_set_interface_alt_setting(handle, ep.number, ep.alternate);
        if (rc < 0) _ = usb.libusb_release_interface(handle, ep.number);
    }
    if (rc < 0) {
        usb.libusb_close(handle);
        return rc;
    }
    out.* = .{ .handle = handle.?, .ep = ep };
    return 0;
}

pub export fn pico_usb_init(ctx: *?*usb.libusb_context) c_int {
    return usb.libusb_init_context(ctx, null, 0);
}
pub export fn pico_usb_exit(ctx: *usb.libusb_context) void {
    usb.libusb_exit(ctx);
}
pub export fn pico_usb_close(link: *const Opened) void {
    _ = usb.libusb_release_interface(link.handle, link.ep.number);
    usb.libusb_close(link.handle);
}

const Wanted = *const fn (*anyopaque, *const Id) callconv(.c) bool;
const Report = *const fn (*anyopaque, *const Id, c_int, ?*const Opened) callconv(.c) void;

pub export fn pico_usb_scan(ctx: *usb.libusb_context, state: *anyopaque, wanted: Wanted, report: Report) c_int {
    var devices: [*c]?*usb.libusb_device = null;
    const n = usb.libusb_get_device_list(ctx, &devices);
    if (n < 0) return @intCast(n);
    defer usb.libusb_free_device_list(devices, 1);
    for (devices[0..@intCast(n)]) |entry| {
        const dev = entry orelse continue;
        var desc: usb.struct_libusb_device_descriptor = undefined;
        if (usb.libusb_get_device_descriptor(dev, &desc) < 0 or !pico_usb_supported(desc.idVendor, desc.idProduct)) continue;
        const id: Id = .{ .vendor = desc.idVendor, .product = desc.idProduct, .bus = usb.libusb_get_bus_number(dev), .address = usb.libusb_get_device_address(dev) };
        if (!wanted(state, &id)) continue;
        var link: Opened = undefined;
        const rc = open(dev, &link);
        report(state, &id, rc, if (rc == 0) &link else null);
    }
    return 0;
}

// libusb can deliver a valid short prefix on timeout. The caller resumes at
// that offset and checks cancellation between transfers in either direction.
fn transfer(link: *const Opened, endpoint: u8, buffer: [*]u8, len: usize) c_int {
    var done: c_int = 0;
    const rc = usb.libusb_bulk_transfer(link.handle, endpoint, buffer, @intCast(@min(len, 1024 * 1024)), &done, 200);
    if (rc == 0 or rc == usb.LIBUSB_ERROR_TIMEOUT) return done;
    return rc;
}
pub export fn pico_usb_read(link: *const Opened, buffer: [*]u8, len: usize) c_int {
    return transfer(link, link.ep.input, buffer, len);
}
pub export fn pico_usb_write(link: *const Opened, buffer: [*]const u8, len: usize) c_int {
    return transfer(link, link.ep.output, @constCast(buffer), len);
}

test "all PICO device ranges and alternate CSP interfaces" {
    var count: usize = 0;
    for (0..65536) |pid| {
        for ([_]u16{ 0x2d40, 0x05c6 }) |vid| count += @intFromBool(pico_usb_supported(vid, @intCast(pid)));
    }
    try std.testing.expectEqual(@as(usize, 30), count);
    const eps = [_]usb.struct_libusb_endpoint_descriptor{
        .{ .bmAttributes = 2, .bEndpointAddress = 0x83 },
        .{ .bmAttributes = 2, .bEndpointAddress = 2 },
    };
    const legacy: usb.struct_libusb_interface_descriptor = .{ .bInterfaceClass = 255, .bInterfaceSubClass = 255, .bInterfaceProtocol = 255, .bNumEndpoints = 2, .endpoint = &eps, .bInterfaceNumber = 1 };
    var alt = [_]usb.struct_libusb_interface_descriptor{ legacy, legacy };
    alt[1].bAlternateSetting = 2;
    alt[1].bInterfaceProtocol = 0;
    const ifaces = [_]usb.struct_libusb_interface{.{ .num_altsetting = 2, .altsetting = &alt }};
    const cfg: usb.struct_libusb_config_descriptor = .{ .bNumInterfaces = 1, .interface = &ifaces };
    try std.testing.expectEqual(Endpoints{ .number = 1, .alternate = 2, .input = 0x83, .output = 2 }, endpoints(&cfg).?);
}
