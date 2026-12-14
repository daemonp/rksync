const std = @import("std");

pub const InvalidTzif = error{InvalidTzif};

fn be32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .big);
}
fn bei32(b: []const u8, off: usize) i32 {
    return std.mem.readInt(i32, b[off..][0..4], .big);
}
fn bei64(b: []const u8, off: usize) i64 {
    return std.mem.readInt(i64, b[off..][0..8], .big);
}

pub const Type = struct { utoff: i32, isdst: bool };

// ---------------------------------------------------------------------------
// POSIX TZ footer
//
// A "slim" TZif (zic -b slim, the default on several distributions) ends its
// explicit transition table at the last irregular change and puts the regular
// rule in a footer such as `EST5EDT,M3.2.0,M11.1.0`. Ignoring that footer makes
// DST wrong for every year after the table ends.
// ---------------------------------------------------------------------------

pub const PosixRule = union(enum) {
    /// `Jn`: 1-based day of the year, February 29 never counted.
    julian_no_leap: u16,
    /// `n`: 0-based day of the year, February 29 counted in leap years.
    day_of_year: u16,
    /// `Mm.w.d`: month, week (1..5, 5 = last), weekday (0 = Sunday).
    month_week_day: struct { month: u8, week: u8, day: u8 },
};

pub const PosixTz = struct {
    std_offset: i32,
    dst_offset: i32,
    has_dst: bool,
    start: PosixRule = .{ .month_week_day = .{ .month = 3, .week = 2, .day = 0 } },
    end: PosixRule = .{ .month_week_day = .{ .month = 11, .week = 1, .day = 0 } },
    start_time: i32 = 2 * 3600,
    end_time: i32 = 2 * 3600,

    pub fn offsetAt(self: PosixTz, unix_secs: i64) i32 {
        if (!self.has_dst) return self.std_offset;
        const year = yearOf(unix_secs);
        var best_at: i64 = std.math.minInt(i64);
        var best_dst = false;
        var y = year - 2;
        while (y <= year + 2) : (y += 1) {
            const s = transitionUnix(y, self.start, self.start_time, self.std_offset);
            if (s <= unix_secs and s > best_at) {
                best_at = s;
                best_dst = true;
            }
            const e = transitionUnix(y, self.end, self.end_time, self.dst_offset);
            if (e <= unix_secs and e > best_at) {
                best_at = e;
                best_dst = false;
            }
        }
        return if (best_dst) self.dst_offset else self.std_offset;
    }

    pub fn nextTransition(self: PosixTz, after: i64) ?i64 {
        if (!self.has_dst) return null;
        const year = yearOf(after);
        var best: ?i64 = null;
        var y = year - 1;
        while (y <= year + 1) : (y += 1) {
            const candidates = [_]i64{
                transitionUnix(y, self.start, self.start_time, self.std_offset),
                transitionUnix(y, self.end, self.end_time, self.dst_offset),
            };
            for (candidates) |c| {
                if (c > after and (best == null or c < best.?)) best = c;
            }
        }
        return best;
    }
};

fn yearOf(unix_secs: i64) i64 {
    return civilFromDays(@divFloor(unix_secs, std.time.epoch.secs_per_day)).year;
}

const Civil = struct { year: i64, month: u8, day: u8 };

fn isLeap(y: i64) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

fn daysInMonth(y: i64, m: u8) u8 {
    const table = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (m == 2 and isLeap(y)) return 29;
    return table[m - 1];
}

/// Days since 1970-01-01 (Howard Hinnant's civil calendar algorithm).
fn daysFromCivil(y: i64, m: u8, d: u8) i64 {
    const yy = y - @as(i64, if (m <= 2) 1 else 0);
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400; // [0, 399]
    const mp = @mod(@as(i64, m) + 9, 12); // March = 0
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, d) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn civilFromDays(z_in: i64) Civil {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097; // [0, 146096]
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = y + @as(i64, if (m <= 2) 1 else 0), .month = @intCast(m), .day = @intCast(d) };
}

