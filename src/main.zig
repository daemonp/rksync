const std = @import("std");
const cli = @import("cli.zig");
const daemon = @import("daemon.zig");
const install = @import("install.zig");
const status = @import("status.zig");
const sync_mod = @import("sync.zig");
const util = @import("util.zig");

const help_text =
    \\rksync — push local time and volume to a Royal Kludge RK-S98 LCD
    \\
    \\Usage:
    \\  rksync sync [--legacy] [--dry-run] [--device PATH] [--clock-only] [--volume N] [--allow-unknown] [--verbose]
    \\  rksync daemon [--interval SECS] [--legacy] [--device PATH] [--allow-unknown] [--verbose]
    \\  rksync install [--group NAME | --uaccess] [--no-systemd] [--no-udev] [--no-copy] [--verbose]
    \\  rksync uninstall [--verbose]
    \\  rksync status [--verbose]
    \\  rksync --version | -V
    \\
    \\  sync       one-shot update (safe for cron or a systemd timer)
    \\  daemon     event-driven updates; this is what rksync.service runs
    \\
    \\  --clock-only is a hardware test: the 11-byte form resets the LCD volume.
    \\  --allow-unknown permits writing to a VID 258a PID outside the S98 family.
    \\  install uses your primary group with write-only access by default;
    \\  --uaccess grants read access to the NKRO report and is not recommended.
    \\
    \\Exit codes: 0 ok, 1 failure, 2 usage, 77 permission denied.
    \\
;

pub fn main(init: std.process.Init) u8 {
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();

    var out_buf: [8192]u8 = undefined;
    var err_buf: [8192]u8 = undefined;
    var out_fw = std.Io.File.stdout().writer(init.io, &out_buf);
    var err_fw = std.Io.File.stderr().writer(init.io, &err_buf);
    defer out_fw.interface.flush() catch {};
    defer err_fw.interface.flush() catch {};

    var ctx: util.Ctx = .{
        .io = init.io,
        .alloc = arena_state.allocator(),
        .gpa = init.gpa,
        .env = init.environ_map,
        .out = &out_fw.interface,
        .err = &err_fw.interface,
    };

    const argv = init.minimal.args.toSlice(ctx.alloc) catch {
        ctx.err.writeAll("rksync: cannot read arguments\n") catch {};
        return 1;
    };

    const cmd = cli.parse(argv) catch {
        ctx.err.writeAll("rksync: invalid arguments; try `rksync --help`\n") catch {};
        return 2;
    };

    dispatch(&ctx, cmd) catch |e| {
        // Most failures print their own, specific message. Anything else (an
        // unwritable config directory, an out-of-memory, a read-only /dev)
        // would otherwise exit 1 in silence.
        if (!util.alreadyReported(e)) {
            ctx.warn("{s}", .{@errorName(e)}) catch {};
        }
        return util.exitCodeFor(e);
    };
    return 0;
}

fn dispatch(ctx: *util.Ctx, cmd: cli.Command) !void {
    switch (cmd) {
        .help => |topic| {
            try ctx.out.writeAll(help_text);
            _ = topic;
        },
        .version => try ctx.say("rksync 0.1.0\n", .{}),
        .sync => |o| {
            ctx.verbose = o.verbose;
            try sync_mod.once(ctx, o);
        },
        .daemon => |o| {
            ctx.verbose = o.verbose;
            try daemon.run(ctx, o);
        },
        .install => |o| {
            ctx.verbose = o.verbose;
            try install.install(ctx, o);
        },
        .uninstall => |o| {
            ctx.verbose = o.verbose;
            try install.uninstall(ctx, o);
        },
        .status => |o| {
            ctx.verbose = o.verbose;
            try status.render(ctx);
        },
    }
}
