const std = @import("std");
const Self = @This();
const Io = std.Io;

pub const filename = "xenv.zon";

name: ?[]const u8 = null,
packages: []const []const u8 = &.{},

pub fn create(io: Io) !void {
    const file = try Io.Dir.cwd().createFile(io, filename, .{
        .exclusive = true,
    });
    defer file.close(io);

    try file.writeStreamingAll(io, @embedFile("default.zon"));
}

pub fn load(io: Io, alloc: std.mem.Allocator) !Self {
    const content = try Io.Dir.cwd().readFileAllocOptions(
        io,
        filename,
        alloc,
        .limited(1024 * 1024),
        .of(u8),
        0,
    );
    defer alloc.free(content);

    var diagnostics: std.zon.parse.Diagnostics = undefined;

    return std.zon.parse.fromSlice(Self, .{
        .gpa = alloc,
        .arena = alloc,
        .source = content,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon)
            diagnostics.log(filename);

        return err;
    };
}

pub fn save(self: Self, io: Io) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, filename, .{
        .replace = true,
    });
    defer file.deinit(io);

    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);

    try writer.interface.print("{f}\n", .{std.zon.fmt(self, .{})});
    try writer.interface.flush();

    try file.replace(io);
}

pub fn contains(self: Self, package: []const u8) bool {
    for (self.packages) |pkg| {
        if (std.mem.eql(u8, pkg, package))
            return true;
    }

    return false;
}

pub fn add(self: *Self, alloc: std.mem.Allocator, packages: []const []const u8) !void {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);

    try list.appendSlice(alloc, self.packages);

    for (packages) |pkg| {
        for (list.items) |existing| {
            if (std.mem.eql(u8, existing, pkg)) break;
        } else {
            try list.append(alloc, pkg);
            continue;
        }

        std.log.warn("Package '{s}' already exists", .{pkg});
    }

    self.packages = try list.toOwnedSlice(alloc);
}

pub fn remove(self: *Self, alloc: std.mem.Allocator, packages: []const []const u8) !void {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);

    try list.appendSlice(alloc, self.packages);

    for (packages) |pkg| {
        for (list.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing, pkg)) {
                _ = list.orderedRemove(i);
                break;
            }
        } else {
            std.log.warn("Package '{s}' not found", .{pkg});
        }
    }

    self.packages = try list.toOwnedSlice(alloc);
}
