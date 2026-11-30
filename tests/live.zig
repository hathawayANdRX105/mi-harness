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
//!   KYMIDO_HOME=$(mktemp -d) KYMIDO_CONFIG_CONTENT='...' ./zig-out/bin/kymido --acp

const std = @import("std");
const kymido = @import("kymido");

const Model = kymido.Model;
const OpenAiModel = kymido.OpenAiModel;
const Scheduler = kymido.Scheduler;
const Storage = kymido.Storage;
const tool = kymido.tool;
const env = kymido.env;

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

    // 隔离的历史目录 + 一个现成文件，供 read 工具读。iterate：session/list 要扫目录。
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const process_cwd = try std.process.currentPathAlloc(io, std.testing.allocator);
    defer std.testing.allocator.free(process_cwd);
    const cwd = try std.fs.path.resolveAlloc(std.testing.allocator, &.{ process_cwd, std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
    defer std.testing.allocator.free(cwd);

    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "the answer is 42\n" });

    var storage = Storage{ .io = io, .allocator = std.testing.allocator, .dir = tmp.dir };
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
