const std = @import("std");

pub fn isHidrawName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "hidraw")) return false;
    const rest = name["hidraw".len..];
    if (rest.len == 0) return false;
    for (rest) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// Trailing debounce in milliseconds.
pub const Debounce = struct {
    window_ms: i64 = 250,
    deadline_ms: ?i64 = null,

    pub fn note(self: *Debounce, now_ms: i64) void {
        self.deadline_ms = now_ms + self.window_ms;
    }

    pub fn due(self: *Debounce, now_ms: i64) bool {
        const d = self.deadline_ms orelse return false;
        if (now_ms < d) return false;
        self.deadline_ms = null;
        return true;
    }

    pub fn timeoutMs(self: *Debounce, now_ms: i64) ?u32 {
        const d = self.deadline_ms orelse return null;
        return @intCast(@max(d - now_ms, 0));
    }

    pub fn clear(self: *Debounce) void {
        self.deadline_ms = null;
    }
};

/// Minimum of the candidate deadlines in milliseconds. `-1` means the candidate
/// is absent; an overdue candidate (any other negative value) clamps to zero.
/// Returns `-1` when every candidate is absent.
pub fn nextWakeMs(tick_ms: i64, dst_ms: i64, debounce_ms: i64, retry_ms: i64) i64 {
    var best: i64 = -1;
    for ([_]i64{ tick_ms, dst_ms, debounce_ms, retry_ms }) |c| {
        if (c == -1) continue;
        if (best == -1 or c < best) best = c;
    }
    if (best == -1) return -1;
    return @max(best, 0);
}

pub const Timer = struct {
    fd: std.posix.fd_t,

    pub fn init() !Timer {
        const rc = std.os.linux.timerfd_create(.REALTIME, .{ .CLOEXEC = true, .NONBLOCK = true });
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return .{ .fd = @intCast(rc) },
            else => return error.TimerfdFailed,
        }
    }

    pub fn arm(self: Timer, deadline_secs: i64) !void {
        var spec: std.os.linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = @intCast(@max(deadline_secs, 0)), .nsec = 0 },
        };
        // CANCEL_ON_SET makes NTP steps, `date -s` and short suspends wake
        // poll() immediately: read() reports ECANCELED, swallowed by `drain`.
        const rc = std.os.linux.timerfd_settime(self.fd, .{ .ABSTIME = true, .CANCEL_ON_SET = true }, &spec, null);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            else => return error.TimerfdFailed,
        }
    }

    pub fn drain(self: Timer) void {
        var b: [8]u8 = undefined;
        _ = std.posix.read(self.fd, &b) catch {};
    }

    pub fn deinit(self: Timer) void {
        _ = std.os.linux.close(self.fd);
    }
};

pub const Event = struct { wd: i32, mask: u32, name: []const u8 };

pub const DrainResult = struct {
    events: []Event,
    /// The kernel queue overflowed (`IN_Q_OVERFLOW`), so events were lost.
    overflow: bool = false,
};

const builtin = @import("builtin");
const native_endian = builtin.cpu.arch.endian();

/// Actions that replace or rewrite a file. `ATTRIB` covers a symlink retarget;
/// `MOVED_TO` covers the atomic rename used by `timedatectl` and by editors
/// replacing `/etc/localtime`.
pub const watch_mask = std.os.linux.IN.CREATE | std.os.linux.IN.DELETE |
    std.os.linux.IN.MOVED_TO | std.os.linux.IN.MOVED_FROM | std.os.linux.IN.ATTRIB;

/// `/etc` also needs `CLOSE_WRITE` for a non-atomic `cp` overwrite of
/// `/etc/localtime`. `/dev` must not use this mask: rksync's own writes to
/// `/dev/hidraw*` would self-trigger the hotplug debounce.
pub const etc_watch_mask = watch_mask | std.os.linux.IN.CLOSE_WRITE;

