//! 连真实端点（wildtoken / beam）的集成测试模板。
//!
//! 这些测试会发真实 HTTP 请求，慢且依赖外部服务，所以默认全部跳过：
//! 每个测试先要求 KYMIDO_LIVE=1，否则 SkipZigTest。
//!
//! 运行方式（build.zig 已把本文件并进默认 test 步骤）：
//!   zig build test                                   # 全部单元测试 + 本文件全 skip
//!   KYMIDO_LIVE=1 WILDTOKEN_API_KEY=<密钥> zig build test
//!   KYMIDO_LIVE=1 WILDTOKEN_API_KEY=<密钥> zig build test --summary all
//!
//! 可用环境变量（变量名统一在 src/config/env.zig 声明，这里只做间接引用）：
//!   KYMIDO_LIVE=1       强制运行（不设置就是 skip）
//!   WILDTOKEN_API_KEY   密钥（必填）
//!   KYMIDO_BASE_URL     端点，默认 http://127.0.0.1:3100/v1
//!   KYMIDO_LIVE_MODEL   模型名，默认 beam
//!
//! 环境变量通过 std.testing.environ 读取：测试 runner 在每个测试开始前
//! 把它设成本进程环境，这是测试里读 env 的官方途径。
//!
//! 注意：zig build 的缓存 key 不含环境变量。切换 KYMIDO_LIVE 后如果
//! 显示 "run test cached"，说明沿用了上一次的结果；删除 .zig-cache 或
//! 修改本文件内容后才会真正重跑。
//! 想看完整协议帧（含思维链分片），用 ACP 模式更直观：
//!   KYMIDO_HOME=$(mktemp -d) KYMIDO_CONFIG_CONTENT='...' ./zig-out/bin/mi-harness --acp

const std = @import("std");
const mi_harness = @import("mi_harness");

const Model = mi_harness.Model;
const OpenAiModel = mi_harness.OpenAiModel;
const Scheduler = mi_harness.Scheduler;
const Storage = mi_harness.Storage;
const tool = mi_harness.tool;
const env = mi_harness.env;

const io = std.testing.io;