fn ruleDate(y: i64, rule: PosixRule) Civil {
    switch (rule) {
        .julian_no_leap => |n| {
            var left: u16 = n;
            var m: u8 = 1;
            while (m <= 12) : (m += 1) {
                const dim: u16 = if (m == 2) 28 else daysInMonth(y, m);
                if (left <= dim) return .{ .year = y, .month = m, .day = @intCast(left) };
                left -= dim;
            }
            return .{ .year = y, .month = 12, .day = 31 };
        },
        .day_of_year => |n| {
            var left: u16 = n;
            var m: u8 = 1;
            while (m <= 12) : (m += 1) {
                const dim: u16 = daysInMonth(y, m);
                if (left < dim) return .{ .year = y, .month = m, .day = @intCast(left + 1) };
                left -= dim;
            }
            return .{ .year = y, .month = 12, .day = 31 };
        },
        .month_week_day => |r| {
            const first_days = daysFromCivil(y, r.month, 1);
            const first_wd: i64 = @mod(first_days + 4, 7); // 1970-01-01 was Thursday
            var day: i64 = 1 + @mod(@as(i64, r.day) - first_wd + 7, 7) + 7 * (@as(i64, r.week) - 1);
            const dim: i64 = daysInMonth(y, r.month);
            while (day > dim) day -= 7;
            return .{ .year = y, .month = r.month, .day = @intCast(day) };
        },
    }
}

