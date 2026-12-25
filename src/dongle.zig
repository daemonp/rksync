//! 2.4 GHz dongle transport (`CDev3632::AccessData`).
//!
//! Unlike the wired path, the dongle is not driven with a 520-byte feature
//! report. Commands are 20-byte *output* reports written to the hidraw node:
//!
//!   [0x13][cmd][pkgCount][pkgIndex][(flags<<4)|len][14 bytes…][sum]
//!
//! The device acknowledges with a report whose byte 1 echoes the command and
//! whose byte 2 has bit 7 clear. The vendor driver retries the write on a
//! 500 ms timeout; we do the same, with a bounded ack wait so a wedged dongle
//! cannot stall the daemon.

const std = @import("std");
const protocol = @import("protocol.zig");
const util = @import("util.zig");

pub const Error = error{
    DongleWriteFailed,
    DongleTimeout,
    DongleRejected,
    DeviceNotFound,
};

fn nowMs(ctx: *util.Ctx) i64 {
    return std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
}

/// Writes one output report. `std.os.linux.write` is used directly so a
/// partial write is treated as an error: splitting one 20-byte report into two
/// writes would corrupt the framing.
fn writeReport(file: std.Io.File, bytes: []const u8) !void {
    while (true) {
        const rc = std.os.linux.write(file.handle, bytes.ptr, bytes.len);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return if (rc == bytes.len) {} else error.DongleWriteFailed,
            .INTR => continue,
            .ACCES, .PERM => return error.PermissionDenied,
            .NODEV, .NOENT => return error.DeviceNotFound,
            else => return error.DongleWriteFailed,
        }
    }
}

fn readReport(file: std.Io.File, buf: []u8) !usize {
    while (true) {
        const rc = std.os.linux.read(file.handle, buf.ptr, buf.len);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .NODEV, .NOENT => return error.DeviceNotFound,
            else => return error.DongleTimeout,
        }
    }
}

/// Discards reports already queued on the node. A late acknowledgement from a
/// previous push must not satisfy the next one. Best effort: any error just
/// stops the drain (the subsequent ack wait has its own deadline).
pub fn drainAcks(file: std.Io.File) void {
    var buf: [protocol.DONGLE_PACKET_LEN]u8 = undefined;
    // Linux's HIDRAW_BUFFER_SIZE is 64 reports. Cap the drain so a shared
    // interface that keeps streaming reports cannot spin here forever and
    // starve the following writeReport.
    for (0..64) |_| {
        var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN }};
        const ready = std.posix.poll(&fds, 0) catch return;
        if (ready == 0) return;
        if ((fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) == 0) return;
        const n = readReport(file, &buf) catch return;
        if (n == 0) return;
    }
}

/// Waits up to `timeout_ms` for an acknowledgement of `cmd`. Returns on a
/// matching report; ignores unrelated reports that arrive first.
pub fn waitAck(ctx: *util.Ctx, file: std.Io.File, cmd: u8, timeout_ms: i64) !void {
    const deadline = nowMs(ctx) + timeout_ms;
    var buf: [protocol.DONGLE_PACKET_LEN]u8 = undefined;
    while (true) {
        const remaining = deadline - nowMs(ctx);
        if (remaining <= 0) return error.DongleTimeout;

        var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN }};
        const timeout: i32 = @intCast(@min(remaining, @as(i64, std.math.maxInt(i32))));
        const ready = std.posix.poll(&fds, timeout) catch return error.DongleTimeout;
        if (ready == 0) return error.DongleTimeout;
        if ((fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) == 0) {
            return error.DongleTimeout;
        }

        const n = readReport(file, &buf) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return e,
        };
        if (n == 0) return error.DongleTimeout;
        // A short report (for example a key event on a shared interface) is
        // not an acknowledgement; keep waiting.
        if (n < 3) continue;

        // The driver filters on the report id and command before looking at
        // the status. Doing the reject test first would turn any keyboard
        // report with bit 7 set in byte 2 into a false `DongleRejected`, and
        // any report whose byte 1 happened to equal the command into a false
        // ack. Both are possible on a shared vendor interface.
        if (buf[0] != protocol.DONGLE_REPORT_ID) continue;
        if (buf[1] != cmd) continue;
        if ((buf[2] & 0x80) != 0) return error.DongleRejected;
        return;
    }
}

/// Sends a command payload and waits for its acknowledgement. The vendor
/// driver retries the write three times on a timeout; a rejection is final.
/// Draining before each write prevents a late ack from the previous attempt
/// from being mistaken for this one.
pub fn exchange(ctx: *util.Ctx, file: std.Io.File, cmd: u8, payload: []const u8, timeout_ms: i64) !void {
    var buf: [protocol.DONGLE_PACKET_LEN * protocol.DONGLE_MAX_PACKETS]u8 = undefined;
    const packets = protocol.buildDongle(cmd, payload, &buf) orelse return error.DongleWriteFailed;

    // `AccessData` writes one packet and reads its acknowledgement before the
    // next packet. That matters for a future multi-packet command; today's
    // SetScreenParam payload is a single packet.
    var off: usize = 0;
    while (off < packets.len) : (off += protocol.DONGLE_PACKET_LEN) {
        const packet = packets[off .. off + protocol.DONGLE_PACKET_LEN];
        var attempt: usize = 0;
        while (true) {
            drainAcks(file);
            try writeReport(file, packet);
            waitAck(ctx, file, cmd, timeout_ms) catch |e| {
                // Only a timeout is retried; a rejection or an unplugged
                // device must not be sent the command again.
                if (e != error.DongleTimeout) return e;
                attempt += 1;
                if (attempt >= 3) return e;
                continue;
            };
            break;
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testPipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true });
    if (std.os.linux.errno(rc) != .SUCCESS) return error.PipeFailed;
    return fds;
}

