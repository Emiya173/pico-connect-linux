// In-process desktop capture. Appsink provides complete encoded access units,
// including AV1 temporal units, without routing raw pixels through a pipe.
const std = @import("std");
const gst = @import("gst_abi");

pub const Config = extern struct {
    source: u32, // 1 PipeWire, 2 X11, 3 test pattern, 4 RGB, 5 RGBx, 6 RGBA
    backend: u32, // 1 VA, 2 NVENC, 3 CPU
    codec: u32, // PICO VideoCodecType
    width: u32,
    height: u32,
    fps: u32,
    bitrate: u32,
    gop: u32,
    ten_bit: bool,
    node: u32,
    remote: c_int,
    crop: [4]i32,
};

fn pipeline(a: std.mem.Allocator, c: *const Config, input_size: ?[2]u32) ![:0]const u8 {
    const source = switch (c.source) {
        1 => try std.fmt.allocPrint(a, "pipewiresrc fd={d} path={d} do-timestamp=true keepalive-time=16 " ++ pipewire_buffers, .{ c.remote, c.node }),
        7 => if (input_size == null) return error.MissingInputSize else try std.fmt.allocPrint(a, "fdsrc fd={d} blocksize=262144 ! rawvideoparse format=nv12 width={d} height={d} framerate={d}/1", .{ c.remote, input_size.?[0], input_size.?[1], c.fps }),
        2 => try std.fmt.allocPrint(a, "ximagesrc use-damage=false endx={d} endy={d}", .{ c.width - 1, c.height - 1 }),
        3 => try std.fmt.allocPrint(a, "videotestsrc is-live=true pattern=ball ! video/x-raw,width={d},height={d},framerate={d}/1", .{ c.width, c.height, c.fps }),
        4, 5, 6 => try std.fmt.allocPrint(a, "appsrc name=raw format=time is-live=true ! video/x-raw,format={s},width={d},height={d},framerate={d}/1", .{ rawFormat(c.source), c.width, c.height, c.fps }),
        else => return error.UnknownSource,
    };
    const crop = if (std.mem.eql(i32, &c.crop, &.{ 0, 0, 0, 0 })) "" else try std.fmt.allocPrint(a, " ! videocrop left={d} top={d} right={d} bottom={d}", .{ c.crop[0], c.crop[1], c.crop[2], c.crop[3] });
    const ten = c.ten_bit and c.codec == 2;
    const convert: []const u8 = switch (c.backend) {
        // Raw VR frames already have the negotiated eye dimensions. Upload
        // encoder-ready YUV directly. Mesa VA VPP's RGB conversion brightens
        // dark tones on the RX 9070 XT, including with explicit colorimetry.
        1 => if (c.source >= 4 and c.source <= 6) "videoconvert n-threads=2 ! video/x-raw,colorimetry=bt709" else "vapostproc ! video/x-raw(memory:VAMemory)",
        2 => "cudaupload ! cudaconvertscale ! video/x-raw(memory:CUDAMemory)",
        3 => "videoconvertscale add-borders=false ! video/x-raw",
        else => return error.UnknownBackend,
    };
    const format: []const u8 = if (c.backend == 3) (if (ten) "I420_10LE" else "I420") else (if (ten) "P010_10LE" else "NV12");
    const caps: []const u8 = switch (c.codec) {
        1 => "h264parse config-interval=-1 ! video/x-h264,stream-format=byte-stream,alignment=au",
        2 => "h265parse config-interval=-1 ! video/x-h265,stream-format=byte-stream,alignment=au",
        3 => "av1parse ! video/x-av1,stream-format=obu-stream,alignment=tu",
        else => return error.UnknownCodec,
    };
    const br = c.bitrate;
    const gop = std.math.clamp(c.gop, 1, 1024);
    const encoder = switch (c.backend) {
        1 => blk: {
            const name: []const u8 = switch (c.codec) {
                1 => "vah264enc",
                2 => "vah265enc",
                else => "vaav1enc",
            };
            const latency: []const u8 = if (c.codec == 3) "hierarchical-level=1" else "b-frames=0";
            break :blk try std.fmt.allocPrint(a, "{s} {s} rate-control=cbr bitrate={d} key-int-max={d}", .{ name, latency, br, gop });
        },
        2 => blk: {
            const name: []const u8 = switch (c.codec) {
                1 => "nvh264enc",
                2 => "nvh265enc",
                else => "nvav1enc",
            };
            break :blk try std.fmt.allocPrint(a, "{s} preset=p1 tune=low-latency zerolatency=true rc-mode=cbr bitrate={d} gop-size={d}", .{ name, br, gop });
        },
        else => switch (c.codec) {
            1 => try std.fmt.allocPrint(a, "x264enc speed-preset=ultrafast tune=zerolatency bframes=0 bitrate={d} key-int-max={d}", .{ br, gop }),
            2 => try std.fmt.allocPrint(a, "x265enc speed-preset=ultrafast tune=zerolatency bitrate={d} key-int-max={d}", .{ br, gop }),
            else => try std.fmt.allocPrint(a, "av1enc cpu-used=8 usage-profile=realtime end-usage=cbr lag-in-frames=0 row-mt=true threads=4 target-bitrate={d} keyframe-max-dist={d}", .{ br, gop }),
        },
    };
    const pacing = if (c.source >= 4) "" else try std.fmt.allocPrint(a, " ! queue max-size-buffers=2 leaky=downstream{s} ! videorate drop-only=true max-rate={d}", .{ crop, c.fps });
    return std.fmt.allocPrintSentinel(a, "{s}{s} ! {s},format={s},width={d},height={d} ! {s} ! {s} ! appsink name=out sync=false max-buffers=2", .{ source, pacing, convert, format, c.width, c.height, encoder, caps }, 0);
}

