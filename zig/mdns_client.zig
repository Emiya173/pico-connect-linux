//! Reuse the host Avahi responder when it is present. Publish the PICO
//! hostname on each active interface and keep the OSCQuery alias on loopback.
const std = @import("std");
const a = @import("avahi_abi");
const dns = @import("dnssd_browser.zig");
const linux = std.os.linux;

const Service = struct {
    discovery: dns.Discovery(true),
    client: ?*a.AvahiClient = null,
    group: ?*a.AvahiEntryGroup = null,
    fqdn: [:0]const u8,
    port: u16,
    failed: bool = false,

    fn fail(self: *Service) void {
        self.failed = true;
        a.avahi_simple_poll_quit(self.discovery.poll);
    }

    fn addAddress(self: *Service, interface: c_int, address: *const a.AvahiAddress) bool {
        return a.avahi_entry_group_add_address(self.group, interface, a.AVAHI_PROTO_UNSPEC, a.AVAHI_PUBLISH_NO_REVERSE, self.fqdn.ptr, address) >= 0;
    }

    fn publishAddresses(self: *Service) bool {
        if (self.discovery.osc) {
            var addr: a.AvahiAddress = undefined;
            _ = a.avahi_address_parse("127.0.0.1", a.AVAHI_PROTO_INET, &addr);
            return self.addAddress(-1, &addr);
        }
        if (a.avahi_domain_equal(self.fqdn.ptr, a.avahi_client_get_host_name_fqdn(self.client)) != 0) return true;
        var list: [*c]a.struct_ifaddrs = null;
        if (a.getifaddrs(&list) != 0) return false;
        defer a.freeifaddrs(list);
        var it = list;
        while (it != null) : (it = it.*.ifa_next) {
            const entry = it.*;
            if (entry.ifa_addr == null or entry.ifa_flags & a.IFF_UP == 0 or entry.ifa_flags & (a.IFF_MULTICAST | a.IFF_LOOPBACK) == 0) continue;
            const index = a.if_nametoindex(entry.ifa_name);
            if (index == 0) continue;
            var addr: a.AvahiAddress = .{};
            switch (entry.ifa_addr.*.sa_family) {
                a.AF_INET => {
                    const ip: *const a.struct_sockaddr_in = @ptrCast(@alignCast(entry.ifa_addr));
                    addr.proto = a.AVAHI_PROTO_INET;
                    addr.data.ipv4.address = ip.sin_addr.s_addr;
                },
                a.AF_INET6 => {
                    const ip: *const a.struct_sockaddr_in6 = @ptrCast(@alignCast(entry.ifa_addr));
                    addr.proto = a.AVAHI_PROTO_INET6;
                    addr.data.ipv6.address = std.mem.asBytes(&ip.sin6_addr).*;
                },
                else => continue,
            }
            if (!self.addAddress(@intCast(index), &addr)) return false;
        }
        return true;
    }
    fn publish(self: *Service) bool {
        if (self.group == null) self.group = a.avahi_entry_group_new(self.client, groupState, self) orelse return false;
        if (a.avahi_entry_group_is_empty(self.group) == 0 and a.avahi_entry_group_reset(self.group) < 0) return false;
        return self.publishAddresses() and a.avahi_entry_group_add_service_strlst(self.group, -1, a.AVAHI_PROTO_UNSPEC, 0, self.discovery.instance.ptr, self.discovery.service(), "local", self.fqdn.ptr, self.port, null) >= 0 and a.avahi_entry_group_commit(self.group) >= 0;
    }
};

