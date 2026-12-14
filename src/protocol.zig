//! SetScreenParam command encoding, HID transfer buffers, and hex dump output.
//!
//! The device expects a vendor-defined report whose bytes are laid out as:
//!
//!   0        report id (9 for the vendor interface, 0 for --legacy)
//!   1        command (0x0B = CMD_SET_SCREEN_PARAM)
//!   2..5     request / profile selector (00 00 01 00)
//!   6..7     payload length, little endian (byte 6 low, byte 7 high)
//!   8..      payload
//!   rest     zero padding up to TRANSFER_SMALL (520 bytes)
//!
//! The full payload carries the status bytes (volume) as well. The 11-byte
//! clock-only form is test-only: hardware showed that it resets the LCD's
//! displayed volume to 0, so it is never used as an "unknown volume" fallback.

const std = @import("std");

pub const CMD_SET_SCREEN_PARAM: u8 = 0x0B;
pub const PAYLOAD_LEN: usize = 14;
pub const CLOCK_PAYLOAD_LEN: usize = 11;
pub const REPORT_ID_VENDOR: u8 = 9;
pub const REPORT_ID_LEGACY: u8 = 0;
pub const TRANSFER_SMALL: usize = 520;

// 2.4 GHz dongle transport (CDev3632::AccessData in the native driver).
// A 20-byte output report (including the report ID) carries one 14-byte chunk:
//   [0x13][cmd][pkgCount][pkgIndex][(flags<<4)|len][14 bytes…][sum]
// The descriptor declares report 19 with a 19-byte payload (the ID is separate),
// and the device acknowledges with a report whose byte 1 echoes the command.
pub const DONGLE_REPORT_ID: u8 = 0x13;
pub const DONGLE_PAYLOAD_LEN: u16 = 19;
pub const DONGLE_CHUNK: usize = 14;
pub const DONGLE_PACKET_LEN: usize = 20;
pub const DONGLE_MAX_PACKETS: usize = 40;

/// Where the payload starts inside a transfer buffer.
pub const PAYLOAD_OFFSET: usize = 8;

pub const SysParam = struct {
    volume: u8,
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    weekday: u8,
};

/// Encodes the 14-byte status+clock payload. Bytes 1..2 are reserved and the
/// trailing three bytes are reserved for values the device ignores.
pub fn encodePayload(p: SysParam) [PAYLOAD_LEN]u8 {
    return .{
        p.volume,
        0,
        0,
        @truncate(p.year),
        @truncate(p.year >> 8),
        p.month,
        p.day,
        p.hour,
        p.minute,
        p.second,
        p.weekday,
        0,
        0,
        0,
    };
}

