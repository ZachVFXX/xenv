const std = @import("std");
const Self = @This();
const Io = std.Io;
const Args = []const []const u8;

const repo = "https://repo-default.voidlinux.org/current/musl";
const base_pkg = &.{ "base-container", "bash", "ca-certificates" };

io: Io,
alloc: std.mem.Allocator,
env_map: *const std.process.Environ.Map,

pub fn validatePackage(pkg: []const u8) !void {
    if (pkg.len == 0 or pkg[0] == '-') return error.InvalidPackage;

    for (pkg) |c| {
        if (!std.ascii.isAlphanumeric(c) and
            std.mem.indexOfScalar(u8, "._+-", c) == null)
            return error.InvalidPackage;
    }
}

fn exec(self: Self, argv: Args) !void {
    var child = try std.process.spawn(self.io, .{
        .environ_map = self.env_map,
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });

    const term = try child.wait(self.io);

    switch (term) {
        .exited => |code| switch (code) {
            0 => {},
            75 => return error.EnvironmentBusy,
            else => return error.CommandFailed,
        },
        else => return error.CommandFailed,
    }
}

fn query(self: Self, root: []const u8, flag: []const u8) ![]const u8 {
    const result = try std.process.run(self.alloc, self.io, .{
        .environ_map = self.env_map,
        .argv = &.{ "/usr/bin/xbps-query", "-r", root, flag },
    });
    if (!result.term.success()) {
        std.log.err("{s}", .{result.stderr});
        return error.QueryFailed;
    }
    return result.stdout;
}

fn batch(self: Self, prefix: Args, pkgs: Args) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(self.alloc, prefix);
    try argv.appendSlice(self.alloc, pkgs);
    try self.exec(argv.items);
}

fn contains(items: Args, value: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, value)) return true;
    }
    return false;
}

pub fn reconcile(self: Self, root: []const u8, packages: Args, update: bool) !void {
    const a = self.alloc;
    var wanted: std.ArrayList([]const u8) = .empty;
    try wanted.appendSlice(a, base_pkg);
    for (packages) |pkg| {
        if (!contains(wanted.items, pkg)) try wanted.append(a, pkg);
    }

    var missing: std.ArrayList([]const u8) = .empty;
    for (wanted.items) |pkg| {
        const result = try std.process.run(a, self.io, .{
            .environ_map = self.env_map,
            .argv = &.{ "/usr/bin/xbps-query", "-r", root, "-p", "pkgver", pkg },
        });
        if (!result.term.success()) try missing.append(a, pkg);
    }

    const install = [_][]const u8{
        "/usr/bin/xbps-install", "-r",              root,
        "-c",                    "/var/cache/xbps", "-R",
        repo,
    };
    if (missing.items.len != 0)
        try self.batch(&(install ++ .{"-S"}), missing.items);

    try self.batch(&.{ "/usr/bin/xbps-pkgdb", "-r", root, "-m", "manual" }, wanted.items);

    var obsolete: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, try self.query(root, "-m"), '\n');
    while (lines.next()) |entry| {
        const i = std.mem.lastIndexOfScalar(u8, entry, '-') orelse return error.InvalidPackage;
        const pkg = entry[0..i];
        try validatePackage(pkg);
        if (!contains(wanted.items, pkg)) try obsolete.append(a, pkg);
    }
    if (obsolete.items.len != 0)
        try self.batch(&.{ "/usr/bin/xbps-pkgdb", "-r", root, "-m", "auto" }, obsolete.items);

    if ((try self.query(root, "-O")).len != 0) {
        try self.exec(&.{ "/usr/bin/xbps-remove", "-r", root, "-o" });
        if ((try self.query(root, "-O")).len != 0) return error.RemovalIncomplete;
    }
    if (update) try self.exec(&(install ++ .{"-Su"}));
}
