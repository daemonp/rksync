const std = @import("std");
const util = @import("util.zig");

pub const Error = error{
    PermissionDenied,
    DeviceNotFound,
    InvalidPath,
    IoctlInvalidLength,
    IoctlFailed,
};

/// Probe with size 1 to pick up the arch-specific direction bits and field
/// widths (`_IOC_SIZEBITS` is 13 and `_IOC_DIRBITS` is 3 on MIPS/PowerPC/SPARC).
const ioc_probe: std.os.linux.IOCTL.Request = @bitCast(std.os.linux.IOCTL.IOWR('H', 0x06, [1]u8));
const max_ioctl_size: usize = @intCast(std.math.maxInt(@TypeOf(ioc_probe.size)));

/// Encodes the `HIDIOCSFEATURE(n)` request number. Mirrors the kernel's
/// `_IOWR('H', 0x06, __u8[n])`. Callers must keep `n <= max_ioctl_size`.
pub fn hidIocSetFeature(n: u32) u32 {
    std.debug.assert(n <= max_ioctl_size);
    const request: std.os.linux.IOCTL.Request = .{
        .nr = 0x06,
        .io_type = 'H',
        .size = @intCast(n),
        .dir = ioc_probe.dir,
    };
    return @bitCast(request);
}

pub const OpenMode = enum { read_write, write_only, read_only };

pub fn open(ctx: *util.Ctx, path: []const u8, mode: OpenMode) !std.Io.File {
    // `openFileAbsolute` asserts on a relative path: a panic in safe builds and
    // undefined behaviour in ReleaseFast. Return a normal error instead.
    if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
    return std.Io.Dir.openFileAbsolute(ctx.io, path, .{
        .mode = switch (mode) {
            .read_write => .read_write,
            .write_only => .write_only,
            .read_only => .read_only,
        },
    }) catch |e| switch (e) {
        error.AccessDenied => error.PermissionDenied,
        error.FileNotFound => error.DeviceNotFound,
        else => e,
    };
}

/// `bytes` MUST be mutable: HIDIOCSFEATURE is `_IOC_WRITE|_IOC_READ` and the
/// kernel may write the report back into the buffer.
pub fn setFeature(file: std.Io.File, bytes: []u8) !void {
    if (bytes.len == 0 or bytes.len > max_ioctl_size) return error.IoctlInvalidLength;
    const request = hidIocSetFeature(@intCast(bytes.len));
    while (true) {
        const rc = std.os.linux.ioctl(file.handle, request, @intFromPtr(bytes.ptr));
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .ACCES, .PERM => return error.PermissionDenied,
            .INVAL => return error.IoctlInvalidLength,
            .NODEV, .NOENT => return error.DeviceNotFound,
            else => return error.IoctlFailed,
        }
    }
}

pub fn remediation(ctx: *util.Ctx, path: []const u8) !void {
    // `rksync install` self-escalates via sudo/pkexec, so invoke it directly
    // rather than through sudo. Print the absolute path because ~/.local/bin
    // may not be in $PATH, and because `sudo {s} sync` below needs it when
    // sudo's secure_path omits ~/.local/bin.
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe = util.selfExe(ctx, &exe_buf) orelse "rksync";
    try ctx.err.print(
        \\rksync: {s}: permission denied
        \\
        \\The kernel hidraw node is root-only. Grant your user access with a udev
        \\rule (recommended), then re-plug the keyboard:
        \\
        \\  {s} install
        \\
        \\That writes /etc/udev/rules.d/60-rk-s98.rules restricted to the RK-S98
        \\vendor HID interface. Wired nodes get write-only access because that
        \\interface also carries an NKRO keyboard report; the dongle's vendor
        \\interface is read-write because it needs acknowledgement packets.
        \\
        \\For a one-off test right now:  sudo {s} sync
        \\
    , .{ path, exe, exe });
    try ctx.err.flush();
}

test "HIDIOCSFEATURE numbers match the kernel header" {
    try std.testing.expectEqual(@as(u32, 0xC2084806), hidIocSetFeature(520));
    try std.testing.expectEqual(@as(u32, 0xC0404806), hidIocSetFeature(64));
}

test "open maps a missing node to DeviceNotFound" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try std.testing.expectError(error.DeviceNotFound, open(&ctx, "/dev/rksync-no-such-hidraw-node", .read_write));
    try std.testing.expectError(error.DeviceNotFound, open(&ctx, "/dev/rksync-no-such-hidraw-node", .write_only));
}

test "setFeature on a non-hidraw fd reports IoctlFailed" {
    const file = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .read_write });
    defer file.close(std.testing.io);

    var report = std.mem.zeroes([64]u8);
    try std.testing.expectError(error.IoctlFailed, setFeature(file, &report));
}

test "remediation names the failing path and the absolute install command" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [2048]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try remediation(&ctx, "/dev/hidraw4");
    const printed = err_w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, printed, "/dev/hidraw4: permission denied") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "vendor HID interface") != null);
    // Install self-escalates, so it is invoked directly; the absolute path is
    // still printed because ~/.local/bin may not be in $PATH.
    try std.testing.expect(std.mem.indexOf(u8, printed, "\n  /") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "\n  sudo /") == null);
    const install_start = std.mem.indexOf(u8, printed, "\n  /").?;
    const install_line = printed[install_start + 1 ..];
    const install_end = std.mem.indexOfScalar(u8, install_line, '\n') orelse install_line.len;
    try std.testing.expect(std.mem.endsWith(u8, install_line[0..install_end], " install"));
    // The one-off sync still runs through sudo, so it keeps the absolute path.
    const sync_start = std.mem.indexOf(u8, printed, "  sudo /").?;
    const sync_line = printed[sync_start..];
    try std.testing.expect(std.mem.indexOf(u8, sync_line, " sync\n") != null);
}

test "open rejects a relative path instead of asserting" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try std.testing.expectError(error.InvalidPath, open(&ctx, "hidraw4", .read_write));
}

test "setFeature rejects empty and oversized reports before the ioctl" {
    const file = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .read_write });
    defer file.close(std.testing.io);

    var report = std.mem.zeroes([64]u8);
    try std.testing.expectError(error.IoctlInvalidLength, setFeature(file, report[0..0]));

    var oversized: [max_ioctl_size + 1]u8 = undefined;
    try std.testing.expectError(error.IoctlInvalidLength, setFeature(file, &oversized));
}
