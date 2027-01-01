const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption([]const u8, "built_at", buildTime(b));

    const exe = b.addExecutable(.{
        .name = "xenv",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    exe.root_module.addOptions("build_options", options);
    b.installArtifact(exe);
    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();
}

/// Format the build time in UTC, allowing reproducible builds to pin it.
fn buildTime(b: *std.Build) []const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{
        .secs = if (b.graph.environ_map.get("SOURCE_DATE_EPOCH")) |value|
            std.fmt.parseInt(u64, value, 10) catch @panic("Invalid SOURCE_DATE_EPOCH")
        else
            @intCast(std.Io.Clock.real.now(b.graph.io).toSeconds()),
    };
    if (epoch.secs > 253402300799) @panic("SOURCE_DATE_EPOCH exceeds year 9999");

    const year = epoch.getEpochDay().calculateYearDay();
    const date = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return b.fmt("{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        year.year, @backingInt(date.month), date.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
}