/// 读单个环境变量；未设置返回 null。
fn envValue(allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
    return std.process.Environ.getAlloc(std.testing.environ, allocator, key) catch |err| switch (err) {
        // 未设置按 skip 处理；其余错误（OOM 等）向上抛，不伪装成 skip。
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
}

/// live 测试的连接配置；任一前提不满足就 skip。
const LiveConfig = struct {
    base_url: []const u8,
    api_key: []const u8,
    model_name: []const u8,
    arena: std.heap.ArenaAllocator,

    fn load() !?LiveConfig {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        // 所有权转移给返回值之前，任何退出路径都要释放 arena。
        // errdefer 只接 error 返回，return null 不触发，所以用标志位自己控制。
        var owned = false;
        defer if (!owned) arena.deinit();
        const a = arena.allocator();

        const force = (try envValue(a, env.live)) orelse return null;
        if (!std.mem.eql(u8, force, "1")) return null;

        const api_key = (try envValue(a, env.live_api_key)) orelse return null;
        const base_url = (try envValue(a, env.base_url)) orelse try a.dupe(u8, "http://127.0.0.1:3100/v1");
        const model_name = (try envValue(a, env.live_model)) orelse try a.dupe(u8, "beam");

        owned = true;
        return LiveConfig{
            .base_url = base_url,
            .api_key = api_key,
            .model_name = model_name,
            .arena = arena,
        };
    }

    fn deinit(self: *LiveConfig) void {
        self.arena.deinit();
    }

    /// 构造一个连真实端点的模型；返回堆上的 OpenAiModel，地址必须稳定（Model 借用 self）。
    fn openAi(self: *LiveConfig) !*OpenAiModel {
        const openai = try std.testing.allocator.create(OpenAiModel);
        openai.* = OpenAiModel.init(std.testing.allocator, io, .{
            .base_url = self.base_url,
            .api_key = self.api_key,
            .model = self.model_name,
        });
        return openai;
    }
};

/// 取 live 配置；前提不满足时 skip 当前测试。
fn requireLive() !LiveConfig {
    return (try LiveConfig.load()) orelse return error.SkipZigTest;
}

test "live：模型请求返回文本（与思维链）" {
    var live = try requireLive();
    defer live.deinit();

    const openai = try live.openAi();
    defer {
        openai.deinit();
        std.testing.allocator.destroy(openai);
    }
    const model = openai.model();

    const response = try model.request(std.testing.allocator, .{
        .history = &.{},
        .system = "You are a helpful assistant. Reply in one short sentence.",
        .tools = &.{},
    });
    defer response.deinit(std.testing.allocator);

    try std.testing.expect(response.text.len > 0);
    // beam 有思维链；别的模型可能没有，没有不算错，只打印前 80 字看看。
    if (response.reasoning) |reasoning| {
        std.debug.print("\n[live] reasoning 前 80 字: {s}\n", .{reasoning[0..@min(reasoning.len, 80)]});
    }
    std.debug.print("[live] 文本前 80 字: {s}\n", .{response.text[0..@min(response.text.len, 80)]});
}

/// 收集 sink 增量的模板。
/// 注意：model.zig 的契约是「增量切片只在回调期间有效」，
/// 这里必须立刻 dupe，不能把借用的切片存到回调返回之后。
const DeltaCollector = struct {
    deltas: std.ArrayList(Model.Delta) = .empty,

    fn onDelta(context: *anyopaque, delta: Model.Delta) void {
        const self: *DeltaCollector = @ptrCast(@alignCast(context));
        const owned: Model.Delta = switch (delta) {
            .text => |t| .{ .text = std.testing.allocator.dupe(u8, t) catch return },
            .reasoning => |r| .{ .reasoning = std.testing.allocator.dupe(u8, r) catch return },
        };
        self.deltas.append(std.testing.allocator, owned) catch return;
    }

    fn deinit(self: *DeltaCollector) void {
        for (self.deltas.items) |delta| switch (delta) {
            .text => |t| std.testing.allocator.free(t),
            .reasoning => |r| std.testing.allocator.free(r),
        };
        self.deltas.deinit(std.testing.allocator);
    }

    /// 把 text 增量按顺序拼起来。
    fn joinedText(self: DeltaCollector, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        for (self.deltas.items) |delta| switch (delta) {
            .text => |t| try out.appendSlice(allocator, t),
            else => {},
        };
        return out.toOwnedSlice(allocator);
    }
};

test "live：流式 sink 收到增量，拼接等于最终文本" {
    var live = try requireLive();
    defer live.deinit();

    const openai = try live.openAi();
    defer {
        openai.deinit();
        std.testing.allocator.destroy(openai);
    }
    const model = openai.model();

    var collector = DeltaCollector{};
    defer collector.deinit();

    const response = try model.request(std.testing.allocator, .{
        .history = &.{},
        .system = "You are a helpful assistant. Reply with one short sentence.",
        .tools = &.{},
        .sink = .{ .context = &collector, .onDelta = DeltaCollector.onDelta },
    });
    defer response.deinit(std.testing.allocator);

    // 一个 text 增量都没有，说明流式链路没通。
    var saw_text = false;
    for (collector.deltas.items) |delta| switch (delta) {
        .text => saw_text = true,
        else => {},
    };
    try std.testing.expect(saw_text);

    // 增量拼接必须等于最终文本：丢了分片或重复分片都会在这里暴露。
    const joined = try collector.joinedText(std.testing.allocator);
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings(response.text, joined);
    std.debug.print("[live] 收到 {d} 个增量\n", .{collector.deltas.items.len});
}

test "live：一个完整 turn，模型调用 read 读文件" {
    var live = try requireLive();
    defer live.deinit();

    // 隔离的历史目录 + 一个现成文件，供 read 工具读。
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const process_cwd = try std.process.currentPathAlloc(io, std.testing.allocator);
    defer std.testing.allocator.free(process_cwd);
    const cwd = try std.fs.path.resolveAlloc(std.testing.allocator, &.{ process_cwd, std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
    defer std.testing.allocator.free(cwd);

    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "the answer is 42\n" });

    const db_path = try std.fs.path.join(std.testing.allocator, &.{ cwd, "sessions.db" });
    defer std.testing.allocator.free(db_path);
    var storage = try Storage.open(std.testing.allocator, io, db_path);
    defer storage.deinit();
    const openai = try live.openAi();
    defer {
        openai.deinit();
        std.testing.allocator.destroy(openai);
    }
    const model = openai.model();

    var scheduler = Scheduler.init(std.testing.allocator, io, &storage, &model, tool.registry, 4);
    defer scheduler.deinit();
    const agent_id = try scheduler.create();
    try scheduler.setCwd(agent_id, cwd);

    var collector = DeltaCollector{};
    defer collector.deinit();

    const turn = try scheduler.runTurn(agent_id, "Read note.txt with the read tool and tell me the number in it.", .{
        .model = .{ .context = &collector, .onDelta = DeltaCollector.onDelta },
    }, .{});

    std.debug.print("[live] stop: {s}\n", .{@tagName(turn.reason)});
    try std.testing.expect(turn.reason == .completed);

    // 历史里必须有 tool_call(read) + tool_result，且结果包含 42。
    const agent = scheduler.getAgent(agent_id).?;
    var saw_read = false;
    var saw_42 = false;
    for (agent.records.items) |record| switch (record.part) {
        .tool_call => |call| if (std.mem.eql(u8, call.name, "read")) {
            saw_read = true;
        },
        .tool_result => |result| if (std.mem.indexOf(u8, result.output, "42") != null) {
            saw_42 = true;
        },
        else => {},
    };
    try std.testing.expect(saw_read);
    try std.testing.expect(saw_42);
}

// ---- 上下文压缩：分阶段 live 校验（~100k 字符历史，beam） ----

const Context = mi_harness.context;
const Agent = mi_harness.Agent;
const Record = mi_harness.Record;
const Part = mi_harness.Part;

fn liveFill(allocator: std.mem.Allocator, n: usize, ch: u8) ![]u8 {
    const buffer = try allocator.alloc(u8, n);
    @memset(buffer, ch);
    return buffer;
}

fn liveRecord(id: u64, part: Part) Record {
    return .{ .id = id, .parent_id = if (id == 0) null else id - 1, .turn_id = 1, .part = part };
}

test "live：S1/S2 发送视图对 100k 字符历史生效且请求成功" {
    var live = try requireLive();
    defer live.deinit();

    const openai = try live.openAi();
    defer {
        openai.deinit();
        std.testing.allocator.destroy(openai);
    }
    const model = openai.model();
    const a = std.testing.allocator;

    const big_output = try liveFill(a, 60_000, 'r');
    defer a.free(big_output);
    const filler = try liveFill(a, 40_000, 'f');
    defer a.free(filler);

    const history = [_]Record{
        liveRecord(1, .{ .input = "read big.txt" }),
        liveRecord(2, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"big.txt\"}" } }),
        liveRecord(3, .{ .tool_result = .{ .call_id = "c1", .output = big_output, .failed = false } }),
        liveRecord(4, .{ .turn_end = .completed }),
        liveRecord(5, .{ .input = filler }),
        liveRecord(6, .{ .assistant = "好的" }),
        liveRecord(7, .{ .turn_end = .completed }),
        liveRecord(8, .{ .input = "Reply with the single word: ok" }),
    };

    // 100k 字符 ≈ 25k token；窗口 30k → 占比 0.83，S1+S2 都启用。
    const options = Context.Options{ .window_tokens = 30_000 };
    const plan = Context.viewPlan(&history, options);
    try std.testing.expect(plan.budget_reduce);
    try std.testing.expect(plan.snip);

    const rewritten = (try Context.viewToolResult(a, &history, plan, 2)).?;
    defer a.free(rewritten);
    try std.testing.expect(std.mem.startsWith(u8, rewritten, "[snipped read:"));
    std.debug.print("\n[live] S1/S2 plan=(budget_reduce={} snip={}), stub: {s}\n", .{
        plan.budget_reduce, plan.snip, rewritten[0..@min(rewritten.len, 100)],
    });

    const response = try model.request(a, .{
        .history = &history,
        .system = "You are a helpful assistant.",
        .tools = &.{},
        .context_options = options,
    });
    defer response.deinit(a);
    try std.testing.expect(response.text.len > 0);
    std.debug.print("[live] S1/S2 请求成功，回复前 80 字: {s}\n", .{response.text[0..@min(response.text.len, 80)]});
}