fn transitionUnix(y: i64, rule: PosixRule, time_secs: i32, offset_before: i32) i64 {
    const date = ruleDate(y, rule);
    return daysFromCivil(date.year, date.month, date.day) * std.time.epoch.secs_per_day +
        @as(i64, time_secs) - @as(i64, offset_before);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn skipName(text: []const u8, i: *usize) bool {
    if (i.* >= text.len) return false;
    if (text[i.*] == '<') {
        const close = std.mem.indexOfScalarPos(u8, text, i.* + 1, '>') orelse return false;
        i.* = close + 1;
        return true;
    }
    const start = i.*;
    while (i.* < text.len and std.ascii.isAlphabetic(text[i.*])) i.* += 1;
    return i.* - start >= 3;
}

/// `[+-]hh[:mm[:ss]]`, returned in seconds. A leading `+` means west of UTC.
///
/// POSIX/TZif v3 caps the hour field at 167 (the `EST5EDT` rule times use the
/// same syntax), so longer values are malformed, not merely large. The
/// accumulation is done in `i64`: `hours * 3600` in `i32` would overflow on a
/// hostile string such as `EST2147483647`.
fn parseTime(text: []const u8, i: *usize) ?i32 {
    var sign: i64 = 1;
    if (i.* < text.len and text[i.*] == '+') {
        i.* += 1;
    } else if (i.* < text.len and text[i.*] == '-') {
        sign = -1;
        i.* += 1;
    }
    const h_start = i.*;
    while (i.* < text.len and isDigit(text[i.*])) i.* += 1;
    if (i.* == h_start) return null;
    const hours = std.fmt.parseInt(u32, text[h_start..i.*], 10) catch return null;
    if (hours > 167) return null;
    var secs: i64 = @as(i64, hours) * 3600;
    if (i.* < text.len and text[i.*] == ':') {
        i.* += 1;
        const m_start = i.*;
        while (i.* < text.len and isDigit(text[i.*])) i.* += 1;
        if (i.* == m_start) return null;
        const minutes = std.fmt.parseInt(u32, text[m_start..i.*], 10) catch return null;
        if (minutes >= 60) return null;
        secs += @as(i64, minutes) * 60;
        if (i.* < text.len and text[i.*] == ':') {
            i.* += 1;
            const s_start = i.*;
            while (i.* < text.len and isDigit(text[i.*])) i.* += 1;
            if (i.* == s_start) return null;
            const seconds = std.fmt.parseInt(u32, text[s_start..i.*], 10) catch return null;
            if (seconds >= 60) return null;
            secs += seconds;
        }
    }
    const signed = sign * secs;
    if (signed < std.math.minInt(i32) or signed > std.math.maxInt(i32)) return null;
    return @intCast(signed);
}

fn parseRule(text: []const u8, i: *usize) ?PosixRule {
    if (i.* >= text.len) return null;
    if (text[i.*] == 'J') {
        i.* += 1;
        const start = i.*;
        while (i.* < text.len and isDigit(text[i.*])) i.* += 1;
        if (i.* == start) return null;
        const n = std.fmt.parseInt(u16, text[start..i.*], 10) catch return null;
        if (n < 1 or n > 365) return null;
        return .{ .julian_no_leap = n };
    }
    if (text[i.*] == 'M') {
        i.* += 1;
        var nums: [3]u16 = undefined;
        for (&nums, 0..) |*out, k| {
            if (k > 0) {
                if (i.* >= text.len or text[i.*] != '.') return null;
                i.* += 1;
            }
            const start = i.*;
            while (i.* < text.len and isDigit(text[i.*])) i.* += 1;
            if (i.* == start) return null;
            out.* = std.fmt.parseInt(u16, text[start..i.*], 10) catch return null;
        }
        if (nums[0] < 1 or nums[0] > 12 or nums[1] < 1 or nums[1] > 5 or nums[2] > 6) return null;
        return .{ .month_week_day = .{ .month = @intCast(nums[0]), .week = @intCast(nums[1]), .day = @intCast(nums[2]) } };
    }
    const start = i.*;
    while (i.* < text.len and isDigit(text[i.*])) i.* += 1;
    if (i.* == start) return null;
    const n = std.fmt.parseInt(u16, text[start..i.*], 10) catch return null;
    if (n > 365) return null;
    return .{ .day_of_year = n };
}

/// Parses the POSIX TZ string from a TZif v2/v3 footer.
pub fn parsePosix(text: []const u8) InvalidTzif!PosixTz {
    var i: usize = 0;
    if (!skipName(text, &i)) return error.InvalidTzif;
    const std_west = parseTime(text, &i) orelse return error.InvalidTzif;
    // The default DST offset is one hour ahead of standard time. `parseTime`
    // bounds its result, but keep the addition widened so a future parser
    // change cannot reintroduce an `i32` overflow here.
    const dst_west_plus_hour = -@as(i64, std_west) + 3600;
    if (dst_west_plus_hour < std.math.minInt(i32) or dst_west_plus_hour > std.math.maxInt(i32)) {
        return error.InvalidTzif;
    }
    var out: PosixTz = .{
        .std_offset = -std_west,
        .dst_offset = @intCast(dst_west_plus_hour),
        .has_dst = false,
    };
    if (i >= text.len) return out;

    if (!skipName(text, &i)) return error.InvalidTzif;
    out.has_dst = true;
    if (i < text.len and (text[i] == '+' or text[i] == '-' or isDigit(text[i]))) {
        const dst_west = parseTime(text, &i) orelse return error.InvalidTzif;
        out.dst_offset = -dst_west;
    }

    if (i < text.len and text[i] == ',') {
        i += 1;
        out.start = parseRule(text, &i) orelse return error.InvalidTzif;
        if (i < text.len and text[i] == '/') {
            i += 1;
            out.start_time = parseTime(text, &i) orelse return error.InvalidTzif;
        }
        if (i >= text.len or text[i] != ',') return error.InvalidTzif;
        i += 1;
        out.end = parseRule(text, &i) orelse return error.InvalidTzif;
        if (i < text.len and text[i] == '/') {
            i += 1;
            out.end_time = parseTime(text, &i) orelse return error.InvalidTzif;
        }
    }
    // A POSIX TZ value has no trailing junk. Accepting it would turn e.g.
    // `EST5EDT,M3.2.0,M11.1.0xyz` into a valid rule instead of falling back
    // to the zoneinfo name lookup (and, for a footer, hiding corruption).
    if (i != text.len) return error.InvalidTzif;
    return out;
}

const Header = struct {
    version: u8,
    isutcnt: u32,
    isstdcnt: u32,
    leapcnt: u32,
    timecnt: u32,
    typecnt: u32,
    charcnt: u32,

    fn parse(data: []const u8, off: usize) InvalidTzif!Header {
        if (off + 44 > data.len) return error.InvalidTzif;
        if (!std.mem.eql(u8, data[off .. off + 4], "TZif")) return error.InvalidTzif;
        const h: Header = .{
            .version = data[off + 4],
            .isutcnt = be32(data, off + 20),
            .isstdcnt = be32(data, off + 24),
            .leapcnt = be32(data, off + 28),
            .timecnt = be32(data, off + 32),
            .typecnt = be32(data, off + 36),
            .charcnt = be32(data, off + 40),
        };
        if (h.typecnt == 0 or h.typecnt > 256) return error.InvalidTzif;
        if (h.timecnt > 100_000 or h.charcnt > 1 << 20 or h.leapcnt > 1000) return error.InvalidTzif;
        // RFC 8536 §3.2: the UT/local and standard/wall indicators are either
        // absent or one byte per local time type. Accepting any other count
        // would let a hostile header inflate `blockLen()` until the `usize`
        // arithmetic overflows on a 32-bit target.
        if (h.isutcnt > 256 or h.isstdcnt > 256) return error.InvalidTzif;
        if (h.isutcnt != 0 and h.isutcnt != h.typecnt) return error.InvalidTzif;
        if (h.isstdcnt != 0 and h.isstdcnt != h.typecnt) return error.InvalidTzif;
        return h;
    }

    fn blockLen(self: Header, time_size: usize) usize {
        return @as(usize, self.timecnt) * (time_size + 1) +
            @as(usize, self.typecnt) * 6 +
            @as(usize, self.charcnt) +
            @as(usize, self.leapcnt) * (time_size + 4) +
            @as(usize, self.isstdcnt) +
            @as(usize, self.isutcnt);
    }
};

pub const Tzif = struct {
    alloc: std.mem.Allocator,
    transitions: []i64,
    indices: []u8,
    types: []Type,
    /// The v2/v3 POSIX footer, used after the explicit table ends. `null` for
    /// a v1 file or an absent/unparseable footer.
    posix: ?PosixTz = null,

    pub fn deinit(self: *Tzif) void {
        self.alloc.free(self.transitions);
        self.alloc.free(self.indices);
        self.alloc.free(self.types);
        self.* = undefined;
    }

    pub fn parse(alloc: std.mem.Allocator, data: []const u8) !Tzif {
        var h = try Header.parse(data, 0);
        var base: usize = 44;
        var time_size: usize = 4;
        if (h.version == '2' or h.version == '3' or h.version == '4') {
            const second = 44 + h.blockLen(4);
            if (second + 44 > data.len) return error.InvalidTzif;
            h = try Header.parse(data, second);
            base = second + 44;
            time_size = 8;
        }

        const tcount: usize = h.timecnt;
        const end = base + h.blockLen(time_size);
        if (end > data.len) return error.InvalidTzif;

        const transitions = try alloc.alloc(i64, tcount);
        errdefer alloc.free(transitions);
        for (transitions, 0..) |*t, i| {
            t.* = if (time_size == 8) bei64(data, base + i * 8) else bei32(data, base + i * 4);
        }
        var p = base + tcount * time_size;

        const indices = try alloc.alloc(u8, tcount);
        errdefer alloc.free(indices);
        @memcpy(indices, data[p .. p + tcount]);
        p += tcount;

        const types = try alloc.alloc(Type, h.typecnt);
        errdefer alloc.free(types);
        for (types, 0..) |*t, i| {
            const o = p + i * 6;
            t.* = .{ .utoff = bei32(data, o), .isdst = data[o + 4] != 0 };
        }

        // v2/v3 footer: "\n<TZ string>\n", immediately after the 64-bit block.
        var posix: ?PosixTz = null;
        if (time_size == 8 and end < data.len and data[end] == '\n') {
            if (std.mem.indexOfScalarPos(u8, data, end + 1, '\n')) |nl| {
                const body = data[end + 1 .. nl];
                if (body.len > 0) posix = parsePosix(body) catch null;
            }
        }

        return .{
            .alloc = alloc,
            .transitions = transitions,
            .indices = indices,
            .types = types,
            .posix = posix,
        };
    }

    pub fn offsetAt(self: Tzif, unix_secs: i64) i32 {
        if (self.types.len == 0) return 0;
        if (self.transitions.len == 0) {
            if (self.posix) |p| return p.offsetAt(unix_secs);
            return self.types[0].utoff;
        }

        // After the last explicit transition, the footer is authoritative: a
        // slim file may stop at 2007 and rely on the rule for every year after.
        if (unix_secs > self.transitions[self.transitions.len - 1]) {
            if (self.posix) |p| return p.offsetAt(unix_secs);
        }

        var lo: usize = 0;
        var hi: usize = self.transitions.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.transitions[mid] <= unix_secs) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return self.types[0].utoff;
        const idx = self.indices[lo - 1];
        if (idx >= self.types.len) return 0;
        return self.types[idx].utoff;
    }

    pub fn nextTransition(self: Tzif, after: i64) ?i64 {
        for (self.transitions) |t| if (t > after) return t;
        if (self.posix) |p| return p.nextTransition(after);
        return null;
    }
};

