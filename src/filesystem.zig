const std = @import("std");
const storage = "/var/lib/xenv";

io: std.Io,
allocator: std.mem.Allocator,
project: []const u8,
base: []const u8,
root: []const u8,
home: []const u8,

/// Keep the store and private home tied to the user who invoked sudo.
fn userId(init: std.process.Init) !u32 {
    if (std.os.linux.geteuid() != 0) return std.os.linux.getuid();
    return std.fmt.parseInt(u32, init.environ_map.get("SUDO_UID") orelse return error.UseSudo, 10);
}

/// Resolve the store for the invoking user.
pub fn storePath(init: std.process.Init) ![]const u8 {
    return init.arena.allocator().print("{s}/{d}", .{ storage, try userId(init) });
}

/// Derive environment paths from the current project directory.
pub fn open(init: std.process.Init) !@This() {
    const alloc = init.arena.allocator();
    const path = try std.process.currentPathAlloc(init.io, alloc);
    const base = try alloc.print("{s}/{x}", .{ try storePath(init), std.hash.Wyhash.hash(0, path) });

    return .{
        .io = init.io,
        .allocator = alloc,
        .project = path,
        .base = base,
        .root = try alloc.print("{s}/root", .{base}),
        .home = try alloc.print("{s}/home", .{base}),
    };
}

/// Append a relative path to the environment directory.
fn pathOf(self: @This(), suffix: []const u8) ![]const u8 {
    return self.allocator.print("{s}/{s}", .{ self.base, suffix });
}

/// Acquire an exclusive lock without waiting; close it to release.
pub fn lock(self: @This()) !std.Io.File {
    const path = try self.pathOf("lock");
    if (std.os.linux.geteuid() == 0) {
        try std.Io.Dir.cwd().createDirPath(self.io, self.base);
        try self.touch(path);
    }

    return std.Io.Dir.openFileAbsolute(self.io, path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => return error.EnvironmentBusy,
        error.FileNotFound => return error.SyncRequired,
        else => return err,
    };
}

/// Read a metadata file, returning null if absent.
pub fn read(self: @This(), key: []const u8) !?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(self.io, try self.pathOf(key), self.allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// Atomically replace one metadata file.
pub fn write(self: @This(), key: []const u8, data: []const u8) !void {
    var f = try std.Io.Dir.cwd().createFileAtomic(self.io, try self.pathOf(key), .{ .replace = true });
    defer f.deinit(self.io);
    try f.file.writeStreamingAll(self.io, data);
    try f.replace(self.io);
}

/// Remove the manifest to require a fresh sync.
pub fn clearManifest(self: @This()) !void {
    std.Io.Dir.deleteFileAbsolute(self.io, try self.pathOf("manifest")) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Delete the package root and private home, leaving the project intact.
pub fn clean(self: @This()) !void {
    if (!try exists(self.io, self.root) and !try exists(self.io, self.home)) return;
    if (std.os.linux.geteuid() != 0) return error.UseSudo;

    const guard = try self.lock();
    defer guard.close(self.io);

    const path = try self.read("path") orelse return error.ProjectMismatch;
    if (!std.mem.eql(u8, path, self.project)) return error.ProjectMismatch;
    try self.ensureUnmounted(self.root);
    try self.ensureUnmounted(self.home);

    try self.clearManifest();
    try std.Io.Dir.cwd().deleteTree(self.io, self.root);
    try std.Io.Dir.cwd().deleteTree(self.io, self.home);
}

/// Check an absolute path, propagating access errors.
pub fn exists(io: std.Io, path: []const u8) !bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };

    return true;
}

/// Create an empty file only if the path is unused.
fn touch(self: @This(), path: []const u8) !void {
    const f = std.Io.Dir.cwd().createFile(self.io, path, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
    f.close(self.io);
}

/// Reject mounts at or below the environment root.
fn ensureUnmounted(self: @This(), root: []const u8) !void {
    const mounts = try std.Io.Dir.cwd().readFileAlloc(self.io, "/proc/self/mountinfo", self.allocator, .limited(16 * 1024 * 1024));
    var lines = std.mem.tokenizeScalar(u8, mounts, '\n');

    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        // Field five in /proc/self/mountinfo is the mount point.
        for (0..4) |_| _ = fields.next() orelse return error.InvalidMountInfo;
        const dest = fields.next() orelse return error.InvalidMountInfo;
        // Require a path boundary so /root-old never matches /root.
        if (std.mem.startsWith(u8, dest, root) and (dest.len == root.len or dest[root.len] == '/'))
            return error.MountedRoot;
    }
}

/// Create /dev/shm and copy XBPS signing keys from the host.
pub fn prepInstall(self: @This()) !void {
    // Parallel Python bytecode compilation needs semaphores before /dev is mounted.
    try std.Io.Dir.cwd().createDirPath(self.io, try self.pathOf("root/dev/shm"));

    const keys = try self.pathOf("root/var/db/xbps/keys");
    var src = try std.Io.Dir.openDirAbsolute(self.io, "/var/db/xbps/keys", .{ .iterate = true });
    defer src.close(self.io);

    try std.Io.Dir.cwd().createDirPath(self.io, keys);
    var dst = try std.Io.Dir.openDirAbsolute(self.io, keys, .{});
    defer dst.close(self.io);

    var iter = src.iterate();
    while (try iter.next(self.io)) |e| {
        if (e.kind == .file) try src.copyFile(e.name, dst, e.name, self.io, .{});
    }
}

/// Keep the writable home outside the root managed by privileged XBPS scripts.
pub fn prepHome(self: @This(), init: std.process.Init) !void {
    const uid = try userId(init);
    const gid = try std.fmt.parseInt(u32, init.environ_map.get("SUDO_GID") orelse return error.UseSudo, 10);
    try self.write("passwd", try self.allocator.print("{s}xenv:x:{d}:{d}:xenv:/home/xenv:/bin/bash\n", .{
        try self.read("root/etc/passwd") orelse return error.FileNotFound, uid, gid,
    }));
    try self.write("group", try self.allocator.print("{s}xenv:x:{d}:\n", .{
        try self.read("root/etc/group") orelse return error.FileNotFound, gid,
    }));

    std.Io.Dir.createDirAbsolute(self.io, self.home, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try std.Io.Dir.openDirAbsolute(self.io, self.home, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(self.io);
    try dir.setPermissions(self.io, .fromMode(0o700));
    try dir.setOwner(self.io, uid, gid);
}

/// Create mount targets before the package root becomes read-only.
pub fn prepMounts(self: @This()) !void {
    for ([_][]const u8{ "home", "dev", "sys", "run", "proc", "tmp", "etc" }) |dir|
        try std.Io.Dir.cwd().createDirPath(self.io, try self.allocator.print("{s}/{s}", .{ self.root, dir }));

    try self.touch(try self.pathOf("root/etc/resolv.conf"));
}
