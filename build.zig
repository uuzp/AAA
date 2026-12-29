const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const explicit_mode = b.option(std.lang.Optimize, "optimize", "debug, safe, fast, or small");
    const optimize: std.lang.Optimize = explicit_mode orelse switch (b.graph.release_mode) {
        .fast => .fast,
        .safe => .safe,
        else => .small,
    };

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // 启用 strip 将剥离符号，通常能够显著减小二进制体积
        .strip = optimize == .small,
    });

    const exe = b.addExecutable(.{
        .name = "aaa",
        .root_module = exe_module,
    });

    // 安装可执行文件（用于 `zig build install` 等）
    b.installArtifact(exe);

    // 支持 `zig build run`
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = explicit_mode orelse .debug,
    });

    const test_exe = b.addTest(.{
        .root_module = test_module,
    });

    const test_run = b.addRunArtifact(test_exe);
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&test_run.step);
}
