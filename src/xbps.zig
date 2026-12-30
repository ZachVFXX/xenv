const std = @import("std");
const Config = @import("config.zig");
const Xbps = @This();
const PackageSet = Config.PackageSet;
const repo = "https://repo-default.voidlinux.org/current/musl";
const base_packages = [_][]const u8{ "base-container", "bash", "ca-certificates" };

init: std.process.Init,
root: []const u8,

/// Check requested packages against the host repository indexes.
pub fn checkRepoPkgs(init: std.process.Init, packages: []const []const u8) !void {
    const host = Xbps{ .init = init, .root = "/" };
    try init.environ_map.put("XBPS_ARCH", "x86_64-musl");

    for (packages) |pkg| {
        const result = try host.query(&.{ "-R", "--repository", repo, "-p", "pkgver", pkg });
        if (result.term.success()) continue;

        // A missing package gives exit status 2 with no diagnostic.
        if (result.term == .exited and result.term.exited == 2 and result.stderr.len == 0) {
            std.log.err("Package '{s}' not found in XBPS repositories", .{pkg});
        } else {
            std.log.err("Could not query XBPS for '{s}': {s}", .{ pkg, result.stderr });
        }
        return error.XbpsFailed;
    }
}

/// Reconcile installed packages with the base and project package sets.
pub fn syncPkgs(init: std.process.Init, root: []const u8, packages: []const []const u8, update: bool) !void {
    const xbps = Xbps{ .init = init, .root = root };
    const a = init.arena.allocator();
    try init.environ_map.put("XBPS_ARCH", "x86_64-musl");

    var wanted: PackageSet = .empty;
    try Config.insertPkgs(&wanted, a, &base_packages);
    try Config.insertPkgs(&wanted, a, packages);

    try xbps.installMissing(wanted.keys());
    try xbps.setInstallMode("manual", wanted.keys());
    try xbps.markUnwantedAuto(wanted);
    try xbps.removeOrphans();
    if (update) try xbps.runInstaller("-Su", &.{});
}

/// Install missing packages in a single transaction.
fn installMissing(self: Xbps, packages: []const []const u8) !void {
    const a = self.init.arena.allocator();
    var missing: std.ArrayList([]const u8) = .empty;

    for (packages) |pkg| {
        const result = try self.query(&.{ "-p", "pkgver", pkg });
        if (!result.term.success()) try missing.append(a, pkg);
    }

    if (missing.items.len > 0) try self.runInstaller("-S", missing.items);
}

/// Mark unrequested packages automatic so XBPS can retain dependencies.
fn markUnwantedAuto(self: Xbps, wanted: PackageSet) !void {
    var obsolete: PackageSet = .empty;
    var lines = std.mem.tokenizeScalar(u8, try self.listPkgs("-m"), '\n');

    while (lines.next()) |entry| {
        // Only the final hyphen separates a package name from its version.
        const i = std.mem.findScalarLast(u8, entry, '-') orelse return error.InvalidPackage;
        const pkg = entry[0..i];
        if (!wanted.contains(pkg)) try Config.insertPkgs(&obsolete, self.init.arena.allocator(), &.{pkg});
    }

    if (obsolete.count() > 0) try self.setInstallMode("auto", obsolete.keys());
}

/// Remove orphaned dependencies and verify none remain.
fn removeOrphans(self: Xbps) !void {
    if ((try self.listPkgs("-O")).len == 0) return;
    try self.executeCmd(&.{ "/usr/bin/xbps-remove", "-r", self.root, "-yo" }, &.{});
    if ((try self.listPkgs("-O")).len > 0) return error.RemovalIncomplete;
}

/// Run xbps-install with the shared cache and automatic confirmation.
fn runInstaller(self: Xbps, flags: []const u8, packages: []const []const u8) !void {
    try self.executeCmd(&.{ "/usr/bin/xbps-install", "-r", self.root, "-c", "/var/cache/xbps", "-R", repo, "-y", flags }, packages);
}

/// Mark packages as manually or automatically installed.
fn setInstallMode(self: Xbps, mode: []const u8, packages: []const []const u8) !void {
    try self.executeCmd(&.{ "/usr/bin/xbps-pkgdb", "-r", self.root, "-m", mode }, packages);
}

/// Run an XBPS command with inherited output and check its exit status.
fn executeCmd(self: Xbps, prefix: []const []const u8, packages: []const []const u8) !void {
    const a = self.init.arena.allocator();
    var child = try std.process.spawn(self.init.io, .{
        .argv = try std.mem.concat(a, []const u8, &.{ prefix, packages }),
        .environ_map = self.init.environ_map,
        .stdin = .ignore,
    });
    if (!(try child.wait(self.init.io)).success()) return error.XbpsFailed;
}

/// Return the package list selected by an XBPS query flag.
fn listPkgs(self: Xbps, flag: []const u8) ![]const u8 {
    const result = try self.query(&.{flag});
    if (!result.term.success()) {
        try std.Io.File.stderr().writeStreamingAll(self.init.io, result.stderr);
        return error.XbpsFailed;
    }
    return result.stdout;
}

/// Capture xbps-query output and exit status for this root.
fn query(self: Xbps, args: []const []const u8) !std.process.RunResult {
    const a = self.init.arena.allocator();
    const prefix = [_][]const u8{ "/usr/bin/xbps-query", "-r", self.root };
    return std.process.run(a, self.init.io, .{
        .argv = try std.mem.concat(a, []const u8, &.{ &prefix, args }),
        .environ_map = self.init.environ_map,
    });
}
