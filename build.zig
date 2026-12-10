const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mi_harness = b.addModule("mi_harness", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mi_harness.linkSystemLibrary("sqlite3", .{});
    mi_harness.linkSystemLibrary("zstd", .{});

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

    // 单元测试根使用可复用模块，宿主与测试看到同一公开 API。
    const tests = b.addTest(.{ .root_module = mi_harness });
    const run_tests = b.addRunArtifact(tests);

    // 集成测试根：tests/live.zig 连真实端点（默认 skip，KYMIDO_LIVE=1 才跑）。
    const live_module = b.createModule(.{
        .root_source_file = b.path("tests/live.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "mi_harness", .module = mi_harness }},
    });
    live_module.linkSystemLibrary("sqlite3", .{});
    live_module.linkSystemLibrary("zstd", .{});

    const live_tests = b.addTest(.{ .root_module = live_module });
    const run_live_tests = b.addRunArtifact(live_tests);

    const sqlite_test_module = b.createModule(.{
        .root_source_file = b.path("src/storage/sqlite.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    sqlite_test_module.linkSystemLibrary("sqlite3", .{});

    const host_module = b.createModule(.{
        .root_source_file = b.path("tests/host_runtime.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "mi_harness", .module = mi_harness },
            .{ .name = "sqlite_conn", .module = sqlite_test_module },
        },
    });
    host_module.linkSystemLibrary("sqlite3", .{});
    host_module.linkSystemLibrary("zstd", .{});
    const host_tests = b.addTest(.{ .root_module = host_module });
    const run_host_tests = b.addRunArtifact(host_tests);
    const test_host_step = b.step("test-host", "Test the embedded Harness Host API");
    test_host_step.dependOn(&run_host_tests.step);

    const test_step = b.step("test", "Run all tests (live tests skip unless KYMIDO_LIVE=1)");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_live_tests.step);
    test_step.dependOn(&run_host_tests.step);
}
