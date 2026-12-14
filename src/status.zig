//! `rksync status`: one screen of facts about the RK-S98 and the install.
//!
//! Every claim is measured, not assumed: the node comes from the same discovery
//! as `sync`, `Access` from an actual open followed by a close (write-only for
//! wired, read-write for a dongle), and `Service` from `systemctl --user`. The
//! udev check is a plain access(2) on the rule path, so an unreadable rule
//! reads as absent rather than crashing.

const std = @import("std");
const discover = @import("discover.zig");
const hidraw = @import("hidraw.zig");
const install = @import("install.zig");
const util = @import("util.zig");

const ACCESS_DENIED = "denied (remediation: run \"rksync install\")";

/// stdout of `argv`, trimmed, or "unknown" only when the command could not be
/// run or printed nothing. `systemctl is-active`/`is-enabled` encode the state
/// in a non-zero exit *and* print it ("inactive", "failed", "disabled",
/// "masked") on stdout; discarding that output hid exactly the states worth
/// reporting.
fn cmdOut(ctx: *util.Ctx, argv: []const []const u8) []const u8 {
    const r = util.runCapture(ctx, argv) catch return "unknown";
    const text = std.mem.trim(u8, r.stdout, " \r\n");
    return if (text.len == 0) "unknown" else text;
}

pub fn serviceState(ctx: *util.Ctx) []const u8 {
    const active = cmdOut(ctx, &.{ "systemctl", "--user", "is-active", "rksync.service" });
    const enabled = cmdOut(ctx, &.{ "systemctl", "--user", "is-enabled", "rksync.service" });
    return std.fmt.allocPrint(ctx.alloc, "{s} ({s})", .{ active, enabled }) catch "unknown";
}

fn ruleState(ctx: *util.Ctx) []const u8 {
    std.Io.Dir.accessAbsolute(ctx.io, install.rulePath, .{ .read = true }) catch return "absent";
    return "present";
}

/// Opens the node in the mode the selected transport needs and closes it at
/// once. This is the only way to tell "the rule is installed and applied" from
/// "the rule file exists but the node is still root-only", which is the state
/// right after `install`.
fn accessState(ctx: *util.Ctx, path: []const u8, mode: hidraw.OpenMode) []const u8 {
    var file = hidraw.open(ctx, path, mode) catch |e| {
        return if (e == error.PermissionDenied) ACCESS_DENIED else @errorName(e);
    };
    file.close(ctx.io);

    if (mode == .write_only and std.os.linux.geteuid() != 0) {
        // A wired node that is also readable is over-permissive: interface 01
        // carries the NKRO report. Surface it instead of silently accepting.
        // Root can always read, so the check is only meaningful unprivileged.
        if (hidraw.open(ctx, path, .read_only)) |readable| {
            readable.close(ctx.io);
            return "ok (write-only), WARNING: readable; re-plug to drop the old ACL";
        } else |_| {}
    }

    return switch (mode) {
        .read_write => "ok (read-write)",
        .write_only => "ok (write-only)",
        .read_only => "ok (read-only)",
    };
}

pub fn render(ctx: *util.Ctx) !void {
    const nodes = try discover.scan(ctx, "/dev", "/sys/class/hidraw", .{});
    const node = discover.pick(nodes) orelse {
        try ctx.say("Device:   not found (no VID 258a hidraw node)\n", .{});
        try ctx.say("udev:     {s} {s}\n", .{ install.rulePath, ruleState(ctx) });
        try ctx.say("Service:  {s}\n", .{serviceState(ctx)});
        return error.NoDevice;
    };

    try ctx.say("Device:   {s}\n", .{node.path});
    try ctx.say("VID:PID:  {x:0>4}:{x:0>4} ({s})\n", .{ node.vid, node.pid, node.product });

    var have_transport = false;
    const is_dongle = discover.isDonglePid(node.pid);
    if (is_dongle) {
        if (node.dongle) |d| {
            have_transport = true;
            try ctx.say("Transport: 2.4 GHz dongle, report 19, {d}-byte output (+1 ID)\n", .{d.bytes});
        } else {
            try ctx.say("Transport: 2.4 GHz dongle, but report 19 is missing from the descriptor\n", .{});
        }
    } else if (node.chosen) |c| {
        have_transport = true;
        try ctx.say("Channel:  report {d}, {d} feature bytes, {d}-byte transfer (usage page 0x{x:0>4})\n", .{
            c.report_id, c.feature_bytes, node.transfer_len, c.usage_page,
        });
    } else {
        try ctx.say("Channel:  none (no 519-byte clock feature report)\n", .{});
    }

    try ctx.say("Access:   {s}\n", .{accessState(ctx, node.path, if (is_dongle) .read_write else .write_only)});
    try ctx.say("udev:     {s} {s}\n", .{ install.rulePath, ruleState(ctx) });
    try ctx.say("Service:  {s}\n", .{serviceState(ctx)});

    if (!have_transport) return error.NoClockChannel;
}

test "cmdOut reports inactive and disabled instead of unknown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out_buf: [64]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = arena.allocator(), .out = &out_w, .err = &err_w };

    try std.testing.expectEqualStrings("inactive", cmdOut(&ctx, &.{ "/bin/sh", "-c", "printf 'inactive\\n'; exit 3" }));
    try std.testing.expectEqualStrings("disabled", cmdOut(&ctx, &.{ "/bin/sh", "-c", "printf 'disabled\\n'; exit 1" }));
    try std.testing.expectEqualStrings("unknown", cmdOut(&ctx, &.{ "/bin/sh", "-c", "exit 1" }));
    try std.testing.expectEqualStrings("unknown", cmdOut(&ctx, &.{"/definitely-not-a-binary-rksync"}));
}

test "the access denial text names the remediation command" {
    try std.testing.expect(std.mem.indexOf(u8, ACCESS_DENIED, "rksync install") != null);
    try std.testing.expect(std.mem.startsWith(u8, ACCESS_DENIED, "denied"));
}