test "live：S3 摘要检查点写入后，真实 turn 继续可用" {
    var live = try requireLive();
    defer live.deinit();

    const openai = try live.openAi();
    defer {
        openai.deinit();
        std.testing.allocator.destroy(openai);
    }
    const model = openai.model();
    const a = std.testing.allocator;

    const turn_text = try liveFill(a, 20_000, 't');
    defer a.free(turn_text);
    const reply_text = try liveFill(a, 10_000, 'a');
    defer a.free(reply_text);

    var agent = Agent{ .id = 1, .allocator = a };
    defer agent.deinit();
    var turn: u64 = 1;
    while (turn <= 3) : (turn += 1) {
        try agent.append(turn, .{ .input = turn_text });
        try agent.append(turn, .{ .assistant = reply_text });
        try agent.append(turn, .{ .turn_end = .completed });
    }

    // 90k 字符 ≈ 22.5k token；窗口 26k → 占比 0.86，只触发 S3。
    const options = Context.Options{ .window_tokens = 26_000 };
    const compacted = try Context.compactIfNeeded(a, &model, &agent, 4, 0, options, .{});
    try std.testing.expect(compacted);

    var summary_index: ?usize = null;
    for (agent.records.items, 0..) |record, i| {
        if (record.part == .summary) summary_index = i;
    }
    const summary_record = agent.records.items[summary_index.?];
    try std.testing.expect(summary_record.part.summary.until > 0);
    try std.testing.expect(summary_record.part.summary.text.len > 0);
    std.debug.print("\n[live] S3 检查点 until={d}，摘要前 120 字: {s}\n", .{
        summary_record.part.summary.until, summary_record.part.summary.text[0..@min(summary_record.part.summary.text.len, 120)],
    });

    // 压缩后用真实模型跑一个 turn：证明检查点视图可被端点接受。
    agent.context_options = options;
    const reason = agent.run(&model, &.{}, "Reply with the single word: ok", 2, .{}, .{}, .{ .io = io, .cwd = "." });
    try std.testing.expect(std.meta.activeTag(reason) == .completed);
    std.debug.print("[live] 压缩后 turn 完成，新增 {d} 条记录\n", .{agent.records.items.len - summary_index.? - 1});
}

