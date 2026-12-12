//! grep 基准入口，直接调用内置工具，计时包含参数解析、遍历、搜索与结果拼接。

const std = @import("std");
const harness = @import("mi_harness");
const Tool = harness.Tool;

pub fn main(init: std.process.Init.Minimal) !void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(io, &output_buffer);

    var args = init.args.iterate();
    _ = args.next();
    const command = args.next() orelse return error.InvalidArguments;
    const grep = for (harness.tool.registry) |registered| {
        if (std.mem.eql(u8, registered.name, "grep")) break registered;
    } else return error.MissingGrep;

    if (std.mem.eql(u8, command, "schema")) {
        if (args.next() != null) return error.InvalidArguments;
        const json = try std.json.Stringify.valueAlloc(allocator, .{
            .name = grep.name,
            .description = grep.description,
            .parameters = grep.parameters,
        }, .{});
        try output.interface.writeAll(json);
        try output.interface.writeByte('\n');
        try output.interface.flush();
        return;
    }

    const is_search = std.mem.eql(u8, command, "search");
    if (!is_search and !std.mem.eql(u8, command, "bench")) return error.InvalidArguments;
    const cwd = args.next() orelse return error.InvalidArguments;
    const arguments = args.next() orelse return error.InvalidArguments;
    const iterations = if (is_search) 1 else if (args.next()) |text|
        try std.fmt.parseInt(usize, text, 10)
    else
        10;
    if (iterations == 0 or iterations > 10_000 or args.next() != null) return error.InvalidArguments;

    const call: Tool.Call = .{ .id = "benchmark", .name = "grep", .arguments = arguments };
    const env: Tool.Env = .{ .io = io, .cwd = cwd };
    if (is_search) {
        const result = try grep.invoke(allocator, call, env);
        const json = try std.json.Stringify.valueAlloc(allocator, .{
            .output = result.output,
            .failed = result.failed,
        }, .{});
        try output.interface.writeAll(json);
        try output.interface.writeByte('\n');
        try output.interface.flush();
        if (result.failed) return error.SearchFailed;
        return;
    }

    // 预热结果同时充当逐字节基准，比较不计入调用耗时。
    const first_start = std.Io.Clock.awake.now(io);
    const reference = try grep.invoke(allocator, call, env);
    const first_ns = first_start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
    const samples = try allocator.alloc(i96, iterations);
    var deterministic = true;
    var failed = reference.failed;
    for (samples) |*sample| {
        var iteration = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer iteration.deinit();
        const start = std.Io.Clock.awake.now(io);
        const result = try grep.invoke(iteration.allocator(), call, env);
        sample.* = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
        failed = failed or result.failed;
        deterministic = deterministic and result.failed == reference.failed and std.mem.eql(u8, result.output, reference.output);
    }

    std.mem.sortUnstable(i96, samples, {}, std.sort.asc(i96));
    const median_ns = if (iterations % 2 == 0)
        @divTrunc(samples[iterations / 2 - 1] + samples[iterations / 2], 2)
    else
        samples[iterations / 2];
    const json = try std.json.Stringify.valueAlloc(allocator, .{
        .iterations = iterations,
        .first_ns = first_ns,
        .min_ns = samples[0],
        .median_ns = median_ns,
        .max_ns = samples[iterations - 1],
        .output_bytes = reference.output.len,
        .failed = failed,
        .deterministic = deterministic,
    }, .{});
    try output.interface.writeAll(json);
    try output.interface.writeByte('\n');
    try output.interface.flush();
    if (failed or !deterministic) return error.BenchmarkFailed;
}
