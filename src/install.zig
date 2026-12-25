const std = @import("std");
const cli = @import("cli.zig");
const discover = @import("discover.zig");
const util = @import("util.zig");

pub const rulePath = "/etc/udev/rules.d/60-rk-s98.rules";
pub const MARKER = "# rksync —";

/// `0150|01af|…`, in the order given.
fn pidAlternation(alloc: std.mem.Allocator, pids: []const u16) ![]u8 {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (pids, 0..) |p, i| {
        if (i > 0) try w.writeByte('|');
        try w.print("{x:0>4}", .{p});
    }
    return alloc.dupe(u8, w.buffered());
}

pub fn validGroup(g: []const u8) bool {
    if (g.len == 0) return false;
    if (!(std.ascii.isAlphabetic(g[0]) or g[0] == '_')) return false;
    for (g[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// The vendor interface is `01` on every S98 measured. It is *not* a
/// keyboard-free interface: the wired descriptor declares report 4 as an NKRO
/// keyboard (8 modifier bits + 104-key bitmap), and the kernel creates
/// `if01-event-kbd` for it. Therefore:
///
///   * group mode uses `MODE="0620"` for wired PIDs: the group may write a
///     feature report but may not read the raw keyboard report;
///   * the 2.4 GHz receiver uses `MODE="0660"` because its report-19 protocol
///     needs to read acknowledgements; its key interface is 00, not 01;
///   * `--uaccess` is opt-in and grants the whole session rw on the wired
///     vendor node. It is kept for users who accept the keylogging risk.
///
/// The interface is matched through ENV{ID_USB_INTERFACE_NUM}, not a second
/// ATTRS: udev requires multiple ATTRS{} in one rule to match the *same*
/// parent device, and idProduct lives on the USB device while
/// bInterfaceNumber lives on the interface. The property is set by
/// 60-persistent-hidraw.rules (which sorts before this file) via usb_id.
pub fn ruleText(alloc: std.mem.Allocator, group: ?[]const u8, uaccess: bool) ![]u8 {
    const header =
        MARKER ++ " Royal Kludge RK-S98 HID clock/volume sync\n" ++
        "# Managed by `rksync install`; removed by `rksync uninstall`.\n";

    if (uaccess) {
        const all = try pidAlternation(alloc, &discover.known_pids);
        defer alloc.free(all);
        return std.fmt.allocPrint(alloc, "{s}" ++
            "# WARNING: interface 01 also carries an NKRO keyboard report. uaccess\n" ++
            "# grants the active session user read access to it, so any process in\n" ++
            "# the session can log raw keystrokes. Prefer the default group mode.\n" ++
            "SUBSYSTEM==\"hidraw\", ATTRS{{idVendor}}==\"258a\", ATTRS{{idProduct}}==\"{s}\", ENV{{ID_USB_INTERFACE_NUM}}==\"01\", TAG+=\"uaccess\"\n", .{ header, all });
    }

    const g = group orelse "root";
    const wired = try pidAlternation(alloc, &discover.wired_pids);
    defer alloc.free(wired);
    const dongle = try pidAlternation(alloc, &discover.dongle_pids);
    defer alloc.free(dongle);
    return std.fmt.allocPrint(alloc, "{s}" ++
        "# Wired: write-only. Interface 01 also carries an NKRO keyboard report,\n" ++
        "# so the group must not be able to read the node.\n" ++
        "# Group mode: the user running rksync must be a member of \"{s}\".\n" ++
        "#   If not already a member: sudo usermod -aG {s} \"$USER\"; log out and back in.\n" ++
        "SUBSYSTEM==\"hidraw\", ATTRS{{idVendor}}==\"258a\", ATTRS{{idProduct}}==\"{s}\", ENV{{ID_USB_INTERFACE_NUM}}==\"01\", GROUP=\"{s}\", MODE=\"0620\"\n" ++
        "# 2.4 GHz receiver: read-write because report 19 needs acknowledgements;\n" ++
        "# its key interface is 00, so interface 01 has no keyboard collection.\n" ++
        "SUBSYSTEM==\"hidraw\", ATTRS{{idVendor}}==\"258a\", ATTRS{{idProduct}}==\"{s}\", ENV{{ID_USB_INTERFACE_NUM}}==\"01\", GROUP=\"{s}\", MODE=\"0660\"\n", .{ header, g, g, wired, g, dongle, g });
}

pub fn serviceUnit() []const u8 {
    return "[Unit]\n" ++
        "Description=Sync clock and volume to the RK-S98 keyboard LCD\n" ++
        "After=pipewire-pulse.service pulseaudio.service\n" ++
        "\n" ++
        "[Service]\n" ++
        "Type=simple\n" ++
        "ExecStart=%h/.local/bin/rksync daemon\n" ++
        "Restart=on-failure\n" ++
        "RestartSec=2\n" ++
        "StandardOutput=journal\n" ++
        "StandardError=journal\n" ++
        "\n" ++
        "[Install]\n" ++
        "WantedBy=default.target\n";
}

pub fn servicePath(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ home, ".config/systemd/user/rksync.service" });
}

pub fn timerPath(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ home, ".config/systemd/user/rksync.timer" });
}