pub const Poll = *const fn (*anyopaque) callconv(.c) u8;
// The source retains its last frame for keepalive. Leave room for the producer
// and encoder as well; the downstream leaky queue already bounds latency.
pub const pipewire_buffers = "max-buffers=8";
const Frame = *const fn (*anyopaque, [*]const u8, usize) callconv(.c) void;

fn describe(out: []u8, err: [*c]gst.GError, fallback: []const u8) void {
    const msg = if (err != null and err.*.message != null) std.mem.span(err.*.message) else fallback;
    const len = @min(msg.len, out.len - 1);
    @memcpy(out[0..len], msg[0..len]);
    out[len] = 0;
    if (err != null) gst.g_error_free(err);
}

pub fn millis() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

const Pipeline = struct {
    pipe: *gst.GstElement,
    sink: *gst.GstElement,
    bus: *gst.GstBus,

    fn open(config: *const Config, input_size: ?[2]u32, reason: *[512]u8) ?Pipeline {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const graph = pipeline(arena.allocator(), config, input_size) catch |err| {
            describe(reason, null, @errorName(err));
            return null;
        };
        var err: [*c]gst.GError = null;
        if (gst.gst_init_check(null, null, &err) == 0) {
            describe(reason, err, "GStreamer unavailable");
            return null;
        }
        const pipe = gst.gst_parse_launch(graph.ptr, &err);
        if (err != null or pipe == null) {
            if (pipe != null) gst.gst_object_unref(pipe);
            describe(reason, err, "incomplete pipeline");
            return null;
        }
        const result: Pipeline = .{
            .pipe = pipe,
            .sink = gst.gst_bin_get_by_name(@ptrCast(pipe), "out"),
            .bus = gst.gst_element_get_bus(pipe),
        };
        if (gst.gst_element_set_state(pipe, gst.GST_STATE_PLAYING) == gst.GST_STATE_CHANGE_FAILURE) {
            if (!busError(result.bus, reason)) describe(reason, null, "could not enter PLAYING");
            result.close();
            return null;
        }
        return result;
    }

    fn close(self: Pipeline) void {
        _ = gst.gst_element_set_state(self.pipe, gst.GST_STATE_NULL);
        gst.gst_object_unref(self.bus);
        gst.gst_object_unref(self.sink);
        gst.gst_object_unref(self.pipe);
    }

    fn keyframe(self: Pipeline) bool {
        const event = gst.gst_video_event_new_upstream_force_key_unit(std.math.maxInt(u64), 1, 0);
        return gst.gst_element_send_event(self.sink, event) != 0;
    }
};

