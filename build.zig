const std = @import("std");

const IntegrationGrep = struct {
    archive: std.Build.LazyPath,
    build_step: *std.Build.Step.Run,
};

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
    const grep_integration = buildGrepIntegration(b, target, optimize);
    const target_triple = rustTargetTriple(target.result);
    const host_triple = rustTargetTriple(b.graph.host.result);
    const host_grep = if (std.mem.eql(u8, target_triple, host_triple))
        grep_integration
    else
        buildGrepIntegration(b, b.graph.host, optimize);

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    linkGrepIntegration(exe_module, target.result, grep_integration.archive);
    exe_module.linkSystemLibrary("sqlite3", .{});
    exe_module.linkSystemLibrary("zstd", .{});
    const exe = b.addExecutable(.{ .name = "mi-harness", .root_module = exe_module });
    exe.step.dependOn(&grep_integration.build_step.step);
    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    b.step("run", "Run the harness").dependOn(&run_exe.step);

    // 单元测试根使用可复用模块，宿主与测试看到同一公开 API。
    linkGrepIntegration(mi_harness, target.result, grep_integration.archive);
    const tests = b.addTest(.{ .root_module = mi_harness });
    tests.step.dependOn(&grep_integration.build_step.step);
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
    live_tests.step.dependOn(&host_grep.build_step.step);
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

    const bench_module = b.createModule(.{
        .root_source_file = b.path("benchmark/main.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "mi_harness", .module = mi_harness }},
    });
    const bench = b.addExecutable(.{ .name = "mi-harness-grep-benchmark", .root_module = bench_module });
    bench.step.dependOn(&host_grep.build_step.step);
    b.installArtifact(bench);
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    b.step("benchmark", "Run the embedded grep integration benchmark").dependOn(&run_bench.step);

    const test_step = b.step("test", "Run all tests (live tests skip unless KYMIDO_LIVE=1)");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_live_tests.step);
    test_step.dependOn(&run_host_tests.step);
    // Rust FFI 适配层的集成测试与 Zig 测试同属一个验证步骤，避免 CI 只看到 Zig 通过。
    const rust_tests = b.addSystemCommand(&.{ "cargo", "test", "--locked", "--target", host_triple, "--target-dir", "target" });
    rust_tests.setCwd(b.path("integration/grep"));
    rust_tests.step.dependOn(&host_grep.build_step.step);
    const rust_test_step = b.step("test-rust", "Run the Rust grep integration tests");
    rust_test_step.dependOn(&rust_tests.step);
    test_step.dependOn(rust_test_step);
}

fn buildGrepIntegration(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) IntegrationGrep {
    const triple = rustTargetTriple(target.result);
    const release = optimize != .debug;
    const build_step = b.addSystemCommand(&.{ "cargo", "build", "--locked", "--target", triple, "--target-dir", "target" });
    build_step.setCwd(b.path("integration/grep"));
    build_step.addFileInput(b.path("integration/grep/Cargo.toml"));
    build_step.addFileInput(b.path("integration/grep/Cargo.lock"));
    build_step.addFileInput(b.path("integration/grep/src/lib.rs"));
    if (release) build_step.addArg("--release");
    return .{
        .archive = b.path(b.fmt("integration/grep/target/{s}/{s}/libmi_harness_grep_ffi.a", .{ triple, if (release) "release" else "debug" })),
        .build_step = build_step,
    };
}

fn rustTargetTriple(target: std.Target) []const u8 {
    return switch (target.os.tag) {
        .linux => switch (target.cpu.arch) {
            .x86_64 => switch (target.abi) {
                .gnu => "x86_64-unknown-linux-gnu",
                .musl => "x86_64-unknown-linux-musl",
                else => @panic("embedded grep requires the Linux GNU or musl ABI"),
            },
            .aarch64 => switch (target.abi) {
                .gnu => "aarch64-unknown-linux-gnu",
                .musl => "aarch64-unknown-linux-musl",
                else => @panic("embedded grep requires the Linux GNU or musl ABI"),
            },
            else => @panic("embedded grep supports x86_64 and aarch64 Linux targets"),
        },
        .macos => switch (target.cpu.arch) {
            .x86_64 => "x86_64-apple-darwin",
            .aarch64 => "aarch64-apple-darwin",
            else => @panic("embedded grep supports x86_64 and aarch64 macOS targets"),
        },
        else => @panic("embedded grep currently supports Linux and macOS targets"),
    };
}

fn linkGrepIntegration(module: *std.Build.Module, target: std.Target, archive: std.Build.LazyPath) void {
    module.addObjectFile(archive);
    if (target.os.tag == .linux) {
        module.linkSystemLibrary("m", .{});
        module.linkSystemLibrary("pthread", .{});
        module.linkSystemLibrary("dl", .{});
        if (target.abi == .gnu) module.linkSystemLibrary("gcc_s", .{});
    }
    if (target.os.tag == .macos) {
        module.linkSystemLibrary("iconv", .{});
        module.linkSystemLibrary("resolv", .{});
    }
}
