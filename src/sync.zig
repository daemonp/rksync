//! One-shot sync: find the right hidraw node, build the SetScreenParam
//! report, and (unless `--dry-run`) send it as a wired feature report or as
//! report-19 output reports on a 2.4 GHz dongle.
//!
//! The whole path is `onceFrom(ctx, dev_root, sys_root, opts)` so tests can
//! point discovery at a fake tree. `once` supplies the real roots.

const std = @import("std");
const cli = @import("cli.zig");
const clock = @import("clock.zig");
const discover = @import("discover.zig");
const dongle = @import("dongle.zig");
const hidraw = @import("hidraw.zig");
const protocol = @import("protocol.zig");
const util = @import("util.zig");
const volume = @import("volume.zig");

pub fn params(vol: u8, lt: clock.LocalTime) protocol.SysParam {
    return .{
        .volume = @min(vol, 100),
        .year = lt.year,
        .month = lt.month,
        .day = lt.day,
        .hour = lt.hour,
        .minute = lt.minute,
        .second = lt.second,
        .weekday = lt.weekday,
    };
}

pub fn once(ctx: *util.Ctx, opts: cli.SyncOpts) !void {
    _ = try onceMode(ctx, "/dev", "/sys/class/hidraw", opts, true, null, 0, null);
}

pub fn onceFrom(ctx: *util.Ctx, dev_root: []const u8, sys_root: []const u8, opts: cli.SyncOpts) !void {
    _ = try onceMode(ctx, dev_root, sys_root, opts, true, null, 0, null);
}

/// A volume read is a point-in-time observation. If the mixer has been dead
/// long enough, repeating the last value forever would hide a broken audio
/// stack; after this age the daemon refuses instead of guessing.
pub const VOLUME_CACHE_TTL_MS: i64 = 10 * 60 * 1000;

pub const VolumeCache = struct {
    value: u8,
    at_ms: i64,
};

/// Daemon variant: the caller rate-limits and prints its own one-line message,
/// so the long udev remediation block must not repeat on every attempt. The
/// cache remembers the last successfully read volume, so a transient PipeWire
/// failure does not force a guessed value. `skip_volume` makes a volume-only
/// wakeup a no-op when the mixer value has not changed.
pub fn onceQuiet(
    ctx: *util.Ctx,
    opts: cli.SyncOpts,
    last_volume: *?VolumeCache,
    now_ms: i64,
    skip_volume: ?u8,
) !bool {
    return onceMode(ctx, "/dev", "/sys/class/hidraw", opts, false, last_volume, now_ms, skip_volume);
}

/// `--volume` wins; otherwise read the mixer and refresh the daemon's cache.
/// On a transient read failure, reuse the last known value only while it is
/// fresh. `null` means there is no honest volume to send.
fn chooseVolume(forced: ?u8, read_value: ?u8, cache: ?*?VolumeCache, now_ms: i64) ?u8 {
    if (forced) |v| {
        if (cache) |c| c.* = .{ .value = v, .at_ms = now_ms };
        return v;
    }
    if (read_value) |v| {
        if (cache) |c| c.* = .{ .value = v, .at_ms = now_ms };
        return v;
    }
    if (cache) |c| {
        if (c.*) |old| {
            if (now_ms >= old.at_ms and now_ms - old.at_ms <= VOLUME_CACHE_TTL_MS) {
                return old.value;
            }
        }
        // Expired (or never set): do not keep sending a stale value forever.
        c.* = null;
    }
    return null;
}

fn resolveVolume(ctx: *util.Ctx, opts: cli.SyncOpts, cache: ?*?VolumeCache, now_ms: i64) ?u8 {
    // `--volume` must bypass the mixer entirely (it is how the hardware test
    // avoids depending on a running sound server).
    const read_value: ?u8 = if (opts.volume == null) volume.read(ctx) else null;
    return chooseVolume(opts.volume, read_value, cache, now_ms);
}

/// A volume-only wakeup is skipped when the resolved volume matches the last
/// value actually sent. Any forced wakeup (tick, DST, hotplug, clock jump,
/// timezone change) must still refresh the clock.
pub fn skipUnchanged(force: bool, volume_due: bool, last_sent: ?u8) ?u8 {
    if (!force and volume_due) return last_sent;
    return null;
}