fn groupState(_: ?*a.AvahiEntryGroup, state: a.AvahiEntryGroupState, ctx: ?*anyopaque) callconv(.c) void {
    const self: *Service = @ptrCast(@alignCast(ctx.?));
    if (state == a.AVAHI_ENTRY_GROUP_FAILURE) self.fail();
}
fn clientState(client: ?*a.AvahiClient, state: a.AvahiClientState, ctx: ?*anyopaque) callconv(.c) void {
    const self: *Service = @ptrCast(@alignCast(ctx.?));
    self.client = client;
    switch (state) {
        a.AVAHI_CLIENT_S_RUNNING => if (!self.publish()) self.fail(),
        a.AVAHI_CLIENT_S_REGISTERING, a.AVAHI_CLIENT_S_COLLISION => if (self.group != null) {
            _ = a.avahi_entry_group_reset(self.group);
        },
        a.AVAHI_CLIENT_FAILURE => self.fail(),
        else => {},
    }
}
fn cancel(_: ?*a.AvahiWatch, _: c_int, _: a.AvahiWatchEvent, ctx: ?*anyopaque) callconv(.c) void {
    const self: *Service = @ptrCast(@alignCast(ctx.?));
    a.avahi_simple_poll_quit(self.discovery.poll);
}
fn addressesChanged(_: ?*a.AvahiWatch, fd: c_int, _: a.AvahiWatchEvent, ctx: ?*anyopaque) callconv(.c) void {
    const self: *Service = @ptrCast(@alignCast(ctx.?));
    var buf: [8192]u8 = undefined;
    while (std.c.recv(fd, &buf, buf.len, linux.MSG.DONTWAIT) > 0) {}
    if (a.avahi_client_get_state(self.client) == a.AVAHI_CLIENT_S_RUNNING and !self.publish()) self.fail();
}

fn addressSocket() c_int {
    const sock = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, linux.NETLINK.ROUTE);
    if (linux.errno(sock) != .SUCCESS) return -1;
    const fd: c_int = @intCast(sock);
    const addr: linux.sockaddr.nl = .{ .pid = 0, .groups = 0x10 | 0x100 }; // IPv4 / IPv6 interface addresses
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.nl))) == .SUCCESS) return fd;
    _ = linux.close(fd);
    return -1;
}

/// null means that the system bus or daemon is unavailable.
pub fn run(instance: [:0]const u8, host: [*:0]const u8, port: u16, osc: bool, cancel_fd: c_int, ctx: *anyopaque, emit: dns.Emit) ?bool {
    const fqdn = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}.local", .{std.mem.span(host)}, 0) catch return false;
    defer std.heap.c_allocator.free(fqdn);
    const poll = a.avahi_simple_poll_new() orelse return false;
    defer a.avahi_simple_poll_free(poll);
    const api = a.avahi_simple_poll_get(poll);
    var self: Service = .{ .fqdn = fqdn, .port = port, .discovery = .{ .instance = instance, .ctx = ctx, .osc = osc, .poll = poll, .emit = emit } };
    var err: c_int = 0;
    const client = a.avahi_client_new(api, 0, clientState, &self, &err) orelse return switch (err) {
        a.AVAHI_ERR_NO_DAEMON, a.AVAHI_ERR_DBUS_ERROR, a.AVAHI_ERR_DISCONNECTED => null,
        else => false,
    };
    defer a.avahi_client_free(client);
    defer self.discovery.deinit();
    if (self.failed or !self.discovery.open(client)) return false;
    const stop = api.*.watch_new.?(api, cancel_fd, a.AVAHI_WATCH_IN | a.AVAHI_WATCH_HUP | a.AVAHI_WATCH_ERR, cancel, &self) orelse return false;
    defer api.*.watch_free.?(stop);
    const fd = if (osc) -1 else addressSocket();
    defer if (fd >= 0) {
        _ = linux.close(fd);
    };
    const changes = if (fd < 0) null else api.*.watch_new.?(api, fd, a.AVAHI_WATCH_IN, addressesChanged, &self);
    defer if (changes) |watch| api.*.watch_free.?(watch);
    return a.avahi_simple_poll_loop(poll) >= 0 and !self.failed and !self.discovery.failed;
}
