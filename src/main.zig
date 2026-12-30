const std = @import("std");
const Env = @import("env.zig");

const Command = enum {
    init,
    shell,
    add,
    remove,
    run,
    sync,
    update,
    list,
    clean,
    help,
};

pub fn main(init: std.process.Init) void {
    execute(init) catch |err| {
        switch (err) {
            error.ParseZon => {},

            error.ConfigAlreadyExists => std.log.err("xenv.zon already exists", .{}),

            error.ConfigNotFound => std.log.err("Run 'xenv init' first", .{}),

            error.SyncRequired => std.log.err("Run 'sudo xenv sync' first", .{}),

            error.UseSudo => std.log.err("This operation requires sudo", .{}),

            error.RunAsNormalUser => std.log.err("Run this command without sudo", .{}),

            error.EnvironmentBusy => std.log.err("Environment is busy", .{}),

            error.ConfirmationRequired => std.log.err("Use 'sudo xenv clean --yes'", .{}),

            else => std.log.err("{s}", .{@errorName(err)}),
        }

        std.process.exit(1);
    };
}

fn execute(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);

    if (args.len < 2) return help();

    if (std.mem.eql(u8, args[1], "--help") or
        std.mem.eql(u8, args[1], "-h"))
        return help();

    const cmd = std.meta.stringToEnum(
        Command,
        args[1],
    ) orelse return error.UnknownCommand;

    if (cmd == .help) return help();

    const privileged = std.os.linux.geteuid() == 0;

    if (privileged) switch (cmd) {
        .sync, .update, .clean => {},
        else => return error.RunAsNormalUser,
    };

    const uid = if (privileged)
        try std.fmt.parseInt(
            u32,
            init.environ_map.get("SUDO_UID") orelse
                return error.UseSudo,
            10,
        )
    else
        std.os.linux.getuid();

    if (privileged)
        try init.environ_map.put(
            "XBPS_ARCH",
            "x86_64-musl",
        );

    const env: Env = .{
        .io = init.io,
        .alloc = alloc,
        .uid = uid,
        .home = init.environ_map.get("HOME") orelse
            return error.MissingHome,
        .env_map = init.environ_map,
    };

    const params = args[2..];

    switch (cmd) {
        .help => unreachable,
        inline else => |tag| {
            try @field(Env, @tagName(tag))(env, params);
        },
    }
}

fn help() void {
    std.debug.print(
        \\Usage: xenv <command> [arguments...]
        \\
        \\  init              Initialize environment
        \\  shell             Enter environment
        \\  add PKG...        Add packages
        \\  remove PKG...     Remove packages
        \\  run CMD...        Execute command
        \\  sync [--force]    Synchronize packages
        \\  update            Update packages
        \\  list              List environments
        \\  clean --yes       Delete environment
        \\
    , .{});
}