fn onceMode(
    ctx: *util.Ctx,
    dev_root: []const u8,
    sys_root: []const u8,
    opts: cli.SyncOpts,
    print_hints: bool,
    last_volume: ?*?VolumeCache,
    now_ms: i64,
    skip_volume: ?u8,
) !bool {
    // `--device` accepts an exact absolute path or a bare `hidrawN` name.
    // Paths with a directory prefix (`/tmp/hidraw4`, `tmp/hidraw4`,
    // `../hidraw4`) must never be stripped to their basename and redirected to
    // `/dev/hidraw4`.
    const raw_device = opts.device;

    var chosen: ?*const discover.Node = null;
    var nodes: []discover.Node = &.{};

    if (raw_device) |raw| {
        nodes = try discover.scan(ctx, dev_root, sys_root, .{ .warn_unknown_pid = print_hints });
        if (std.fs.path.isAbsolute(raw)) {
            for (nodes) |*n| {
                if (std.mem.eql(u8, n.path, raw)) {
                    chosen = n;
                    break;
                }
            }
        } else {
            for (nodes) |*n| {
                if (std.mem.eql(u8, n.name, raw)) {
                    chosen = n;
                    break;
                }
            }
        }
        // `--legacy` relaxes the report-id choice, not discovery. Writing to a
        // path that is not a scanned 258a node (including a non-258a device)
        // is exactly how report 0 lands on a boot keyboard.
        if (chosen == null) {
            if (print_hints) {
                try ctx.err.print("rksync: {s}: not a VID 258a hidraw node in the scan; refusing to write\n", .{raw});
            }
            return error.NoDevice;
        }
    } else {
        nodes = try discover.scan(ctx, dev_root, sys_root, .{ .warn_unknown_pid = print_hints });
        chosen = discover.pick(nodes);
    }

    const n = chosen orelse {
        if (print_hints) {
            try ctx.err.print("rksync: no RK-S98 found (no VID 258a hidraw node under {s})\n", .{dev_root});
        }
        return error.NoDevice;
    };
    // Always operate on the scanned node, never on a caller-supplied path that
    // merely shares a basename with it.
    const node_path = n.path;

    // 258A is a shared SinoWealth vendor id. A matching 519-byte descriptor is
    // necessary but not sufficient: an unrelated model could assign a
    // different meaning to command 0x0B. Writes to unknown ids are opt-in.
    if (!discover.knownPid(n.pid) and !opts.allow_unknown) {
        if (print_hints) {
            try ctx.err.print(
                "rksync: {s}: VID 258a PID 0x{x:0>4} is not a known RK-S98 id; refusing to guess\n" ++
                    "rksync: (use --allow-unknown only if you know this model takes the 0x0B command)\n",
                .{ node_path, n.pid },
            );
        }
        return error.UnknownPid;
    }

    const is_dongle = discover.isDonglePid(n.pid);

    // Validate the transport and its channel before touching the mixer. An
    // unusable node (for example the boot interface) must fail with
    // NoClockChannel or DongleUnsupported, not VolumeUnknown or a spawned
    // wpctl/pactl.
    var report_id: u8 = protocol.REPORT_ID_VENDOR;
    if (is_dongle) {
        try validateDongle(ctx, n, node_path, print_hints);
    } else if (opts.legacy) {
        report_id = protocol.REPORT_ID_LEGACY;
        // Relaxing the 519-byte requirement must not turn the boot keyboard
        // into a target. Require at least one vendor collection on the node.
        if (!discover.hasVendorPage(&n.channels)) {
            if (print_hints) {
                try ctx.err.print(
                    "rksync: {s}: no vendor HID collection; --legacy refuses to use the boot interface\n",
                    .{node_path},
                );
            }
            return error.NoClockChannel;
        }
    } else {
        // No 519-byte channel means no clock frame. In particular, never write
        // the clock into the display channel or send a 520-byte transfer to a
        // smaller declared report.
        const c = n.chosen orelse {
            if (print_hints) {
                try ctx.err.print(
                    "rksync: {s}: no 519-byte clock feature report; refusing to write\n" ++
                        "rksync: use `--legacy` only if you know this device takes report 0\n",
                    .{n.path},
                );
            }
            return error.NoClockChannel;
        };
        report_id = c.report_id;
    }

    // The 11-byte clock-only form was tested on hardware and it resets the
    // LCD's volume to 0. It is therefore never a fallback: reuse the last
    // known volume, or refuse to write rather than send a guessed value.
    // Both transports share the policy, so resolve it before branching.
    const vol = resolveVolume(ctx, opts, last_volume, now_ms);
    if (vol == null and !opts.clock_only) {
        if (print_hints) {
            try ctx.err.print(
                "rksync: cannot read the default sink volume; refusing to send a guessed value\n" ++
                    "rksync: (the 11-byte --clock-only form resets the LCD volume to 0)\n",
                .{},
            );
        }
        return error.VolumeUnknown;
    }
    if (!opts.clock_only and skip_volume != null and vol != null and vol.? == skip_volume.?) {
        try ctx.debug("volume unchanged ({d}%); skipping HID write", .{vol.?});
        return false;
    }

    // A 2.4 GHz dongle is a different transport: report 19 output reports,
    // never the 520-byte wired feature report.
    if (is_dongle) {
        try onceDongle(ctx, opts, node_path, print_hints, vol);
        return !opts.dry_run;
    }
    const transfer_len = protocol.TRANSFER_SMALL;

    const now = try clock.now(ctx);
    const p = params(vol orelse 0, now.local);
    var buf = if (opts.clock_only)
        protocol.buildClockOnly(report_id, transfer_len, p)
    else
        protocol.build(report_id, transfer_len, p);

    if (opts.dry_run) {
        try ctx.say("rksync: dry run — report id {d}, {d} bytes, {s}\n", .{ report_id, transfer_len, node_path });
        try protocol.writeHexDump(ctx.out, buf.bytes[0..buf.len]);
        return false;
    }

    const vol_text: []const u8 = if (opts.clock_only)
        "test-only clock-only"
    else if (vol) |v|
        try std.fmt.allocPrint(ctx.alloc, "{d}", .{v})
    else
        "unknown";
    try ctx.debug("writing report {d} ({d} bytes) to {s} (volume {s}, {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} wd {d})", .{
        report_id,        transfer_len,     node_path,         vol_text,
        now.local.year,   now.local.month,  now.local.day,     now.local.hour,
        now.local.minute, now.local.second, now.local.weekday,
    });

    // Write-only: interface 01 also carries an NKRO keyboard report, so the
    // udev rule deliberately omits read permission. `HIDIOCSFEATURE` does not
    // need an O_RDONLY fd.
    var file = hidraw.open(ctx, node_path, .write_only) catch |e| switch (e) {
        error.PermissionDenied => {
            if (print_hints) try hidraw.remediation(ctx, node_path);
            return error.PermissionDenied;
        },
        else => |err| {
            if (print_hints) {
                try ctx.warn("{s}: cannot open: {s}", .{ node_path, @errorName(err) });
                return error.Reported;
            }
            return err;
        },
    };
    defer file.close(ctx.io);

    // Deliberately no HIDIOCGFEATURE readback: no clock/status reply has been
    // verified on this firmware. A successful ioctl means the control transfer
    // completed, not that the firmware accepted the command. A NAK that still
    // completes the transfer is therefore not detectable; see README.
    hidraw.setFeature(file, buf.bytes[0..buf.len]) catch |e| switch (e) {
        // The device can be revoked between open and ioctl; that is still the
        // permission-denied exit code, not a generic failure.
        error.PermissionDenied => {
            if (print_hints) try ctx.warn("{s}: feature report denied; re-plug or re-run `rksync install`", .{node_path});
            return error.PermissionDenied;
        },
        else => |err| {
            if (print_hints) {
                try ctx.warn("{s}: feature report failed: {s}", .{ node_path, @errorName(err) });
                return error.Reported;
            }
            return err;
        },
    };
    return true;
}