pub const Inotify = struct {
    fd: std.posix.fd_t,

    pub fn init() !Inotify {
        const rc = std.os.linux.inotify_init1(std.os.linux.IN.CLOEXEC | std.os.linux.IN.NONBLOCK);
        const fd: std.posix.fd_t = switch (std.os.linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            else => return error.InotifyFailed,
        };
        return .{ .fd = fd };
    }

    /// Adds a watch and returns its descriptor; callers dispatch events by
    /// comparing `Event.wd` against the descriptors they asked for.
    pub fn addWatchWithMask(self: Inotify, path: [:0]const u8, mask: u32) !i32 {
        const wd = std.os.linux.inotify_add_watch(self.fd, path, mask);
        switch (std.os.linux.errno(wd)) {
            .SUCCESS => return @intCast(wd),
            .ACCES => return error.PermissionDenied,
            else => return error.InotifyFailed,
        }
    }

    pub fn addWatch(self: Inotify, path: [:0]const u8) !i32 {
        return self.addWatchWithMask(path, watch_mask);
    }

    /// Drains queued events into `out`. The kernel is the producer and will
    /// not split an event across reads; a 4 KiB read can hold ~128 events, so
    /// callers should pass at least that many slots. Names point into `buf`.
    ///
    /// Each read fills the *unwritten tail* of `buf`, because `Event.name` is
    /// a slice into it: reading into `buf[0..]` again would overwrite the names
    /// returned by the previous read. When `buf` is full the remaining events
    /// stay queued; the inotify fd is level-triggered, so the next poll wakes
    /// up again.
    pub fn drain(self: Inotify, buf: []u8, out: []Event) DrainResult {
        return drainFrom(FdReader{ .fd = self.fd }, buf, out);
    }

    pub fn deinit(self: Inotify) void {
        _ = std.os.linux.close(self.fd);
    }
};

const FdReader = struct {
    fd: std.posix.fd_t,

    fn read(self: FdReader, buf: []u8) !usize {
        if (buf.len == 0) return 0;
        while (true) {
            const rc = std.os.linux.read(self.fd, buf.ptr, buf.len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return rc,
                .INTR => continue,
                // Queue drained, or the remaining buffer tail is smaller than
                // the next queued inotify_event (up to 272 bytes). `posix.read`
                // maps EINVAL to `unreachable`; return nothing and let the
                // level-triggered fd wake the next poll instead.
                .AGAIN, .INVAL => return 0,
                else => return error.InotifyReadFailed,
            }
        }
    }
};

/// The read loop behind `Inotify.drain`. Split out (and generic over the
/// reader) so the multi-read name-preservation behaviour is testable without
/// a kernel queue.
fn drainFrom(reader: anytype, buf: []u8, out: []Event) DrainResult {
    var count: usize = 0;
    var used: usize = 0;
    var overflow = false;
    while (count < out.len and used < buf.len) {
        const n = reader.read(buf[used..]) catch break;
        if (n == 0) break;
        const parsed = parseEvents(buf[used .. used + n], out[count..], &overflow);
        used += n;
        count += parsed;
        if (parsed == 0) break;
    }
    return .{ .events = out[0..count], .overflow = overflow };
}

/// Parses `n` bytes of inotify data. Returns the number of events written to
/// `out`; sets `overflow` when the kernel reported a dropped-event condition.
pub fn parseEvents(data: []const u8, out: []Event, overflow: *bool) usize {
    var count: usize = 0;
    var off: usize = 0;
    while (off + 16 <= data.len and count < out.len) {
        const wd = std.mem.readInt(i32, data[off..][0..4], native_endian);
        const mask = std.mem.readInt(u32, data[off + 4 ..][0..4], native_endian);
        const len = std.mem.readInt(u32, data[off + 12 ..][0..4], native_endian);
        const start = off + 16;
        if (start + len > data.len) break;
        if ((mask & std.os.linux.IN.Q_OVERFLOW) != 0) {
            overflow.* = true;
            off = start + len;
            continue;
        }
        const name = std.mem.sliceTo(data[start .. start + len], 0);
        out[count] = .{ .wd = wd, .mask = mask, .name = name };
        count += 1;
        off = start + len;
    }
    return count;
}

test "hidraw name matching" {
    try std.testing.expect(isHidrawName("hidraw0"));
    try std.testing.expect(isHidrawName("hidraw12"));
    try std.testing.expect(!isHidrawName("hidraw"));
    try std.testing.expect(!isHidrawName("hidrawx"));
    try std.testing.expect(!isHidrawName("snd/hidraw3"));
    try std.testing.expect(!isHidrawName(""));
}

