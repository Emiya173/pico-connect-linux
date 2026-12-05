//! Embedded DNS-SD advertiser and browser. Each worker owns its poll loop,
//! resolver lifetimes and cancel FD watch, independent of the system mDNS daemon.
const std = @import("std");
const a = @import("avahi_abi");
const dns = @import("dnssd_browser.zig");
const Emit = dns.Emit;

const Worker = struct {
    poll: *a.AvahiSimplePoll,
    discovery: dns.Discovery(false),
    group: ?*a.AvahiSEntryGroup = null,
    port: u16,
    failed: bool = false,
    fn fail(self: *Worker) void {
        self.failed = true;
        a.avahi_simple_poll_quit(self.poll);
    }
    fn publish(self: *Worker, server: *a.AvahiServer) bool {
        if (self.group == null) self.group = self.discovery.core.s_entry_group_new(server, groupState, self) orelse return false;
        if (self.discovery.core.s_entry_group_is_empty(self.group) == 0) return true;
        const host = self.discovery.core.server_get_host_name_fqdn(server);
        if (self.discovery.osc) {
            var loopback: a.AvahiAddress = undefined;
            _ = a.avahi_address_parse("127.0.0.1", a.AVAHI_PROTO_INET, &loopback);
            if (self.discovery.core.server_add_address(server, self.group, -1, a.AVAHI_PROTO_UNSPEC, a.AVAHI_PUBLISH_NO_REVERSE, host, &loopback) < 0) return false;
        }
        return self.discovery.core.server_add_service_strlst(server, self.group, -1, a.AVAHI_PROTO_UNSPEC, 0, self.discovery.instance.ptr, self.discovery.service(), "local", host, self.port, null) >= 0 and
            self.discovery.core.s_entry_group_commit(self.group) >= 0;
    }
};
fn worker(ctx: ?*anyopaque) *Worker {
    return @ptrCast(@alignCast(ctx.?));
}
fn cancel(_: ?*a.AvahiWatch, _: c_int, _: a.AvahiWatchEvent, ctx: ?*anyopaque) callconv(.c) void {
    a.avahi_simple_poll_quit(worker(ctx).poll);
}
fn groupState(_: ?*a.AvahiServer, _: ?*a.AvahiSEntryGroup, state: a.AvahiEntryGroupState, ctx: ?*anyopaque) callconv(.c) void {
    // Service IDs identify the application in the PICO protocol. Do not invent
    // a different instance when that ID is already in use.
    if (state == a.AVAHI_ENTRY_GROUP_FAILURE) worker(ctx).fail();
}
fn serverState(ptr: ?*a.AvahiServer, state: a.AvahiServerState, ctx: ?*anyopaque) callconv(.c) void {
    const self = worker(ctx);
    const server = ptr.?;
    switch (state) {
        a.AVAHI_SERVER_RUNNING => if (!self.publish(server)) self.fail(),
        a.AVAHI_SERVER_REGISTERING => if (self.group != null) self.discovery.core.s_entry_group_reset(self.group),
        a.AVAHI_SERVER_COLLISION => {
            const alt = a.avahi_alternative_host_name(self.discovery.core.server_get_host_name(server));
            if (alt == null) return self.fail();
            defer a.avahi_free(alt);
            if (self.discovery.core.server_set_host_name(server, alt) < 0) self.fail();
        },
        a.AVAHI_SERVER_FAILURE => self.fail(),
        else => {},
    }
}
pub fn run(instance: [*:0]const u8, host: [*:0]const u8, port: u16, osc: bool, cancel_fd: c_int, ctx: *anyopaque, emit: Emit) callconv(.c) bool {
    if (@import("mdns_client.zig").run(std.mem.span(instance), host, port, osc, cancel_fd, ctx, emit)) |result| return result;
    const core = @import("avahi_core.zig").Api.load() orelse return false;
    defer core.close();
    const poll = a.avahi_simple_poll_new() orelse return false;
    defer a.avahi_simple_poll_free(poll);
    var self: Worker = .{ .poll = poll, .port = port, .discovery = .{ .core = &core, .poll = poll, .instance = std.mem.span(instance), .osc = osc, .ctx = ctx, .emit = emit } };
    var config: a.AvahiServerConfig = undefined;
    if (core.server_config_init(&config) == null) return false;
    defer core.server_config_free(&config);
    a.avahi_free(config.host_name);
    config.host_name = a.avahi_strdup(host);
    if (config.host_name == null) return false;
    config.publish_addresses = @intFromBool(!osc);
    config.publish_workstation = 0;
    config.publish_domain = 0;
    config.publish_hinfo = 0;
    config.enable_wide_area = 0;
    config.disallow_other_stacks = 0;
    const api = a.avahi_simple_poll_get(poll);
    const watch = api.*.watch_new.?(api, cancel_fd, a.AVAHI_WATCH_IN | a.AVAHI_WATCH_HUP | a.AVAHI_WATCH_ERR, cancel, &self) orelse return false;
    defer api.*.watch_free.?(watch);
    var err: c_int = 0;
    const server = core.server_new(api, &config, serverState, &self, &err) orelse return false;
    defer core.server_free(server);
    defer self.discovery.deinit();
    if (!self.discovery.open(server)) return false;
    return a.avahi_simple_poll_loop(poll) >= 0 and !self.failed and !self.discovery.failed;
}