pub fn run(c: *const Config, ctx: *anyopaque, poll: Poll, frame: Frame, reason: *[512]u8) callconv(.c) bool {
    return runOutput(c, null, ctx, poll, frame, reason);
}
pub fn runOutput(c: *const Config, input_size: ?[2]u32, ctx: *anyopaque, poll: Poll, frame: Frame, reason: *[512]u8) bool {
    const pipe = Pipeline.open(c, input_size, reason) orelse return false;
    defer pipe.close();
    const sink = pipe.sink;
    const bus = pipe.bus;
    var last_frame = millis();
    var produced = false;
    var keyframe_at: ?i64 = null;
    var last_request: i64 = -1000;
    while (true) {
        const now = millis();
        switch (poll(ctx)) {
            1 => return true,
            2 => if (produced and keyframe_at == null and now - last_request >= 250) {
                if (!pipe.keyframe()) {
                    describe(reason, null, "keyframe request rejected");
                    return false;
                }
                keyframe_at = now;
                last_request = now;
            },
            else => {},
        }
        const sample = gst.gst_app_sink_try_pull_sample(@ptrCast(sink), 40 * std.time.ns_per_ms);
        if (sample == null) {
            if (busError(bus, reason)) return false;
            if (gst.gst_app_sink_is_eos(@ptrCast(sink)) != 0) {
                describe(reason, null, "capture reached end of stream");
                return false;
            }
            if (now - last_frame > 5000) {
                describe(reason, null, if (produced) "desktop encoder stopped producing frames" else "no encoded frame within five seconds");
                return false;
            }
            continue;
        }
        defer gst.gst_sample_unref(sample);
        const buffer = gst.gst_sample_get_buffer(sample);
        if (buffer == null) continue;
        var map: gst.GstMapInfo = undefined;
        if (gst.gst_buffer_map(buffer, &map, gst.GST_MAP_READ) == 0) {
            describe(reason, null, "encoded sample could not be mapped");
            return false;
        }
        defer gst.gst_buffer_unmap(buffer, &map);
        if (map.size == 0) continue;
        if (gst.gst_buffer_get_flags(buffer) & gst.GST_BUFFER_FLAG_DELTA_UNIT == 0) keyframe_at = null;
        if (keyframe_at) |when| if (now - when > 1200) {
            describe(reason, null, "encoder missed the requested keyframe");
            return false;
        };
        frame(ctx, map.data, map.size);
        last_frame = millis();
        produced = true;
    }
}

fn busError(bus: [*c]gst.GstBus, reason: *[512]u8) bool {
    const message = gst.gst_bus_pop_filtered(bus, gst.GST_MESSAGE_ERROR);
    if (message == null) return false;
    defer gst.gst_message_unref(message);
    var err: [*c]gst.GError = null;
    gst.gst_message_parse_error(message, &err, null);
    describe(reason, err, "GStreamer streaming error");
    return true;
}

// One agreed format is used in the session description, reply, and encoder.
// A late portal grant can change the input size while the output stays fixed.
pub const Format = extern struct { width: u32, height: u32, fps: u32, bitrate: u32 };