test "debounce fires exactly once per burst" {
    var d: Debounce = .{};
    try std.testing.expect(!d.due(1000));
    try std.testing.expect(d.timeoutMs(1000) == null);

    d.note(1000);
    try std.testing.expectEqual(@as(?u32, 250), d.timeoutMs(1000));
    try std.testing.expect(!d.due(1200));
    d.note(1200); // trailing: pushes the deadline out
    try std.testing.expectEqual(@as(?u32, 250), d.timeoutMs(1200));
    try std.testing.expect(!d.due(1400));
    try std.testing.expect(d.due(1450));
    try std.testing.expect(!d.due(1450)); // consumed
    try std.testing.expect(d.timeoutMs(1450) == null);
}

test "next wake picks the minimum and never goes negative" {
    // Absent candidates are -1; 0 means "due now".
    try std.testing.expectEqual(@as(i64, 100), nextWakeMs(100, -1, -1, -1));
    try std.testing.expectEqual(@as(i64, 50), nextWakeMs(300, 50, -1, -1));
    try std.testing.expectEqual(@as(i64, 10), nextWakeMs(300, 200, 10, -1));
    try std.testing.expectEqual(@as(i64, 0), nextWakeMs(-5, -1, -1, -1));
    try std.testing.expectEqual(@as(i64, 0), nextWakeMs(300, 200, 0, -1));
    // A pending subscriber retry must not wait for the 300 s tick.
    try std.testing.expectEqual(@as(i64, 10_000), nextWakeMs(300_000, -1, -1, 10_000));
}

test "inotify parsing keeps every event in a full buffer" {
    var data: [128]u8 = @splat(0);
    var off: usize = 0;
    for ([_][]const u8{ "hidraw2", "hidraw4", "localtime" }) |name| {
        std.mem.writeInt(i32, data[off..][0..4], 1, native_endian);
        std.mem.writeInt(u32, data[off + 4 ..][0..4], std.os.linux.IN.CREATE, native_endian);
        std.mem.writeInt(u32, data[off + 12 ..][0..4], @intCast(name.len + 1), native_endian);
        @memcpy(data[off + 16 .. off + 16 + name.len], name);
        off += 16 + name.len + 1;
    }

    var out: [8]Event = undefined;
    var overflow = false;
    const n = parseEvents(data[0..off], &out, &overflow);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expect(!overflow);
    try std.testing.expectEqualStrings("hidraw4", out[1].name);
    try std.testing.expectEqualStrings("localtime", out[2].name);
}

test "inotify overflow is reported, not turned into a fake event" {
    var data: [16]u8 = @splat(0);
    std.mem.writeInt(i32, data[0..4], -1, native_endian);
    std.mem.writeInt(u32, data[4..8], std.os.linux.IN.Q_OVERFLOW, native_endian);

    var out: [4]Event = undefined;
    var overflow = false;
    const n = parseEvents(&data, &out, &overflow);
    try std.testing.expectEqual(@as(usize, 0), n);
    try std.testing.expect(overflow);
}

/// Yields one prepared chunk per `read`, standing in for the kernel handing
/// back one whole event per syscall.
const ChunkReader = struct {
    chunks: []const []const u8,
    index: usize = 0,
    /// When set, reads at or after this index fail as EINVAL does.
    error_after: ?usize = null,

    fn read(self: *ChunkReader, buf: []u8) !usize {
        if (self.error_after) |limit| if (self.index >= limit) return error.BufferTooSmall;
        if (self.index >= self.chunks.len) return 0;
        const chunk = self.chunks[self.index];
        std.debug.assert(chunk.len <= buf.len);
        @memcpy(buf[0..chunk.len], chunk);
        self.index += 1;
        return chunk.len;
    }
};

fn writeEvent(data: []u8, off: usize, name: []const u8) usize {
    std.mem.writeInt(i32, data[off..][0..4], 1, native_endian);
    std.mem.writeInt(u32, data[off + 4 ..][0..4], std.os.linux.IN.CREATE, native_endian);
    std.mem.writeInt(u32, data[off + 12 ..][0..4], @intCast(name.len + 1), native_endian);
    @memcpy(data[off + 16 .. off + 16 + name.len], name);
    return off + 16 + name.len + 1;
}

