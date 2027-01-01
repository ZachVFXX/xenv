const std = @import("std");
const build = @import("build_options");
const Config = @import("config.zig");
const Env = @import("env.zig");
const Files = @import("filesystem.zig");

const Command = enum { init, add, remove, sync, update, list, clean, shell, run, help };

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.toSlice(init.arena.allocator()) catch |err| {
        std.log.err("Could not read command arguments: {s}", .{@errorName(err)});
        std.process.exit(1);
    };

    if (argv.len < 2 or std.mem.eql(u8, argv[1], "-h") or std.mem.eql(u8, argv[1], "--help")) return printHelp();
    if (std.mem.eql(u8, argv[1], "--version")) {
        return printVersion(init) catch std.process.exit(1);
    }

    const cmd = std.meta.stringToEnum(Command, argv[1]) orelse {
        std.log.err("Unknown command '{s}'. Run 'xenv --help' for available commands.", .{argv[1]});
        std.process.exit(1);
    };

    executeCmd(init, cmd, argv[2..]) catch |err| {
        const elevate = std.os.linux.geteuid() != 0 and needsSudo(cmd, err);
        reportError(cmd, if (elevate) runSudo(init, argv[1..]) else err);
        std.process.exit(1);
    };
}

fn printVersion(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const timestamp = std.fmt.comptimePrint("@{d}", .{build.built_at});
    const result = std.process.run(a, init.io, .{
        .argv = &.{ "/usr/bin/date", "-d", timestamp, "+%Y-%m-%d %H:%M:%S %Z %z" },
        .environ_map = init.environ_map,
    }) catch null;

    const time = if (result != null and result.?.term.success())
        std.mem.trimEnd(u8, result.?.stdout, "\n")
    else
        std.fmt.comptimePrint("Unix timestamp {d}", .{build.built_at});
    const version = try a.print("xenv {s} (built {s})\n", .{ build.version, time });
    try std.Io.File.stdout().writeStreamingAll(init.io, version);
}

/// Retry only explicit maintenance commands after validation releases the lock.
fn needsSudo(cmd: Command, err: anyerror) bool {
    return switch (cmd) {
        .sync, .update => err == error.SyncRequired,
        .clean => err == error.UseSudo,
        else => false,
    };
}

/// Let sudo handle authentication and preserve its exit status.
fn runSudo(init: std.process.Init, args: []const []const u8) anyerror {
    const a = init.arena.allocator();
    const exe = try std.process.executablePathAlloc(init.io, a);
    // Never elevate a project-local build or resolve xenv through PATH.
    if (!std.mem.eql(u8, exe, "/usr/local/bin/xenv") and !std.mem.eql(u8, exe, "/usr/bin/xenv"))
        return error.InstallRequired;

    const prefix = [_][]const u8{ "/usr/bin/sudo", "--", exe };
    const argv = try std.mem.concat(a, []const u8, &.{ &prefix, args });
    std.log.info("Requesting sudo for xenv {s}", .{args[0]});
    const err = std.process.replace(init.io, .{ .argv = argv });
    return if (err == error.FileNotFound) error.SudoMissing else err;
}

fn reportError(cmd: Command, err: anyerror) void {
    const message: []const u8 = switch (err) {
        error.ParseZon, error.XbpsFailed => return,

        error.ConfigExists => "xenv.zon already exists. Edit it to change the environment name or packages.",
        error.ConfigNotFound => "No xenv.zon in this directory. Run 'xenv init [NAME]' first.",
        error.InvalidName => "Environment names cannot be empty or contain line breaks.",

        error.InvalidArguments => switch (cmd) {
            .init => "Usage: xenv init [NAME]. Quote names with spaces, e.g. xenv init \"my project\".",
            .sync => "Usage: xenv sync [--force]",
            .update => "Usage: xenv update",
            else => "Invalid arguments. Run 'xenv --help' for usage.",
        },
        error.MissingPackages => return std.log.err("Usage: xenv {s} PKG...", .{@tagName(cmd)}),
        error.MissingCommand => "Usage: xenv run COMMAND [ARGS...]",
        error.InvalidPackage => "Package names must use letters, digits or ._+- and cannot start with '-'.",

        error.SyncRequired => "Environment needs syncing. Run 'xenv sync' first.",
        error.ConfirmationRequired => "To delete this environment and its private home, run 'xenv clean --yes'.",
        error.InstallRequired => "Automatic sudo requires xenv installed in /usr/local/bin or /usr/bin.",
        error.SudoMissing => "Could not find /usr/bin/sudo. Install sudo to manage environments.",
        error.RunAsNormalUser => "Run this command as a regular user without sudo.",
        error.UseSudo => "Run this command with sudo from your regular user account.",

        error.EnvironmentBusy => "Another xenv operation is using this environment. Try again when it finishes.",
        error.ProjectMismatch => "The saved project path does not match the current directory.",
        error.ProjectPathConflict => "Choose a project directory below your home, such as ~/dev/barz.",
        error.MountedRoot => "Cannot clean this environment while its root contains active mounts.",
        error.InvalidMountInfo => "Could not read the mount list in /proc/self/mountinfo.",
        error.BubblewrapMissing => "Install Bubblewrap on the host with 'sudo xbps-install bubblewrap'.",
        error.RemovalIncomplete => "XBPS left orphaned packages. Retry with 'xenv sync --force'.",

        error.AccessDenied, error.PermissionDenied => "Permission denied. Check your access to the project and environment files.",
        error.NoSpaceLeft => "No space left on the filesystem.",
        else => return std.log.err("Could not complete 'xenv {s}': {s}", .{ @tagName(cmd), @errorName(err) }),
    };
    std.log.err("{s}", .{message});
}

/// Check privileges and run the requested subcommand.
fn executeCmd(init: std.process.Init, cmd: Command, args: []const []const u8) !void {
    const root = std.os.linux.geteuid() == 0;
    if (root) switch (cmd) {
        .sync, .update, .clean, .help => {},
        else => return error.RunAsNormalUser,
    };

    switch (cmd) {
        .help => return printHelp(),
        .init => {
            if (args.len > 1) return error.InvalidArguments;
            return Config.create(init.io, if (args.len == 1) args[0] else null);
        },
        .add => try Config.editPkgs(init, args, .add),
        .remove => try Config.editPkgs(init, args, .remove),
        .list => return Env.list(init),

        .clean => {
            if (args.len != 1 or !std.mem.eql(u8, args[0], "--yes")) return error.ConfirmationRequired;
            const files = try Files.open(init);
            try files.clean();
        },
        .sync => {
            if (args.len > 1 or (args.len == 1 and !std.mem.eql(u8, args[0], "--force"))) return error.InvalidArguments;
            try Env.sync(init, try Files.open(init), if (args.len == 1) .force else .normal);
        },
        .update => {
            if (args.len != 0) return error.InvalidArguments;
            try Env.sync(init, try Files.open(init), .update);
        },

        .shell => try Env.run(init, try Files.open(init), &.{"/bin/bash"}),
        .run => try Env.run(init, try Files.open(init), args),
    }
}

fn printHelp() void {
    std.debug.print(
        \\Usage: xenv <command> [arguments...]
        \\  --version    Show version and build time
        \\  init [NAME]
        \\  add PKG...
        \\  remove PKG...
        \\  sync [--force]
        \\  update
        \\  list
        \\  clean --yes  Delete the environment and its private home
        \\  shell
        \\  run COMMAND [ARGS...]
        \\
        \\sync, update and clean request sudo when needed by xbps.
        \\
    , .{});
}
