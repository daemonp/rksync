const std = @import("std");

pub const AppError = error{ Usage, PermissionDenied, GeneralFailure, NoDevice, NoClockChannel, UnknownPid, DongleUnsupported, VolumeUnknown, Reported, ChildFailed };

pub const Ctx = struct {
    io: std.Io,
    /// Scratch allocator for the current command or daemon attempt. The daemon
    /// replaces this with a resettable per-attempt arena; everything allocated
    /// here must not outlive the command/attempt.
    alloc: std.mem.Allocator,
    /// Long-lived allocator, used to create the per-attempt arena. Commands
    /// other than the daemon may leave this null.
    gpa: ?std.mem.Allocator = null,
    env: ?*std.process.Environ.Map = null,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    verbose: bool = false,

    pub fn say(self: *Ctx, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(fmt, args);
        // The daemon lives for days; a buffered writer would never reach the
        // journal. Flush per message.
        try self.out.flush();
    }

    fn emitErr(self: *Ctx, comptime fmt: []const u8, args: anytype) !void {
        try self.err.print("rksync: ", .{});
        try self.err.print(fmt, args);
        try self.err.writeByte('\n');
        try self.err.flush();
    }

    pub fn warn(self: *Ctx, comptime fmt: []const u8, args: anytype) !void {
        try self.emitErr(fmt, args);
    }

    pub fn debug(self: *Ctx, comptime fmt: []const u8, args: anytype) !void {
        if (!self.verbose) return;
        try self.emitErr(fmt, args);
    }

    pub fn getenv(self: *Ctx, name: []const u8) ?[]const u8 {
        const map = self.env orelse return null;
        return map.get(name);
    }

    /// Print a diagnostic and return `error.Reported`, so `main` knows not to
    /// print a second, generic message for the same failure.
    pub fn fail(self: *Ctx, comptime fmt: []const u8, args: anytype) error{Reported} {
        self.emitErr(fmt, args) catch {};
        return error.Reported;
    }
};

pub fn exitCodeFor(err: anyerror) u8 {
    return switch (err) {
        error.Usage => 2,
        error.PermissionDenied => 77,
        else => 1,
    };
}

/// Errors whose message was already printed by the module that raised them.
pub fn alreadyReported(err: anyerror) bool {
    return switch (err) {
        error.Usage, error.PermissionDenied, error.NoDevice, error.NoClockChannel, error.UnknownPid, error.DongleUnsupported, error.VolumeUnknown, error.Reported => true,
        else => false,
    };
}

/// `--device` accepts either an absolute path or a bare `hidrawN` name. The
/// latter is rooted at `/dev`, so it never reaches `openFileAbsolute` (which
/// asserts on relative paths).
pub fn devicePath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return alloc.dupe(u8, path);
    return std.fs.path.join(alloc, &.{ "/dev", std.fs.path.basename(path) });
}

/// Absolute path of the running executable, copied into `buf`.
pub fn selfExe(ctx: *Ctx, buf: *[std.Io.Dir.max_path_bytes]u8) ?[]const u8 {
    const n = std.Io.Dir.readLinkAbsolute(ctx.io, "/proc/self/exe", buf) catch return null;
    return buf[0..n];
}

pub const RunResult = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

/// Runs `argv`, capturing stdout/stderr. Stdin is ignored, so this MUST NOT be
/// used for commands that prompt (sudo, pkexec).
pub fn runCapture(ctx: *Ctx, argv: []const []const u8) !RunResult {
    return runCaptureTimeout(ctx, argv, 3000);
}

/// As `runCapture`, with an explicit environment (or `null` to inherit).
pub fn runCaptureEnv(ctx: *Ctx, argv: []const []const u8, env: ?*const std.process.Environ.Map) !RunResult {
    return runCaptureTimeoutEnv(ctx, argv, 3000, env);
}

/// As `runCapture`, but a wedged PipeWire/PulseAudio process cannot stall the
/// daemon: the command is killed once `timeout_ms` elapses. A non-positive
/// timeout waits forever.
pub fn runCaptureTimeout(ctx: *Ctx, argv: []const []const u8, timeout_ms: i64) !RunResult {
    return runCaptureTimeoutEnv(ctx, argv, timeout_ms, null);
}

