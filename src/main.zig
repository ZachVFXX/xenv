const std = @import("std");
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
    const cmd = std.meta.stringToEnum(Command, argv[1]) orelse {
        std.log.err("Unknown command '{s}'. Run 'xenv --help' for available commands.", .{argv[1]});
        std.process.exit(1);
    };

    executeCmd(init, cmd, argv[2..]) catch |err| {
        reportError(cmd, err);
        std.process.exit(1);
    };
}

fn reportError(cmd: Command, err: anyerror) void {
    const message: []const u8 = switch (err) {
        error.ParseZon, error.XbpsFailed, error.NamespaceSetupFailed, error.InvalidMountTarget, error.CommandNotFound => return,

        error.ConfigExists => "xenv.zon already exists. Edit it to change the environment name or packages.",
        error.ConfigNotFound => "No xenv.zon in this directory. Run 'xenv init [NAME]' first.",
        error.InvalidName => "Environment names cannot be empty or contain line breaks.",

        error.InvalidArguments => switch (cmd) {
            .init => "Usage: xenv init [NAME]. Quote names with spaces, e.g. xenv init \"my project\".",
            .sync => "Usage: sudo xenv sync [--force]",
            else => "Invalid arguments. Run 'xenv --help' for usage.",
        },
        error.MissingPackages => return std.log.err("Usage: xenv {s} PKG...", .{@tagName(cmd)}),
        error.MissingCommand => "Usage: xenv run COMMAND [ARGS...]",
        error.InvalidPackage => "Package names must use letters, digits or ._+- and cannot start with '-'.",

        error.SyncRequired => "Environment needs syncing. Run 'sudo xenv sync' first.",
        error.ConfirmationRequired => "To delete this environment, run 'sudo xenv clean --yes'.",
        error.RunAsNormalUser => "Run this command as a regular user without sudo.",
        error.UseSudo => "Run this command with sudo from your regular user account.",

        error.EnvironmentBusy => "Another xenv operation is using this environment. Try again when it finishes.",
        error.ProjectMismatch => "The saved project path does not match the current directory.",
        error.MountedRoot => "Cannot clean this environment while its root contains active mounts.",
        error.InvalidMountInfo => "Could not read the mount list in /proc/self/mountinfo.",
        error.InvalidHome => "HOME must point to a directory under /home without empty, '.' or '..' components.",
        error.ParentExited => "The parent process exited during environment setup.",
        error.RemovalIncomplete => "XBPS left orphaned packages. Retry with 'sudo xenv sync --force'.",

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
        .update => try Env.sync(init, try Files.open(init), .update),

        .shell => try Env.run(init, try Files.open(init), &.{"/bin/bash"}),
        .run => try Env.run(init, try Files.open(init), args),
    }
}

fn printHelp() void {
    std.debug.print(
        \\Usage: xenv <command> [arguments...]
        \\  init [NAME]
        \\  add PKG...
        \\  remove PKG...
        \\  sync [--force]
        \\  update
        \\  list
        \\  clean --yes
        \\  shell
        \\  run COMMAND [ARGS...]
        \\
    , .{});
}
