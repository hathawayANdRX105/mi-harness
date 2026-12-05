//! 入口：装配「配置 → 模型 → 存储 → 调度」，再挑一种方式跑起来。
//!
//! 两种运行模式：
//! - `--acp`：作为 ACP 服务端，stdin/stdout 收发 JSON-RPC（给编辑器等客户端用）
//! - 默认：CLI 单次运行，跑一个 turn，把记录打到 stderr
//!
//! 层次（自上而下）：
//!
//!   main（装配 + 选模式）
//!    ├─ acp.Server   传输层：JSON-RPC 帧 ↔ 方法调用
//!    ├─ CLI 打印      展示层：把记录打成人能读的文本
//!    └─ Scheduler     调度层：谁在什么时候跑一个 turn
//!         └─ Agent    工作流层：一个 turn 内部的循环
//!              └─ Model / Storage / Tool   外部资源
//!
//! ACP 和 CLI 是平级的两条入口，都只调 Scheduler，不直接驱动 Agent 的循环。

const std = @import("std");
const StopReason = @import("runtime/agent.zig").StopReason;
const Model = @import("model.zig").Model;
const OpenAiModel = @import("model.zig").OpenAiModel;
const loadConfig = @import("config/root.zig").load;
const file = @import("config/file.zig");
const env = @import("config/env.zig");
const AcpServer = @import("acp.zig").Server;
const acp_flag = @import("acp.zig").flag;
const acp_uds_flag = @import("acp.zig").uds_flag;
const tool_registry = @import("tool/root.zig").registry;
const Scheduler = @import("runtime/scheduler.zig").Scheduler;
const Storage = @import("storage/storage.zig").Storage;

/// 未设 KYMIDO_PROMPT 时的默认输入。
const default_prompt = "Hello! Reply with one short sentence.";

/// CLI 模式固定用 agent 1；ACP 模式下每个 session 一个 agent id。
const cli_agent_id: u64 = 1;

