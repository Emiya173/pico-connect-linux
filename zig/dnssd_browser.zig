//! Shared DNS-SD identity, address selection and removal rules for the
//! system Avahi daemon and the daemon-free responder.
const std = @import("std");
const a = @import("avahi_abi");
const alloc = std.heap.c_allocator;
pub const Emit = *const fn (*anyopaque, [*]const u8, usize, u32, u16) callconv(.c) void;

pub fn Discovery(comptime system: bool) type {
    return struct {
        const Self = @This();
        const Server = if (system) a.AvahiClient else a.AvahiServer;
        const Browser = if (system) a.AvahiServiceBrowser else a.AvahiSServiceBrowser;
        const Resolver = if (system) a.AvahiServiceResolver else a.AvahiSServiceResolver;

        fn freeResolver(self: *Self, resolver: *Resolver) void {
            if (system) {
                _ = a.avahi_service_resolver_free(resolver);
            } else self.core.s_service_resolver_free(resolver);
        }
        const Peer = struct {
            name: []const u8,
            interface: c_int,
            protocol: c_int,
            resolver: *Resolver,
            ip: u32 = 0,
            ipv4: bool = false,
            port: u16 = 0,
        };

        core: if (system) void else *const @import("avahi_core.zig").Api = if (system) {} else undefined,
        server: ?*Server = null,
        browser: ?*Browser = null,
        poll: *a.AvahiSimplePoll,
        instance: [:0]const u8,
        osc: bool,
        ctx: *anyopaque,
        emit: Emit,
        failed: bool = false,
        peers: std.ArrayList(Peer) = .empty,

        pub fn service(self: Self) [*:0]const u8 {
            return if (self.osc) "_oscjson._tcp" else "_picoxrss2._tcp";
        }
        pub fn open(self: *Self, server: *Server) bool {
            self.server = server;
            const start = if (system) a.avahi_service_browser_new else self.core.s_service_browser_new;
            self.browser = start(server, -1, a.AVAHI_PROTO_UNSPEC, self.service(), "local", 0, browse, self) orelse return false;
            return true;
        }
        pub fn deinit(self: *Self) void {
            const freeBrowser = if (system) a.avahi_service_browser_free else self.core.s_service_browser_free;
            if (self.browser) |b| _ = freeBrowser(b);
            for (self.peers.items) |peer| {
                self.freeResolver(peer.resolver);
                alloc.free(peer.name);
            }
            self.peers.deinit(alloc);
        }
        fn remove(self: *Self, index: usize) void {
            const old = self.peers.swapRemove(index);
            defer alloc.free(old.name);
            self.freeResolver(old.resolver);
            if (old.port != 0 and self.osc) self.emitPreferred(old.name);
        }
        fn emitPreferred(self: *Self, name: []const u8) void {
            var best: ?Peer = null;
            for (self.peers.items) |peer| {
                if (peer.port == 0 or !std.mem.eql(u8, name, peer.name)) continue;
                if (best == null or (peer.ipv4 and !best.?.ipv4) or
                    (peer.ipv4 == best.?.ipv4 and peer.interface < best.?.interface)) best = peer;
            }
            if (best) |peer| self.emit(self.ctx, name.ptr, name.len, peer.ip, peer.port) else self.emit(self.ctx, name.ptr, name.len, 0, 0);
        }
        fn resolved(resolver: ?*Resolver, _: c_int, _: c_int, event: a.AvahiResolverEvent, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, address: [*c]const a.AvahiAddress, port: u16, _: ?*a.AvahiStringList, _: a.AvahiLookupResultFlags, ctx: ?*anyopaque) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(ctx.?));
            if (event != a.AVAHI_RESOLVER_FOUND or address == null or port == 0) return;
            const ip: u32 = if (address.*.proto == a.AVAHI_PROTO_INET) std.mem.bigToNative(u32, address.*.data.ipv4.address) else if (self.osc) 0x7f000001 else return;
            for (self.peers.items) |*peer| {
                if (peer.resolver != resolver) continue;
                const ipv4 = address.*.proto == a.AVAHI_PROTO_INET;
                if (peer.ip != ip or peer.port != port or peer.ipv4 != ipv4) {
                    peer.ipv4 = ipv4;
                    peer.ip = ip;
                    peer.port = port;
                    if (self.osc) self.emitPreferred(peer.name) else self.emit(self.ctx, peer.name.ptr, peer.name.len, ip, port);
                }
                return;
            }
        }
        fn browse(_: ?*Browser, interface: c_int, protocol: c_int, event: a.AvahiBrowserEvent, name: [*c]const u8, service_type: [*c]const u8, domain: [*c]const u8, _: a.AvahiLookupResultFlags, ctx: ?*anyopaque) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(ctx.?));
            if (event == a.AVAHI_BROWSER_FAILURE) {
                self.failed = true;
                a.avahi_simple_poll_quit(self.poll);
                return;
            }
            if (event != a.AVAHI_BROWSER_NEW and event != a.AVAHI_BROWSER_REMOVE) return;
            const id = std.mem.span(name);
            if (std.mem.eql(u8, id, self.instance)) return;
            if (self.osc) {
                if (!std.mem.startsWith(u8, id, "VRChat-Client-")) return;
            } else if (std.mem.startsWith(u8, id, "xre_")) return;
            for (self.peers.items, 0..) |peer, i| {
                if (peer.interface == interface and peer.protocol == protocol and std.mem.eql(u8, peer.name, id)) {
                    if (event == a.AVAHI_BROWSER_REMOVE) self.remove(i);
                    return;
                }
            }
            if (event != a.AVAHI_BROWSER_NEW) return;
            const family: c_int = if (self.osc) a.AVAHI_PROTO_UNSPEC else a.AVAHI_PROTO_INET;
            const start = if (system) a.avahi_service_resolver_new else self.core.s_service_resolver_prepare;
            const resolver = start(self.server, interface, protocol, name, service_type, domain, family, a.AVAHI_LOOKUP_NO_TXT, resolved, ctx) orelse return;
            const owned = alloc.dupe(u8, id) catch {
                self.freeResolver(resolver);
                return;
            };
            self.peers.append(alloc, .{ .name = owned, .interface = interface, .protocol = protocol, .resolver = resolver }) catch {
                self.freeResolver(resolver);
                alloc.free(owned);
                return;
            };
            if (!system) self.core.s_service_resolver_start(resolver);
        }
    };
}
