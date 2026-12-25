//! Event-driven sync daemon: push the clock and volume once at startup, then
//! again whenever something relevant happens.
//!
//! Wakeups that cause a push:
//!   * the periodic timerfd, armed absolutely on CLOCK_REALTIME at
//!     `now + interval` so a deadline that passed during suspend fires
//!     immediately on resume;
//!   * a DST transition from the tzdata transition table (`next_transition`);
//!   * a `hidraw*` node appearing or disappearing under `/dev` (150 ms
//!     debounce), which is how a re-plugged keyboard is noticed;
//!   * a `pactl subscribe` line about a sink or the server (250 ms debounce),
//!     which is how volume keys are noticed;
//!   * a step between CLOCK_REALTIME and CLOCK_MONOTONIC above 2 s (suspend,
//!     NTP, `date`), so the LCD does not keep a stale time after a resume.
//!
//! Every failure is transient from the daemon's point of view: a missing
//! keyboard, a root-only hidraw node, a dead `pactl` are all normal steady
//! states. `run` only returns on an unrecoverable setup error (no timerfd).

const std = @import("std");
const cli = @import("cli.zig");
const clock = @import("clock.zig");
const event = @import("event.zig");
const sync = @import("sync.zig");
const util = @import("util.zig");

/// "No device" and "permission denied" are steady states, not events: mention
/// them at most once per ten minutes instead of once per tick.
const WARN_INTERVAL_SECS: i64 = 600;
/// A realtime/monotonic divergence above this is a wall-clock step, not drift.
const CLOCK_JUMP_SECS: i64 = 2;
/// How long to wait before respawning a `pactl subscribe` that ended.
const SUBSCRIBER_RETRY_MS: i64 = 10_000;
/// Pause after a `poll` failure so an unexpected errno cannot spin the CPU.
const POLL_ERROR_BACKOFF_MS: i64 = 250;

/// Write a diagnostic and push it out immediately. A daemon can be killed by
/// SIGTERM at any point and main's buffered writer would never flush, so a
/// delayed warning is a lost warning.
fn note(ctx: *util.Ctx, comptime fmt: []const u8, args: anytype) void {
    ctx.warn(fmt, args) catch {};
}

/// `note`, but only when `--verbose` is set.
fn trace(ctx: *util.Ctx, comptime fmt: []const u8, args: anytype) void {
    if (!ctx.verbose) return;
    ctx.debug(fmt, args) catch {};
}

fn nowMs(ctx: *util.Ctx) i64 {
    return std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
}

fn realSecs(ctx: *util.Ctx) i64 {
    return std.Io.Timestamp.now(ctx.io, .real).toSeconds();
}

/// Next DST transition as realtime seconds, or -1 when the zone has none (UTC,
/// no TZ, unreadable tzdata, or past the tzdata horizon). The clock read is
/// scratch work: it must not grow the daemon's long-lived arena.
fn nextTransition(ctx: *util.Ctx, scratch: *std.heap.ArenaAllocator) i64 {
    _ = scratch.reset(.retain_capacity);
    var sc = ctx.*;
    sc.alloc = scratch.allocator();
    const t = clock.now(&sc) catch return -1;
    return t.next_transition orelse -1;
}

/// The earliest deadline for the realtime timerfd: the periodic tick, pulled
/// earlier when a DST transition is due first.
fn alarmAt(tick_secs: i64, dst_secs: i64) i64 {
    if (dst_secs > 0 and dst_secs < tick_secs) return dst_secs;
    return tick_secs;
}

/// Milliseconds until the next DST transition; -1 when unknown. An overdue
/// transition yields 0 or a small negative countdown, which `nextWakeMs`
/// clamps to zero: the poll returns at once, the timerfd (armed in the past)
/// fires, and the transition is consumed exactly once.
fn dstRemainingMs(dst_secs: i64, now_secs: i64) i64 {
    if (dst_secs <= 0) return -1;
    return (dst_secs - now_secs) * 1000;
}