test "live：S4 文件清单折叠（零模型）" {
    var live = try requireLive();
    defer live.deinit();

    const a = std.testing.allocator;
    const file_a = try liveFill(a, 30_000, 'x');
    defer a.free(file_a);
    const file_b = try liveFill(a, 30_000, 'y');
    defer a.free(file_b);
    const filler = try liveFill(a, 20_000, 'z');
    defer a.free(filler);

    var agent = Agent{ .id = 1, .allocator = a };
    defer agent.deinit();
    // 只有 2 个 turn：S3 的切点不存在；
    // 历史含 read 调用且窗口占比 > 0.9 → S4 折叠。
    try agent.append(1, .{ .input = "读两个文件" });
    try agent.append(1, .{ .tool_call = .{ .id = "r1", .name = "read", .arguments = "{\"path\":\"a.txt\"}" } });
    try agent.append(1, .{ .tool_result = .{ .call_id = "r1", .output = file_a, .failed = false } });
    try agent.append(1, .{ .tool_call = .{ .id = "r2", .name = "read", .arguments = "{\"path\":\"b.txt\"}" } });
    try agent.append(1, .{ .tool_result = .{ .call_id = "r2", .output = file_b, .failed = false } });
    try agent.append(1, .{ .turn_end = .completed });
    try agent.append(2, .{ .input = filler });
    try agent.append(2, .{ .assistant = "好的" });
    try agent.append(2, .{ .turn_end = .completed });

    // 总 80k 字符 ≈ 20k token；窗口 20k → 占比 > 1.0，越过 90%。
    const options = Context.Options{ .window_tokens = 20_000 };
    const compacted = try Context.compactIfNeeded(a, &modelStubForS4(), &agent, 3, 0, options, .{});
    try std.testing.expect(compacted);

    const last = agent.records.items[agent.records.items.len - 1];
    try std.testing.expect(std.mem.indexOf(u8, last.part.summary.text, "File inventory") != null);
    // N4 修复后折叠输出保留用户/assistant 对话文本，不只清单。
    try std.testing.expect(std.mem.indexOf(u8, last.part.summary.text, "读两个文件") != null);
    try std.testing.expect(std.mem.indexOf(u8, last.part.summary.text, "a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, last.part.summary.text, "b.txt") != null);
    std.debug.print("\n[live] S4 清单 until={d}，前 160 字: {s}\n", .{
        last.part.summary.until, last.part.summary.text[0..@min(last.part.summary.text.len, 160)],
    });
}

fn modelStubForS4() Model {
    return .{ .context = undefined, .request_fn = unreachableRequest };
}

fn unreachableRequest(context: *anyopaque, allocator: std.mem.Allocator, value: Model.Request) Model.CallError!Model.Response {
    _ = context;
    _ = allocator;
    _ = value;
    return error.Failed; // S4 是零模型阶段；被调到就说明阶梯顺序错了。
}

test "live：S5 整体重写（beam）" {
    var live = try requireLive();
    defer live.deinit();

    const openai = try live.openAi();
    defer {
        openai.deinit();
        std.testing.allocator.destroy(openai);
    }
    const model = openai.model();
    const a = std.testing.allocator;

    const text = try liveFill(a, 50_000, 'q');
    defer a.free(text);

    var agent = Agent{ .id = 1, .allocator = a };
    defer agent.deinit();
    // 2 个 turn（S3 无切点）+ 无 read 记录（S4 无可折叠）→ 只剩 S5。
    try agent.append(1, .{ .input = text });
    try agent.append(1, .{ .assistant = text });
    try agent.append(1, .{ .turn_end = .completed });
    try agent.append(2, .{ .input = text });
    try agent.append(2, .{ .assistant = "ok" });
    try agent.append(2, .{ .turn_end = .completed });

    // 100k 字符 ≈ 25k token；窗口 24k → 占比 > 1.0，越过 95%。
    const options = Context.Options{ .window_tokens = 24_000 };
    const compacted = try Context.compactIfNeeded(a, &model, &agent, 3, 0, options, .{});
    try std.testing.expect(compacted);

    const last = agent.records.items[agent.records.items.len - 1];
    try std.testing.expect(last.part.summary.text.len > 0);
    try std.testing.expect(!std.mem.startsWith(u8, last.part.summary.text, "File inventory"));
    std.debug.print("\n[live] S5 重写 until={d}，摘要前 160 字: {s}\n", .{
        last.part.summary.until, last.part.summary.text[0..@min(last.part.summary.text.len, 160)],
    });
}

test "live：压缩后模型能从摘要里取回关键事实" {
    var live = try requireLive();
    defer live.deinit();

    const openai = try live.openAi();
    defer {
        openai.deinit();
        std.testing.allocator.destroy(openai);
    }
    const model = openai.model();
    const a = std.testing.allocator;

    const filler_user = try liveFill(a, 20_000, 'x');
    defer a.free(filler_user);
    const filler_reply = try liveFill(a, 10_000, 'y');
    defer a.free(filler_reply);

    var agent = Agent{ .id = 1, .allocator = a, .context_options = .{ .window_tokens = 26_000 } };
    defer agent.deinit();

    // turn 1 放关键事实；后续 turn 全是填充，保证事实现落在「被摘要」的较早区间。
    // 用中性代号而不是密码：实测摘要模型会把密码类内容主动脱敏（另见报告）。
    try agent.append(1, .{ .input = "重要：项目部署代号是 ORANGE-42。之后的消息都是填充字符。" });
    try agent.append(1, .{ .assistant = "已记住 ORANGE-42。" });
    try agent.append(1, .{ .turn_end = .completed });
    var turn: u64 = 2;
    while (turn <= 4) : (turn += 1) {
        try agent.append(turn, .{ .input = filler_user });
        try agent.append(turn, .{ .assistant = filler_reply });
        try agent.append(turn, .{ .turn_end = .completed });
    }

    // 90k 字符 ≈ 22.5k token；窗口 26k → 占比 0.86，触发 S3（事实所在 turn 被摘要）。
    const compacted = try Context.compactIfNeeded(a, &model, &agent, 5, 0, agent.context_options, .{});
    try std.testing.expect(compacted);
    var summary_preview: []const u8 = "";
    for (agent.records.items) |record| switch (record.part) {
        .summary => |summary| summary_preview = summary.text,
        else => {},
    };
    std.debug.print("\n[live] 事实保留测试：检查点摘要前 120 字: {s}\n", .{summary_preview[0..@min(summary_preview.len, 120)]});

    // 压缩后用真实模型提问：答案只能来自摘要（事实所在 turn 已不在原文尾部）。
    const reason = agent.run(&model, &.{}, "项目部署代号是什么？只回答代号。", 2, .{}, .{}, .{ .io = io, .cwd = "." });
    try std.testing.expect(std.meta.activeTag(reason) == .completed);

    var answer: []const u8 = "";
    for (agent.records.items) |record| switch (record.part) {
        .assistant => |text| answer = text,
        else => {},
    };
    std.debug.print("[live] 压缩后回答: {s}\n", .{answer[0..@min(answer.len, 80)]});
    try std.testing.expect(std.mem.indexOf(u8, answer, "ORANGE-42") != null);
}