/// Validates that a dongle node has a report-19 output channel big enough for
/// the status/clock payload. Kept separate so `onceMode` can reject an
/// unusable dongle node before spawning a volume mixer.
fn validateDongle(
    ctx: *util.Ctx,
    n: *const discover.Node,
    node_path: []const u8,
    print_hints: bool,
) !void {
    const channel = n.dongle orelse {
        if (print_hints) {
            try ctx.err.print(
                "rksync: {s}: 2.4 GHz dongle (258a:{x:0>4}) has no report-19 output channel; refusing to write\n",
                .{ node_path, n.pid },
            );
            return error.Reported;
        }
        return error.DongleUnsupported;
    };
    if (channel.bytes < protocol.DONGLE_PAYLOAD_LEN) {
        if (print_hints) {
            try ctx.err.print("rksync: {s}: report 19 is only {d} bytes; refusing to write\n", .{ node_path, channel.bytes });
            return error.Reported;
        }
        return error.DongleUnsupported;
    }
}

/// 2.4 GHz dongle path. The payload is the same 14-byte status/clock block the
/// wired frame carries; `CDev3632` chunks it into report-19 output reports.
fn onceDongle(
    ctx: *util.Ctx,
    opts: cli.SyncOpts,
    node_path: []const u8,
    print_hints: bool,
    vol: ?u8,
) !void {
    const now = try clock.now(ctx);
    const p = params(vol orelse 0, now.local);
    const full = protocol.encodePayload(p);
    const clock_only = protocol.clockOnlyPayload(p);
    const payload: []const u8 = if (opts.clock_only) &clock_only else &full;

    var packet_buf: [protocol.DONGLE_PACKET_LEN * protocol.DONGLE_MAX_PACKETS]u8 = undefined;
    const packets = protocol.buildDongle(protocol.CMD_SET_SCREEN_PARAM, payload, &packet_buf) orelse {
        if (print_hints) {
            try ctx.warn("cannot encode a dongle payload", .{});
            return error.Reported;
        }
        return error.DongleUnsupported;
    };

    if (opts.dry_run) {
        try ctx.say("rksync: dry run — dongle report 19, {d} bytes, {s}\n", .{ packets.len, node_path });
        try protocol.writeHexDump(ctx.out, packets);
        return;
    }

    const vol_text: []const u8 = if (opts.clock_only)
        "test-only clock-only"
    else if (vol) |v|
        try std.fmt.allocPrint(ctx.alloc, "{d}", .{v})
    else
        "unknown";
    try ctx.debug("writing {d} dongle report(s) ({d} bytes) to {s} (volume {s}, {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} wd {d})", .{
        packets.len / protocol.DONGLE_PACKET_LEN, packets.len,      node_path,         vol_text,
        now.local.year,                           now.local.month,  now.local.day,     now.local.hour,
        now.local.minute,                         now.local.second, now.local.weekday,
    });

    // The dongle protocol reads acknowledgements, so this node needs read
    // access. Its vendor interface has no keyboard collection (interface 00 is
    // the key interface), which is why the rule can grant rw for 0x0150.
    var file = hidraw.open(ctx, node_path, .read_write) catch |e| switch (e) {
        error.PermissionDenied => {
            if (print_hints) try hidraw.remediation(ctx, node_path);
            return error.PermissionDenied;
        },
        else => |err| {
            if (print_hints) {
                try ctx.warn("{s}: cannot open: {s}", .{ node_path, @errorName(err) });
                return error.Reported;
            }
            return err;
        },
    };
    defer file.close(ctx.io);

    dongle.exchange(ctx, file, protocol.CMD_SET_SCREEN_PARAM, payload, 500) catch |e| switch (e) {
        error.PermissionDenied => {
            if (print_hints) try ctx.warn("{s}: dongle write denied; re-plug or re-run `rksync install`", .{node_path});
            return error.PermissionDenied;
        },
        else => |err| {
            if (print_hints) {
                try ctx.warn("{s}: dongle exchange failed: {s}", .{ node_path, @errorName(err) });
                return error.Reported;
            }
            return err;
        },
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "params to buffer for a local time" {
    const lt: clock.LocalTime = .{
        .year = 2026,
        .month = 11,
        .day = 4,
        .hour = 8,
        .minute = 26,
        .second = 6,
        .weekday = 3,
        .offset_seconds = -18000,
    };
    const p = params(46, lt);
    const b = protocol.build(protocol.REPORT_ID_VENDOR, 520, p);
    try std.testing.expectEqual(@as(u8, 0xEA), b.bytes[11]);
    try std.testing.expectEqual(@as(u8, 0x07), b.bytes[12]);
}

test "volume policy: forced, mixer, fresh cache, then refusal" {
    var cache: ?VolumeCache = null;
    // Forced volume is used and remembered.
    try std.testing.expectEqual(@as(?u8, 37), chooseVolume(37, 81, &cache, 1000));
    try std.testing.expectEqual(@as(u8, 37), cache.?.value);
    // No forced value: the mixer reading wins and refreshes the cache.
    try std.testing.expectEqual(@as(?u8, 55), chooseVolume(null, 55, &cache, 2000));
    // A transient mixer failure reuses a fresh cached value.
    try std.testing.expectEqual(@as(?u8, 55), chooseVolume(null, null, &cache, 3000));
    // But the cache is not eternal: once it is older than the TTL, refuse.
    try std.testing.expect(chooseVolume(null, null, &cache, 3000 + VOLUME_CACHE_TTL_MS + 1) == null);
    try std.testing.expect(cache == null);
    // With no cache either, there is no honest value.
    var empty: ?VolumeCache = null;
    try std.testing.expect(chooseVolume(null, null, &empty, 0) == null);
}

test "volume-only wakeup skips only an unchanged value" {
    try std.testing.expectEqual(@as(?u8, 55), skipUnchanged(false, true, 55));
    try std.testing.expect(skipUnchanged(true, true, 55) == null);
    try std.testing.expect(skipUnchanged(false, false, 55) == null);
    try std.testing.expect(skipUnchanged(false, true, null) == null);
}

test "no device is a general failure with a message" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dev");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dev = try std.fs.path.join(arena.allocator(), &.{ ".zig-cache/tmp", &tmp.sub_path, "dev" });

    var out_buf: [1024]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&out_buf);
    var ew: std.Io.Writer = .fixed(&err_buf);

    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = arena.allocator(), .env = null, .out = &ow, .err = &ew };

    try std.testing.expectError(error.NoDevice, onceFrom(&ctx, dev, "/nonexistent-sys", .{}));
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "no RK-S98") != null);
}

