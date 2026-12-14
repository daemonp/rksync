const std = @import("std");

pub const Channel = struct {
    report_id: u8,
    usage_page: u16,
    feature_bytes: u16,
};

pub const Output = struct {
    report_id: u8,
    usage_page: u16,
    bytes: u16,
};

pub const Channels = struct {
    items: [32]Channel = undefined,
    len: usize = 0,
    outputs: [16]Output = undefined,
    output_len: usize = 0,
    /// Declared bit totals behind `items` / `outputs`, kept in lockstep so a
    /// report's byte size is rounded once from the sum. Rounding per item
    /// would turn two 4-bit Feature items into two bytes instead of one.
    feature_bits: [32]u64 = @splat(0),
    output_bits: [16]u64 = @splat(0),

    pub fn slice(self: *const Channels) []const Channel {
        return self.items[0..self.len];
    }

    /// A report is one channel even when its fields span several usage pages.
    /// `usage_page` is the strongest page seen for that report id (0xFF02
    /// beats 0xFF00 beats anything else), which is what ranking needs.
    pub fn get(self: *const Channels, report_id: u8) ?Channel {
        for (self.items[0..self.len]) |c| {
            if (c.report_id == report_id) return c;
        }
        return null;
    }

    pub fn output(self: *const Channels, report_id: u8, min_bytes: u16) ?Output {
        for (self.outputs[0..self.output_len]) |o| {
            if (o.report_id == report_id and o.bytes >= min_bytes) return o;
        }
        return null;
    }

    fn pagePriority(page: u16) u8 {
        return if (page == 0xFF02) 2 else if (page == 0xFF00) 1 else 0;
    }

    fn bytesForBits(bits: u64) u16 {
        return @intCast(@min((bits +| 7) / 8, 0xFFFF));
    }

    fn upsert(self: *Channels, report_id: u8, usage_page: u16, bits: u64) void {
        for (self.items[0..self.len], 0..) |*c, k| {
            if (c.report_id == report_id) {
                self.feature_bits[k] +|= bits;
                c.feature_bytes = bytesForBits(self.feature_bits[k]);
                if (pagePriority(usage_page) > pagePriority(c.usage_page)) {
                    c.usage_page = usage_page;
                }
                return;
            }
        }
        if (self.len == self.items.len) return;
        self.feature_bits[self.len] = bits;
        self.items[self.len] = .{
            .report_id = report_id,
            .usage_page = usage_page,
            .feature_bytes = bytesForBits(bits),
        };
        self.len += 1;
    }

    fn upsertOutput(self: *Channels, report_id: u8, usage_page: u16, bits: u64) void {
        for (self.outputs[0..self.output_len], 0..) |*o, k| {
            if (o.report_id == report_id) {
                self.output_bits[k] +|= bits;
                o.bytes = bytesForBits(self.output_bits[k]);
                if (pagePriority(usage_page) > pagePriority(o.usage_page)) {
                    o.usage_page = usage_page;
                }
                return;
            }
        }
        if (self.output_len == self.outputs.len) return;
        self.output_bits[self.output_len] = bits;
        self.outputs[self.output_len] = .{
            .report_id = report_id,
            .usage_page = usage_page,
            .bytes = bytesForBits(bits),
        };
        self.output_len += 1;
    }
};

const Global = struct {
    usage_page: u16 = 0,
    report_id: u8 = 0,
    report_size: u32 = 0,
    report_count: u32 = 0,
};