pub fn run(ctx: *util.Ctx, opts: cli.DaemonOpts) !void {
    const timer = try event.Timer.init();
    defer timer.deinit();

    // Per-attempt scratch: discovery, tzdata parsing and child-process output
    // are all transient, so reuse one arena instead of growing the long-lived
    // arena by tens of KB on every tick and every volume change.
    const gpa = ctx.gpa orelse ctx.alloc;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    const ino: ?event.Inotify = event.Inotify.init() catch |e| blk: {
        note(ctx, "cannot initialize inotify ({s}); hotplug and timezone changes will wait for the next tick", .{@errorName(e)});
        break :blk null;
    };
    defer if (ino) |w| w.deinit();

    // Events are dispatched by watch descriptor: `/dev` and `/etc` use
    // different masks, and the same name (for example "localtime") could in
    // principle be reported from either directory.
    var dev_wd: ?i32 = null;
    var etc_wd: ?i32 = null;
    if (ino) |w| {
        dev_wd = w.addWatch("/dev") catch |e| blk: {
            note(ctx, "cannot watch /dev ({s}); keyboard hotplug will be missed", .{@errorName(e)});
            break :blk null;
        };
        etc_wd = w.addWatchWithMask("/etc", event.etc_watch_mask) catch |e| blk: {
            note(ctx, "cannot watch /etc ({s}); timezone changes will wait for the next tick", .{@errorName(e)});
            break :blk null;
        };
    }

    var sub: ?Subscriber = startSubscriber(ctx);
    var sub_retry_ms: i64 = nowMs(ctx) + SUBSCRIBER_RETRY_MS;
    defer if (sub) |*s| s.deinit(ctx.io);

    var volume_debounce: event.Debounce = .{ .window_ms = 250 };
    var device_debounce: event.Debounce = .{ .window_ms = 150 };
    var tz_debounce: event.Debounce = .{ .window_ms = 150 };
    var catch_up_debounce: event.Debounce = .{ .window_ms = 250 };

    // Seed the rate limits so the first "no device" is reported immediately,
    // and without an overflow when subtracting from `minInt`. They are
    // monotonic milliseconds so a wall-clock step cannot silence warnings.
    var last_no_device: i64 = nowMs(ctx) - WARN_INTERVAL_SECS * 1000;
    var last_perm: i64 = nowMs(ctx) - WARN_INTERVAL_SECS * 1000;
    var last_error: i64 = nowMs(ctx) - WARN_INTERVAL_SECS * 1000;
    var last_delta: i64 = realSecs(ctx) - @divTrunc(nowMs(ctx), 1000);
    // Remember the last successfully read volume so a transient wpctl/pactl
    // failure does not force the (volume-clobbering) 11-byte form. Also keep
    // the last value actually sent, so a sink change that only starts/stops a
    // stream does not cause a HID write.
    var last_volume: ?sync.VolumeCache = null;
    var last_sent_volume: ?u8 = null;

    // Startup push, then learn when the next DST transition is.
    if (attempt(ctx, &scratch, opts, &last_no_device, &last_perm, &last_error, &last_volume, null)) {
        last_sent_volume = if (last_volume) |c| c.value else null;
    }
    var next_dst: i64 = nextTransition(ctx, &scratch);
    var next_tick: i64 = realSecs(ctx) + @as(i64, opts.interval);
    arm(ctx, timer, next_tick, next_dst);

    while (true) {
        // A `pactl subscribe` that ended (or never started) is retried, so
        // volume events resume without restarting the daemon. If it reconnects
        // after a failed startup push, schedule a short debounced catch-up sync
        // instead of waiting for the 300 s tick; an immediate `Connection
        // refused` EOF cancels it in `drop_sub` so a dead audio server never
        // turns the 10 s retry into a 10 s sync storm.
        if (sub == null and nowMs(ctx) >= sub_retry_ms) {
            sub = startSubscriber(ctx);
            if (sub != null and last_sent_volume == null) {
                catch_up_debounce.note(nowMs(ctx));
            }
            sub_retry_ms = nowMs(ctx) + SUBSCRIBER_RETRY_MS;
        }

        var fds: [3]std.posix.pollfd = undefined;
        var n: usize = 0;
        fds[n] = .{ .fd = timer.fd, .events = std.posix.POLL.IN };
        n += 1;

        const ino_index: ?usize = if (ino) |w| ind: {
            fds[n] = .{ .fd = w.fd, .events = std.posix.POLL.IN };
            n += 1;
            break :ind n - 1;
        } else null;

        const sub_index: ?usize = if (sub) |s| ind: {
            fds[n] = .{ .fd = s.fd, .events = std.posix.POLL.IN };
            n += 1;
            break :ind n - 1;
        } else null;

        const now_ms = nowMs(ctx);
        const now_secs = realSecs(ctx);
        const tick_ms: i64 = @max(next_tick - now_secs, 0) * 1000;
        const dst_ms: i64 = dstRemainingMs(next_dst, now_secs);
        var debounce_ms: i64 = -1;
        for ([_]*event.Debounce{ &volume_debounce, &device_debounce, &tz_debounce, &catch_up_debounce }) |d| {
            if (d.timeoutMs(now_ms)) |ms| debounce_ms = if (debounce_ms < 0) ms else @min(debounce_ms, ms);
        }

        // A dead `pactl subscribe` must be retried on its own deadline, not at
        // the next 300 s tick.
        const retry_ms: i64 = if (sub == null) @max(sub_retry_ms - now_ms, 0) else -1;

        const wake = event.nextWakeMs(tick_ms, dst_ms, debounce_ms, retry_ms);
        const timeout: i32 = if (wake < 0) -1 else @intCast(@min(wake, @as(i64, std.math.maxInt(i32))));

        _ = std.posix.poll(fds[0..n], timeout) catch |e| {
            note(ctx, "poll failed: {s}", .{@errorName(e)});
            std.Io.sleep(ctx.io, .fromMilliseconds(POLL_ERROR_BACKOFF_MS), .awake) catch {};
            continue;
        };

        // A timeout only means *a* candidate deadline expired. It may have
        // been the subscriber retry, which must not become a HID write: with
        // no pactl, that would turn the 10 s retry into a 10 s push interval.
        // Compute the actual deadlines below before deciding to sync.
        var fired = false;
        var force = false;

        if ((fds[0].revents & std.posix.POLL.IN) != 0) {
            timer.drain();
            fired = true;
            force = true;
        }

        if (ino_index) |i| {
            if ((fds[i].revents & std.posix.POLL.IN) != 0) {
                // 4 KiB holds at most ~170 inotify events, so 256 slots is
                // always enough for one read; `drain` loops until EAGAIN.
                var buf: [4096]u8 = undefined;
                var events: [256]event.Event = undefined;
                const drained = ino.?.drain(&buf, &events);
                if (drained.overflow) {
                    trace(ctx, "inotify queue overflowed; some hotplug events were lost", .{});
                    device_debounce.note(nowMs(ctx));
                    tz_debounce.note(nowMs(ctx));
                }
                for (drained.events) |ev| {
                    if (dev_wd) |wd| {
                        if (ev.wd == wd and event.isHidrawName(ev.name)) {
                            device_debounce.note(nowMs(ctx));
                        }
                    }
                    if (etc_wd) |wd| {
                        if (ev.wd == wd and std.mem.eql(u8, ev.name, "localtime")) {
                            // `timedatectl set-timezone` and travelling both
                            // replace /etc/localtime without moving the realtime
                            // clock, so the jump detector cannot see them.
                            tz_debounce.note(nowMs(ctx));
                        }
                    }
                }
            }
        }

        var drop_sub = false;
        if (sub_index) |i| {
            const masked = fds[i].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR);
            if (masked != 0) {
                if (sub) |*s| switch (s.readOnce(ctx)) {
                    .relevant => volume_debounce.note(nowMs(ctx)),
                    .irrelevant => {},
                    .eof => drop_sub = true,
                };
            }
        }
        if (drop_sub) {
            if (sub) |*s| s.deinit(ctx.io);
            sub = null;
            catch_up_debounce.clear();
            sub_retry_ms = nowMs(ctx) + SUBSCRIBER_RETRY_MS;
            trace(ctx, "pactl subscribe ended; will retry", .{});
        }

        // Suspend/resume or a manual/NTP step shows up as a jump in realtime
        // relative to CLOCK_MONOTONIC, which never jumps.
        const delta = realSecs(ctx) - @divTrunc(nowMs(ctx), 1000);
        if (@abs(delta - last_delta) > CLOCK_JUMP_SECS) {
            trace(ctx, "wall clock jumped by {d}s; resyncing", .{delta - last_delta});
            fired = true;
            force = true;
        }
        last_delta = delta;

        const check_ms = nowMs(ctx);
        const check_secs = realSecs(ctx);
        const volume_due = volume_debounce.due(check_ms);
        const device_due = device_debounce.due(check_ms);
        const tz_due = tz_debounce.due(check_ms);
        const catch_up_due = catch_up_debounce.due(check_ms);
        const tick_due = check_secs >= next_tick;
        const dst_due = next_dst > 0 and check_secs >= next_dst;

        if (volume_due) fired = true;
        if (device_due or tz_due or catch_up_due or tick_due or dst_due) {
            fired = true;
            force = true;
        }

        if (fired) {
            // PipeWire emits sink "change" events for streams starting and
            // stopping too. If this wakeup was only a volume event and the
            // value did not change, skip the HID write (and the mixer spawn
            // happens once, in the attempt, to make that comparison).
            const skip = sync.skipUnchanged(force, volume_due, last_sent_volume);
            const wrote = attempt(ctx, &scratch, opts, &last_no_device, &last_perm, &last_error, &last_volume, skip);
            if (wrote) {
                last_sent_volume = if (last_volume) |c| c.value else null;
                catch_up_debounce.clear();
            }

            // A skipped volume-only event must not postpone the safety tick:
            // no clock was written, and a steady stream of stream
            // start/stop events would otherwise keep moving the deadline.
            // A forced attempt is always re-armed, even on failure, so a
            // past-due tick cannot spin the loop.
            if (wrote or force) {
                next_dst = nextTransition(ctx, &scratch);
                next_tick = realSecs(ctx) + @as(i64, opts.interval);
                // Absolute realtime deadline: a deadline that passed during
                // suspend fires immediately on resume.
                arm(ctx, timer, next_tick, next_dst);
            }
        }
    }
}

