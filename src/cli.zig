const std = @import("std");

pub const Error = error{Usage};

pub const SyncOpts = struct {
    legacy: bool = false,
    dry_run: bool = false,
    device: ?[]const u8 = null,
    verbose: bool = false,
    /// Allow a VID 258A PID that is not in the S98 family. Off by default:
    /// 258A is SinoWealth's shared vendor id, and the command byte is not
    /// guaranteed to mean the same thing on another model.
    allow_unknown: bool = false,
    /// Force the 11-byte clock-only payload. Test only: hardware showed that
    /// it resets the LCD's displayed volume to 0. Normal runs never use it.
    clock_only: bool = false,
    /// Bypass the mixer and send this volume (0..100). Useful for a controlled
    /// hardware test.
    volume: ?u8 = null,
};

pub const DaemonOpts = struct {
    interval: u32 = 300,
    legacy: bool = false,
    device: ?[]const u8 = null,
    verbose: bool = false,
    allow_unknown: bool = false,
};

pub const InstallOpts = struct {
    group: ?[]const u8 = null,
    /// Opt into logind `uaccess` for the wired node. This grants the session
    /// user read access to interface 01, which also carries an NKRO keyboard
    /// report. Off by default; `--group` uses write-only mode 0620 instead.
    uaccess: bool = false,
    no_systemd: bool = false,
    no_udev: bool = false,
    no_copy: bool = false,
    verbose: bool = false,
    udev_phase: bool = false,
    remove: bool = false,
    home: ?[]const u8 = null,
};

pub const UninstallOpts = struct { verbose: bool = false };
pub const StatusOpts = struct { verbose: bool = false };

pub const Command = union(enum) {
    sync: SyncOpts,
    daemon: DaemonOpts,
    install: InstallOpts,
    uninstall: UninstallOpts,
    status: StatusOpts,
    help: ?[]const u8,
    version,
};

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn value(argv: []const [:0]const u8, i: *usize) Error![]const u8 {
    i.* += 1;
    if (i.* >= argv.len) return error.Usage;
    return argv[i.*];
}

pub fn parse(argv: []const [:0]const u8) Error!Command {
    if (argv.len < 2) return .{ .help = null };
    const sub = argv[1];
    if (is(sub, "--help") or is(sub, "-h")) return .{ .help = null };
    if (is(sub, "--version") or is(sub, "-V")) return .version;
    if (is(sub, "help")) return .{ .help = if (argv.len > 2) argv[2] else null };

    var i: usize = 2;
    if (is(sub, "sync")) {
        var o: SyncOpts = .{};
        while (i < argv.len) : (i += 1) {
            if (is(argv[i], "--legacy")) {
                o.legacy = true;
            } else if (is(argv[i], "--dry-run")) {
                o.dry_run = true;
            } else if (is(argv[i], "--verbose")) {
                o.verbose = true;
            } else if (is(argv[i], "--clock-only")) {
                o.clock_only = true;
            } else if (is(argv[i], "--allow-unknown")) {
                o.allow_unknown = true;
            } else if (is(argv[i], "--device")) {
                o.device = try value(argv, &i);
            } else if (is(argv[i], "--volume")) {
                const raw = try value(argv, &i);
                o.volume = std.fmt.parseInt(u8, raw, 10) catch return error.Usage;
                if (o.volume.? > 100) return error.Usage;
            } else return error.Usage;
        }
        return .{ .sync = o };
    }
    if (is(sub, "daemon")) {
        var o: DaemonOpts = .{};
        while (i < argv.len) : (i += 1) {
            if (is(argv[i], "--legacy")) o.legacy = true else if (is(argv[i], "--verbose")) o.verbose = true else if (is(argv[i], "--allow-unknown")) o.allow_unknown = true else if (is(argv[i], "--device")) o.device = try value(argv, &i) else if (is(argv[i], "--interval")) {
                const raw = try value(argv, &i);
                o.interval = std.fmt.parseInt(u32, raw, 10) catch return error.Usage;
                if (o.interval < 5) return error.Usage;
            } else return error.Usage;
        }
        return .{ .daemon = o };
    }
    if (is(sub, "install")) {
        var o: InstallOpts = .{};
        while (i < argv.len) : (i += 1) {
            if (is(argv[i], "--no-systemd")) o.no_systemd = true else if (is(argv[i], "--no-udev")) o.no_udev = true else if (is(argv[i], "--no-copy")) o.no_copy = true else if (is(argv[i], "--verbose")) o.verbose = true else if (is(argv[i], "--udev-phase")) o.udev_phase = true else if (is(argv[i], "--remove")) o.remove = true else if (is(argv[i], "--uaccess")) o.uaccess = true else if (is(argv[i], "--group")) o.group = try value(argv, &i) else if (is(argv[i], "--home")) o.home = try value(argv, &i) else return error.Usage;
        }
        if (o.remove and !o.udev_phase) return error.Usage;
        return .{ .install = o };
    }
    if (is(sub, "uninstall")) {
        var o: UninstallOpts = .{};
        while (i < argv.len) : (i += 1) {
            if (is(argv[i], "--verbose")) o.verbose = true else return error.Usage;
        }
        return .{ .uninstall = o };
    }
    if (is(sub, "status")) {
        var o: StatusOpts = .{};
        while (i < argv.len) : (i += 1) {
            if (is(argv[i], "--verbose")) o.verbose = true else return error.Usage;
        }
        return .{ .status = o };
    }
    return error.Usage;
}