fn writeIfChanged(ctx: *util.Ctx, path: []const u8, data: []const u8) !void {
    if (std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.alloc, .limited(1 << 20))) |old| {
        defer ctx.alloc.free(old);
        if (std.mem.eql(u8, old, data)) {
            try ctx.debug("{s}: unchanged", .{path});
            return;
        }
    } else |_| {}

    var af = try std.Io.Dir.cwd().createFileAtomic(ctx.io, path, .{
        .permissions = @fromBackingInt(@intCast(0o644)),
        .replace = true,
        .make_path = true,
    });
    defer af.deinit(ctx.io);
    try af.file.writeStreamingAll(ctx.io, data);
    try af.replace(ctx.io);
    try ctx.debug("{s}: written", .{path});
}

fn udevReload(ctx: *util.Ctx) !void {
    try runQuiet(ctx, &.{ "udevadm", "control", "--reload-rules" });
    try runQuiet(ctx, &.{ "udevadm", "trigger", "--subsystem-match=hidraw" });
}

/// Runs a command whose failure matters. The caller decides whether a failure
/// is fatal, but it is never silently reported as a successful install.
fn runQuiet(ctx: *util.Ctx, argv: []const []const u8) !void {
    const ok = runWith(ctx, argv, .inherit) catch |e| {
        try ctx.warn("`{s}` failed: {s}; the operation is incomplete", .{ argv[0], @errorName(e) });
        return error.Reported;
    };
    if (!ok) {
        try ctx.warn("`{s}` failed; the operation is incomplete", .{argv[0]});
        return error.Reported;
    }
}

/// For expected-absent units: `systemctl disable` on a missing unit exits
/// non-zero and prints a scary message that is not an install failure.
fn runSilent(ctx: *util.Ctx, argv: []const []const u8) void {
    _ = runWith(ctx, argv, .ignore) catch {};
}

fn runWith(ctx: *util.Ctx, argv: []const []const u8, io_mode: std.process.SpawnOptions.StdIo) !bool {
    var child = std.process.spawn(ctx.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = io_mode,
        .stderr = io_mode,
    }) catch |e| {
        try ctx.debug("spawn `{s}` failed: {s}", .{ argv[0], @errorName(e) });
        return error.ChildFailed;
    };
    const term = child.wait(ctx.io) catch |e| {
        try ctx.debug("wait for `{s}` failed: {s}", .{ argv[0], @errorName(e) });
        return error.ChildFailed;
    };
    return term.success();
}