fn arm(ctx: *util.Ctx, timer: event.Timer, tick_secs: i64, dst_secs: i64) void {
    timer.arm(alarmAt(tick_secs, dst_secs)) catch |e| {
        // Never fatal: the poll timeout still drives the loop.
        note(ctx, "cannot arm the timer ({s})", .{@errorName(e)});
    };
}

/// One sync attempt. All failures are swallowed: the daemon keeps running and
/// only the noisy ones are rate-limited. `scratch` is reset first, so the
/// allocations made by discovery, tzdata and the volume tools are reclaimed
/// after every attempt.
fn attempt(
    ctx: *util.Ctx,
    scratch: *std.heap.ArenaAllocator,
    opts: cli.DaemonOpts,
    last_no_device: *i64,
    last_perm: *i64,
    last_error: *i64,
    last_volume: *?sync.VolumeCache,
    skip_volume: ?u8,
) bool {
    _ = scratch.reset(.retain_capacity);
    var sc = ctx.*;
    sc.alloc = scratch.allocator();
    return sync.onceQuiet(&sc, .{
        .legacy = opts.legacy,
        .device = opts.device,
        .allow_unknown = opts.allow_unknown,
    }, last_volume, nowMs(ctx), skip_volume) catch |e| {
        const now = nowMs(ctx);
        const interval_ms = WARN_INTERVAL_SECS * 1000;
        switch (e) {
            error.NoDevice => if (now - last_no_device.* >= interval_ms) {
                last_no_device.* = now;
                note(ctx, "no RK-S98 present; waiting for it to appear", .{});
            },
            error.NoClockChannel => if (now - last_no_device.* >= interval_ms) {
                last_no_device.* = now;
                note(ctx, "a 258a device is present but has no 519-byte clock channel; waiting", .{});
            },
            error.UnknownPid => if (now - last_error.* >= interval_ms) {
                last_error.* = now;
                note(ctx, "a 258a device with an unknown PID is present; not writing (use --allow-unknown to override)", .{});
            },
            error.PermissionDenied => if (now - last_perm.* >= interval_ms) {
                last_perm.* = now;
                note(ctx, "permission denied on the hidraw node; run `rksync install` (once, then re-plug)", .{});
            },
            error.VolumeUnknown => if (now - last_error.* >= interval_ms) {
                last_error.* = now;
                note(ctx, "cannot read the default sink volume and have no fresh cached value; skipping this push", .{});
            },
            error.DongleUnsupported => if (now - last_error.* >= interval_ms) {
                last_error.* = now;
                note(ctx, "2.4 GHz dongle has no usable report-19 output channel; waiting", .{});
            },
            else => if (now - last_error.* >= interval_ms) {
                last_error.* = now;
                note(ctx, "sync failed: {s}; will keep retrying", .{@errorName(e)});
            },
        }
        return false;
    };
}