pub const Buffer = struct {
    bytes: [TRANSFER_SMALL]u8 = @splat(0),
    len: usize,

    /// The populated part of the buffer.
    pub fn slice(self: *const Buffer) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn frame(report_id: u8, transfer_len: usize, payload: []const u8) Buffer {
    // Only the 520-byte transfer is supported. The 1032-byte form belongs to
    // the image channel and is never a valid clock target.
    std.debug.assert(transfer_len == TRANSFER_SMALL);
    std.debug.assert(payload.len == CLOCK_PAYLOAD_LEN or payload.len == PAYLOAD_LEN);
    std.debug.assert(PAYLOAD_OFFSET + payload.len <= TRANSFER_SMALL);

    var b: Buffer = .{ .len = transfer_len };
    b.bytes[0] = report_id;
    b.bytes[1] = CMD_SET_SCREEN_PARAM;
    b.bytes[2] = 0x00; // flags / request
    b.bytes[3] = 0x00; // profile slot: 0 for clock/status
    b.bytes[4] = 0x01;
    b.bytes[5] = 0x00;
    b.bytes[6] = @intCast(payload.len);
    b.bytes[7] = 0x00;
    @memcpy(b.bytes[PAYLOAD_OFFSET .. PAYLOAD_OFFSET + payload.len], payload);
    return b;
}

/// Full status+clock form, 14-byte payload.
pub fn build(report_id: u8, transfer_len: usize, p: SysParam) Buffer {
    const payload = encodePayload(p);
    return frame(report_id, transfer_len, &payload);
}

/// The 11-byte clock-only payload. Test-only: it resets the LCD's displayed
/// volume to 0 on the S98 (verified on hardware); never use it as a fallback.
pub fn clockOnlyPayload(p: SysParam) [CLOCK_PAYLOAD_LEN]u8 {
    const full = encodePayload(p);
    return .{
        0,       0,        0,
        full[3], full[4],  full[5],
        full[6], full[7],  full[8],
        full[9], full[10],
    };
}

/// Clock-only form: omits the three status bytes. Test-only: it zeroes the
/// LCD's displayed volume (hardware-verified); normal runs always send 14 bytes.
pub fn buildClockOnly(report_id: u8, transfer_len: usize, p: SysParam) Buffer {
    const clock = clockOnlyPayload(p);
    return frame(report_id, transfer_len, &clock);
}

/// Chunks a payload into report-19 output packets for the 2.4 GHz dongle.
/// Returns the number of bytes written to `out` (a whole number of 20-byte
/// packets), or `null` when the payload is empty or too large.
pub fn buildDongle(cmd: u8, payload: []const u8, out: *[DONGLE_PACKET_LEN * DONGLE_MAX_PACKETS]u8) ?[]const u8 {
    if (payload.len == 0 or payload.len > DONGLE_CHUNK * DONGLE_MAX_PACKETS) return null;
    const count = (payload.len + DONGLE_CHUNK - 1) / DONGLE_CHUNK;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const start: usize = i * DONGLE_CHUNK;
        const n: usize = @min(DONGLE_CHUNK, payload.len - start);
        const pkt = out[i * DONGLE_PACKET_LEN ..][0..DONGLE_PACKET_LEN];
        @memset(pkt, 0);
        pkt[0] = DONGLE_REPORT_ID;
        pkt[1] = cmd;
        pkt[2] = @intCast(count);
        pkt[3] = @intCast(i);
        pkt[4] = @intCast(n); // flags nibble is zero for SetScreenParam
        const data_end: usize = 5 + n;
        @memcpy(pkt[5..data_end], payload[start .. start + n]);
        var sum: u8 = 0;
        for (pkt[0 .. DONGLE_PACKET_LEN - 1]) |b| sum +%= b;
        pkt[DONGLE_PACKET_LEN - 1] = sum;
    }
    return out[0 .. count * DONGLE_PACKET_LEN];
}

