//! Default-sink volume reading.
//!
//! `read` reports the sink volume as an integer percent, or `null` when no
//! tool could tell us. `null` deliberately does NOT mean zero: the caller
//! reuses its last known value or refuses to write. The 11-byte clock-only
//! form is not a safe fallback; it resets the LCD's volume to 0.

const std = @import("std");
const util = @import("util.zig");

fn clampPercent(v: f64) ?u8 {
    if (!std.math.isFinite(v)) return null;
    const r = @round(v);
    if (r <= 0) return 0;
    if (r >= 100) return 100;
    return @intFromFloat(r);
}

/// Parses `wpctl get-volume`, e.g. `Volume: 0.46 [MUTED]`.
pub fn parseWpctl(s: []const u8) ?u8 {
    const marker = "Volume:";
    const start = std.mem.indexOf(u8, s, marker) orelse return null;
    const after = std.mem.trimStart(u8, s[start + marker.len ..], " \t\r\n");
    const end = std.mem.indexOfAny(u8, after, " \t\r\n[") orelse after.len;
    const v = std.fmt.parseFloat(f64, after[0..end]) catch return null;
    return clampPercent(v * 100.0);
}

/// Parses `pactl get-sink-volume` and returns the loudest channel, clamped
/// to 100. Every `NN%` token after `Volume:` is considered.
pub fn parsePactl(s: []const u8) ?u8 {
    const marker = "Volume:";
    const start = std.mem.indexOf(u8, s, marker) orelse return null;
    var best: ?u8 = null;
    var i = start;
    while (std.mem.indexOfScalarPos(u8, s, i, '%')) |pct| {
        var j = pct;
        while (j > start and (s[j - 1] == ' ' or s[j - 1] == '\t')) j -= 1;
        const end = j;
        while (j > start and s[j - 1] >= '0' and s[j - 1] <= '9') j -= 1;
        if (j != end) {
            // PulseAudio can report channels above 100% (and above 255%).
            // Parse wide and clamp; `u8` would silently drop those channels.
            if (std.fmt.parseInt(u32, s[j..end], 10)) |n| {
                const clamped: u8 = @intCast(@min(n, 100));
                if (best == null or clamped > best.?) best = clamped;
            } else |_| {}
        }
        i = pct + 1;
    }
    return best;
}

/// Tries wpctl (PipeWire) then pactl (PulseAudio). Never errors; `null` means
/// "unknown", so the caller reuses its last known value or skips the push.
pub fn read(ctx: *util.Ctx) ?u8 {
    var env = util.cLocaleEnv(ctx, ctx.alloc) catch null;
    defer if (env) |*m| m.deinit();
    const env_ptr: ?*const std.process.Environ.Map = if (env) |*m| m else null;

    if (util.runCaptureEnv(ctx, &.{ "wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@" }, env_ptr)) |r| {
        defer ctx.alloc.free(r.stdout);
        defer ctx.alloc.free(r.stderr);
        if (r.term.success()) {
            if (parseWpctl(r.stdout)) |v| return v;
        }
    } else |_| {}

    if (util.runCaptureEnv(ctx, &.{ "pactl", "get-sink-volume", "@DEFAULT_SINK@" }, env_ptr)) |r| {
        defer ctx.alloc.free(r.stdout);
        defer ctx.alloc.free(r.stderr);
        if (r.term.success()) {
            if (parsePactl(r.stdout)) |v| return v;
        }
    } else |_| {}

    ctx.debug("could not read default sink volume; caller will reuse or skip", .{}) catch {};
    return null;
}

test "wpctl formats" {
    try std.testing.expectEqual(@as(?u8, 46), parseWpctl("Volume: 0.46\n"));
    try std.testing.expectEqual(@as(?u8, 46), parseWpctl("Volume: 0.46 [MUTED]\n"));
    try std.testing.expectEqual(@as(?u8, 46), parseWpctl("Volume: 0.46\t[MUTED]\n"));
    try std.testing.expectEqual(@as(?u8, 46), parseWpctl("Volume: 0.46\nextra line\n"));
    try std.testing.expectEqual(@as(?u8, 100), parseWpctl("Volume: 1.00\n"));
    try std.testing.expectEqual(@as(?u8, 100), parseWpctl("Volume: 1.37\n"));
    try std.testing.expectEqual(@as(?u8, 0), parseWpctl("Volume: 0.00\n"));
    try std.testing.expect(parseWpctl("nonsense") == null);
    try std.testing.expect(parseWpctl("Volume: nan") == null);
}

test "wpctl rejects infinity" {
    try std.testing.expect(parseWpctl("Volume: inf") == null);
}

test "pactl takes the loudest channel" {
    try std.testing.expectEqual(@as(?u8, 100), parsePactl("Volume: front-left: 27525 /  42% / -22.00 dB,   front-right: 65536 / 100% / 0.00 dB\n"));
    try std.testing.expectEqual(@as(?u8, 42), parsePactl("Volume: front-left: 27525 /  42% / -22.00 dB\n"));
    try std.testing.expect(parsePactl("Volume: front-left: 0 /  / 0 dB") == null);
}

test "pactl clamps above 100 and ignores missing marker" {
    try std.testing.expectEqual(@as(?u8, 100), parsePactl("Volume: mono: 65536 / 153%\n"));
    // A channel above u8 range must not be dropped: 300% is louder than 42%.
    try std.testing.expectEqual(@as(?u8, 100), parsePactl("Volume: front-left: 1 / 42% / -22 dB, front-right: 1 / 300% / 0 dB\n"));
    try std.testing.expectEqual(@as(?u8, 100), parsePactl("Volume: mono: 1 / 300%\n"));
    try std.testing.expect(parsePactl("nothing here") == null);
}