const Subscriber = struct {
    child: std.process.Child,
    /// Read end of the child's stdout pipe. The pipe is owned by `child`:
    /// `kill` closes it, so this fd must not be closed (or used) after
    /// `deinit`.
    fd: std.posix.fd_t,
    /// A `pactl subscribe` line can be split across two reads. Keep the
    /// incomplete tail here instead of testing each read as a whole.
    line: [4096]u8 = undefined,
    line_len: usize = 0,
    /// True after a line exceeded `line.len`: ignore everything up to its
    /// newline rather than parsing the tail as a new line.
    discarding: bool = false,

    fn deinit(self: *Subscriber, io: std.Io) void {
        self.child.kill(io);
    }

    /// `.eof` means the child is gone; `.irrelevant` means the lines were not
    /// sink/server events and the subscriber is still healthy.
    const Read = enum { eof, irrelevant, relevant };

    /// True only for a default sink or the server itself. `sink-input` events
    /// (per-stream volume, pause, new app stream) also contain "on sink" and
    /// must never cause a HID write.
    fn relevantLine(line: []const u8) bool {
        return std.mem.indexOf(u8, line, "on sink #") != null or
            std.mem.indexOf(u8, line, "on server") != null;
    }

    fn readOnce(self: *Subscriber, ctx: *util.Ctx) Read {
        var buf: [2048]u8 = undefined;
        const n = std.posix.read(self.fd, &buf) catch |e| {
            trace(ctx, "subscriber read failed: {s}", .{@errorName(e)});
            return .eof;
        };
        if (n == 0) {
            trace(ctx, "subscriber pipe closed", .{});
            return .eof;
        }

        var relevant = false;
        for (buf[0..n]) |c| {
            if (c == '\n') {
                if (!self.discarding and self.line_len > 0) {
                    const line = std.mem.trim(u8, self.line[0..self.line_len], " \r");
                    trace(ctx, "audio event: {s}", .{line[0..@min(line.len, 200)]});
                    if (relevantLine(line)) relevant = true;
                }
                self.line_len = 0;
                self.discarding = false;
            } else if (self.discarding) {
                // Still inside an overlong line; wait for its newline.
            } else if (self.line_len < self.line.len) {
                self.line[self.line_len] = c;
                self.line_len += 1;
            } else {
                // A pathological line: drop it rather than grow without limit,
                // including the rest of its bytes until the newline.
                self.line_len = 0;
                self.discarding = true;
            }
        }
        return if (relevant) .relevant else .irrelevant;
    }
};

