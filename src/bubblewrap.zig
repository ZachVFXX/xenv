const std = @import("std");

pub fn run(io: std.Io, alloc: std.mem.Allocator, home: []const u8, directory: []const u8, root: []const u8, name: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);

    try argv.appendSlice(alloc, &.{
        "/usr/bin/bwrap",
        "--die-with-parent",

        // Isolated system packages.
        "--ro-bind",
        root,
        "/",

        // Hardware.
        "--dev-bind",
        "/dev",
        "/dev",
        "--proc",
        "/proc",
        "--ro-bind",
        "/sys",
        "/sys",

        // Desktop services.
        "--bind",
        "/run",
        "/run",

        // Temporary files.
        "--tmpfs",
        "/tmp",

        // Shared home and project.
        "--tmpfs",
        "/home",
        "--bind",
        home,
        home,
        "--bind",
        directory,
        "/project",

        // Host configuration.
        "--ro-bind",
        "/etc/passwd",
        "/etc/passwd",
        "--ro-bind",
        "/etc/group",
        "/etc/group",
        "--ro-bind",
        "/etc/resolv.conf",
        "/etc/resolv.conf",
        "--ro-bind",
        "/etc/localtime",
        "/etc/localtime",
        "--ro-bind",
        "/etc/hosts",
        "/etc/hosts",

        // Prevent dependency leakage.
        "--unsetenv",
        "LD_LIBRARY_PATH",
        "--unsetenv",
        "LD_PRELOAD",
        "--unsetenv",
        "LIBRARY_PATH",
        "--unsetenv",
        "CPATH",
        "--unsetenv",
        "C_INCLUDE_PATH",
        "--unsetenv",
        "CPLUS_INCLUDE_PATH",
        "--unsetenv",
        "PKG_CONFIG_PATH",
        "--unsetenv",
        "PKG_CONFIG_LIBDIR",

        // Environment variables.
        "--setenv",
        "PATH",
        "/usr/bin:/bin",
        "--setenv",
        "XENV_ROOT",
        root,
        "--setenv",
        "XENV_NAME",
        name,

        // Working directory.
        "--chdir",
        "/project",

        "--",
    });

    try argv.appendSlice(alloc, args);

    return std.process.replace(io, .{
        .argv = argv.items,
    });
}