test "a dongle dry-run builds a report-19 packet, not a wired frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dev");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw0/device");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw0", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw0/device/uevent",
        .data = "HID_ID=0003:0000258A:00000150\nHID_NAME=SINO WEALTH Dongle\n",
    });
    // Usage page 0xFF02, report 19, 19-byte Output report.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw0/device/report_descriptor",
        .data = &.{ 0x06, 0x02, 0xFF, 0x85, 0x13, 0x75, 0x08, 0x95, 0x13, 0x91, 0x02 },
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "dev" });
    const sys = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "sys" });

    var out_buf: [2048]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&out_buf);
    var ew: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = a, .env = null, .out = &ow, .err = &ew };

    try onceFrom(&ctx, dev, sys, .{ .dry_run = true, .volume = 42 });
    const printed = ow.buffered();
    try std.testing.expect(std.mem.indexOf(u8, printed, "dongle report 19, 20 bytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "0000  13 0b 01 00 0e") != null);
}

test "a bare --device name is rooted at /dev instead of reaching openFileAbsolute" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dev");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dev = try std.fs.path.join(arena.allocator(), &.{ ".zig-cache/tmp", &tmp.sub_path, "dev" });

    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&out_buf);
    var ew: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = arena.allocator(), .env = null, .out = &ow, .err = &ew };

    try std.testing.expectError(error.NoDevice, onceFrom(&ctx, dev, "/nonexistent-sys", .{ .device = "hidraw4" }));
    // `--legacy` must not create a write target out of an unscanned path.
    try std.testing.expectError(error.NoDevice, onceFrom(&ctx, dev, "/nonexistent-sys", .{ .device = "hidraw4", .legacy = true }));
}

