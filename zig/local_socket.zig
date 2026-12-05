// Linux pathname sockets shared with Steam's mount namespace.
const std = @import("std");
const linux = std.os.linux;
const types = linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC;

pub const Lease = extern struct { lock: c_int, major: u32, minor: u32, inode: u64 };

fn failure(err: linux.E) c_int {
    return -@as(c_int, @backingInt(err));
}

fn stat(path: [*:0]const u8, info: *linux.Statx) linux.E {
    return linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .INO = true }, info));
}

fn removeOwned(path: [*:0]const u8, lease: Lease) void {
    var info: linux.Statx = undefined;
    if (stat(path, &info) == .SUCCESS and info.mode & linux.S.IFMT == linux.S.IFSOCK and
        info.ino == lease.inode and info.dev_major == lease.major and info.dev_minor == lease.minor)
    {
        _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    }
}

pub fn release(path: [*:0]const u8, lease: *const Lease) callconv(.c) void {
    removeOwned(path, lease.*);
    _ = linux.close(lease.lock);
}

pub fn listen(path: [*:0]const u8, lease: *Lease) callconv(.c) c_int {
    const name = std.mem.span(path);
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    if (name.len == 0 or name.len >= address.path.len) return failure(.NAMETOOLONG);
    @memcpy(address.path[0..name.len], name);
    const addr_len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + name.len + 1);

    // Keep the lock inode in place between restarts so competing openers always
    // rendezvous on the same inode. Never truncate user-supplied files.
    var buffer: [116]u8 = undefined;
    const lock_name = std.fmt.bufPrintSentinel(&buffer, "{s}.lock", .{name}, 0) catch return failure(.NAMETOOLONG);
    const fd = linux.openat(linux.AT.FDCWD, lock_name.ptr, .{ .ACCMODE = .RDONLY, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0o600);
    if (linux.errno(fd) != .SUCCESS) return failure(linux.errno(fd));
    const lock: i32 = @intCast(fd);
    var installed = false;
    defer if (!installed) {
        _ = linux.close(lock);
    };
    const flock_ex_nb = 2 | 4;
    const locked = linux.errno(linux.flock(lock, flock_ex_nb));
    if (locked != .SUCCESS) return failure(if (locked == .AGAIN) .ADDRINUSE else locked);

    const result = linux.socket(linux.AF.UNIX, types, 0);
    if (linux.errno(result) != .SUCCESS) return failure(linux.errno(result));
    const sock: i32 = @intCast(result);
    defer if (!installed) {
        _ = linux.close(sock);
    };
    var err = linux.errno(linux.bind(sock, @ptrCast(&address), addr_len));
    if (err == .ADDRINUSE) {
        var previous: linux.Statx = undefined;
        if (stat(path, &previous) != .SUCCESS or previous.mode & linux.S.IFMT != linux.S.IFSOCK) return failure(.ADDRINUSE);
        // Older hosts did not hold the lock. Only reclaim a refused stale socket.
        const probe = linux.socket(linux.AF.UNIX, types, 0);
        if (linux.errno(probe) != .SUCCESS) return failure(linux.errno(probe));
        const state = linux.errno(linux.connect(@intCast(probe), &address, addr_len));
        _ = linux.close(@intCast(probe));
        if (state != .CONNREFUSED) return failure(.ADDRINUSE);
        removeOwned(path, .{ .lock = lock, .major = previous.dev_major, .minor = previous.dev_minor, .inode = previous.ino });
        err = linux.errno(linux.bind(sock, @ptrCast(&address), addr_len));
    }
    if (err != .SUCCESS) return failure(err);
    var info: linux.Statx = undefined;
    err = stat(path, &info);
    if (err != .SUCCESS) return failure(err);
    lease.* = .{ .lock = lock, .major = info.dev_major, .minor = info.dev_minor, .inode = info.ino };
    err = linux.errno(linux.listen(sock, 128));
    if (err != .SUCCESS) {
        removeOwned(path, lease.*);
        return failure(err);
    }
    installed = true;
    return sock;
}