pub fn negotiate(request_w: f32, request_h: f32, available_w: u32, available_h: u32, rate: i32, bitrate: i32, default_rate: u32, default_bitrate: u32, out: *Format) callconv(.c) void {
    const valid = std.math.isFinite(request_w) and std.math.isFinite(request_h) and request_w > 0 and request_h > 0;
    const w: f64 = if (valid) request_w else 1920;
    const h: f64 = if (valid) request_h else 1080;
    const bound_w: f64 = @floatFromInt(if (available_w > 0) @min(4096, available_w) else 4096);
    const bound_h: f64 = @floatFromInt(if (available_h > 0) @min(4096, available_h) else 4096);
    const scale = @min(1.0, bound_w / w, bound_h / h);
    const fps: u32 = if (rate > 1000) @divTrunc(@as(u32, @intCast(rate)) + 500, 1000) else if (rate > 0) @intCast(rate) else default_rate;
    out.* = .{
        .width = @as(u32, @intFromFloat(@max(320.0, @round(w * scale)))) & ~@as(u32, 1),
        .height = @as(u32, @intFromFloat(@max(240.0, @round(h * scale)))) & ~@as(u32, 1),
        .fps = std.math.clamp(fps, 15, 144),
        .bitrate = std.math.clamp(if (bitrate > 0) @as(u32, @intCast(bitrate)) else default_bitrate, 4000, 60000),
    };
}

test "desktop negotiated sizes preserve requests, source limits and fractional refresh" {
    var out: Format = undefined;
    negotiate(720, 1280, 1600, 2560, 59940, 20000, 90, 25000, &out);
    try std.testing.expectEqual(Format{ .width = 720, .height = 1280, .fps = 60, .bitrate = 20000 }, out);
    negotiate(3200, 5120, 1600, 2560, 160000, 204800, 90, 25000, &out);
    try std.testing.expectEqual(Format{ .width = 1600, .height = 2560, .fps = 144, .bitrate = 60000 }, out);
    negotiate(std.math.nan(f32), 1, 0, 0, 0, -1, 60, 30, &out);
    try std.testing.expectEqual(Format{ .width = 1920, .height = 1080, .fps = 60, .bitrate = 4000 }, out);
}

fn rawFormat(source: u32) [:0]const u8 {
    return switch (source) {
        4 => "RGB",
        5 => "RGBx",
        else => "RGBA",
    };
}

pub const RawFrame = extern struct { pixels: [*]u8, len: usize, owner: *anyopaque };
pub const Next = *const fn (*anyopaque, u64, bool, *RawFrame) callconv(.c) u8;
pub const Release = *const fn (?*anyopaque) callconv(.c) void;
pub const Output = *const fn (*anyopaque, u64, [*]const u8, usize) callconv(.c) void;

fn submit(src: *gst.GstAppSrc, config: *const Config, raw: RawFrame, index: u64, release: Release) bool {
    // GStreamer owns the raw storage until the converter releases its last reference.
    const buffer = gst.gst_buffer_new_wrapped_full(gst.GST_MEMORY_FLAG_READONLY, raw.pixels, raw.len, 0, raw.len, raw.owner, release);
    if (buffer == null) {
        release(raw.owner);
        return false;
    }
    const stride = config.width * (if (config.source == 4) @as(u32, 3) else @as(u32, 4));
    var strides = [_]c_int{ @intCast(stride), 0, 0, 0 };
    var offsets = [_]usize{ 0, 0, 0, 0 };
    if (raw.len != @as(usize, stride) * config.height or gst.gst_buffer_add_video_meta_full(buffer, gst.GST_VIDEO_FRAME_FLAG_NONE, gst.gst_video_format_from_string(rawFormat(config.source)), config.width, config.height, 1, &offsets, &strides) == null) {
        gst.gst_buffer_unref(buffer);
        return false;
    }
    buffer.*.pts = gst.gst_util_uint64_scale(index, gst.GST_SECOND, config.fps);
    buffer.*.duration = gst.gst_util_uint64_scale(index + 1, gst.GST_SECOND, config.fps) - buffer.*.pts;
    return gst.gst_app_src_push_buffer(src, buffer) == gst.GST_FLOW_OK;
}

