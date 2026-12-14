//! Discovery of RK-S98 hidraw nodes: sysfs uevent parsing, report-descriptor
//! probing, and ranking so the vendor interface (report 9, page 0xFF02) wins.
//!
//! `scan` takes explicit `dev_root` / `sys_root` so tests can point it at a
//! fake tree; production code passes `/dev` and `/sys/class/hidraw`.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const protocol = @import("protocol.zig");
const util = @import("util.zig");

pub const VENDOR_ID: u16 = 0x258A;

/// RK-S98 family only. The official V4.6 driver's `app/Cfg.ini` maps these
/// PIDs to `RK S98RGB` / `RK-S98RGB` / `RK-S98RGB ISO Return`; the web app
/// lists the regional wired variants. See `docs/reference/device-ids.md`.
/// Do not add an unrelated 258a model just because it shares the vendor ID.
pub const dongle_pids = [_]u16{0x0150};
pub const wired_pids = [_]u16{
    0x01AF, // RK-S98RGB-New (hardware-verified)
    0x0174, // RK S98RGB
    0x01BF, // RK-S98RGB ISO Return Keyboard
    0x021E, // RK-S98 POR (web app)
    0x0223, // RK-S98 TH
    0x0224, // RK-S98 DE
    0x022B, // RK-S98 ES
    0x022F, // RK-S98
    0x0230, // RK-S98 RU
    0x023F, // RK-S98
    0x0240, // RK-S98
    0x0241, // RK-S98 FR
};
pub const known_pids = dongle_pids ++ wired_pids;

pub fn knownPid(pid: u16) bool {
    for (known_pids) |p| if (p == pid) return true;
    return false;
}

/// 2.4 GHz dongles use a different transport (report 19 output). 0x01FF and
/// 0x00C5 are RK987/RK-S108 dongles, not S98 receivers, and must not be sent
/// the S98 command.
pub fn isDonglePid(pid: u16) bool {
    for (dongle_pids) |p| if (p == pid) return true;
    return false;
}

pub const UsbId = struct { bus: u16, vid: u16, pid: u16 };

pub fn parseHidId(uevent: []const u8) ?UsbId {
    var lines = std.mem.splitScalar(u8, uevent, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "HID_ID=")) continue;
        var parts = std.mem.splitScalar(u8, line["HID_ID=".len..], ':');
        const bus = parts.next() orelse return null;
        const vid = parts.next() orelse return null;
        const pid = parts.next() orelse return null;
        return .{
            .bus = std.fmt.parseInt(u16, std.mem.trim(u8, bus, "\r"), 16) catch return null,
            .vid = std.fmt.parseInt(u16, std.mem.trim(u8, vid, "\r"), 16) catch return null,
            .pid = std.fmt.parseInt(u16, std.mem.trim(u8, pid, "\r"), 16) catch return null,
        };
    }
    return null;
}

pub fn parseHidName(uevent: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, uevent, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "HID_NAME=")) {
            return std.mem.trim(u8, line["HID_NAME=".len..], " \r");
        }
    }
    return null;
}

pub const Node = struct {
    path: []const u8,
    name: []const u8,
    product: []const u8,
    bus: u16,
    vid: u16,
    pid: u16,
    channels: descriptor.Channels,
    chosen: ?descriptor.Channel,
    /// Report 19 output channel, present on 2.4 GHz dongles.
    dongle: ?descriptor.Output,
    transfer_len: usize,
    score: u64,
};

pub fn hasVendorPage(channels: *const descriptor.Channels) bool {
    for (channels.slice()) |c| if (c.usage_page >= 0xFF00) return true;
    return false;
}

fn nodeScore(chosen: ?descriptor.Channel, channels: *const descriptor.Channels) u64 {
    if (chosen) |c| {
        const vendor_bonus: u64 = if (c.usage_page == 0xFF02) 1 << 40 else 0;
        const id_bonus: u64 = if (c.report_id == 9) 1 << 32 else 0;
        return vendor_bonus + id_bonus + c.feature_bytes;
    }
    // No 519-byte channel: still rank a vendor collection above a boot
    // keyboard, so `--legacy` does not pick interface 00 by accident.
    var best: u64 = 0;
    for (channels.slice()) |c| {
        if (c.usage_page < 0xFF00) continue;
        const s: u64 = @as(u64, 1 << 20) + c.feature_bytes;
        if (s > best) best = s;
    }
    return best;
}

