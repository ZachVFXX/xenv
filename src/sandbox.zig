const std = @import("std");
const linux = std.os.linux;
const Files = @import("filesystem.zig");
const shell_path = "/usr/bin:/bin";

/// Run a trusted command in the project root with access to host resources.
pub fn run(init: std.process.Init, files: Files, name: []const u8, args: []const []const u8) !void {
    if (args.len == 0 or args[0].len == 0) return error.MissingCommand;

    const home = init.environ_map.get("HOME") orelse return error.InvalidHome;
    try validateHome(home);
    const home_path = try files.allocator.dupeSentinel(u8, home, 0);

    try setupEnv(init.environ_map, files.root, name);
    try enterNamespaces(init.io);
    try setupRoot(files, home_path);
    return execCmd(init, args);
}

/// Require a path under /home without empty or relative components.
fn validateHome(home: []const u8) !void {
    const prefix = "/home/";
    if (!std.mem.startsWith(u8, home, prefix)) return error.InvalidHome;
    var parts = std.mem.splitScalar(u8, home[prefix.len..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return error.InvalidHome;
    }
}

/// Clear host build paths and set the project environment variables.
fn setupEnv(env: *std.process.Environ.Map, root: []const u8, name: []const u8) !void {
    const clear = [_][]const u8{ "LD_LIBRARY_PATH", "LD_PRELOAD", "LIBRARY_PATH", "CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "PKG_CONFIG_PATH", "PKG_CONFIG_LIBDIR", "OLDPWD" };
    for (clear) |key| _ = env.swapRemove(key);

    try env.put("PATH", shell_path);
    try env.put("PWD", "/project");
    try env.put("XENV_ROOT", root);
    try env.put("XENV_NAME", name);
}

/// Report a failed syscall with its operation, target and errno.
fn checkSyscall(rc: usize, op: []const u8, path: []const u8) !void {
    const err = linux.errno(rc);
    if (err == .SUCCESS) return;
    std.log.err("{s} {s} failed ({s})", .{ op, path, @tagName(err) });
    return error.NamespaceSetupFailed;
}

/// Write a namespace setting through procfs.
fn writeProc(io: std.Io, path: []const u8, data: []const u8) !void {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

/// Map one host UID or GID to the same namespace ID.
fn mapId(io: std.Io, path: []const u8, id: u32) !void {
    var buf: [64]u8 = undefined;
    try writeProc(io, path, try std.mem.print(&buf, "{d} {d} 1\n", .{ id, id }));
}

/// Configure parent-death handling and privilege limits for the sandbox command.
fn prctl(option: linux.PR, value: usize) !void {
    try checkSyscall(linux.prctl(@backingInt(option), value, 0, 0, 0), "prctl", @tagName(option));
}

/// Create user and mount namespaces with the original UID and GID.
fn enterNamespaces(io: std.Io) !void {
    const uid = linux.getuid();
    const gid = linux.getgid();
    if (uid == 0 or uid != linux.geteuid() or gid != linux.getegid()) return error.RunAsNormalUser;

    const parent = linux.getppid();
    try checkSyscall(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS), "unshare", "user + mount namespaces");
    try mapId(io, "/proc/self/uid_map", uid);
    // Linux requires unprivileged callers to disable setgroups before writing gid_map.
    try writeProc(io, "/proc/self/setgroups", "deny\n");
    try mapId(io, "/proc/self/gid_map", gid);

    // Kill the sandbox command if the parent that launched xenv exits.
    try prctl(.SET_PDEATHSIG, @backingInt(linux.SIG.KILL));
    // The parent could have exited before the death signal was armed.
    if (parent != linux.getppid()) return error.ParentExited;

    // Prevent exec from granting privileges through setuid, setgid or file capabilities.
    try prctl(.SET_NO_NEW_PRIVS, 1);

    // Keep mount changes from propagating back to the host.
    try checkSyscall(linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0), "make private", "/");
}

/// Add read-only protection while preserving existing mount restrictions.
fn setReadOnly(path: [:0]const u8, recursive: bool) !void {
    // The Zig wrapper omits the last two arguments: the attribute pointer and size.
    const Attr = extern struct {
        attr_set: u64 = 1, // MOUNT_ATTR_RDONLY
        attr_clr: u64 = 0,
        propagation: u64 = 0,
        userns_fd: u64 = 0,
    };
    const attr: Attr = .{};

    const rc = linux.syscall5(
        .mount_setattr,
        @bitCast(@as(isize, linux.AT.FDCWD)),
        @intFromPtr(path.ptr),
        if (recursive) linux.AT.RECURSIVE else 0,
        @intFromPtr(&attr),
        @sizeOf(Attr),
    );
    try checkSyscall(rc, "mount_setattr", path);
}

/// Bind a path or mount tree with the requested access mode.
fn bindMount(source: [:0]const u8, dest: [:0]const u8, mode: enum { read_only, tree_ro, tree_rw }) !void {
    const recursive = mode != .read_only;
    const flags: u32 = if (recursive) linux.MS.BIND | linux.MS.REC else linux.MS.BIND;
    try checkSyscall(linux.mount(source, dest, null, flags, 0), "bind", dest);
    if (mode != .tree_rw) try setReadOnly(dest, recursive);
}

/// Mount temporary storage with device and setuid support disabled.
fn mountTmpfs(path: [:0]const u8, options: [:0]const u8) !void {
    const flags = linux.MS.NOSUID | linux.MS.NODEV;
    try checkSyscall(linux.mount("tmpfs", path, "tmpfs", flags, @intFromPtr(options.ptr)), "tmpfs", path);
}

/// Mount host resources, switch roots and enter /project.
fn setupRoot(files: Files, home: [:0]const u8) !void {
    const io = files.io;
    const root = try files.allocator.dupeSentinel(u8, files.root, 0);
    const project = try files.allocator.dupeSentinel(u8, files.project, 0);

    // pivot_root requires a mount point, so bind the directory onto itself.
    try bindMount(root, root, .read_only);
    try checkSyscall(linux.chdir(root), "chdir", root);

    inline for (.{ "dev", "proc", "run" }) |dir| {
        const source = std.fmt.comptimePrint("/{s}", .{dir});
        try bindMount(source, dir, .tree_rw);
    }

    if (try Files.exists(io, "/sys")) {
        try bindMount("/sys", "sys", .tree_ro);
    } else {
        std.log.warn("Host /sys is unavailable", .{});
    }

    // The sticky bit limits who can delete files in the shared writable /tmp.
    try mountTmpfs("tmp", "mode=1777");
    try mountTmpfs("home", "mode=0755");
    // Drop the leading slash to resolve the target under the new root.
    try std.Io.Dir.cwd().createDirPath(io, home[1..]);
    try bindMount(home, home[1..], .tree_rw);
    try bindMount(project, "project", .tree_rw);
    try bindHostEtc(io, root);

    // Using "." twice stacks the old root on the new one until umount2 detaches it.
    try checkSyscall(linux.pivot_root(".", "."), "pivot_root", root);
    try checkSyscall(linux.umount2(".", linux.MNT.DETACH), "detach", "old root");
    try checkSyscall(linux.chdir("/project"), "chdir", "/project");
}

/// Bind selected host /etc files onto regular files only.
fn bindHostEtc(io: std.Io, root: []const u8) !void {
    inline for (.{ "passwd", "group", "resolv.conf", "localtime", "hosts" }) |file| {
        const source = std.fmt.comptimePrint("/etc/{s}", .{file});
        const dest = source[1..];
        const st = try std.Io.Dir.cwd().statFile(io, dest, .{ .follow_symlinks = false });
        if (st.kind != .file) {
            std.log.err("Expected a regular mount destination at {s}/{s}", .{ root, dest });
            return error.InvalidMountTarget;
        }
        try bindMount(source, dest, .read_only);
    }
}

/// Replace xenv, resolving bare commands only through the project PATH.
fn execCmd(init: std.process.Init, args: []const []const u8) !void {
    const io = init.io;
    const env = init.environ_map;
    const a = init.arena.allocator();

    if (std.mem.findScalar(u8, args[0], '/') != null)
        return std.process.replace(io, .{ .argv = args, .environ_map = env });

    // Zig searches the parent PATH even when replace receives a new environment.
    var dirs = std.mem.tokenizeScalar(u8, shell_path, ':');
    while (dirs.next()) |dir| {
        const path = try a.print("{s}/{s}", .{ dir, args[0] });
        const err = std.process.replace(io, .{
            .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = path } },
            .argv = args,
            .environ_map = env,
        });
        switch (err) {
            error.FileNotFound => continue,
            else => return err,
        }
    }

    std.log.err("Command '{s}' not found in /usr/bin or /bin", .{args[0]});
    return error.CommandNotFound;
}
