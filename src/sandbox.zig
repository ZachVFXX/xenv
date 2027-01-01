const std = @import("std");
const Files = @import("filesystem.zig");
const bwrap = "/usr/bin/bwrap";
const home = "/home/xenv";

/// Run a command with private processes, devices, runtime files and user data.
pub fn run(init: std.process.Init, files: Files, name: []const u8, args: []const []const u8) !void {
    if (args.len == 0 or args[0].len == 0) return error.MissingCommand;
    const linux = std.os.linux;
    if (linux.getuid() == 0 or linux.getuid() != linux.geteuid() or linux.getgid() != linux.getegid())
        return error.RunAsNormalUser;
    if (!try Files.exists(init.io, bwrap)) return error.BubblewrapMissing;

    const a = files.allocator;
    const passwd = try a.print("{s}/passwd", .{files.base});
    const group = try a.print("{s}/group", .{files.base});
    const project = try projectPath(a, files.project, init.environ_map.get("HOME") orelse "");
    const env = try setupEnv(init, name, project);

    // Outside the temporary mounts, create missing parents in a disposable layer.
    const tmp_parent = std.mem.startsWith(u8, project, "/home/") or std.mem.startsWith(u8, project, "/tmp/");
    const root_args: []const []const u8 = if (tmp_parent)
        &.{ "--ro-bind", files.root, "/" }
    else
        &.{ "--overlay-src", files.root, "--tmp-overlay", "/" };

    const prefix = [_][]const u8{
        bwrap,        "--die-with-parent", "--unshare-all",
        "--hostname", "xenv",
    };
    const mounts = [_][]const u8{
        "--dev",            "/dev",
        "--proc",           "/proc",
        "--tmpfs",          "/run",
        "--tmpfs",          "/tmp",
        "--tmpfs",          "/home",

        // Downloads need network access and DNS.
        "--share-net",      "--ro-bind",
        "/etc/resolv.conf", "/etc/resolv.conf",
        "--ro-bind",        passwd,
        "/etc/passwd",      "--ro-bind",
        group,              "/etc/group",

        "--bind",           files.home,
        home,               "--bind",
        files.project,      project,
        "--remount-ro",     "/",
        "--chdir",          project,
        "--",
    };

    return std.process.replace(init.io, .{
        .argv = try std.mem.concat(a, []const u8, &.{ &prefix, root_args, &mounts, args }),
        .environ_map = &env,
    });
}

/// Preserve the path relative to HOME while mounting only the project.
fn projectPath(a: std.mem.Allocator, path: []const u8, host_home: []const u8) ![]const u8 {
    const base = std.mem.trimEnd(u8, host_home, "/");
    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/home") or std.mem.eql(u8, path, base))
        return error.ProjectPathConflict;

    if (base.len > 0 and std.mem.startsWith(u8, path, base) and path[base.len] == '/')
        return a.print("{s}{s}", .{ home, path[base.len..] });

    if (std.mem.eql(u8, path, home) or std.mem.startsWith(u8, path, "/home/xenv/"))
        return error.ProjectPathConflict;
    return path;
}

/// Start with a clean environment so host credentials and tool paths stay outside.
fn setupEnv(init: std.process.Init, name: []const u8, project: []const u8) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(init.arena.allocator());
    for ([_][]const u8{ "TERM", "COLORTERM", "LANG", "LC_ALL", "NO_COLOR" }) |key| {
        if (init.environ_map.get(key)) |value| try env.put(key, value);
    }

    try env.put("HOME", home);
    try env.put("USER", "xenv");
    try env.put("LOGNAME", "xenv");
    try env.put("SHELL", "/bin/bash");
    try env.put("PATH", "/home/xenv/.local/bin:/usr/bin:/bin");
    try env.put("XDG_CACHE_HOME", "/home/xenv/.cache");
    try env.put("XDG_CONFIG_HOME", "/home/xenv/.config");
    try env.put("XDG_DATA_HOME", "/home/xenv/.local/share");
    try env.put("XDG_STATE_HOME", "/home/xenv/.local/state");
    try env.put("PWD", project);
    try env.put("XENV_ROOT", "/");
    try env.put("XENV_NAME", name);

    try env.put("PS1", "[\\h \\W]\\$ ");
    return env;
}