fn startSubscriber(ctx: *util.Ctx) ?Subscriber {
    var env = util.cLocaleEnv(ctx, ctx.gpa orelse ctx.alloc) catch null;
    defer if (env) |*m| m.deinit();
    const env_ptr: ?*const std.process.Environ.Map = if (env) |*m| m else null;

    var child = std.process.spawn(ctx.io, .{
        .argv = &.{ "pactl", "subscribe" },
        .environ_map = env_ptr,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |e| {
        trace(ctx, "pactl subscribe unavailable: {s}", .{@errorName(e)});
        return null;
    };
    const out = child.stdout orelse {
        child.kill(ctx.io);
        return null;
    };
    return .{ .child = child, .fd = out.handle };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "the timerfd is armed at the earlier of the tick and the DST transition" {
    try std.testing.expectEqual(@as(i64, 1300), alarmAt(1300, -1));
    try std.testing.expectEqual(@as(i64, 1300), alarmAt(1300, 0));
    try std.testing.expectEqual(@as(i64, 900), alarmAt(1300, 900));
    // A transition behind us is still the deadline (the timerfd fires at once).
    try std.testing.expectEqual(@as(i64, 800), alarmAt(1300, 800));
}

test "DST remaining time is -1 only when unknown; an overdue deadline clamps at poll time" {
    try std.testing.expectEqual(@as(i64, -1), dstRemainingMs(-1, 1000));
    try std.testing.expectEqual(@as(i64, -1), dstRemainingMs(0, 1000));
    try std.testing.expectEqual(@as(i64, 5000), dstRemainingMs(1005, 1000));
    try std.testing.expectEqual(@as(i64, 0), dstRemainingMs(1000, 1000));
    try std.testing.expectEqual(@as(i64, -1000), dstRemainingMs(999, 1000));
    // `nextWakeMs` clamps the overdue value to "now", never to "forever".
    try std.testing.expectEqual(@as(i64, 0), event.nextWakeMs(300_000, dstRemainingMs(999, 1000), -1, -1));
}

test "run has the interface the dispatcher calls" {
    // Resolving the inferred error set forces semantic analysis of `run` and
    // everything it calls, so a compile error cannot hide behind "0 tests ran".
    const entry: *const fn (*util.Ctx, cli.DaemonOpts) anyerror!void = &run;
    _ = entry;
}

test "subscriber ignores sink-input events and handles a line split across reads" {
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true });
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }

    var sub: Subscriber = .{ .child = undefined, .fd = fds[0] };
    const writer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };

    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    // A sink-input line, split mid-word, must not trigger a push.
    try writer.writeStreamingAll(std.testing.io, "Event 'change' on sink-in");
    try std.testing.expectEqual(Subscriber.Read.irrelevant, sub.readOnce(&ctx));
    try writer.writeStreamingAll(std.testing.io, "put #3\n");
    try std.testing.expectEqual(Subscriber.Read.irrelevant, sub.readOnce(&ctx));

    // The default sink and the server are the two events that matter.
    try writer.writeStreamingAll(std.testing.io, "Event 'change' on sink #61\n");
    try std.testing.expectEqual(Subscriber.Read.relevant, sub.readOnce(&ctx));
    try writer.writeStreamingAll(std.testing.io, "Event 'change' on server\n");
    try std.testing.expectEqual(Subscriber.Read.relevant, sub.readOnce(&ctx));
}