test "an unknown 258a pid is refused unless explicitly allowed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dev");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw0/device");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw0", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw0/device/uevent",
        .data = "HID_ID=0003:0000258A:00001234\nHID_NAME=Other SinoWealth keyboard\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw0/device/report_descriptor",
        .data = @embedFile("fixtures/s98-vendor.bin"),
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "dev" });
    const sys = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "sys" });

    var out_buf: [8192]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&out_buf);
    var ew: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = a, .env = null, .out = &ow, .err = &ew };

    try std.testing.expectError(error.UnknownPid, onceFrom(&ctx, dev, sys, .{ .dry_run = true, .volume = 42 }));
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "not a known RK-S98") != null);

    try onceFrom(&ctx, dev, sys, .{ .dry_run = true, .volume = 42, .allow_unknown = true });
    try std.testing.expect(std.mem.indexOf(u8, ow.buffered(), "report id 9, 520 bytes") != null);
}

test "--legacy prefers the vendor interface and refuses a boot-only node" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dev");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw2/device");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw4/device");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw2", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw4", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw2/device/uevent",
        .data = "HID_ID=0003:0000258A:000001AF\nHID_NAME=Keyboard\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw4/device/uevent",
        .data = "HID_ID=0003:0000258A:000001AF\nHID_NAME=Keyboard\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw2/device/report_descriptor", .data = @embedFile("fixtures/s98-novendor.bin") });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw4/device/report_descriptor", .data = @embedFile("fixtures/s98-vendor.bin") });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "dev" });
    const sys = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "sys" });

    var out_buf: [8192]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&out_buf);
    var ew: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = a, .env = null, .out = &ow, .err = &ew };

    try onceFrom(&ctx, dev, sys, .{ .dry_run = true, .volume = 42, .legacy = true });
    const printed = ow.buffered();
    try std.testing.expect(std.mem.indexOf(u8, printed, "report id 0, 520 bytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "hidraw4") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "hidraw2") == null);

    // A boot-only tree must be refused even when report 0 was requested.
    var boot = std.testing.tmpDir(.{});
    defer boot.cleanup();
    try boot.dir.createDirPath(std.testing.io, "dev");
    try boot.dir.createDirPath(std.testing.io, "sys/hidraw2/device");
    try boot.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw2", .data = "" });
    try boot.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw2/device/uevent",
        .data = "HID_ID=0003:0000258A:000001AF\nHID_NAME=Keyboard\n",
    });
    try boot.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw2/device/report_descriptor", .data = @embedFile("fixtures/s98-novendor.bin") });
    const boot_dev = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &boot.sub_path, "dev" });
    const boot_sys = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &boot.sub_path, "sys" });

    try std.testing.expectError(error.NoClockChannel, onceFrom(&ctx, boot_dev, boot_sys, .{
        .dry_run = true,
        .volume = 42,
        .legacy = true,
        .device = "hidraw2",
    }));
}

