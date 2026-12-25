const std = @import("std");
const util = @import("util.zig");
const tzif = @import("tzif.zig");

pub const LocalTime = struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    weekday: u8,
    offset_seconds: i32,
};

pub fn fromUnix(unix_secs: i64, offset_seconds: i32) LocalTime {
    // Civil dates are clamped to years 1..9999 so the u16/u64 epoch math below
    // cannot overflow on absurd device clocks, and so pre-1970 timestamps still
    // produce a real date instead of saturating at the epoch.
    const min_unix: i64 = -62_135_596_800; // 0001-01-01T00:00:00Z
    const max_unix: i64 = 253_402_300_799; // 9999-12-31T23:59:59Z
    const shifted = std.math.clamp(unix_secs +| @as(i64, offset_seconds), min_unix, max_unix);

    const days = @divFloor(shifted, std.time.epoch.secs_per_day);
    const day_secs: u17 = @intCast(@mod(shifted, std.time.epoch.secs_per_day));
    const ds: std.time.epoch.DaySeconds = .{ .secs = day_secs };

    var year: u16 = undefined;
    var day_of_year: u9 = undefined;
    if (days >= 0) {
        const yd = (std.time.epoch.EpochDay{ .day = @intCast(days) }).calculateYearDay();
        year = yd.year;
        day_of_year = yd.day;
    } else {
        // std.time.epoch only walks forward from 1970, so step back year by year.
        // Clamping bounds this to at most 1969 iterations.
        var y: u16 = std.time.epoch.epoch_year;
        var d = days;
        while (d < 0) {
            y -= 1;
            d += std.time.epoch.getDaysInYear(y);
        }
        year = y;
        day_of_year = @intCast(d);
    }

    const md = (std.time.epoch.YearAndDay{ .year = year, .day = day_of_year }).calculateMonthDay();
    return .{
        .year = year,
        .month = @backingInt(md.month),
        .day = md.day_index + 1,
        .hour = @intCast(ds.getHoursIntoDay()),
        .minute = @intCast(ds.getMinutesIntoHour()),
        .second = @intCast(ds.getSecondsIntoMinute()),
        // 1970-01-01 was a Thursday, so Sunday = 0 is (days + 4) mod 7.
        .weekday = @intCast(@mod(days + 4, 7)),
        .offset_seconds = offset_seconds,
    };
}

pub const Now = struct {
    local: LocalTime,
    next_transition: ?i64,
};

/// A broken TZ file is a steady state for the daemon; do not print the same
/// warning on every attempt (or twice per attempt). One line per ten minutes
/// is enough to diagnose it.
const TZ_WARN_INTERVAL_MS: i64 = 600_000;
var tz_warned = false;
var last_tz_warn_ms: i64 = 0;

fn warnTz(ctx: *util.Ctx, comptime fmt: []const u8, args: anytype) void {
    const ms = std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
    if (tz_warned and ms - last_tz_warn_ms < TZ_WARN_INTERVAL_MS) return;
    tz_warned = true;
    last_tz_warn_ms = ms;
    ctx.warn(fmt, args) catch {};
}

/// Per glibc/POSIX, a leading `:` (and an absolute path) means the TZ value
/// names a file or zoneinfo entry, never a POSIX rule. Stripping the `:` and
/// parsing `EST5` as a rule would silently ignore the file the caller asked
/// for: `TZ=:EST5` is the zoneinfo name `EST5`, not the rule `EST5`.
fn isPosixTz(raw: []const u8) bool {
    return raw.len > 0 and raw[0] != ':' and raw[0] != '/';
}

pub fn now(ctx: *util.Ctx) !Now {
    const unix = std.Io.Timestamp.now(ctx.io, .real).toSeconds();

    // TZ may be a POSIX rule such as `EST5EDT,M3.2.0,M11.1.0` rather than a
    // zoneinfo name. Joining that onto /usr/share/zoneinfo used to fail and
    // silently fall back to UTC. Try the parser first; a zone name like
    // `America/Detroit` fails it and still resolves as a file.
    if (ctx.getenv("TZ")) |raw| {
        if (isPosixTz(raw)) {
            if (tzif.parsePosix(raw)) |p| {
                return .{
                    .local = fromUnix(unix, p.offsetAt(unix)),
                    .next_transition = p.nextTransition(unix),
                };
            } else |_| {}
        }
    }

    const tz_path = try tzif.resolvePath(ctx.alloc, ctx.getenv("TZ"));
    if (tz_path == null) {
        return .{ .local = fromUnix(unix, 0), .next_transition = null };
    }

    // Everything below is allocated from `ctx.alloc`, which is an arena owned by
    // the caller: the buffer and `tz` are intentionally not deinit'd here.
    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, tz_path.?, ctx.alloc, .limited(1 << 20)) catch |e| {
        warnTz(ctx, "cannot read {s}: {s}; using UTC", .{ tz_path.?, @errorName(e) });
        return .{ .local = fromUnix(unix, 0), .next_transition = null };
    };

    const tz = tzif.Tzif.parse(ctx.alloc, bytes) catch |e| {
        warnTz(ctx, "cannot parse {s}: {s}; using UTC", .{ tz_path.?, @errorName(e) });
        return .{ .local = fromUnix(unix, 0), .next_transition = null };
    };

    const next = tz.nextTransition(unix);
    if (next == null and tz.transitions.len > 0) {
        // No POSIX footer and no future transition: the file is older than the
        // current date by more than a year, so the extrapolated offset is
        // suspect. Say so under --verbose.
        const last = tz.transitions[tz.transitions.len - 1];
        if (unix > last + 365 * @as(i64, std.time.epoch.secs_per_day)) {
            ctx.debug("tzdata ends at {d}; no POSIX footer, so DST may be wrong", .{last}) catch {};
        }
    }
    return .{
        .local = fromUnix(unix, tz.offsetAt(unix)),
        .next_transition = next,
    };
}

