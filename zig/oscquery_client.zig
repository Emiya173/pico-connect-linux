// Fetch local OSCQuery metadata using HTTP framing from libcurl (including
// chunked bodies), then project writable avatar nodes into the caller's map.
const std = @import("std");
const curl = @import("curl_abi");
const allocator = std.heap.c_allocator;
const Value = std.json.Value;
const Emit = *const fn (*anyopaque, [*]const u8, usize, [*]const u8, usize) callconv(.c) void;
const Host = extern struct { port: u16 = 0, ip: [64]u8 = @splat(0), ip_len: usize = 0 };

fn write(data: [*]const u8, size: usize, items: usize, ctx: *anyopaque) callconv(.c) usize {
    const body: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx));
    const n = std.math.mul(usize, size, items) catch return 0;
    if (n > 16 * 1024 * 1024 - body.items.len) return 0;
    body.appendSlice(allocator, data[0..n]) catch return 0;
    return n;
}

fn fetch(http: *curl.CURL, endpoint: []const u8, path: []const u8, body: *std.ArrayList(u8)) bool {
    var buffer: [256]u8 = undefined;
    const url = std.fmt.bufPrintSentinel(&buffer, "http://{s}{s}", .{ endpoint, path }, 0) catch return false;
    body.clearRetainingCapacity();
    if (curl.curl_easy_setopt(http, curl.CURLOPT_URL, url.ptr) != curl.CURLE_OK or
        curl.curl_easy_setopt(http, curl.CURLOPT_WRITEDATA, body) != curl.CURLE_OK) return false;
    if (curl.curl_easy_perform(http) != curl.CURLE_OK) return false;
    var status: c_long = 0;
    return curl.curl_easy_getinfo(http, curl.CURLINFO_RESPONSE_CODE, &status) == curl.CURLE_OK and status >= 200 and status < 300;
}

fn readHost(bytes: []const u8, out: *Host) void {
    const tree = std.json.parseFromSlice(Value, allocator, bytes, .{}) catch return;
    defer tree.deinit();
    if (tree.value != .object) return;
    const obj = tree.value.object;
    const port = obj.get("OSC_PORT") orelse return;
    if (port != .integer or port.integer <= 0 or port.integer > 65535) return;
    out.port = @intCast(port.integer);
    if (obj.get("OSC_IP")) |ip| {
        if (ip == .string and ip.string.len <= out.ip.len) {
            @memcpy(out.ip[0..ip.string.len], ip.string);
            out.ip_len = ip.string.len;
        }
    }
}

// Walk only CONTENTS. A tree can contain other JSON objects with unrelated data.
fn nodes(node: Value, ctx: *anyopaque, emit: Emit, depth: usize) void {
    if (node != .object or depth > 128) return;
    const obj = node.object;
    if (obj.get("FULL_PATH")) |path| if (obj.get("TYPE")) |ty| {
        const access = obj.get("ACCESS") orelse Value{ .integer = 3 };
        const writable = access != .integer or access.integer < 0 or access.integer == 2 or access.integer == 3;
        if (path == .string and ty == .string and writable)
            emit(ctx, path.string.ptr, path.string.len, ty.string.ptr, ty.string.len);
    };
    if (obj.get("CONTENTS")) |sub| {
        if (sub == .object) for (sub.object.values()) |child| nodes(child, ctx, emit, depth + 1);
    }
}

pub fn parse(ptr: [*]const u8, len: usize, ctx: *anyopaque, emit: Emit) callconv(.c) bool {
    const tree = std.json.parseFromSlice(Value, allocator, ptr[0..len], .{}) catch return false;
    defer tree.deinit();
    nodes(tree.value, ctx, emit, 0);
    return true;
}

pub fn refresh(ptr: [*]const u8, len: usize, out: *Host, ctx: *anyopaque, emit: Emit) callconv(.c) bool {
    out.* = .{};
    const http = curl.curl_easy_init() orelse return false;
    defer curl.curl_easy_cleanup(http);
    if (curl.curl_easy_setopt(http, curl.CURLOPT_NOSIGNAL, @as(c_long, 1)) != curl.CURLE_OK or
        curl.curl_easy_setopt(http, curl.CURLOPT_NOPROXY, @as([*:0]const u8, "*")) != curl.CURLE_OK or
        curl.curl_easy_setopt(http, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, 800)) != curl.CURLE_OK or
        curl.curl_easy_setopt(http, curl.CURLOPT_TIMEOUT_MS, @as(c_long, 2000)) != curl.CURLE_OK or
        curl.curl_easy_setopt(http, curl.CURLOPT_WRITEFUNCTION, &write) != curl.CURLE_OK) return false;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    const endpoint = ptr[0..len];
    if (fetch(http, endpoint, "/?HOST_INFO", &body)) readHost(body.items, out);
    return fetch(http, endpoint, "/avatar/parameters", &body) and parse(body.items.ptr, body.items.len, ctx, emit);
}