test "an unusable wired or dongle node is rejected before volume is resolved" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dev");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw2/device");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw3/device");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw2", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw3", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw2/device/uevent",
        .data = "HID_ID=0003:0000258A:000001AF\nHID_NAME=Keyboard\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw2/device/report_descriptor", .data = @embedFile("fixtures/s98-novendor.bin") });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw3/device/uevent",
        .data = "HID_ID=0003:0000258A:00000150\nHID_NAME=SINO WEALTH Dongle\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw3/device/report_descriptor", .data = @embedFile("fixtures/s98-novendor.bin") });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "dev" });
    const sys = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "sys" });

    // Empty environment (no PATH): guarantees volume.read() cannot find wpctl
    // or pactl even on a host with working audio, so calling resolveVolume()
    // before channel validation would deterministically fail with VolumeUnknown.
    var empty_env = std.process.Environ.Map.init(a);
    var out_buf: [512]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&out_buf);
    var ew: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = a, .env = &empty_env, .out = &ow, .err = &ew };

    try std.testing.expectError(error.NoClockChannel, onceFrom(&ctx, dev, sys, .{
        .dry_run = true,
        .device = "hidraw2",
    }));
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "no 519-byte clock feature report") != null);

    ew.end = 0;
    try std.testing.expectError(error.Reported, onceFrom(&ctx, dev, sys, .{
        .dry_run = true,
        .device = "hidraw3",
    }));
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "no report-19 output channel") != null);
}

test "--device matches only an exact absolute path or bare node name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dev");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw4/device");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw4", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sys/hidraw4/device/uevent",
        .data = "HID_ID=0003:0000258A:000001AF\nHID_NAME=Keyboard\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw4/device/report_descriptor", .data = @embedFile("fixtures/s98-vendor.bin") });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    const dev = try std.fs.path.join(a, &.{ cwd, ".zig-cache/tmp", &tmp.sub_path, "dev" });
    const sys = try std.fs.path.join(a, &.{ cwd, ".zig-cache/tmp", &tmp.sub_path, "sys" });
    const exact = try std.fs.path.join(a, &.{ dev, "hidraw4" });
    try std.testing.expect(std.fs.path.isAbsolute(exact));

    var out_buf: [16384]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&out_buf);
    var ew: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = a, .env = null, .out = &ow, .err = &ew };

    // Paths in another directory (absolute or relative) must not be stripped
    // to their basename and redirected to the scanned node.
    for ([_][]const u8{ "/tmp/hidraw4", "tmp/hidraw4", "../hidraw4" }) |bad| {
        try std.testing.expectError(error.NoDevice, onceFrom(&ctx, dev, sys, .{
            .dry_run = true,
            .volume = 42,
            .device = bad,
        }));
    }

    // A bare name and the exact absolute scanned path both match.
    try onceFrom(&ctx, dev, sys, .{ .dry_run = true, .volume = 42, .device = "hidraw4" });
    try onceFrom(&ctx, dev, sys, .{ .dry_run = true, .volume = 42, .device = exact });
    const printed = ow.buffered();
    try std.testing.expect(std.mem.indexOf(u8, printed, "report id 9, 520 bytes") != null);
}
