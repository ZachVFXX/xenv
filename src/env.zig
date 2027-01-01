const std = @import("std");
const Files = @import("filesystem.zig");
const Config = @import("config.zig");
const sandbox = @import("sandbox.zig");
const xbps = @import("xbps.zig");

const Mode = enum {
    normal,
    force,
    update,
};

/// Sync the project environment and report completion.
pub fn sync(init: std.process.Init, files: Files, mode: Mode) !void {
    _ = try ensureSynced(init, files, mode);
    std.log.info("Environment synchronized", .{});
}

/// Run a command once the environment matches the config.
pub fn run(init: std.process.Init, files: Files, args: []const []const u8) !void {
    if (args.len == 0) return error.MissingCommand;
    const name = try ensureSynced(init, files, .normal);
    return sandbox.run(init, files, name, args);
}

/// Return the environment name, syncing as root when needed.
fn ensureSynced(init: std.process.Init, files: Files, mode: Mode) ![]const u8 {
    const arena = init.arena.allocator();
    const config = try Config.load(init.io, arena);
    const name = config.name orelse std.Io.Dir.path.basename(files.project);
    try Config.validateName(name);

    // Reordering packages in xenv.zon should not trigger a sync.
    const packages = try config.sortedPkgs(arena);
    const manifest = try std.mem.join(arena, "\n", packages);

    const guard = try files.lock();
    defer guard.close(init.io);

    const root = std.os.linux.geteuid() == 0;
    // Verify the full path in case two projects share a directory hash.
    if (try files.read("path")) |path| {
        if (!std.mem.eql(u8, path, files.project)) return error.ProjectMismatch;
    } else {
        if (!root) return error.SyncRequired;
        try files.write("path", files.project);
    }
    if (!std.mem.eql(u8, try files.read("name") orelse "", name)) {
        if (!root) return error.SyncRequired;
        try files.write("name", name);
    }

    if (mode == .normal and try Files.exists(init.io, files.root) and try Files.exists(init.io, files.home)) {
        if (try files.read("manifest")) |saved| {
            if (std.mem.eql(u8, saved, manifest)) return name;
        }
    }
    if (!root) return error.SyncRequired;

    // Leave the manifest absent if any step fails.
    try files.clearManifest();
    try files.prepInstall();
    try xbps.syncPkgs(init, files.root, packages, mode == .update);
    try files.prepMounts();
    try files.prepHome(init);
    try files.write("manifest", manifest);
    return name;
}

/// Print stored environments, package hashes and sync status.
pub fn list(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const store = try Files.storePath(init);
    var dir = std.Io.Dir.openDirAbsolute(io, store, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    const out = &stdout.interface;
    try out.print("{s:<20} {s:<16} {s}\n", .{ "NAME", "PACKAGE HASH", "PACKAGES" });

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var d = try dir.openDir(io, entry.name, .{});
        defer d.close(io);
        d.access(io, "root", .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };

        const name = d.readFileAlloc(io, "name", a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => entry.name,
            else => return err,
        };
        const manifest = d.readFileAlloc(io, "manifest", a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => {
                try out.print("{s:<20} {s:<16} pending sync\n", .{ name, "-" });
                continue;
            },
            else => return err,
        };

        const hash = std.hash.Wyhash.hash(0, manifest);
        std.mem.replaceScalar(u8, manifest, '\n', ' ');
        try out.print("{s:<20} {x:0>16} {s}\n", .{ name, hash, if (manifest.len == 0) "-" else manifest });
    }
    try out.flush();
}
