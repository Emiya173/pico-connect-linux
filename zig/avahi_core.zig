//! Avahi's client and embedded responder export conflicting internal symbols.
//! Keep the optional responder local and resolve its internal calls within its DSO.
const std = @import("std");
const a = @import("avahi_abi");

pub const Api = struct {
    handle: *anyopaque,
    s_entry_group_commit: *const @TypeOf(a.avahi_s_entry_group_commit),
    s_entry_group_is_empty: *const @TypeOf(a.avahi_s_entry_group_is_empty),
    s_entry_group_new: *const @TypeOf(a.avahi_s_entry_group_new),
    s_entry_group_reset: *const @TypeOf(a.avahi_s_entry_group_reset),
    s_service_browser_free: *const @TypeOf(a.avahi_s_service_browser_free),
    s_service_browser_new: *const @TypeOf(a.avahi_s_service_browser_new),
    s_service_resolver_free: *const @TypeOf(a.avahi_s_service_resolver_free),
    s_service_resolver_prepare: *const @TypeOf(a.avahi_s_service_resolver_prepare),
    s_service_resolver_start: *const @TypeOf(a.avahi_s_service_resolver_start),
    server_add_address: *const @TypeOf(a.avahi_server_add_address),
    server_add_service_strlst: *const @TypeOf(a.avahi_server_add_service_strlst),
    server_config_free: *const @TypeOf(a.avahi_server_config_free),
    server_config_init: *const @TypeOf(a.avahi_server_config_init),
    server_free: *const @TypeOf(a.avahi_server_free),
    server_get_host_name: *const @TypeOf(a.avahi_server_get_host_name),
    server_get_host_name_fqdn: *const @TypeOf(a.avahi_server_get_host_name_fqdn),
    server_new: *const @TypeOf(a.avahi_server_new),
    server_set_host_name: *const @TypeOf(a.avahi_server_set_host_name),

    pub fn load() ?Api {
        const handle = std.c.dlopen("libavahi-core.so.7", .{ .NOW = true, .DEEPBIND = true }) orelse return null;
        var api: Api = undefined;
        api.handle = handle;
        inline for (comptime std.meta.fieldNames(Api)[1..]) |name| {
            @field(api, name) = @ptrCast(std.c.dlsym(handle, "avahi_" ++ name) orelse {
                _ = std.c.dlclose(handle);
                return null;
            });
        }
        return api;
    }

    pub fn close(api: *const Api) void {
        _ = std.c.dlclose(api.handle);
    }
};