test "sync parses all flags" {
    const argv: []const [:0]const u8 = &.{ "rksync", "sync", "--legacy", "--dry-run", "--device", "/dev/hidraw4", "--verbose", "--clock-only", "--allow-unknown", "--volume", "37" };
    const cmd = try parse(argv);
    const s = cmd.sync;
    try std.testing.expect(s.legacy and s.dry_run and s.verbose and s.clock_only and s.allow_unknown);
    try std.testing.expectEqualStrings("/dev/hidraw4", s.device.?);
    try std.testing.expectEqual(@as(?u8, 37), s.volume);
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "sync", "--volume", "101" }));
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "sync", "--volume", "256" }));
}

test "sync defaults" {
    const cmd = try parse(&.{ "rksync", "sync" });
    const s = cmd.sync;
    try std.testing.expect(!s.legacy and !s.dry_run and !s.verbose and s.device == null);
}

test "daemon interval default and floor" {
    const cmd = try parse(&.{ "rksync", "daemon" });
    try std.testing.expectEqual(@as(u32, 300), cmd.daemon.interval);
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "daemon", "--interval", "4" }));
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "daemon", "--interval" }));
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "daemon", "--interval", "abc" }));
}

test "unknown flag and subcommand are usage errors" {
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "sync", "--nope" }));
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "wat" }));
}

test "help and version" {
    try std.testing.expect((try parse(&.{ "rksync", "--help" })) == .help);
    try std.testing.expect((try parse(&.{ "rksync", "-V" })) == .version);
    try std.testing.expect((try parse(&.{"rksync"})) == .help);
    try std.testing.expectEqualStrings("sync", (try parse(&.{ "rksync", "help", "sync" })).help.?);
}

test "install flags" {
    const cmd = try parse(&.{ "rksync", "install", "--group", "plugdev", "--no-systemd", "--no-copy" });
    const o = cmd.install;
    try std.testing.expectEqualStrings("plugdev", o.group.?);
    try std.testing.expect(o.no_systemd and o.no_copy);
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "install", "--group" }));
    const ua = try parse(&.{ "rksync", "install", "--uaccess" });
    try std.testing.expect(ua.install.uaccess);
}

test "install rejects --remove without --udev-phase" {
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "install", "--remove" }));
    try std.testing.expectError(error.Usage, parse(&.{ "rksync", "install", "--remove", "--no-udev" }));
    const ok = try parse(&.{ "rksync", "install", "--udev-phase", "--remove" });
    try std.testing.expect(ok.install.udev_phase and ok.install.remove);
}