pub fn main(init: std.process.Init.Minimal) !void {
    // ── 1. 基础资源 ────────────────────────────────────────────────
    // gpa 负责长生命周期对象；arena 负责配置字符串，退出时一次性释放。
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const gpa_allocator = gpa.allocator();

    var arena = std.heap.ArenaAllocator.init(gpa_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var threaded: std.Io.Threaded = .init(gpa_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // ── 2. 配置 ────────────────────────────────────────────────────
    // 优先级从低到高：内置默认 < 用户 ZON < 项目 ZON < 环境变量 < 命令行。
    const cfg = try loadConfig(allocator, io, init.environ, init.args);

    // ── 3. 模型 ────────────────────────────────────────────────────
    // 单一渠道 + 多模型；密钥只从环境变量读，不落配置文件和命令行。
    const api_key = (try env.read(allocator, init.environ, cfg.api_key_env)) orelse {
        std.debug.print("{s} is required\n", .{cfg.api_key_env});
        return error.MissingApiKey;
    };
    const model_name = cfg.currentModel() orelse {
        std.debug.print("config.models 不能为空\n", .{});
        return error.NoModels;
    };
    var openai = OpenAiModel.init(gpa_allocator, io, .{
        .base_url = cfg.base_url,
        .api_key = api_key,
        .model = model_name,
    });
    defer openai.deinit();
    const model = openai.model();

    // ── 4. 存储 ────────────────────────────────────────────────────
    // 一个 SQLite 文件存全部会话；目录是 $KYMIDO_HOME。
    const data_dir = try file.rootDir(allocator, init.environ);
    std.Io.Dir.cwd().createDirPath(io, data_dir) catch |err| {
        std.debug.print("create data dir {s} failed: {s}\n", .{ data_dir, @errorName(err) });
        return err;
    };
    const db_path = try std.fs.path.join(allocator, &.{ data_dir, "sessions.db" });
    var storage = try Storage.open(gpa_allocator, io, db_path);
    defer storage.deinit();

    // ── 5. 调度 ────────────────────────────────────────────────────
    // 调度层只负责「注册 Agent / 跑一个 turn / 落盘」，循环逻辑在 Agent 里。
    // 工具注册表是硬编码的：工具不是编译项，也不需要用户配置。
    var scheduler = Scheduler.init(gpa_allocator, io, &storage, &model, tool_registry, cfg.max_iters);
    defer scheduler.deinit();
    // 压缩阈值按窗口占比触发；窗口与五档比例都来自配置层。
    scheduler.context_options = .{
        .window_tokens = cfg.context_window_tokens,
        .thresholds = .{
            .budget_reduce = cfg.context_ratio_reduce,
            .snip = cfg.context_ratio_snip,
            .microcompact = cfg.context_ratio_microcompact,
            .context_collapse = cfg.context_ratio_collapse,
            .auto_compact = cfg.context_ratio_auto_compact,
        },
    };

    // ── 6. 选模式 ──────────────────────────────────────────────────
    // ACP 模式把 stdin/stdout 全让给协议帧，普通输出一律不能有。
    const user_home = try env.read(allocator, init.environ, env.user_home);
    if (argValue(init.args, acp_uds_flag)) |path| return runAcpUds(gpa_allocator, io, &scheduler, path, user_home);
    if (hasFlag(init.args, acp_flag)) return runAcp(gpa_allocator, io, &scheduler, user_home);

    const prompt = (try env.read(allocator, init.environ, env.prompt)) orelse default_prompt;
    return runOnce(&scheduler, prompt);
}

/// ACP 模式：服务端循环读写 stdio，直到 stdin 关闭。
fn runAcp(allocator: std.mem.Allocator, io: std.Io, scheduler: *Scheduler, home_dir: ?[]const u8) !void {
    var server = AcpServer.init(allocator, io, scheduler);
    server.home_dir = home_dir;
    defer server.deinit();
    try server.run();
}

/// ACP over UDS：监听本机 socket，断开后继续接受下一条连接。
fn runAcpUds(
    allocator: std.mem.Allocator,
    io: std.Io,
    scheduler: *Scheduler,
    path: []const u8,
    home_dir: ?[]const u8,
) !void {
    var server = AcpServer.init(allocator, io, scheduler);
    server.home_dir = home_dir;
    defer server.deinit();
    try server.runUds(path);
}

/// CLI 的 sink：模型增量实时打到 stderr。
/// 前缀只在第一个分片前打一次，结尾由 finish 补换行。
const CliSink = struct {
    state: enum { idle, in_reasoning, in_text } = .idle,

    fn onDelta(context: *anyopaque, delta: Model.Delta) void {
        const self: *CliSink = @ptrCast(@alignCast(context));
        switch (delta) {
            .reasoning => |chunk| {
                if (self.state != .in_reasoning) {
                    std.debug.print("\n[reasoning] ", .{});
                    self.state = .in_reasoning;
                }
                std.debug.print("{s}", .{chunk});
            },
            .text => |chunk| {
                if (self.state != .in_text) {
                    std.debug.print("\n[assistant] ", .{});
                    self.state = .in_text;
                }
                std.debug.print("{s}", .{chunk});
            },
        }
    }

    fn finish(self: *CliSink) void {
        if (self.state != .idle) std.debug.print("\n", .{});
    }
};

/// CLI 模式：恢复历史 → 跑一个 turn → 增量实时打印；工具事件在发生时补打。
fn runOnce(scheduler: *Scheduler, prompt: []const u8) !void {
    try scheduler.restore(cli_agent_id);

    std.debug.print("[input] {s}\n", .{prompt});

    var sink = CliSink{};
    const turn = try scheduler.runTurn(cli_agent_id, prompt, .{ .model = .{ .context = &sink, .onDelta = CliSink.onDelta } }, .{});
    sink.finish();

    // 文本/思维链已实时打印；这里只补打 sink 覆盖不到的工具事件。
    for (turn.added) |record| switch (record.part) {
        .tool_call => |call| std.debug.print("[tool_call] {s}({s})\n", .{ call.name, call.arguments }),
        .tool_result => |result| std.debug.print("[tool_result] {s} failed={}\n", .{ result.output, result.failed }),
        else => {},
    };

    switch (turn.reason) {
        .failed => |message| {
            std.debug.print("stop: failed: {s}\n", .{message});
            return error.TurnFailed;
        },
        else => printReason(turn.reason),
    }
}

/// 命令行里是否出现了某个开关（目前只用于 `--acp`）。
/// 跳过 argv[0]：可执行文件自己的路径不算开关。
fn hasFlag(args: std.process.Args, flag: []const u8) bool {
    var it = args.iterate();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, flag)) return true;
    }
    return false;
}

/// 读取 `--flag value` 形式的下一个参数；缺失时返回 null。
fn argValue(args: std.process.Args, flag: []const u8) ?[]const u8 {
    var it = args.iterate();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, flag)) return it.next();
    }
    return null;
}

fn printReason(reason: StopReason) void {
    switch (reason) {
        .completed => std.debug.print("stop: completed\n", .{}),
        .cancelled => std.debug.print("stop: cancelled\n", .{}),
        .max_iters => std.debug.print("stop: max_iters\n", .{}),
        .failed => |text| std.debug.print("stop: failed: {s}\n", .{text}),
    }
}