fn expectDate(unix: i64, off: i32, y: u16, m: u8, d: u8, h: u8, mi: u8, s: u8, wd: u8) !void {
    const t = fromUnix(unix, off);
    try std.testing.expectEqual(y, t.year);
    try std.testing.expectEqual(m, t.month);
    try std.testing.expectEqual(d, t.day);
    try std.testing.expectEqual(h, t.hour);
    try std.testing.expectEqual(mi, t.minute);
    try std.testing.expectEqual(s, t.second);
    try std.testing.expectEqual(wd, t.weekday);
}

test "weekday encoding is Sunday zero" {
    // 1970-01-04 was a Sunday; 1970-01-05 a Monday.
    try expectDate(3 * 86400, 0, 1970, 1, 4, 0, 0, 0, 0);
    try expectDate(4 * 86400, 0, 1970, 1, 5, 0, 0, 0, 1);
}

test "month is one-based and local offset applies" {
    // 2026-11-04T12:26:06Z, America/Detroit on that date is UTC-5.
    try expectDate(1793795166, -18000, 2026, 11, 4, 7, 26, 6, 3);
}

test "negative offset near the epoch clamps instead of underflowing" {
    const t = fromUnix(0, -18000);
    try std.testing.expectEqual(@as(u16, 1969), t.year);
}

test "extreme timestamps saturate instead of overflowing" {
    const low = fromUnix(std.math.minInt(i64), -18000);
    try std.testing.expectEqual(@as(u16, 1), low.year);
    try std.testing.expectEqual(@as(u8, 1), low.month);
    try std.testing.expectEqual(@as(u8, 1), low.day);

    const high = fromUnix(std.math.maxInt(i64), 18000);
    try std.testing.expectEqual(@as(u16, 9999), high.year);
    try std.testing.expectEqual(@as(u8, 12), high.month);
    try std.testing.expectEqual(@as(u8, 31), high.day);
}

test "now resolves the host zone and stays self-consistent" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = util.Ctx{
        .io = std.testing.io,
        .alloc = arena.allocator(),
        .out = &out_w,
        .err = &err_w,
    };

    // Missing/unparseable tzdata falls back to UTC with a warning, so this only
    // has to prove the plumbing works and cannot panic.
    const n = try now(&ctx);
    try std.testing.expect(n.local.year >= 1970);
    try std.testing.expect(n.local.month >= 1 and n.local.month <= 12);
    try std.testing.expect(n.local.day >= 1 and n.local.day <= 31);
    try std.testing.expect(n.local.hour < 24);
    try std.testing.expect(n.local.minute < 60);
    try std.testing.expect(n.local.second < 60);
    try std.testing.expect(n.local.weekday <= 6);
    if (n.next_transition) |t| try std.testing.expect(t > 0);
}

test "a POSIX TZ string is used instead of falling back to UTC" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TZ", "XXX-5");

    var out_buf: [64]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = util.Ctx{
        .io = std.testing.io,
        .alloc = arena.allocator(),
        .env = &env,
        .out = &out_w,
        .err = &err_w,
    };

    const n = try now(&ctx);
    // POSIX `-5` means five hours east of UTC.
    try std.testing.expectEqual(@as(i32, 18000), n.local.offset_seconds);
    try std.testing.expect(n.next_transition == null);
}

test "a leading colon makes TZ a file lookup, not a POSIX rule" {
    try std.testing.expect(!isPosixTz(":EST5"));
    try std.testing.expect(!isPosixTz(":EST5EDT,M3.2.0,M11.1.0"));
    try std.testing.expect(!isPosixTz("/usr/share/zoneinfo/EST5"));
    try std.testing.expect(!isPosixTz(""));
    try std.testing.expect(isPosixTz("EST5"));
    try std.testing.expect(isPosixTz("XXX-5"));
}

test "TZ=:EST5EDT,... falls through to the zoneinfo lookup" {
    // Without the colon the same bytes are a valid rule (EST, UTC-5 in
    // December). With it, glibc/POSIX says the value names a file, so `now`
    // must not parse it as a rule; the missing zoneinfo entry ends in UTC.
    const rule = try tzif.parsePosix("EST5EDT,M3.2.0,M11.1.0");
    try std.testing.expectEqual(@as(i32, -18000), rule.std_offset);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TZ", ":EST5EDT,M3.2.0,M11.1.0");

    var out_buf: [64]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = util.Ctx{
        .io = std.testing.io,
        .alloc = arena.allocator(),
        .env = &env,
        .out = &out_w,
        .err = &err_w,
    };

    const n = try now(&ctx);
    try std.testing.expectEqual(@as(i32, 0), n.local.offset_seconds);
    try std.testing.expect(n.next_transition == null);
}