// Real-time codecs can buffer or skip input. Recover its original frame index
// from the sample segment even when the encoder applies a constant PTS offset.
pub fn runRaw(c: *const Config, ctx: *anyopaque, poll: Poll, next: Next, release: Release, output: Output, reason: *[512]u8) callconv(.c) bool {
    if (c.source < 4 or c.source > 6 or c.fps == 0 or c.width == 0 or c.width > 8192 or c.height == 0 or c.height > 8192) {
        describe(reason, null, "unsupported raw frame format");
        return false;
    }
    const pipe = Pipeline.open(c, null, reason) orelse return false;
    defer pipe.close();
    const src: *gst.GstAppSrc = @ptrCast(gst.gst_bin_get_by_name(@ptrCast(pipe.pipe), "raw"));
    defer gst.gst_object_unref(src);
    var sent: u64 = 0;
    var consumed: u64 = 0;
    var eos = false;
    var progress = millis();
    var keyframe_at: ?i64 = null;
    while (true) {
        switch (poll(ctx)) {
            1 => return true,
            2 => if (consumed > 0 and !eos and keyframe_at == null) {
                if (!pipe.keyframe()) {
                    describe(reason, null, "VR encoder rejected keyframe request");
                    return false;
                }
                keyframe_at = millis();
            },
            else => {},
        }

        var submitted = false;
        if (!eos and sent - consumed < 16) {
            var raw: RawFrame = undefined;
            switch (next(ctx, sent, sent == consumed, &raw)) {
                1 => {
                    if (!submit(src, c, raw, sent, release)) {
                        describe(reason, null, "VR encoder rejected raw frame");
                        return false;
                    }
                    if (sent == consumed) progress = millis();
                    sent += 1;
                    submitted = true;
                },
                2 => {
                    _ = gst.gst_app_src_end_of_stream(src);
                    eos = true;
                    progress = millis();
                },
                3 => return true,
                else => {},
            }
        }

        const sample = gst.gst_app_sink_try_pull_sample(@ptrCast(pipe.sink), if (submitted) 0 else 2 * std.time.ns_per_ms);
        if (sample == null) {
            if (busError(pipe.bus, reason)) return false;
            if (gst.gst_app_sink_is_eos(@ptrCast(pipe.sink)) != 0) return eos;
            if ((eos or sent > consumed) and millis() - progress > 5000) {
                describe(reason, null, "VR encoder stalled");
                return false;
            }
            continue;
        }
        defer gst.gst_sample_unref(sample);
        const buffer = gst.gst_sample_get_buffer(sample);
        if (buffer == null) continue;
        const stamp = gst.gst_segment_to_running_time(gst.gst_sample_get_segment(sample), gst.GST_FORMAT_TIME, buffer.*.pts);
        if (stamp == gst.GST_CLOCK_TIME_NONE) {
            describe(reason, null, "encoded VR frame missing timestamp");
            return false;
        }
        const index = gst.gst_util_uint64_scale_round(stamp, c.fps, gst.GST_SECOND);
        if (index < consumed or index >= sent) {
            describe(reason, null, "VR encoder returned an unmatched pose timestamp");
            return false;
        }
        var map: gst.GstMapInfo = undefined;
        if (gst.gst_buffer_map(buffer, &map, gst.GST_MAP_READ) == 0) {
            describe(reason, null, "could not map encoded VR frame");
            return false;
        }
        defer gst.gst_buffer_unmap(buffer, &map);
        progress = millis();
        if (gst.gst_buffer_get_flags(buffer) & gst.GST_BUFFER_FLAG_DELTA_UNIT == 0) keyframe_at = null;
        if (keyframe_at) |at| if (progress - at > 1200) {
            describe(reason, null, "VR encoder missed keyframe request");
            return false;
        };
        output(ctx, index, map.data, map.size);
        consumed = index + 1;
    }
}