/// null means "UTC, no file". Absolute paths are used verbatim; relative zone
/// names are rooted at the system zoneinfo directory.
pub fn resolvePath(alloc: std.mem.Allocator, tz_env: ?[]const u8) !?[]u8 {
    var tz = tz_env orelse return try alloc.dupe(u8, "/etc/localtime");
    if (tz.len > 0 and tz[0] == ':') tz = tz[1..];
    if (tz.len == 0 or std.mem.eql(u8, tz, "UTC") or std.mem.eql(u8, tz, "Etc/UTC")) return null;
    if (tz[0] == '/') return try alloc.dupe(u8, tz);
    return try std.fs.path.join(alloc, &.{ "/usr/share/zoneinfo", tz });
}

/// Fixtures live under `src/fixtures/` so `@embedFile` stays inside the module
/// path (Zig rejects embeds that escape it).
fn loadFixture(alloc: std.mem.Allocator) ![]u8 {
    return alloc.dupe(u8, @embedFile("fixtures/America_Detroit.tzif"));
}

test "Detroit offsets from the real tzdata" {
    const bytes = try loadFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var tz = try Tzif.parse(std.testing.allocator, bytes);
    defer tz.deinit();

    // 2026-11-04T12:26:06Z — EST (UTC-5) after the Nov 1 fall-back.
    try std.testing.expectEqual(@as(i32, -18000), tz.offsetAt(1793795166));
    // 2026-01-15T12:00:00Z — EST.
    try std.testing.expectEqual(@as(i32, -18000), tz.offsetAt(1768478400));
    // 2026-07-15T12:00:00Z — EDT (UTC-4).
    try std.testing.expectEqual(@as(i32, -14400), tz.offsetAt(1784116800));

    const next = tz.nextTransition(1793795166).?;
    try std.testing.expect(next > 1793795166);
    try std.testing.expectEqual(@as(i32, -14400), tz.offsetAt(next + 1));
}