fn runCaptureTimeoutEnv(
    ctx: *Ctx,
    argv: []const []const u8,
    timeout_ms: i64,
    env: ?*const std.process.Environ.Map,
) !RunResult {
    const timeout: std.Io.Timeout = if (timeout_ms > 0)
        .{ .duration = .{
            .raw = std.Io.Duration.fromMilliseconds(timeout_ms),
            .clock = .awake,
        } }
    else
        .none;
    const r = std.process.run(ctx.alloc, ctx.io, .{
        .argv = argv,
        .environ_map = env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = timeout,
    }) catch |e| {
        ctx.debug("spawn `{s}` failed: {s}", .{ argv[0], @errorName(e) }) catch {};
        return error.ChildFailed;
    };
    return .{ .term = r.term, .stdout = r.stdout, .stderr = r.stderr };
}

/// Clones the process environment with `LC_ALL=C` and `LANGUAGE` removed so
/// `wpctl` and `pactl` emit untranslated output and `.` decimal separators
/// regardless of the user's locale. Returns `null` when `ctx.env` is null
/// (unit tests), letting the child inherit the process environment unchanged.
/// The caller owns the returned map and must call `deinit`.
pub fn cLocaleEnv(ctx: *Ctx, alloc: std.mem.Allocator) !?std.process.Environ.Map {
    const base = ctx.env orelse return null;
    var map = try base.clone(alloc);
    errdefer map.deinit();
    try map.put("LC_ALL", "C");
    _ = map.swapRemove("LANGUAGE");
    return map;
}

/// Returns the joined `dir/name` path for the first absolute `$PATH` entry
/// containing an executable `name`. Empty and relative entries are skipped.
/// Only the execute bit is checked, not the file type, so an executable
/// directory would match too. Caller owns the returned memory.
pub fn findOnPath(ctx: *Ctx, name: []const u8) ?[]u8 {
    const path = ctx.getenv("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (!std.fs.path.isAbsolute(dir)) continue;
        const candidate = std.fs.path.join(ctx.alloc, &.{ dir, name }) catch return null;
        std.Io.Dir.accessAbsolute(ctx.io, candidate, .{ .execute = true }) catch {
            ctx.alloc.free(candidate);
            continue;
        };
        return candidate;
    }
    return null;
}

pub fn home(ctx: *Ctx) ![]const u8 {
    return ctx.getenv("HOME") orelse error.GeneralFailure;
}

fn testCtx(out: *std.Io.Writer, err: *std.Io.Writer, alloc: std.mem.Allocator) Ctx {
    return .{ .io = std.testing.io, .alloc = alloc, .out = out, .err = err };
}

test "exitCodeFor maps errors to exit codes" {
    try std.testing.expectEqual(@as(u8, 77), exitCodeFor(error.PermissionDenied));
    try std.testing.expectEqual(@as(u8, 2), exitCodeFor(error.Usage));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFor(error.NoDevice));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFor(error.NoClockChannel));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFor(error.Reported));
    try std.testing.expectEqual(@as(u8, 1), exitCodeFor(error.OutOfMemory));
}

test "alreadyReported suppresses only errors whose message was printed" {
    try std.testing.expect(alreadyReported(error.Reported));
    try std.testing.expect(alreadyReported(error.NoDevice));
    try std.testing.expect(alreadyReported(error.NoClockChannel));
    try std.testing.expect(alreadyReported(error.PermissionDenied));
    try std.testing.expect(!alreadyReported(error.AccessDenied));
    try std.testing.expect(!alreadyReported(error.OutOfMemory));
}

test "devicePath roots a bare name at /dev and keeps an absolute path" {
    const a = std.testing.allocator;
    const bare = try devicePath(a, "hidraw4");
    defer a.free(bare);
    try std.testing.expectEqualStrings("/dev/hidraw4", bare);

    const abs = try devicePath(a, "/dev/hidraw9");
    defer a.free(abs);
    try std.testing.expectEqualStrings("/dev/hidraw9", abs);

    const rel = try devicePath(a, "some/dir/hidraw7");
    defer a.free(rel);
    try std.testing.expectEqualStrings("/dev/hidraw7", rel);
}