/// Writes a classic 16-bytes-per-line hex dump: offset, hex bytes, then the
/// printable ASCII rendering with non-printables shown as `.`.
pub fn writeHexDump(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    var off: usize = 0;
    while (off < bytes.len) : (off += 16) {
        const end = @min(off + 16, bytes.len);
        try w.print("{x:0>4}  ", .{off});
        for (0..16) |k| {
            if (off + k < end) {
                try w.print("{x:0>2} ", .{bytes[off + k]});
            } else {
                try w.writeAll("   ");
            }
        }
        try w.writeAll(" |");
        for (bytes[off..end]) |c| {
            try w.writeByte(if (c >= 0x20 and c < 0x7f) c else '.');
        }
        try w.writeAll("|\n");
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const sample: SysParam = .{
    .volume = 46,
    .year = 2026,
    .month = 11,
    .day = 4,
    .hour = 8,
    .minute = 26,
    .second = 6,
    .weekday = 3,
};

test "payload is exactly 14 bytes and correct" {
    const p = encodePayload(sample);
    try std.testing.expectEqualSlices(u8, &.{
        46, 0, 0, 0xEA, 0x07, 11, 4, 8, 26, 6, 3, 0, 0, 0,
    }, &p);
}

test "520-byte buffer" {
    const b = build(9, 520, sample);
    try std.testing.expectEqual(@as(usize, 520), b.len);
    try std.testing.expectEqualSlices(u8, &.{
        0x09, 0x0B, 0x00, 0x00, 0x01, 0x00, 0x0E, 0x00,
        46,   0,    0,    0xEA, 0x07, 11,   4,    8,
        26,   6,    3,    0,    0,    0,
    }, b.bytes[0..22]);
    for (b.bytes[22..b.len]) |x| try std.testing.expectEqual(@as(u8, 0), x);
}

test "legacy uses report id zero" {
    const b = build(0, 520, sample);
    try std.testing.expectEqual(@as(u8, 0), b.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x0B), b.bytes[1]);
}

test "clock-only form has an 11-byte payload and no volume" {
    const b = buildClockOnly(9, 520, sample);
    try std.testing.expectEqual(@as(usize, 520), b.len);
    try std.testing.expectEqual(@as(u8, 0x0B), b.bytes[6]);
    try std.testing.expectEqualSlices(u8, &.{
        0x09, 0x0B, 0x00, 0x00, 0x01, 0x00, 0x0B, 0x00,
        0,    0,    0,    0xEA, 0x07, 11,   4,    8,
        26,   6,    3,
    }, b.bytes[0..19]);
    for (b.bytes[19..b.len]) |x| try std.testing.expectEqual(@as(u8, 0), x);
}

test "dongle packet for SetScreenParam" {
    const payload = encodePayload(sample);
    var out: [DONGLE_PACKET_LEN * DONGLE_MAX_PACKETS]u8 = undefined;
    const bytes = buildDongle(CMD_SET_SCREEN_PARAM, &payload, &out).?;
    try std.testing.expectEqual(@as(usize, 20), bytes.len);
    try std.testing.expectEqualSlices(u8, &.{
        0x13, 0x0B, 0x01, 0x00, 0x0E,
        46,   0,    0,    0xEA, 0x07,
        11,   4,    8,    26,   6,
        3,    0,    0,    0,    0x86,
    }, bytes);
}

test "dongle packet chunks a longer payload and sums every byte" {
    var out: [DONGLE_PACKET_LEN * DONGLE_MAX_PACKETS]u8 = undefined;
    var payload: [20]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @intCast(i);

    const bytes = buildDongle(0x0C, &payload, &out).?;
    try std.testing.expectEqual(@as(usize, 40), bytes.len);
    // First packet: count 2, index 0, length 14.
    try std.testing.expectEqualSlices(u8, &.{ 0x13, 0x0C, 0x02, 0x00, 0x0E }, bytes[0..5]);
    // Second packet: index 1, length 6, then the tail, zero padded.
    try std.testing.expectEqualSlices(u8, &.{ 0x13, 0x0C, 0x02, 0x01, 0x06 }, bytes[20..25]);
    try std.testing.expectEqualSlices(u8, payload[14..20], bytes[25..31]);

    var sum: u8 = 0;
    for (bytes[0..19]) |b| sum +%= b;
    try std.testing.expectEqual(sum, bytes[19]);
}

test "dongle builder rejects empty and oversized payloads" {
    var out: [DONGLE_PACKET_LEN * DONGLE_MAX_PACKETS]u8 = undefined;
    try std.testing.expect(buildDongle(0x0B, &.{}, &out) == null);
    var big: [DONGLE_CHUNK * DONGLE_MAX_PACKETS + 1]u8 = @splat(0);
    try std.testing.expect(buildDongle(0x0B, &big, &out) == null);
}

test "hex dump layout" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHexDump(&w, &.{ 0x09, 0x0B, 0x41, 0x7F });
    const s = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, s, "0000  09 0b 41 7f"));
    try std.testing.expect(std.mem.endsWith(u8, s, "|..A.|\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "\n"));
}

test "hex dump spans multiple lines with offsets" {
    var bytes: [18]u8 = undefined;
    for (&bytes, 0..) |*x, i| x.* = @intCast(i);
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHexDump(&w, &bytes);
    const s = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, s, "0000  00 01 02"));
    try std.testing.expect(std.mem.indexOf(u8, s, "0010  10 11") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "\n"));
}

test "empty buffer produces no output" {
    var buf: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHexDump(&w, &.{});
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
}