fn numericSuffix(name: []const u8) u32 {
    if (!std.mem.startsWith(u8, name, "hidraw")) return std.math.maxInt(u32);
    return std.fmt.parseInt(u32, name["hidraw".len..], 10) catch std.math.maxInt(u32);
}

pub const ScanOpts = struct {
    /// A one-shot or `status` run wants to know that an unknown PID was seen;
    /// the daemon must not repeat the same warning every 300 s.
    warn_unknown_pid: bool = true,
};

pub fn scan(ctx: *util.Ctx, dev_root: []const u8, sys_root: []const u8, opts: ScanOpts) ![]Node {
    var dir = try std.Io.Dir.cwd().openDir(ctx.io, dev_root, .{ .iterate = true });
    defer dir.close(ctx.io);
    var it = dir.iterate();

    var list: std.ArrayList(Node) = .empty;
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind == .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, "hidraw")) continue;

        const name = try ctx.alloc.dupe(u8, entry.name);
        const sys_dir = try std.fs.path.join(ctx.alloc, &.{ sys_root, name, "device" });
        const uevent_path = try std.fs.path.join(ctx.alloc, &.{ sys_dir, "uevent" });
        const uevent = std.Io.Dir.cwd().readFileAlloc(ctx.io, uevent_path, ctx.alloc, .limited(1 << 16)) catch |e| {
            ctx.debug("{s}: cannot read uevent: {s}", .{ name, @errorName(e) }) catch {};
            continue;
        };
        const id = parseHidId(uevent) orelse continue;
        if (id.vid != VENDOR_ID) continue;

        if (!knownPid(id.pid) and opts.warn_unknown_pid) {
            // `known_pids` also drives the udev rule, so an unknown PID will
            // usually fail the access check even though discovery sees it.
            try ctx.warn("warning: VID 258a PID 0x{x:0>4} is not a known RK-S98 id; add it to known_pids if this is a new model", .{id.pid});
        }

        const desc_path = try std.fs.path.join(ctx.alloc, &.{ sys_dir, "report_descriptor" });
        var channels: descriptor.Channels = .{};
        if (std.Io.Dir.cwd().readFileAlloc(ctx.io, desc_path, ctx.alloc, .limited(4096))) |desc| {
            channels = descriptor.parse(desc);
        } else |e| {
            ctx.debug("{s}: cannot read report_descriptor: {s}", .{ name, @errorName(e) }) catch {};
        }

        const chosen = descriptor.choose(channels.slice());
        // The only supported wired transfer is the 520-byte form. There is no
        // 1032-byte clock path; that size belongs to the image channel.
        const transfer_len = protocol.TRANSFER_SMALL;
        const dongle_channel: ?descriptor.Output = if (isDonglePid(id.pid))
            channels.output(protocol.DONGLE_REPORT_ID, protocol.DONGLE_PAYLOAD_LEN)
        else
            null;
        try list.append(ctx.alloc, .{
            .path = try std.fs.path.join(ctx.alloc, &.{ dev_root, name }),
            .name = name,
            .product = parseHidName(uevent) orelse "",
            .bus = id.bus,
            .vid = id.vid,
            .pid = id.pid,
            .channels = channels,
            .chosen = chosen,
            .dongle = dongle_channel,
            .transfer_len = transfer_len,
            // A usable dongle beats a 258a node with no command channel (for
            // example the dongle's own key interface), but loses to any wired
            // node with a 519-byte clock channel.
            .score = if (isDonglePid(id.pid)) (if (dongle_channel != null) 1 else 0) else nodeScore(chosen, &channels),
        });
    }
    return list.items;
}

fn selectionScore(n: *const Node) u64 {
    // A known S98 must win over an unrelated 258a node that happens to declare
    // a 519-byte channel. Unknown nodes are still visible (and selectable with
    // --allow-unknown when they are the only candidate), but they never shadow
    // a known device.
    const known_bonus: u64 = if (knownPid(n.pid)) 1 << 50 else 0;
    return known_bonus + n.score;
}

fn isUsable(n: *const Node) bool {
    return n.chosen != null or n.dongle != null;
}

fn better(n: *const Node, score: u64, best: *const Node) bool {
    const best_score = selectionScore(best);
    return score > best_score or
        (score == best_score and numericSuffix(n.name) < numericSuffix(best.name));
}

