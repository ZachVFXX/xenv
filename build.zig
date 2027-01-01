const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const options = b.addOptions();

    options.addOption([]const u8, "version", @import("build.zig.zon").version);

    const epoch: u64 = if (b.graph.environ_map.get("SOURCE_DATE_EPOCH")) |value|
        std.fmt.parseInt(u64, value, 10) catch @panic("Invalid SOURCE_DATE_EPOCH")
    else
        @intCast(std.Io.Clock.real.now(b.graph.io).toSeconds());
    options.addOption(u64, "built_at", epoch);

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

    // Keep compilation unprivileged and elevate only the final copy
    const system = b.step("system-install", "Install xenv to /usr/local/bin/xenv with sudo");
    if (b.graph.environ_map.get("XENV_MODE") != null) {
        system.dependOn(&b.addFail("Exit xenv before running system-install. To build here, run 'zig build --release=safe', then exit and run 'sudo install -Dm755 zig-out/bin/xenv /usr/local/bin/xenv' on the host.").step);
    } else {
        const install = b.addSystemCommand(&.{ "/usr/bin/sudo", "--", "/usr/bin/install", "-Dm755" });
        install.addArtifactArg(exe);
        install.addArg("/usr/local/bin/xenv");
        system.dependOn(&install.step);
    }

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();
}