fn userPhase(ctx: *util.Ctx, opts: cli.InstallOpts, home: []const u8) !void {
    if (!opts.no_copy) try selfCopy(ctx, home);
    if (opts.no_systemd) return;

    const unit = try servicePath(ctx.alloc, home);
    try writeIfChanged(ctx, unit, serviceUnit());

    if (opts.no_copy) {
        const dest = try std.fs.path.join(ctx.alloc, &.{ home, ".local/bin/rksync" });
        std.Io.Dir.accessAbsolute(ctx.io, dest, .{ .read = true }) catch {
            try ctx.warn("--no-copy was used but {s} does not exist; the unit will fail to start", .{dest});
        };
    }

    // Migration: never leave a revision-1 timer running alongside the daemon.
    const stale_timer = try timerPath(ctx.alloc, home);
    _ = std.Io.Dir.cwd().deleteFile(ctx.io, stale_timer) catch {};
    runSilent(ctx, &.{ "systemctl", "--user", "disable", "--now", "rksync.timer" });
    try runQuiet(ctx, &.{ "systemctl", "--user", "daemon-reload" });
    try runQuiet(ctx, &.{ "systemctl", "--user", "enable", "rksync.service" });
    // `enable --now` is a no-op on an already-running unit, so re-running
    // install would keep the old binary in memory until logout. Always restart.
    try runQuiet(ctx, &.{ "systemctl", "--user", "restart", "rksync.service" });
}

fn privilegedPhase(ctx: *util.Ctx, opts: cli.InstallOpts) !void {
    if (std.os.linux.geteuid() != 0) {
        try ctx.warn("--udev-phase requires root", .{});
        return error.PermissionDenied;
    }
    if (opts.remove) {
        std.Io.Dir.cwd().deleteFile(ctx.io, rulePath) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        };
        try udevReload(ctx);
        return;
    }
    if (opts.group == null and !opts.uaccess) {
        // Direct `--udev-phase` use: derive the invoking user's primary group
        // rather than falling back to root, which would grant nobody access.
        if (primaryGroup(ctx)) |g| {
            var effective = opts;
            effective.group = g;
            return privilegedPhase(ctx, effective);
        }
        try ctx.warn("--udev-phase needs --group NAME or --uaccess when SUDO_USER is unavailable", .{});
        return error.Usage;
    }
    const text = try ruleText(ctx.alloc, opts.group, opts.uaccess);
    defer ctx.alloc.free(text);
    try writeIfChanged(ctx, rulePath, text);
    try udevReload(ctx);
}

fn selfCopy(ctx: *util.Ctx, home: []const u8) !void {
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.readLinkAbsolute(ctx.io, "/proc/self/exe", &exe_buf) catch |e| {
        try ctx.warn("cannot resolve /proc/self/exe: {s}", .{@errorName(e)});
        return;
    };
    const src = exe_buf[0..n];
    const dir = try std.fs.path.join(ctx.alloc, &.{ home, ".local/bin" });
    const dest = try std.fs.path.join(ctx.alloc, &.{ dir, "rksync" });
    std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch {};
    if (std.mem.eql(u8, src, dest)) return;

    const identical = blk: {
        const a = std.Io.Dir.cwd().readFileAlloc(ctx.io, src, ctx.alloc, .limited(64 << 20)) catch break :blk false;
        defer ctx.alloc.free(a);
        const b = std.Io.Dir.cwd().readFileAlloc(ctx.io, dest, ctx.alloc, .limited(64 << 20)) catch break :blk false;
        defer ctx.alloc.free(b);
        break :blk std.mem.eql(u8, a, b);
    };
    if (identical) {
        try ctx.debug("{s}: up to date", .{dest});
        return;
    }

    try std.Io.Dir.copyFileAbsolute(src, dest, ctx.io, .{});
    try ctx.debug("{s}: installed", .{dest});
}

