const std = @import("std");
const Self = @This();
const Io = std.Io;
const Dir = Io.Dir;
const storage = "/var/lib/xenv";
io: Io,
alloc: std.mem.Allocator,
uid: u32,

pub fn fmt(self: Self, comptime format: []const u8, args: anytype) ![]const u8 {
    return self.alloc.print(format, args);
}

pub fn exists(self: Self, path: []const u8) !bool {
    Dir.accessAbsolute(self.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };

    return true;
}

pub fn cwd(self: Self) ![]const u8 {
    return std.process.currentPathAlloc(
        self.io,
        self.alloc,
    );
}

pub fn store(self: Self) ![]const u8 {
    return self.fmt("{s}/{d}", .{
        storage,
        self.uid,
    });
}

pub fn project(self: Self) ![]const u8 {
    const path = try self.cwd();
    const id = std.hash.Wyhash.hash(0, path);

    return self.fmt("{s}/{x}", .{
        try self.store(),
        id,
    });
}

pub fn lockProject(self: Self, base: []const u8) !Io.File {
    const path = try self.fmt("{s}/lock", .{base});
    if (std.os.linux.geteuid() == 0) {
        try Dir.cwd().createDirPath(self.io, base);
        try self.touch(path);
    } else if (!try self.exists(path)) return error.SyncRequired;
    return Dir.openFileAbsolute(self.io, path, .{
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => return error.EnvironmentBusy,
        else => return err,
    };
}

fn touch(self: Self, path: []const u8) !void {
    const f = Dir.cwd().createFile(self.io, path, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
    f.close(self.io);
}

pub fn writeMeta(self: Self, base: []const u8, key: []const u8, data: []const u8) !void {
    const path = try self.fmt("{s}/{s}", .{ base, key });
    var f = try Dir.cwd().createFileAtomic(self.io, path, .{ .replace = true });
    defer f.deinit(self.io);
    try f.file.writeStreamingAll(self.io, data);
    try f.replace(self.io);
}

pub fn invalidate(self: Self, base: []const u8) !void {
    Dir.deleteFileAbsolute(self.io, try self.fmt("{s}/manifest", .{base})) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn copyKeys(self: Self, root: []const u8) !void {
    const keys = try self.fmt("{s}/var/db/xbps/keys", .{root});
    var src = try Dir.openDirAbsolute(self.io, "/var/db/xbps/keys", .{ .iterate = true });
    defer src.close(self.io);
    try Dir.cwd().createDirPath(self.io, keys);
    var dst = try Dir.openDirAbsolute(self.io, keys, .{});
    defer dst.close(self.io);
    var iter = src.iterate();
    while (try iter.next(self.io)) |e| {
        if (e.kind == .file) try src.copyFile(e.name, dst, e.name, self.io, .{});
    }
}

pub fn readMeta(self: Self, base: []const u8, key: []const u8) !?[]const u8 {
    const file = try self.fmt("{s}/{s}", .{ base, key });
    return Dir.cwd().readFileAlloc(self.io, file, self.alloc, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

pub fn clean(self: Self) !void {
    const base = try self.project();
    const root = try self.fmt("{s}/root", .{base});

    if (!try self.exists(root)) return;

    const lock = try self.lockProject(base);
    defer lock.close(self.io);

    const path = try self.readMeta(base, "path") orelse return error.ProjectMismatch;

    if (!std.mem.eql(u8, path, try self.cwd())) return error.ProjectMismatch;
    if (std.os.linux.geteuid() != 0) return error.UseSudo;

    try self.checkMounts(root);
    try self.invalidate(base);
    try Dir.cwd().deleteTree(self.io, root);
}

fn checkMounts(self: Self, root: []const u8) !void {
    const mounts = try Dir.cwd().readFileAlloc(self.io, "/proc/self/mountinfo", self.alloc, .limited(16 * 1024 * 1024));
    var lines = std.mem.tokenizeScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        for (0..4) |_| _ = fields.next() orelse return error.InvalidMountInfo;
        const dest = fields.next() orelse return error.InvalidMountInfo;
        if (std.mem.startsWith(u8, dest, root) and (dest.len == root.len or dest[root.len] == '/'))
            return error.MountedRoot;
    }
}

pub fn prepareRoot(self: Self, root: []const u8) !void {
    for ([_][]const u8{ "home", "dev", "sys", "run", "proc", "tmp", "project", "etc" }) |dir|
        try Dir.cwd().createDirPath(self.io, try self.fmt("{s}/{s}", .{ root, dir }));
    for ([_][]const u8{ "hosts", "resolv.conf", "localtime" }) |key|
        try self.touch(try self.fmt("{s}/etc/{s}", .{ root, key }));
}