/// Walks a HID report descriptor, collecting the Feature and Output channels it
/// declares. Truncated items end the walk; the result holds no pointer into
/// `data`. The parser is intentionally total: a malformed descriptor is a
/// device property, not an error the caller can act on.
pub fn parse(data: []const u8) Channels {
    var out: Channels = .{};
    var g: Global = .{};
    var stack: [16]Global = undefined;
    var depth: usize = 0;

    var i: usize = 0;
    while (i < data.len) {
        const prefix = data[i];
        i += 1;

        if (prefix == 0xFE) {
            if (i + 2 > data.len) break;
            const n: usize = data[i];
            i += 2; // data-size byte and long-item tag
            if (i + n > data.len) break;
            i += n;
            continue;
        }

        const size: usize = switch (prefix & 0x03) {
            0 => 0,
            1 => 1,
            2 => 2,
            else => 4,
        };
        const item_type = (prefix >> 2) & 0x03;
        const tag = prefix >> 4;

        if (i + size > data.len) break;

        var value: u32 = 0;
        for (0..size) |k| value |= @as(u32, data[i + k]) << @intCast(8 * k);
        i += size;

        switch (item_type) {
            1 => switch (tag) {
                0x0 => g.usage_page = @truncate(value),
                0x7 => g.report_size = value,
                0x8 => g.report_id = @truncate(value),
                0x9 => g.report_count = value,
                // Push/Pop save and restore the whole global state. Ignoring
                // them leaves the wrong page/id/size in effect after a Pop.
                0xA => {
                    if (depth < stack.len) {
                        stack[depth] = g;
                        depth += 1;
                    }
                },
                0xB => {
                    if (depth > 0) {
                        depth -= 1;
                        g = stack[depth];
                    }
                },
                else => {},
            },
            0 => if (tag == 0x0B or tag == 0x09) {
                // Track bits, not bytes: narrowing per item rounds each item
                // up separately and overstates a report made of sub-byte
                // fields. Saturing math keeps a 0xFFFF_FFFF count harmless.
                const bits = @as(u64, g.report_size) *| @as(u64, g.report_count);
                if (tag == 0x0B) {
                    out.upsert(g.report_id, g.usage_page, bits);
                } else {
                    out.upsertOutput(g.report_id, g.usage_page, bits);
                }
            },
            else => {},
        }
    }
    return out;
}

fn clockRank(c: Channel) u64 {
    // The vendor web app and Studio key on the 519-byte payload; among equally
    // sized channels, page 0xFF02 and report 9 are the strongest signals.
    const page_bonus: u64 = if (c.usage_page == 0xFF02) 1 << 40 else 0;
    const id_bonus: u64 = if (c.report_id == 9) 1 << 32 else 0;
    return page_bonus + id_bonus + c.feature_bytes;
}

/// The clock/status channel: a 519-byte feature report, and nothing else.
///
/// A 1031-byte channel is the display/GIF path, and a 64-byte channel cannot
/// hold the frame; sending `0b` there is silent corruption (or EINVAL). There
/// is deliberately no fallback: a node without this channel must not receive a
/// clock frame.
pub fn choose(ch: []const Channel) ?Channel {
    var clock: ?Channel = null;
    for (ch) |c| {
        if (c.feature_bytes != 519) continue;
        if (clock == null or clockRank(c) > clockRank(clock.?)) clock = c;
    }
    return clock;
}

/// Fixtures live under `src/fixtures/` so `@embedFile` stays inside the module
/// path (Zig rejects embeds that escape it).
fn fixture(comptime name: []const u8) []const u8 {
    return @embedFile("fixtures/" ++ name);
}

test "real S98 vendor descriptor" {
    const data = fixture("s98-vendor.bin");
    const ch = parse(data);
    try std.testing.expectEqual(@as(usize, 3), ch.len);

    const r9 = ch.get(9).?;
    try std.testing.expectEqual(@as(u16, 519), r9.feature_bytes);
    try std.testing.expectEqual(@as(u16, 0xFF02), r9.usage_page);

    const r6 = ch.get(6).?;
    try std.testing.expectEqual(@as(u16, 1031), r6.feature_bytes);

    const r5 = ch.get(5).?;
    try std.testing.expectEqual(@as(u16, 5), r5.feature_bytes);

    try std.testing.expectEqual(@as(u8, 9), choose(ch.slice()).?.report_id);
}