test "getenv and home are null-safe without an environment" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w, std.testing.allocator);

    try std.testing.expect(ctx.getenv("PATH") == null);
    try std.testing.expectError(error.GeneralFailure, home(&ctx));
}

test "warn and debug prefix output; debug is gated by verbose" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w, std.testing.allocator);

    try ctx.warn("oops {d}", .{7});
    try std.testing.expectEqualStrings("rksync: oops 7\n", err_w.buffered());

    const before = err_w.end;
    try ctx.debug("quiet", .{});
    try std.testing.expectEqual(before, err_w.end);

    ctx.verbose = true;
    try ctx.debug("loud", .{});
    try std.testing.expectEqualStrings("rksync: oops 7\nrksync: loud\n", err_w.buffered());
}

test "runCapture captures stdout and reports spawn failure" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w, std.testing.allocator);

    const r = try runCapture(&ctx, &.{ "/bin/echo", "hello" });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    try std.testing.expect(r.term.success());
    try std.testing.expectEqualStrings("hello", std.mem.trim(u8, r.stdout, "\n"));

    try std.testing.expectError(error.ChildFailed, runCapture(&ctx, &.{"/definitely-not-a-binary-rksync"}));
}

test "cLocaleEnv forces LC_ALL=C and drops LANGUAGE without losing the rest" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("LANG", "de_DE.UTF-8");
    try env.put("LC_ALL", "de_DE.UTF-8");
    try env.put("LANGUAGE", "de");
    try env.put("XDG_RUNTIME_DIR", "/run/user/1000");

    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w, alloc);
    ctx.env = &env;

    var c_env = (try cLocaleEnv(&ctx, alloc)).?;
    defer c_env.deinit();
    try std.testing.expectEqualStrings("C", c_env.get("LC_ALL").?);
    try std.testing.expect(c_env.get("LANGUAGE") == null);
    try std.testing.expectEqualStrings("/run/user/1000", c_env.get("XDG_RUNTIME_DIR").?);
    // The original environment is untouched.
    try std.testing.expectEqualStrings("de_DE.UTF-8", env.get("LC_ALL").?);
    try std.testing.expectEqualStrings("de", env.get("LANGUAGE").?);

    // Without an environment map the helper declines rather than dropping PATH.
    ctx.env = null;
    try std.testing.expect((try cLocaleEnv(&ctx, alloc)) == null);
}

test "runCaptureTimeout kills a wedged child instead of blocking the daemon" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w, std.testing.allocator);

    try std.testing.expectError(error.ChildFailed, runCaptureTimeout(&ctx, &.{ "/bin/sleep", "5" }, 50));
}

test "findOnPath finds an executable in an absolute PATH entry" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "rksync-fake",
        .data = "#!/bin/sh\n",
        .flags = .{ .permissions = .executable_file },
    });

    const cwd = try std.process.currentPathAlloc(std.testing.io, alloc);
    defer alloc.free(cwd);
    const dir_abs = try std.fs.path.join(alloc, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer alloc.free(dir_abs);

    var out_buf: [64]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx = testCtx(&out_w, &err_w, alloc);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", dir_abs);
    ctx.env = &env;

    const found = findOnPath(&ctx, "rksync-fake").?;
    defer alloc.free(found);
    const want = try std.fs.path.join(alloc, &.{ dir_abs, "rksync-fake" });
    defer alloc.free(want);
    try std.testing.expectEqualStrings(want, found);
    try std.testing.expect(findOnPath(&ctx, "rksync-missing") == null);

    // Relative entries must be skipped rather than handed to accessAbsolute,
    // which asserts on non-absolute paths.
    const rel_dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(rel_dir);
    try env.put("PATH", rel_dir);
    try std.testing.expect(findOnPath(&ctx, "rksync-fake") == null);
}