fn escalate(ctx: *util.Ctx, opts: cli.InstallOpts) !void {
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self = util.selfExe(ctx, &exe_buf) orelse return error.GeneralFailure;

    const sudo = util.findOnPath(ctx, "sudo");
    const pkexec = util.findOnPath(ctx, "pkexec");

    // Without a TTY, sudo cannot prompt. Prefer pkexec, which uses the desktop
    // polkit agent. With a TTY, sudo is the least surprising choice.
    const have_tty = blk: {
        _ = std.posix.tcgetattr(std.posix.STDERR_FILENO) catch break :blk false;
        break :blk true;
    };
    const tool = if (!have_tty and pkexec != null)
        pkexec.?
    else
        (sudo orelse pkexec) orelse {
            try printManual(ctx, opts.group, opts.uaccess, opts.remove);
            return error.PermissionDenied;
        };
    ctx.debug("escalating with {s}", .{tool}) catch {};

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.alloc, tool);
    try argv.append(ctx.alloc, self);
    try argv.append(ctx.alloc, "install");
    try argv.append(ctx.alloc, "--udev-phase");
    if (opts.remove) try argv.append(ctx.alloc, "--remove");
    if (opts.verbose) try argv.append(ctx.alloc, "--verbose");
    if (opts.uaccess) try argv.append(ctx.alloc, "--uaccess");
    if (opts.group) |g| {
        try argv.append(ctx.alloc, "--group");
        try argv.append(ctx.alloc, g);
    }

    var child = std.process.spawn(ctx.io, .{
        .argv = argv.items,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |e| {
        try ctx.warn("cannot run {s}: {s}", .{ tool, @errorName(e) });
        return error.Reported;
    };
    const term = try child.wait(ctx.io);
    switch (term) {
        // The child inherits stdio and prints its own reason; do not add a
        // second, generic line.
        .exited => |code| if (code != 0) return if (code == 77) error.PermissionDenied else error.Reported,
        else => return error.Reported,
    }
}

fn printManual(ctx: *util.Ctx, group: ?[]const u8, uaccess: bool, remove: bool) !void {
    if (remove) {
        try ctx.err.print(
            \\rksync: could not find sudo or pkexec.
            \\
            \\Delete this file as root:
            \\
            \\  {s}
            \\
            \\then run (as root):
            \\
            \\  udevadm control --reload-rules
            \\  udevadm trigger --subsystem-match=hidraw
            \\
        , .{rulePath});
        return;
    }

    const text = try ruleText(ctx.alloc, group, uaccess);
    defer ctx.alloc.free(text);
    try ctx.err.print(
        \\rksync: could not find sudo or pkexec.
        \\
        \\Write this file as root:
        \\
        \\  {s}
        \\
        \\with these contents:
        \\
        \\{s}
        \\
        \\then run (as root):
        \\
        \\  udevadm control --reload-rules
        \\  udevadm trigger --subsystem-match=hidraw
        \\
    , .{ rulePath, text });
}

/// The invoking user's primary group. The default rule uses it with
/// `MODE="0620"` so the user can write a feature report without gaining read
/// access to the NKRO report on the same interface. No group creation or
/// logout is needed because the user is already a member of their primary
/// group.
fn primaryGroup(ctx: *util.Ctx) ?[]const u8 {
    // Root without SUDO_USER would resolve to "root", producing a rule that
    // grants the invoking user nothing. Refuse rather than write a useless rule.
    if (std.os.linux.geteuid() == 0 and ctx.getenv("SUDO_USER") == null) return null;
    const user: ?[]const u8 = if (std.os.linux.geteuid() == 0) ctx.getenv("SUDO_USER") else null;
    const argv: []const []const u8 = if (user) |u| &.{ "id", "-gn", "--", u } else &.{ "id", "-gn" };
    const r = util.runCapture(ctx, argv) catch return null;
    defer ctx.alloc.free(r.stdout);
    defer ctx.alloc.free(r.stderr);
    if (!r.term.success()) return null;
    const name = std.mem.trim(u8, r.stdout, " \t\r\n");
    if (!validGroup(name)) return null;
    return ctx.alloc.dupe(u8, name) catch null;
}

pub fn install(ctx: *util.Ctx, opts: cli.InstallOpts) !void {
    if (opts.remove and !opts.udev_phase) {
        try ctx.warn("--remove is only valid with --udev-phase", .{});
        return error.Usage;
    }
    if (opts.group) |g| if (!validGroup(g)) {
        try ctx.warn("invalid group name `{s}`", .{g});
        return error.Usage;
    };
    if (opts.group != null and opts.uaccess) {
        try ctx.warn("--group and --uaccess are mutually exclusive", .{});
        return error.Usage;
    }
    if (opts.udev_phase) return privilegedPhase(ctx, opts);

    const home = opts.home orelse (ctx.getenv("HOME") orelse {
        return ctx.fail("HOME is not set", .{});
    });
    if (!std.fs.path.isAbsolute(home)) {
        try ctx.warn("home must be an absolute path: {s}", .{home});
        return error.Usage;
    }

    var eff = opts;
    if (std.os.linux.geteuid() == 0 and !eff.no_udev and !eff.remove and
        eff.group == null and !eff.uaccess and ctx.getenv("SUDO_USER") == null)
    {
        try ctx.warn("running as root without SUDO_USER; pass --group NAME (or --uaccess) so the rule grants your user access", .{});
        return error.Usage;
    }
    if (!eff.no_udev and !eff.remove and eff.group == null and !eff.uaccess) {
        if (primaryGroup(ctx)) |g| {
            eff.group = g;
        } else {
            // Never silently fall back to the rule that exposes keystrokes.
            // --uaccess is opt-in; a failed lookup is a usage error with the
            // exact remedy.
            try ctx.warn("cannot determine your primary group; pass --group NAME (or --uaccess if you accept the keyboard-read risk)", .{});
            return error.Usage;
        }
    }
    if (eff.uaccess) {
        try ctx.warn("warning: --uaccess grants session processes read access to the NKRO keyboard report; prefer the default group mode", .{});
    }

    // Running the whole command as root must not write root's dotfiles. Do the
    // privileged half only, and tell the user the unprivileged command to run.
    if (std.os.linux.geteuid() == 0) {
        if (eff.no_udev) {
            try ctx.say("rksync: --no-udev: nothing to do as root\n", .{});
            return;
        }
        try privilegedPhase(ctx, eff);
        var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const exe = util.selfExe(ctx, &exe_buf) orelse "rksync";
        const who = ctx.getenv("SUDO_USER");
        if (who) |u| {
            try ctx.say("rksync: udev rule installed as root\n", .{});
            // Re-running plain `rksync install` would prompt for sudo a second
            // time just to rewrite the same rule.
            try ctx.say("rksync: now run `{s} install --no-udev` as {s} (without sudo) to install the user service\n", .{ exe, u });
            return;
        }
        try ctx.say("rksync: installed the udev rule; no user service was written for root\n", .{});
        return;
    }

    try userPhase(ctx, eff, home);
    if (!eff.no_udev) try escalate(ctx, eff);
    try ctx.say("rksync: installed; replug the keyboard, then run `rksync status`\n", .{});
}

pub fn uninstall(ctx: *util.Ctx, opts: cli.UninstallOpts) !void {
    // As root, `systemctl --user` talks to root's user manager (or none), not
    // the invoking user's. Remove the system-wide rule and tell the user how
    // to remove their own service.
    if (std.os.linux.geteuid() == 0) {
        std.Io.Dir.cwd().deleteFile(ctx.io, rulePath) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        };
        try udevReload(ctx);
        const who = ctx.getenv("SUDO_USER") orelse "your user";
        try ctx.say("rksync: removed the udev rule; run `rksync uninstall` as {s} (without sudo) to stop and remove the user service\n", .{who});
        return;
    }

    const home = ctx.getenv("HOME") orelse return ctx.fail("HOME is not set", .{});
    if (!std.fs.path.isAbsolute(home)) {
        return ctx.fail("HOME must be an absolute path: {s}", .{home});
    }
    // Removing files is still useful if the user manager is already gone.
    runSilent(ctx, &.{ "systemctl", "--user", "disable", "--now", "rksync.service" });
    runSilent(ctx, &.{ "systemctl", "--user", "disable", "--now", "rksync.timer" });
    std.Io.Dir.cwd().deleteFile(ctx.io, try servicePath(ctx.alloc, home)) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    std.Io.Dir.cwd().deleteFile(ctx.io, try timerPath(ctx.alloc, home)) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    runSilent(ctx, &.{ "systemctl", "--user", "daemon-reload" });

    try escalate(ctx, .{ .remove = true, .verbose = opts.verbose });
    try ctx.say("rksync: uninstalled; ~/.local/bin/rksync was left in place\n", .{});
}

