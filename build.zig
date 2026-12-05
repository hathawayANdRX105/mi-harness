const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_module.linkSystemLibrary("sqlite3", .{});
    exe_module.linkSystemLibrary("zstd", .{});
    const exe = b.addExecutable(.{ .name = "mi-harness", .root_module = exe_module });
    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the harness");
    run_step.dependOn(&run_exe.step);

    // 单元测试根：src/root.zig 聚合 src/ 下所有模块的测试。
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    test_module.linkSystemLibrary("sqlite3", .{});
    test_module.linkSystemLibrary("zstd", .{});
    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);

    // 集成测试根：tests/live.zig 连真实端点（默认 skip，KYMIDO_LIVE=1 才跑）。
    // 单列一个测试目标而不是塞进 src/：集成测试是使用方，通过命名模块
    // mi_harness 引用 src/ 的类型，依赖方向与生产代码一致（tests → src）。
    const lib_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    lib_module.linkSystemLibrary("sqlite3", .{});
    lib_module.linkSystemLibrary("zstd", .{});
    const live_module = b.createModule(.{
        .root_source_file = b.path("tests/live.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    live_module.linkSystemLibrary("sqlite3", .{});
    live_module.linkSystemLibrary("zstd", .{});
    live_module.addImport("mi_harness", lib_module);
    const live_tests = b.addTest(.{ .root_module = live_module });
    const run_live_tests = b.addRunArtifact(live_tests);

    const test_step = b.step("test", "Run all tests (live tests skip unless KYMIDO_LIVE=1)");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_live_tests.step);
}