test "subscriber discards an overlong line through its newline" {
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true });
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));
    defer {
        _ = std.os.linux.close(fds[0]);
        _ = std.os.linux.close(fds[1]);
    }

    var sub: Subscriber = .{ .child = undefined, .fd = fds[0] };
    const writer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };

    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    // Fill the line buffer exactly; the next fragment must be discarded even
    // though it happens to contain a real sink event string.
    const junk: [4096]u8 = @splat('x');
    try writer.writeStreamingAll(std.testing.io, &junk);
    try std.testing.expectEqual(Subscriber.Read.irrelevant, sub.readOnce(&ctx));
    try std.testing.expectEqual(Subscriber.Read.irrelevant, sub.readOnce(&ctx));

    try writer.writeStreamingAll(std.testing.io, "on sink #61\n");
    try std.testing.expectEqual(Subscriber.Read.irrelevant, sub.readOnce(&ctx));
    try std.testing.expect(!sub.discarding);

    // A complete line after the discarded one is parsed normally.
    try writer.writeStreamingAll(std.testing.io, "Event 'change' on sink #61\n");
    try std.testing.expectEqual(Subscriber.Read.relevant, sub.readOnce(&ctx));
}

test "scratch arena capacity stays flat across attempts" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();

    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&out_buf);
    var err_w: std.Io.Writer = .fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = scratch.allocator(), .out = &out_w, .err = &err_w };

    for (0..100) |_| {
        _ = scratch.reset(.retain_capacity);
        ctx.alloc = scratch.allocator();
        _ = try clock.now(&ctx);
        _ = try ctx.alloc.alloc(u8, 64 * 1024);
    }
    // Without the reset this would be several megabytes; with it, the arena
    // stops growing after the largest iteration.
    try std.testing.expect(scratch.queryCapacity() < 512 * 1024);
}