const wired_pids = "01af|0174|01bf|021e|0223|0224|022b|022f|0230|023f|0240|0241";
const dongle_pids = "0150";

test "default udev rule is write-only for wired and has no uaccess" {
    const a = std.testing.allocator;
    const text = try ruleText(a, "plugdev", false);
    defer a.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "# Wired: write-only.") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "idProduct}==\"" ++ wired_pids ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "GROUP=\"plugdev\", MODE=\"0620\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "idProduct}==\"" ++ dongle_pids ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "GROUP=\"plugdev\", MODE=\"0660\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ENV{ID_USB_INTERFACE_NUM}==\"01\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "uaccess") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "key interface stays private") == null);
}

test "uaccess rule is explicit about the keyboard-read risk" {
    const a = std.testing.allocator;
    const text = try ruleText(a, null, true);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "WARNING: interface 01 also carries an NKRO keyboard report") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "TAG+=\"uaccess\"") != null);
    // It must cover the S98 family, not the unrelated 258a PIDs.
    try std.testing.expect(std.mem.indexOf(u8, text, "0150") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "01af") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "01ff") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "00c5") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "MODE=") == null);
}

test "printManual in remove mode says to delete the rule" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try printManual(&ctx, null, false, true);
    const printed = err_w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, printed, "Delete this file as root") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, rulePath) != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "with these contents") == null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "sudo udevadm") == null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "udevadm control --reload-rules") != null);
}

