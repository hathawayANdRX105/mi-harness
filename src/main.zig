//! 最小入口：加载配置（ZON + env + args），一个 Agent，跑一个 turn，
//! 使用 OpenAI 兼容模型，JSONL 历史存放在 $KYMIDO_HOME 下。

const std = @import("std");
const Agent = @import("agent.zig");
const Model = @import("model.zig");
const Config = @import("config/root.zig");
const file = @import("config/file.zig");
const env = @import("config/env.zig");
const Scheduler = @import("runtime/scheduler.zig").Scheduler;
const Storage = @import("storage/storage.zig").Storage;

/// 未设 KYMIDO_PROMPT 时的默认输入。
const default_prompt = "Hello! Reply with one short sentence.";

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const gpa_allocator = gpa.allocator();

    // Arena 持有整个运行期的配置字符串。
    var arena = std.heap.ArenaAllocator.init(gpa_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var threaded: std.Io.Threaded = .init(gpa_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const cfg = try Config.load(allocator, io, init.environ, init.args);

    const api_key = (try env.read(allocator, init.environ, cfg.api_key_env)) orelse {
        std.debug.print("{s} is required\n", .{cfg.api_key_env});
        return error.MissingApiKey;
    };
    const prompt = (try env.read(allocator, init.environ, env.prompt)) orelse default_prompt;

    const model_name = cfg.currentModel() orelse {
        std.debug.print("config.models 不能为空\n", .{});
        return error.NoModels;
    };
    var openai = Model.OpenAiModel.init(gpa_allocator, io, .{
        .base_url = cfg.base_url,
        .api_key = api_key,
        .model = model_name,
    });
    defer openai.deinit();
    const model = openai.model();

    const data_dir = try file.rootDir(allocator, init.environ);
    std.Io.Dir.cwd().createDirPath(io, data_dir) catch |err| {
        std.debug.print("create data dir {s} failed: {s}\n", .{ data_dir, @errorName(err) });
        return err;
    };
    const dir = try std.Io.Dir.cwd().openDir(io, data_dir, .{});
    defer dir.close(io);
    var storage = Storage{ .io = io, .allocator = gpa_allocator, .dir = dir };

    var scheduler = Scheduler.init(gpa_allocator, &storage, &model, &.{}, cfg.max_iters);
    defer scheduler.deinit();

    const agent_id: u64 = 1;
    const loaded = try storage.loadHistory(agent_id, gpa_allocator);
    try scheduler.register(Agent.Agent.restore(gpa_allocator, agent_id, loaded));

    const reason = try scheduler.runTurn(agent_id, prompt);
    switch (reason) {
        .failed => |message| {
            std.debug.print("stop: failed: {s}\n", .{message});
            return error.TurnFailed;
        },
        else => printReason(reason),
    }

    const agent = scheduler.agents.get(agent_id).?;
    for (agent.records.items) |record| {
        switch (record.part) {
            .input => |text| std.debug.print("[input] {s}\n", .{text}),
            .reasoning => |text| std.debug.print("[reasoning] {s}\n", .{text}),
            .assistant => |text| std.debug.print("[assistant] {s}\n", .{text}),
            .tool_call => |call| std.debug.print("[tool_call] {s}({s})\n", .{ call.name, call.arguments }),
            .tool_result => |result| std.debug.print("[tool_result] {s} failed={}\n", .{ result.output, result.failed }),
            .turn_end => {},
        }
    }
}

fn printReason(reason: Agent.StopReason) void {
    switch (reason) {
        .completed => std.debug.print("stop: completed\n", .{}),
        .cancelled => std.debug.print("stop: cancelled\n", .{}),
        .max_iters => std.debug.print("stop: max_iters\n", .{}),
        .failed => |text| std.debug.print("stop: failed: {s}\n", .{text}),
    }
}