test "slim tzif uses the POSIX footer after the table ends" {
    const bytes = try std.testing.allocator.dupe(u8, @embedFile("fixtures/America_Detroit_slim.tzif"));
    defer std.testing.allocator.free(bytes);
    var tz = try Tzif.parse(std.testing.allocator, bytes);
    defer tz.deinit();

    // The slim fixture has one historical transition and a footer.
    try std.testing.expect(tz.transitions.len <= 2);
    try std.testing.expect(tz.posix != null);

    // 2026-01-15T12:00:00Z — EST.
    try std.testing.expectEqual(@as(i32, -18000), tz.offsetAt(1768478400));
    // 2026-07-15T12:00:00Z — EDT, derived from the footer.
    try std.testing.expectEqual(@as(i32, -14400), tz.offsetAt(1784116800));

    const next = tz.nextTransition(1793795166).?;
    try std.testing.expect(next > 1793795166);
    try std.testing.expectEqual(@as(i32, -14400), tz.offsetAt(next + 1));
}

test "POSIX TZ strings" {
    const est = try parsePosix("EST5EDT,M3.2.0,M11.1.0");
    try std.testing.expect(est.has_dst);
    try std.testing.expectEqual(@as(i32, -18000), est.std_offset);
    try std.testing.expectEqual(@as(i32, -14400), est.dst_offset);
    // 2026-01-15 and 2026-07-15.
    try std.testing.expectEqual(@as(i32, -18000), est.offsetAt(1768478400));
    try std.testing.expectEqual(@as(i32, -14400), est.offsetAt(1784116800));

    const utc = try parsePosix("UTC0");
    try std.testing.expect(!utc.has_dst);
    try std.testing.expectEqual(@as(i32, 0), utc.offsetAt(1784116800));

    // Southern hemisphere: DST in January, standard time in July.
    const aus = try parsePosix("AEST-10AEDT,M10.1.0,M4.1.0/3");
    try std.testing.expectEqual(@as(i32, 36000), aus.std_offset);
    try std.testing.expectEqual(@as(i32, 39600), aus.dst_offset);
    try std.testing.expectEqual(@as(i32, 39600), aus.offsetAt(1768478400)); // Jan
    try std.testing.expectEqual(@as(i32, 36000), aus.offsetAt(1784116800)); // Jul
    const n = aus.nextTransition(1768478400).?;
    try std.testing.expect(n > 1768478400);
    try std.testing.expectEqual(@as(i32, 36000), aus.offsetAt(n + 1)); // fall back

    // Jn and n forms, plus the default US rule when none is given.
    _ = try parsePosix("XXX0YYY,J60,J300");
    _ = try parsePosix("XXX0YYY,59,300");
    _ = try parsePosix("EST5EDT");
    try std.testing.expectError(error.InvalidTzif, parsePosix(""));
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST5EDT,M13.2.0,M11.1.0"));
    // Trailing junk must not be accepted as a POSIX rule; it would shadow a
    // zoneinfo lookup or hide a corrupt footer.
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST5EDT,M3.2.0,M11.1.0xyz"));
}