test "519-byte payload beats page and size" {
    // A firmware that declares report 0 on page 0xFF00 with 519 payload bytes
    // must beat a report 9 / 1031 channel on page 0xFF02: the latter is the
    // image channel and is never a valid clock target.
    const ch = [_]Channel{
        .{ .report_id = 9, .usage_page = 0xFF02, .feature_bytes = 1031 },
        .{ .report_id = 0, .usage_page = 0xFF00, .feature_bytes = 519 },
    };
    try std.testing.expectEqual(@as(u8, 0), choose(&ch).?.report_id);
}

test "a display-only channel is not a clock channel" {
    const ch = [_]Channel{
        .{ .report_id = 6, .usage_page = 0xFF00, .feature_bytes = 1031 },
        .{ .report_id = 5, .usage_page = 0xFF00, .feature_bytes = 5 },
    };
    try std.testing.expect(choose(&ch) == null);
}

test "among 519-byte channels, page 0xFF02 wins over report 9" {
    const ch = [_]Channel{
        .{ .report_id = 9, .usage_page = 0xFF00, .feature_bytes = 519 },
        .{ .report_id = 0, .usage_page = 0xFF02, .feature_bytes = 519 },
    };
    try std.testing.expectEqual(@as(u8, 0), choose(&ch).?.report_id);
}

test "choose is null when no feature channel is usable" {
    const ch = [_]Channel{
        .{ .report_id = 1, .usage_page = 0x0001, .feature_bytes = 8 },
    };
    try std.testing.expect(choose(&ch) == null);
}

test "real S98 non-vendor descriptor has no 0xFF02 channel" {
    const data = fixture("s98-novendor.bin");
    const ch = parse(data);
    try std.testing.expect(choose(ch.slice()) == null);
}

test "report id defaults to zero" {
    // Usage Page 0xFF02, Report Size 8, Report Count 8, Feature
    const data = [_]u8{ 0x06, 0x02, 0xFF, 0x75, 0x08, 0x95, 0x08, 0xB1, 0x02 };
    const ch = parse(&data);
    try std.testing.expectEqual(@as(u16, 8), ch.get(0).?.feature_bytes);
}

test "repeated feature items accumulate" {
    const data = [_]u8{
        0x06, 0x02, 0xFF, // usage page 0xFF02
        0x85, 0x09, // report id 9
        0x75, 0x08, 0x95, 0x0A, 0xB1, 0x02, // 10 bytes
        0x75, 0x08, 0x95, 0x05, 0xB1, 0x02, // +5 bytes
    };
    const ch = parse(&data);
    try std.testing.expectEqual(@as(u16, 15), ch.get(9).?.feature_bytes);
}

test "sub-byte feature items round once per report id" {
    // Two 4-bit Feature fields total 8 bits: one byte, not two. Rounding each
    // item on its own would report 2 bytes and hide the real report size.
    const data = [_]u8{
        0x06, 0x02, 0xFF, // usage page 0xFF02
        0x85, 0x09, // report id 9
        0x75, 0x04, 0x95, 0x01, 0xB1, 0x02, // 4 bits
        0x75, 0x04, 0x95, 0x01, 0xB1, 0x02, // +4 bits
    };
    const ch = parse(&data);
    try std.testing.expectEqual(@as(u16, 1), ch.get(9).?.feature_bytes);

    // 4 + 5 = 9 bits still rounds up to 2 bytes in total.
    const data9 = [_]u8{
        0x06, 0x02, 0xFF,
        0x85, 0x09,
        0x75, 0x04, 0x95, 0x01, 0xB1, 0x02, // 4 bits
        0x75, 0x05, 0x95, 0x01, 0xB1, 0x02, // +5 bits
    };
    try std.testing.expectEqual(@as(u16, 2), parse(&data9).get(9).?.feature_bytes);
}