fn testCtx(out: *std.Io.Writer, err: *std.Io.Writer) util.Ctx {
    return .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = out, .err = err };
}

test "waitAck accepts a matching acknowledgement" {
    const fds = try testPipe();
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }
    const writer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    try writer.writeStreamingAll(std.testing.io, &.{ 0x13, 0x0B, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });

    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w);

    try waitAck(&ctx, .{ .handle = fds[0], .flags = .{ .nonblocking = false } }, 0x0B, 500);
}

test "waitAck ignores a stale report, then accepts the matching one" {
    const fds = try testPipe();
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }
    const writer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var stale: [20]u8 = @splat(0);
    stale[0] = 0x13;
    stale[1] = 0x0A; // a different command
    try writer.writeStreamingAll(std.testing.io, &stale);
    try writer.writeStreamingAll(std.testing.io, &.{ 0x13, 0x0B, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });

    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w);

    try waitAck(&ctx, .{ .handle = fds[0], .flags = .{ .nonblocking = false } }, 0x0B, 500);
}

test "waitAck reports a rejected command and a timeout" {
    const fds = try testPipe();
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }
    const writer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var rejected: [20]u8 = @splat(0);
    rejected[0] = 0x13;
    rejected[1] = 0x0B;
    rejected[2] = 0x80;
    try writer.writeStreamingAll(std.testing.io, &rejected);

    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w);
    const reader = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };

    try std.testing.expectError(error.DongleRejected, waitAck(&ctx, reader, 0x0B, 500));

    const empty = try testPipe();
    defer {
        _ = std.os.linux.close(empty[0]);
        _ = std.os.linux.close(empty[1]);
    }
    try std.testing.expectError(error.DongleTimeout, waitAck(&ctx, .{ .handle = empty[0], .flags = .{ .nonblocking = false } }, 0x0B, 50));
}

test "waitAck ignores keyboard reports that look like rejections or acks" {
    const fds = try testPipe();
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }
    const writer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };

    // Report 7 of an NKRO keyboard with the D key pressed has bit 7 set in
    // byte 2; report 6 of a vendor collection could echo the command byte in
    // byte 1. Neither is the dongle's report 0x13.
    var key_report: [20]u8 = @splat(0);
    key_report[0] = 0x07;
    key_report[1] = 0x0B;
    key_report[2] = 0x80;
    try writer.writeStreamingAll(std.testing.io, &key_report);

    var false_ack: [20]u8 = @splat(0);
    false_ack[0] = 0x06;
    false_ack[1] = 0x0B;
    try writer.writeStreamingAll(std.testing.io, &false_ack);

    var error_report: [20]u8 = @splat(0);
    error_report[0] = 0xFF;
    error_report[1] = 0x0B;
    error_report[2] = 0x80;
    try writer.writeStreamingAll(std.testing.io, &error_report);

    try writer.writeStreamingAll(std.testing.io, &.{ 0x13, 0x0B, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });

    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w);

    try waitAck(&ctx, .{ .handle = fds[0], .flags = .{ .nonblocking = false } }, 0x0B, 500);
}

test "drainAcks discards a stale acknowledgement before the next write" {
    const fds = try testPipe();
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }
    const writer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    const reader = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };

    var stale: [20]u8 = @splat(0);
    stale[0] = 0x13;
    stale[1] = 0x0A; // previous command
    try writer.writeStreamingAll(std.testing.io, &stale);

    drainAcks(reader);
    // The pipe is now empty; this must not block.
    drainAcks(reader);

    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w);

    try writer.writeStreamingAll(std.testing.io, &.{ 0x13, 0x0B, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    try waitAck(&ctx, reader, 0x0B, 500);
}

test "drainAcks is bounded on a continuously readable interface" {
    const fds = try testPipe();
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }
    const writer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    const reader = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };

    // Queue more reports than the 64-iteration cap. 100 * 20 = 2000 bytes fits
    // comfortably in a pipe.
    var stale: [20]u8 = @splat(0);
    stale[0] = 0x13;
    stale[1] = 0x0A;
    for (0..100) |_| try writer.writeStreamingAll(std.testing.io, &stale);

    drainAcks(reader);

    // Exactly 64 reports were discarded; the remaining 36 are still queued.
    var remaining: [4096]u8 = undefined;
    const left = std.os.linux.read(fds[0], &remaining, remaining.len);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(left));
    try std.testing.expectEqual(@as(usize, (100 - 64) * 20), left);
}