pub fn pick(nodes: []Node) ?*const Node {
    // Prefer any node with an actual command transport over a node that only
    // has a vendor collection. Without this, a wired node with no 519-byte
    // clock channel (score ~1<<20 for `--legacy`) would shadow a working dongle
    // (score 1), and sync would return NoClockChannel instead of using it.
    var best_usable: ?*const Node = null;
    var best_any: ?*const Node = null;
    for (nodes) |*n| {
        const score = selectionScore(n);
        if (best_any == null or better(n, score, best_any.?)) best_any = n;
        if (isUsable(n) and (best_usable == null or better(n, score, best_usable.?))) {
            best_usable = n;
        }
    }
    return best_usable orelse best_any;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "parse HID_ID" {
    const id = parseHidId("DRIVER=hid-generic\nHID_ID=0003:0000258A:000001AF\n").?;
    try std.testing.expectEqual(@as(u16, 3), id.bus);
    try std.testing.expectEqual(@as(u16, 0x258A), id.vid);
    try std.testing.expectEqual(@as(u16, 0x01AF), id.pid);
    try std.testing.expect(parseHidId("HID_NAME=x\n") == null);
    try std.testing.expect(parseHidId("HID_ID=zz:00:11\n") == null);
}

test "parse HID_NAME" {
    try std.testing.expectEqualStrings("SINO WEALTH Gaming Keyboard", parseHidName("HID_ID=1:2:3\nHID_NAME=SINO WEALTH Gaming Keyboard\nHID_UNIQ=\n").?);
}

test "known pids are the S98 family only" {
    try std.testing.expect(knownPid(0x01AF));
    try std.testing.expect(knownPid(0x0150));
    try std.testing.expect(knownPid(0x0174));
    try std.testing.expect(knownPid(0x01BF));
    try std.testing.expect(knownPid(0x0223));
    try std.testing.expect(knownPid(0x0241));
    // RK987/RK-S108 dongles share VID 258A but are not S98 receivers.
    try std.testing.expect(!knownPid(0x01FF));
    try std.testing.expect(!knownPid(0x00C5));
    try std.testing.expect(!knownPid(0x1234));
}

test "only the S98 receiver is a dongle" {
    try std.testing.expect(isDonglePid(0x0150));
    try std.testing.expect(!isDonglePid(0x01FF));
    try std.testing.expect(!isDonglePid(0x00C5));
    try std.testing.expect(!isDonglePid(0x01AF));
}

test "a usable dongle loses to a wired clock node but beats a no-channel node" {
    var empty: descriptor.Channels = .{};
    const wired = Node{
        .path = "/dev/hidraw4",
        .name = "hidraw4",
        .product = "Keyboard",
        .bus = 3,
        .vid = VENDOR_ID,
        .pid = 0x01AF,
        .channels = .{},
        .chosen = .{ .report_id = 9, .usage_page = 0xFF02, .feature_bytes = 519 },
        .dongle = null,
        .transfer_len = protocol.TRANSFER_SMALL,
        .score = nodeScore(.{ .report_id = 9, .usage_page = 0xFF02, .feature_bytes = 519 }, &empty),
    };
    const dongle = Node{
        .path = "/dev/hidraw0",
        .name = "hidraw0",
        .product = "Dongle",
        .bus = 3,
        .vid = VENDOR_ID,
        .pid = 0x0150,
        .channels = .{},
        .chosen = null,
        .dongle = .{ .report_id = 19, .usage_page = 0xFF02, .bytes = 19 },
        .transfer_len = protocol.TRANSFER_SMALL,
        .score = 1,
    };
    const key_interface = Node{
        .path = "/dev/hidraw1",
        .name = "hidraw1",
        .product = "Dongle",
        .bus = 3,
        .vid = VENDOR_ID,
        .pid = 0x0150,
        .channels = .{},
        .chosen = null,
        .dongle = null,
        .transfer_len = protocol.TRANSFER_SMALL,
        .score = 0,
    };

    var wired_and_dongle = [_]Node{ dongle, wired };
    try std.testing.expectEqualStrings("hidraw4", pick(&wired_and_dongle).?.name);

    var dongle_and_key = [_]Node{ key_interface, dongle };
    try std.testing.expectEqualStrings("hidraw0", pick(&dongle_and_key).?.name);
}

test "a usable dongle beats a vendor-only wired node" {
    var vendor_ch: descriptor.Channels = .{};
    vendor_ch.items[0] = .{ .report_id = 3, .usage_page = 0xFF00, .feature_bytes = 64 };
    vendor_ch.len = 1;

    const vendor_only = Node{
        .path = "/dev/hidraw4",
        .name = "hidraw4",
        .product = "",
        .bus = 3,
        .vid = VENDOR_ID,
        .pid = 0x01AF,
        .channels = vendor_ch,
        .chosen = null,
        .dongle = null,
        .transfer_len = protocol.TRANSFER_SMALL,
        .score = nodeScore(null, &vendor_ch),
    };
    const dongle = Node{
        .path = "/dev/hidraw0",
        .name = "hidraw0",
        .product = "",
        .bus = 3,
        .vid = VENDOR_ID,
        .pid = 0x0150,
        .channels = .{},
        .chosen = null,
        .dongle = .{ .report_id = 19, .usage_page = 0xFF02, .bytes = 19 },
        .transfer_len = protocol.TRANSFER_SMALL,
        .score = 1,
    };

    var nodes = [_]Node{ vendor_only, dongle };
    try std.testing.expectEqualStrings("hidraw0", pick(&nodes).?.name);
}

test "a vendor feature page outranks a boot interface without one" {
    var boot: descriptor.Channels = .{};
    boot.items[0] = .{ .report_id = 1, .usage_page = 0x0001, .feature_bytes = 8 };
    boot.len = 1;

    var vendor: descriptor.Channels = .{};
    vendor.items[0] = .{ .report_id = 3, .usage_page = 0xFF00, .feature_bytes = 64 };
    vendor.len = 1;

    try std.testing.expect(!hasVendorPage(&boot));
    try std.testing.expect(hasVendorPage(&vendor));
    try std.testing.expect(nodeScore(null, &vendor) > nodeScore(null, &boot));
}

test "a known PID beats an unknown PID with a larger channel" {
    var nodes = [_]Node{
        .{ .path = "/dev/hidraw2", .name = "hidraw2", .product = "", .bus = 3, .vid = VENDOR_ID, .pid = 0x01AF, .channels = .{}, .chosen = .{ .report_id = 9, .usage_page = 0xFF02, .feature_bytes = 519 }, .dongle = null, .transfer_len = 520, .score = 100 },
        .{ .path = "/dev/hidraw4", .name = "hidraw4", .product = "", .bus = 3, .vid = VENDOR_ID, .pid = 0x1234, .channels = .{}, .chosen = .{ .report_id = 9, .usage_page = 0xFF02, .feature_bytes = 519 }, .dongle = null, .transfer_len = 520, .score = 200 },
    };
    try std.testing.expectEqualStrings("hidraw2", pick(&nodes).?.name);
}

test "pick breaks ties by lower numeric suffix" {
    var nodes = [_]Node{
        .{ .path = "a", .name = "hidraw9", .product = "", .bus = 3, .vid = VENDOR_ID, .pid = 0x01AF, .channels = .{}, .chosen = null, .dongle = null, .transfer_len = 520, .score = 7 },
        .{ .path = "b", .name = "hidraw4", .product = "", .bus = 3, .vid = VENDOR_ID, .pid = 0x01AF, .channels = .{}, .chosen = null, .dongle = null, .transfer_len = 520, .score = 7 },
    };
    try std.testing.expectEqualStrings("hidraw4", pick(&nodes).?.name);
}

test "scan builds a fake sysfs tree and prefers the vendor node" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "dev");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw2/device");
    try tmp.dir.createDirPath(std.testing.io, "sys/hidraw4/device");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw2", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dev/hidraw4", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw2/device/uevent", .data = "HID_ID=0003:0000258A:000001AF\nHID_NAME=Keyboard\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw4/device/uevent", .data = "HID_ID=0003:0000258A:000001AF\nHID_NAME=Keyboard\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw2/device/report_descriptor", .data = @embedFile("fixtures/s98-novendor.bin") });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sys/hidraw4/device/report_descriptor", .data = @embedFile("fixtures/s98-vendor.bin") });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // tmp.dir lives at .zig-cache/tmp/<sub_path>, relative to the test runner's
    // cwd (the project root), so relative roots work without realpath().
    const dev_path = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "dev" });
    const sys_path = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &tmp.sub_path, "sys" });

    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);

    var ctx: util.Ctx = .{
        .io = std.testing.io,
        .alloc = a,
        .env = null,
        .out = &out_w,
        .err = &err_w,
    };

    const nodes = try scan(&ctx, dev_path, sys_path, .{});
    try std.testing.expectEqual(@as(usize, 2), nodes.len);
    const best = pick(nodes).?;
    try std.testing.expectEqualStrings("hidraw4", best.name);
    try std.testing.expectEqual(@as(u8, 9), best.chosen.?.report_id);
    try std.testing.expectEqual(@as(usize, 520), best.transfer_len);
}