test "sub-byte output items round once per report id" {
    const data = [_]u8{
        0x06, 0x02, 0xFF, // usage page 0xFF02
        0x85, 0x13, // report id 19
        0x75, 0x04, 0x95, 0x01, 0x91, 0x02, // 4 bits
        0x75, 0x04, 0x95, 0x01, 0x91, 0x02, // +4 bits
    };
    const ch = parse(&data);
    try std.testing.expectEqual(@as(u16, 1), ch.output(19, 1).?.bytes);
}

test "one report id sums fields across usage pages" {
    const data = [_]u8{
        0x06, 0x00, 0xFF, // usage page 0xFF00
        0x85, 0x09, // report id 9
        0x75, 0x08, 0x96, 0xF4, 0x01, 0xB1, 0x02, // 500 bytes
        0x06, 0x02, 0xFF, // usage page 0xFF02
        0x95, 0x13, 0xB1, 0x02, // +19 bytes
    };
    const ch = parse(&data);
    const c = ch.get(9).?;
    try std.testing.expectEqual(@as(u16, 519), c.feature_bytes);
    // The stronger page is the representative one for ranking.
    try std.testing.expectEqual(@as(u16, 0xFF02), c.usage_page);
    try std.testing.expectEqual(@as(u8, 9), choose(ch.slice()).?.report_id);
}

test "push and pop restore the global state" {
    const data = [_]u8{
        0x06, 0x02, 0xFF, // page 0xFF02
        0x85, 0x09, // report id 9
        0x75, 0x08, 0x95, 0x08, // 8 bytes
        0xA4, // push
        0x06, 0x01, 0x00, // page 0x0001
        0x75, 0x01, 0x95, 0x01, // 1 bit
        0xB4, // pop
        0xB1, 0x02, // feature: should be page 0xFF02, id 9, 8 bytes
    };
    const ch = parse(&data);
    const c = ch.get(9).?;
    try std.testing.expectEqual(@as(u16, 8), c.feature_bytes);
    try std.testing.expectEqual(@as(u16, 0xFF02), c.usage_page);
}

test "long items are skipped" {
    const data = [_]u8{ 0xFE, 0x02, 0x00, 0xAA, 0xBB, 0x06, 0x02, 0xFF, 0x75, 0x08, 0x95, 0x08, 0xB1, 0x02 };
    const ch = parse(&data);
    try std.testing.expectEqual(@as(u16, 8), ch.get(0).?.feature_bytes);
}

test "truncated tail is tolerated" {
    const data = [_]u8{ 0x06, 0x02, 0xFF, 0x75, 0x08, 0x95, 0x08, 0xB1 };
    const ch = parse(&data);
    try std.testing.expectEqual(@as(usize, 0), ch.len);
}

test "zero report size yields zero bytes" {
    const data = [_]u8{ 0x06, 0x02, 0xFF, 0x75, 0x00, 0x95, 0x08, 0xB1, 0x02 };
    const ch = parse(&data);
    try std.testing.expectEqual(@as(u16, 0), ch.get(0).?.feature_bytes);
}

test "output report 19 is parsed separately from feature reports" {
    const data = [_]u8{
        0x06, 0x02, 0xFF, // usage page 0xFF02
        0x85, 0x13, // report id 19
        0x75, 0x08, 0x95, 0x13, 0x91, 0x02, // 19-byte Output
        0x85, 0x09, 0x75, 0x08, 0x95, 0x08, 0xB1, 0x02, // 8-byte Feature
    };
    const ch = parse(&data);
    const out = ch.output(19, 19).?;
    try std.testing.expectEqual(@as(u16, 0xFF02), out.usage_page);
    try std.testing.expectEqual(@as(u16, 19), out.bytes);
    try std.testing.expect(ch.get(9).?.feature_bytes == 8);
    try std.testing.expect(ch.output(19, 20) == null);
}

test "the wired S98 descriptor has no report-19 output channel" {
    const ch = parse(fixture("s98-vendor.bin"));
    try std.testing.expect(ch.output(19, 19) == null);
}