test "printManual does not tell the user to run sudo udevadm" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [8192]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try printManual(&ctx, "plugdev", false, false);
    const printed = err_w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, printed, "could not find sudo or pkexec") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "sudo udevadm") == null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "then run (as root):") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "udevadm control --reload-rules") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "udevadm trigger --subsystem-match=hidraw") != null);
}

test "install rejects a relative --home" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try std.testing.expectError(error.Usage, install(&ctx, .{ .home = "relative/home", .no_systemd = true, .no_udev = true }));
}

test "install rejects --udev-phase with --group and --uaccess before checking root" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try std.testing.expectError(error.Usage, install(&ctx, .{ .udev_phase = true, .group = "plugdev", .uaccess = true }));
}

test "uninstall rejects unset or relative HOME" {
    if (std.os.linux.geteuid() == 0) return;
    var out_buf: [64]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try std.testing.expectError(error.Reported, uninstall(&ctx, .{}));
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "HOME is not set") != null);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "relative/home");
    ctx.env = &env;
    err_w.end = 0;

    try std.testing.expectError(error.Reported, uninstall(&ctx, .{}));
    try std.testing.expect(std.mem.indexOf(u8, err_w.buffered(), "HOME must be an absolute path") != null);
}

test "runWith reports a failing child" {
    var out_buf: [64]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_w = std.Io.Writer.fixed(&err_buf);
    var ctx: util.Ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = &out_w, .err = &err_w };

    try std.testing.expect(try runWith(&ctx, &.{ "/bin/sh", "-c", "exit 0" }, .ignore));
    try std.testing.expect(!(try runWith(&ctx, &.{ "/bin/sh", "-c", "exit 3" }, .ignore)));
}

test "group name validation" {
    try std.testing.expect(validGroup("plugdev"));
    try std.testing.expect(validGroup("_rk-98"));
    try std.testing.expect(!validGroup(""));
    try std.testing.expect(!validGroup("-x"));
    try std.testing.expect(!validGroup("bad name"));
    try std.testing.expect(!validGroup("bad\"x"));
}

test "service unit" {
    try std.testing.expectEqualStrings(
        "[Unit]\n" ++
            "Description=Sync clock and volume to the RK-S98 keyboard LCD\n" ++
            "After=pipewire-pulse.service pulseaudio.service\n" ++
            "\n" ++
            "[Service]\n" ++
            "Type=simple\n" ++
            "ExecStart=%h/.local/bin/rksync daemon\n" ++
            "Restart=on-failure\n" ++
            "RestartSec=2\n" ++
            "StandardOutput=journal\n" ++
            "StandardError=journal\n" ++
            "\n" ++
            "[Install]\n" ++
            "WantedBy=default.target\n",
        serviceUnit(),
    );
}