test "inotify drain keeps names valid across multiple reads" {
    // Two events arrive in two separate reads. The second read must land after
    // the first event in `buf`, or event 0's name (a slice into `buf`) would be
    // overwritten by event 1's header bytes.
    var data: [128]u8 = @splat(0);
    const first_end = writeEvent(&data, 0, "hidraw2");
    const total = writeEvent(&data, first_end, "hidraw4");

    const chunks = [_][]const u8{ data[0..first_end], data[first_end..total] };
    var reader: ChunkReader = .{ .chunks = &chunks };

    var buf: [128]u8 = undefined;
    var out: [4]Event = undefined;
    const drained = drainFrom(&reader, &buf, &out);

    try std.testing.expectEqual(@as(usize, 2), drained.events.len);
    try std.testing.expect(!drained.overflow);
    try std.testing.expectEqualStrings("hidraw2", drained.events[0].name);
    try std.testing.expectEqualStrings("hidraw4", drained.events[1].name);
    // Both names must live at distinct offsets in `buf`.
    try std.testing.expect(@intFromPtr(drained.events[0].name.ptr) < @intFromPtr(drained.events[1].name.ptr));
}

test "inotify drain stops when the buffer is full" {
    var data: [128]u8 = @splat(0);
    const first_end = writeEvent(&data, 0, "hidraw2");
    const total = writeEvent(&data, first_end, "localtime");

    // Only enough room for the first event: the second read gets an empty
    // slice, so the event stays queued for the next (level-triggered) poll.
    const chunks = [_][]const u8{ data[0..first_end], data[first_end..total] };
    var reader: ChunkReader = .{ .chunks = &chunks };

    var buf: [128]u8 = undefined;
    var out: [4]Event = undefined;
    const drained = drainFrom(&reader, buf[0..first_end], &out);

    try std.testing.expectEqual(@as(usize, 1), drained.events.len);
    try std.testing.expectEqualStrings("hidraw2", drained.events[0].name);
}

test "inotify drain keeps parsed events when a later read fails with EINVAL" {
    var data: [128]u8 = @splat(0);
    const first_end = writeEvent(&data, 0, "hidraw2");
    const total = writeEvent(&data, first_end, "localtime");

    // The first read yields one event; the remaining buffer is too small for
    // the next one, so the kernel returns EINVAL instead of consuming it.
    const chunks = [_][]const u8{ data[0..first_end], data[first_end..total] };
    var reader: ChunkReader = .{ .chunks = &chunks, .error_after = 1 };

    var buf: [128]u8 = undefined;
    var out: [4]Event = undefined;
    const drained = drainFrom(&reader, &buf, &out);

    try std.testing.expectEqual(@as(usize, 1), drained.events.len);
    try std.testing.expect(!drained.overflow);
    try std.testing.expectEqualStrings("hidraw2", drained.events[0].name);
}

test "real inotify drain handles kernel EINVAL on a short buffer tail" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const alloc = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(std.testing.io, alloc);
    defer alloc.free(cwd);
    const dir_path = try std.fs.path.joinZ(alloc, &.{ cwd, ".zig-cache/tmp", &tmp.sub_path });
    defer alloc.free(dir_path);

    const ino = try Inotify.init();
    defer ino.deinit();
    const wd = try ino.addWatchWithMask(dir_path, std.os.linux.IN.CREATE);

    // Create two files so two 32-byte inotify events are queued (16-byte header
    // + 16-byte padded name). A 40-byte buffer fits the first event and leaves
    // an 8-byte tail, causing the kernel to return EINVAL on the second read.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b", .data = "" });

    var small_buf: [40]u8 = undefined;
    var out1: [4]Event = undefined;
    const first = ino.drain(&small_buf, &out1);
    try std.testing.expectEqual(@as(usize, 1), first.events.len);
    try std.testing.expect(!first.overflow);
    try std.testing.expectEqual(wd, first.events[0].wd);
    try std.testing.expectEqualStrings("a", first.events[0].name);

    // The second event stayed queued and arrives on the next drain.
    var big_buf: [128]u8 = undefined;
    var out2: [4]Event = undefined;
    const second = ino.drain(&big_buf, &out2);
    try std.testing.expectEqual(@as(usize, 1), second.events.len);
    try std.testing.expect(!second.overflow);
    try std.testing.expectEqual(wd, second.events[0].wd);
    try std.testing.expectEqualStrings("b", second.events[0].name);
}

test "etc watch mask catches close-write; dev mask does not" {
    try std.testing.expect((etc_watch_mask & std.os.linux.IN.CLOSE_WRITE) != 0);
    try std.testing.expect((watch_mask & std.os.linux.IN.CLOSE_WRITE) == 0);
    try std.testing.expect((etc_watch_mask & watch_mask) == watch_mask);
}