test "corrupt tzif returns an error, not a panic" {
    try std.testing.expectError(error.InvalidTzif, Tzif.parse(std.testing.allocator, "not a tzif"));
    try std.testing.expectError(error.InvalidTzif, Tzif.parse(std.testing.allocator, ""));
}

test "out-of-range POSIX offsets are rejected, not overflowed" {
    // `hours * 3600` used to overflow `i32` here (panic in safe builds).
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST9999999"));
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST2147483647"));
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST99999999999999999999"));
    // Above the POSIX/TZif cap of 167 hours, even though an `i32` could hold it.
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST200"));
    // Minutes and seconds have their own ranges.
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST5:60"));
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST5:00:60"));
    try std.testing.expectError(error.InvalidTzif, parsePosix("EST5EDT,M3.2.0/9999999999,M11.1.0"));

    // 167 hours is the documented maximum and must still parse.
    const max = try parsePosix("EST167");
    try std.testing.expectEqual(@as(i32, -167 * 3600), max.std_offset);
    try std.testing.expectEqual(@as(i32, -167 * 3600 + 3600), max.dst_offset);
}

test "malformed header indicator counts are rejected" {
    var h: [44]u8 = @splat(0);
    @memcpy(h[0..4], "TZif");
    h[4] = '2';
    std.mem.writeInt(u32, h[36..40], 4, .big); // typecnt

    // Huge isutcnt: out of range and not equal to typecnt.
    std.mem.writeInt(u32, h[20..24], 0xFFFF_FFFF, .big);
    try std.testing.expectError(error.InvalidTzif, Header.parse(&h, 0));

    // In range (<= 256) but neither zero nor typecnt.
    std.mem.writeInt(u32, h[20..24], 0, .big);
    std.mem.writeInt(u32, h[24..28], 2, .big); // isstdcnt = 2, typecnt = 4
    try std.testing.expectError(error.InvalidTzif, Header.parse(&h, 0));

    // 0 or typecnt is valid for both.
    std.mem.writeInt(u32, h[24..28], 4, .big);
    _ = try Header.parse(&h, 0);
    std.mem.writeInt(u32, h[24..28], 0, .big);
    std.mem.writeInt(u32, h[20..24], 4, .big);
    _ = try Header.parse(&h, 0);
}

test "a v1 header with huge indicator counts is rejected before blockLen" {
    var data: [64]u8 = @splat(0);
    @memcpy(data[0..4], "TZif");
    data[4] = '1';
    std.mem.writeInt(u32, data[20..24], 0xFFFF_FFFF, .big); // isutcnt
    std.mem.writeInt(u32, data[24..28], 0xFFFF_FFFF, .big); // isstdcnt
    std.mem.writeInt(u32, data[36..40], 1, .big); // typecnt
    try std.testing.expectError(error.InvalidTzif, Tzif.parse(std.testing.allocator, &data));
}

test "TZ resolution" {
    const a = std.testing.allocator;

    const localtime = (try resolvePath(a, null)).?;
    defer a.free(localtime);
    try std.testing.expectEqualStrings("/etc/localtime", localtime);

    try std.testing.expect((try resolvePath(a, "")) == null);
    try std.testing.expect((try resolvePath(a, "UTC")) == null);

    const detroit = (try resolvePath(a, "America/Detroit")).?;
    defer a.free(detroit);
    try std.testing.expectEqualStrings("/usr/share/zoneinfo/America/Detroit", detroit);

    const absolute = (try resolvePath(a, "/tmp/x.tz")).?;
    defer a.free(absolute);
    try std.testing.expectEqualStrings("/tmp/x.tz", absolute);
}
