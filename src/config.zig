const std = @import("std");
pub const PackageSet = std.array_hash_map.String(void);

pub const filename = "xenv.zon";
name: ?[]const u8 = null,
packages: []const []const u8 = &.{},

/// Require a nonempty, single-line environment name.
pub fn validateName(value: []const u8) !void {
    if (value.len == 0 or std.mem.findAny(u8, value, "\x00\n\r") != null) return error.InvalidName;
}

/// Create xenv.zon without overwriting an existing file.
pub fn create(io: std.Io, name: ?[]const u8) !void {
    if (name) |value| try validateName(value);

    const f = std.Io.Dir.cwd().createFile(io, filename, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.ConfigExists,
        else => return err,
    };
    defer f.close(io);

    if (name == null) return f.writeStreamingAll(io, @embedFile("default.zon"));
    const config: @This() = .{ .name = name };
    try config.writeZon(io, f);
}

/// Parse xenv.zon and report syntax errors with source locations.
pub fn load(io: std.Io, a: std.mem.Allocator) !@This() {
    const src = std.Io.Dir.cwd().readFileAllocOptions(io, filename, a, .limited(1024 * 1024), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return error.ConfigNotFound,
        else => return err,
    };

    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(@This(), .{ .gpa = a, .arena = a, .source = src, .diagnostics = &diag }) catch |err| {
        if (err == error.ParseZon) diag.log(filename);
        return err;
    };
}

/// Atomically replace the project configuration.
pub fn save(self: @This(), io: std.Io) !void {
    var f = try std.Io.Dir.cwd().createFileAtomic(io, filename, .{ .replace = true });
    defer f.deinit(io);
    try self.writeZon(io, f.file);
    try f.replace(io);
}

/// Serialize the configuration as newline-terminated ZON.
fn writeZon(self: @This(), io: std.Io, file: std.Io.File) !void {
    var buf: [4096]u8 = undefined;
    var w = file.writer(io, &buf);
    try w.interface.print("{f}\n", .{std.zon.fmt(self, .{})});
    try w.interface.flush();
}

/// Validate package names and insert them in first-seen order.
pub fn insertPkgs(set: *PackageSet, a: std.mem.Allocator, items: []const []const u8) !void {
    for (items) |pkg| {
        if (pkg.len == 0 or pkg[0] == '-') return error.InvalidPackage;
        for (pkg) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._+-", c) == null)
                return error.InvalidPackage;
        }
        try set.put(a, pkg, {});
    }
}

/// Save package edits after checking additions against XBPS.
pub fn editPkgs(init: std.process.Init, args: []const []const u8, op: enum { add, remove }) !void {
    if (args.len == 0) return error.MissingPackages;

    const a = init.arena.allocator();
    var config = try load(init.io, a);
    var set: PackageSet = .empty;
    try insertPkgs(&set, a, config.packages);

    switch (op) {
        .add => {
            try insertPkgs(&set, a, args);
            try @import("xbps.zig").checkRepoPkgs(init, args);
        },
        .remove => for (args) |pkg| {
            _ = set.orderedRemove(pkg);
        },
    }

    config.packages = set.keys();
    try config.save(init.io);
}

/// Return sorted, unique package names for the manifest.
pub fn sortedPkgs(self: @This(), a: std.mem.Allocator) ![]const []const u8 {
    var set: PackageSet = .empty;
    try insertPkgs(&set, a, self.packages);

    const keys = try a.dupe([]const u8, set.keys());
    std.mem.sort([]const u8, keys, {}, struct {
        /// Compare package names in byte order.
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return keys;
}
