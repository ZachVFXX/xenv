const std = @import("std");
const Config = @import("config.zig");

const Self = @This();
const Io = std.Io;
const Dir = Io.Dir;
const Args = []const []const u8;

const Fs = @import("filesystem.zig");
const Xbps = @import("xbps.zig");
const bwrap = @import("bubblewrap.zig");
const Mode = enum { normal, force, update };
const validatePackage = Xbps.validatePackage;

io: Io,
alloc: std.mem.Allocator,
home: []const u8,
uid: u32,
env_map: *const std.process.Environ.Map,

fn fs(self: Self) Fs {
    return .{ .io = self.io, .alloc = self.alloc, .uid = self.uid };
}

fn xbps(self: Self) Xbps {
    return .{ .io = self.io, .alloc = self.alloc, .env_map = self.env_map };
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn init(self: Self, _: Args) !void {
    Config.create(self.io) catch |err| switch (err) {
        error.PathAlreadyExists => return error.ConfigAlreadyExists,
        else => return err,
    };

    std.log.info("Created {s}", .{Config.filename});
}

fn load(self: Self) !Config {
    return Config.load(self.io, self.alloc) catch |err| switch (err) {
        error.FileNotFound => return error.ConfigNotFound,
        else => return err,
    };
}

pub fn add(self: Self, args: Args) !void {
    if (args.len == 0)
        return error.MissingPackages;

    for (args) |pkg|
        try validatePackage(pkg);

    var config = try self.load();

    try config.add(self.alloc, args);
    try config.save(self.io);
}

pub fn remove(self: Self, args: Args) !void {
    if (args.len == 0)
        return error.MissingPackages;

    var config = try self.load();

    try config.remove(self.alloc, args);
    try config.save(self.io);
}

fn ensure(self: Self, config: Config, mode: Mode) ![]const u8 {
    const files = self.fs();
    const base = try files.project();
    const root = try files.fmt("{s}/root", .{base});
    const path = try files.cwd();
    const name = config.name orelse std.fs.path.basename(path);
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "\x00\n\r") != null)
        return error.InvalidArguments;

    const sorted = try self.alloc.dupe([]const u8, config.packages);
    std.mem.sort([]const u8, sorted, {}, lessThan);
    var n: usize = 0;
    for (sorted) |pkg| {
        try validatePackage(pkg);
        if (n > 0 and std.mem.eql(u8, sorted[n - 1], pkg)) continue;
        sorted[n] = pkg;
        n += 1;
    }
    const packages = sorted[0..n];
    const manifest = try std.mem.join(self.alloc, "\n", packages);
    const lock = try files.lockProject(base);
    defer lock.close(self.io);
    if (try files.readMeta(base, "path")) |old| {
        if (!std.mem.eql(u8, old, path)) return error.ProjectMismatch;
    } else {
        if (std.os.linux.geteuid() != 0) return error.SyncRequired;
        try files.writeMeta(base, "path", path);
    }

    const previous = try files.readMeta(base, "name") orelse "";
    if (std.os.linux.geteuid() == 0 and !std.mem.eql(u8, previous, name)) try files.writeMeta(base, "name", name);
    if (mode == .normal and try files.exists(root)) {
        if (try files.readMeta(base, "manifest")) |saved| {
            if (std.mem.eql(u8, saved, manifest)) return root;
        }
    }

    if (std.os.linux.geteuid() != 0) return error.SyncRequired;
    try files.invalidate(base);
    try files.copyKeys(root);
    try self.xbps().reconcile(root, packages, mode == .update);
    try files.prepareRoot(root);
    try files.writeMeta(base, "manifest", manifest);
    return root;
}

pub fn sync(self: Self, args: Args) !void {
    const force = args.len == 1 and
        std.mem.eql(u8, args[0], "--force");

    if (args.len > 0 and !force)
        return error.InvalidArguments;

    const config = try self.load();

    _ = try self.ensure(
        config,
        if (force) .force else .normal,
    );

    std.log.info("Environment synchronized", .{});
}

pub fn update(self: Self, _: Args) !void {
    const config = try self.load();

    _ = try self.ensure(config, .update);

    std.log.info("Environment updated", .{});
}

pub fn shell(self: Self, _: Args) !void {
    return self.run(&.{"/bin/bash"});
}

pub fn run(self: Self, args: Args) !void {
    if (args.len == 0) return error.MissingCommand;
    const config = try self.load();
    const root = try self.ensure(config, .normal);
    const directory = try self.fs().cwd();
    const name = config.name orelse std.fs.path.basename(directory);
    return bwrap.run(self.io, self.alloc, self.home, directory, root, name, args);
}

pub fn list(self: Self, _: Args) !void {
    const files = self.fs();
    const base = try files.store();
    var dir = Dir.openDirAbsolute(self.io, base, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(self.io);

    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(self.io, &buf);
    const out = &stdout.interface;
    try out.print("{s:<20} {s:<16} {s}\n", .{ "NAME", "PACKAGE HASH", "PACKAGES" });

    var iter = dir.iterate();
    while (try iter.next(self.io)) |entry| {
        if (entry.kind != .directory) continue;
        const prefix = try files.fmt("{s}/{s}", .{ base, entry.name });
        if (!try files.exists(try files.fmt("{s}/root", .{prefix}))) continue;

        const path = try files.readMeta(prefix, "path") orelse entry.name;
        const name = try files.readMeta(prefix, "name") orelse std.fs.path.basename(path);
        const manifest = try files.readMeta(prefix, "manifest") orelse {
            try out.print("{s:<20} {s:<16} pending sync\n", .{ name, "-" });
            continue;
        };
        const hash = std.hash.Wyhash.hash(0, manifest);
        try out.print("{s:<20} {x:0>16} ", .{ name, hash });
        for (manifest) |c| try out.writeByte(if (c == '\n') ' ' else c);
        if (manifest.len == 0) try out.writeAll("-");
        try out.writeByte('\n');
    }
    try out.flush();
}

pub fn clean(self: Self, args: Args) !void {
    if (args.len != 1 or !std.mem.eql(u8, args[0], "--yes"))
        return error.ConfirmationRequired;
    if (std.os.linux.geteuid() != 0) return error.UseSudo;
    try self.fs().clean();
    std.log.info("Environment removed", .{});
}
