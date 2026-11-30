//! Agent：记录历史 + 驱动它的循环。
//! 循环就是 Agent 上的一个方法，直接读写自身 records —— 最小的 pi-from-scratch 形态。
//! Storage 与 Model 只读写这些类型。

const std = @import("std");
const Tool = @import("../tool/root.zig").Tool;
const Model = @import("../model.zig").Model;
const Context = @import("../context/root.zig");

const system_prompt = "You are a helpful coding agent.";

pub const StopReason = union(enum) {
    completed,
    cancelled,
    max_iters,
    failed: []const u8,
};

/// 压缩检查点：`id ≤ until` 的记录已由 `text` 摘要取代（发送视图跳过，
/// 落盘记录全量保留）。
pub const Summary = struct {
    until: u64,
    text: []const u8,
};

pub const Part = union(enum) {
    input: []const u8,
    /// 模型返回的思维链（reasoning_content / reasoning），只展示与落盘。
    reasoning: []const u8,
    assistant: []const u8,
    tool_call: Tool.Call,
    tool_result: Tool.Result,
    /// 压缩检查点；见 `Summary`。
    summary: Summary,
    turn_end: StopReason,
};

pub const Record = struct { id: u64, parent_id: ?u64, turn_id: u64, part: Part };

/// dispatch 产生的工具事件，给上层做展示/审批。
/// `result` 里的切片只在回调期间有效，要保留必须自己 copy。
pub const ToolEvent = union(enum) {
    call: Tool.Call,
    result: Tool.Result,
};

pub const ToolObserver = struct {
    context: *anyopaque,
    onEvent: *const fn (context: *anyopaque, event: ToolEvent) void,
};

/// 一个 turn 期间的上行观察者：模型增量 + 工具事件。
/// 两者都是观察，不参与控制流；传空结构就是完全不观察。
pub const Observer = struct {
    model: ?Model.Sink = null,
    tool: ?ToolObserver = null,
};

/// turn 级控制：取消标志由外层（ACP worker）持有，Agent 只在安全点检查。
pub const Control = struct {
    cancel: ?*const std.atomic.Value(bool) = null,

    fn cancelled(self: Control) bool {
        const flag = self.cancel orelse return false;
        return flag.load(.acquire);
    }
};

pub const Agent = struct {
    id: u64,
    records: std.ArrayList(Record) = .empty,
    next_id: u64 = 1,
    next_turn_id: u64 = 1,
    allocator: ?std.mem.Allocator = null,
    /// 压缩策略参数；默认值即可，测试注入小窗口验证触发。
    context_options: Context.Options = .initial,

    pub fn restore(allocator: std.mem.Allocator, id: u64, records: []Record) Agent {
        var next_id: u64 = 1;
        var next_turn: u64 = 1;
        for (records) |record| {
            next_id = @max(next_id, std.math.add(u64, record.id, 1) catch std.math.maxInt(u64));
            next_turn = @max(next_turn, std.math.add(u64, record.turn_id, 1) catch std.math.maxInt(u64));
        }

        return .{
            .id = id,
            .records = std.ArrayList(Record).fromOwnedSlice(records),
            .next_id = next_id,
            .allocator = allocator,
            .next_turn_id = next_turn,
        };
    }

    pub fn deinit(self: *Agent) void {
        const allocator = self.allocator orelse return;
        for (self.records.items) |record| deinitPart(allocator, record.part);
        self.records.deinit(allocator);
    }

    pub fn append(self: *Agent, turn_id: u64, part: Part) std.mem.Allocator.Error!void {
        const allocator = self.allocator orelse return error.OutOfMemory;
        const owned = try clonePart(allocator, part);
        errdefer deinitPart(allocator, owned);
        const parent_id: ?u64 = if (self.records.items.len == 0) null else self.records.items[self.records.items.len - 1].id;

        try self.records.append(allocator, .{ .id = self.next_id, .parent_id = parent_id, .turn_id = turn_id, .part = owned });
        self.next_id += 1;
    }

    /// 失败时把内存记录回滚到 `len`，保证与磁盘历史一致。
    pub fn rollbackTo(self: *Agent, len: usize) void {
        const allocator = self.allocator orelse return;
        var i = len;
        while (i < self.records.items.len) : (i += 1) deinitPart(allocator, self.records.items[i].part);
        self.records.shrinkRetainingCapacity(len);

        self.next_id = 1;
        self.next_turn_id = 1;
        for (self.records.items) |record| {
            self.next_id = @max(self.next_id, std.math.add(u64, record.id, 1) catch std.math.maxInt(u64));
            self.next_turn_id = @max(self.next_turn_id, std.math.add(u64, record.turn_id, 1) catch std.math.maxInt(u64));
        }
    }

    /// 一个 turn：请求 -> 有工具调用就执行 -> 重复，直到模型停止或用完迭代预算。
    /// `observer` 可选：把模型增量与工具事件实时交给上层（ACP 写帧、CLI 打印）。
    /// `env` 是工具执行环境（cwd 等），来自调度层。
    /// 循环本身不变——流式是观察，不是控制流。
    pub fn run(self: *Agent, model: *const Model, tools: []const Tool, input: []const u8, max_iters: u32, observer: Observer, control: Control, env: Tool.Env) StopReason {
        const allocator = self.allocator orelse return .{ .failed = "no allocator" };
        const turn_id = self.next_turn_id;

        self.next_turn_id += 1;
        // 压缩前先查取消：本轮还没落任何记录，直接返回，不产生只有 turn_end
        // 的空 turn（currentTurnStart/cutForTurns 都以 .input 为 turn 起点）。
        if (control.cancelled()) return .cancelled;

        // 压缩在 input 追加之前：切点按「已完成的 turn」算，待发送 input 只计入
        // 触发占比。压缩失败不阻塞对话（pi-from-scratch 同款安全默认）：
        // 只有取消终止 turn，其余错误记录后按原历史继续。
        _ = Context.compactIfNeeded(allocator, model, self, turn_id, Context.estimateTokens(input), self.context_options, control) catch |err| switch (err) {
            error.Cancelled => return .cancelled,
            else => blk: {
                std.debug.print("compact: {s}\n", .{@errorName(err)});
                break :blk false;
            },
        };
        self.append(turn_id, .{ .input = input }) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });

        var iter: u32 = 0;
        while (iter < max_iters) : (iter += 1) {
            if (control.cancelled()) return self.failTurn(turn_id, .cancelled);

            const response = model.request(allocator, .{
                .history = self.records.items,
                .sink = observer.model,
                .cancel = control.cancel,
                .system = system_prompt,
                .tools = tools,
                .context_options = self.context_options,
            }) catch |err| switch (err) {
                // 流式读循环里的取消：不再继续，按 cancelled 收尾。
                error.Cancelled => return self.failTurn(turn_id, .cancelled),
                else => return self.failTurn(turn_id, .{ .failed = @errorName(err) }),
            };
            defer response.deinit(allocator);

            if (response.reasoning) |reasoning| {
                self.append(turn_id, .{ .reasoning = reasoning }) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });
            }
            // 空 assistant 文本不落盘；tool_calls 由 model 回放时合并成一条 assistant 消息。
            if (response.text.len != 0) {
                self.append(turn_id, .{ .assistant = response.text }) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });
            }
            for (response.tool_calls) |call| self.append(turn_id, .{ .tool_call = call }) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });

            if (response.tool_calls.len == 0) {
                self.append(turn_id, .{ .turn_end = .completed }) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });
                return .completed;
            }

            for (response.tool_calls) |call| {
                if (control.cancelled()) return self.failTurn(turn_id, .cancelled);
                self.dispatch(tools, turn_id, call, observer, env) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });
            }
        }

        return self.failTurn(turn_id, .max_iters);
    }

    /// 失败也要补 turn_end，避免历史停在 input/tool_result 上导致下一轮消息非法。
    fn failTurn(self: *Agent, turn_id: u64, reason: StopReason) StopReason {
        self.append(turn_id, .{ .turn_end = reason }) catch {};
        return reason;
    }

    fn dispatch(self: *Agent, tools: []const Tool, turn_id: u64, call: Tool.Call, observer: Observer, env: Tool.Env) std.mem.Allocator.Error!void {
        const allocator = self.allocator orelse return error.OutOfMemory;
        const tool = findTool(tools, call.name) orelse {
            const output = "tool not found";
            emitTool(observer, .{ .result = .{ .call_id = call.id, .output = output, .failed = true } });
            try self.append(turn_id, .{ .tool_result = .{ .call_id = call.id, .output = output, .failed = true } });
            return;
        };

        // 先告诉上层「要调这个工具」，再校验/执行；失败也会走到 result 事件。
        emitTool(observer, .{ .call = call });

        // 参数先过 schema：模型给错时把错误文本回给它，让它在下一轮纠正，
        // 而不是让工具实现去猜。校验失败不炸 turn。
        if (try validateArguments(allocator, tool, call.arguments)) |message| {
            defer allocator.free(message);
            emitTool(observer, .{ .result = .{ .call_id = call.id, .output = message, .failed = true } });
            try self.append(turn_id, .{ .tool_result = .{ .call_id = call.id, .output = message, .failed = true } });
            return;
        }

        const result = tool.invoke(allocator, call, env) catch |err| {
            const output = try std.fmt.allocPrint(allocator, "tool failed: {s}", .{@errorName(err)});
            defer allocator.free(output);
            emitTool(observer, .{ .result = .{ .call_id = call.id, .output = output, .failed = true } });
            try self.append(turn_id, .{ .tool_result = .{ .call_id = call.id, .output = output, .failed = true } });
            return;
        };
        defer allocator.free(result.call_id);
        defer allocator.free(result.output);

        emitTool(observer, .{ .result = result });
        try self.append(turn_id, .{ .tool_result = .{ .call_id = result.call_id, .output = result.output, .failed = result.failed } });
    }
};

fn emitTool(observer: Observer, event: ToolEvent) void {
    if (observer.tool) |tool| tool.onEvent(tool.context, event);
}

fn findTool(tools: []const Tool, name: []const u8) ?Tool {
    for (tools) |tool| if (std.mem.eql(u8, tool.name, name)) return tool;
    return null;
}

/// 按工具的 schema 校验模型给出的 arguments。
/// 返回 null 表示合法；否则返回错误说明（调用方负责 free）。
/// 只校验必需字段的缺失与类型；未知字段放行（有的模型会多给，交给工具实现自己处理）。
fn validateArguments(allocator: std.mem.Allocator, tool: Tool, arguments: []const u8) std.mem.Allocator.Error!?[]u8 {
    // 解析结果只在本次校验里用，挂在局部 arena 上；返回的错误文案才用调用方
    // 的 allocator，避免把整棵 JSON 树带进 agent 的长生命周期内存。
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), arguments, .{}) catch
        return try std.fmt.allocPrint(allocator, "invalid arguments: not valid JSON", .{});
    if (parsed != .object)
        return try std.fmt.allocPrint(allocator, "invalid arguments: must be a JSON object", .{});

    for (tool.parameters.required) |name| {
        const value = parsed.object.get(name) orelse
            return try std.fmt.allocPrint(allocator, "invalid arguments: missing \"{s}\"", .{name});

        // required 里的字段没有对应的 properties 定义：工具 schema 自身写错了。
        // 存在性已经检查过，类型校验只能跳过——打个 stderr 让工具作者看见。
        const property: ?Tool.Parameters.Property = for (tool.parameters.properties) |p| {
            if (std.mem.eql(u8, p.name, name)) break p;
        } else null;
        const kind = (property orelse {
            std.debug.print("tool {s}: required 字段 {s} 缺少 properties 定义，类型校验被跳过\n", .{ tool.name, name });
            continue;
        }).kind;
        const matches = switch (kind) {
            .string => value == .string,
            .integer => value == .integer,
            .boolean => value == .bool,
        };
        if (!matches)
            return try std.fmt.allocPrint(allocator, "invalid arguments: \"{s}\" must be {s}", .{ name, kind.jsonName() });
    }
    return null;
}

pub fn clonePart(allocator: std.mem.Allocator, part: Part) std.mem.Allocator.Error!Part {
    return switch (part) {
        .input => |text| .{ .input = try allocator.dupe(u8, text) },
        .reasoning => |text| .{ .reasoning = try allocator.dupe(u8, text) },
        .assistant => |text| .{ .assistant = try allocator.dupe(u8, text) },
        .tool_call => |call| .{ .tool_call = try cloneCall(allocator, call) },
        .tool_result => |result| blk: {
            const call_id = try allocator.dupe(u8, result.call_id);
            errdefer allocator.free(call_id);
            const output = try allocator.dupe(u8, result.output);
            break :blk .{ .tool_result = .{ .call_id = call_id, .output = output, .failed = result.failed } };
        },
        .summary => |summary| .{ .summary = .{ .until = summary.until, .text = try allocator.dupe(u8, summary.text) } },
        .turn_end => |reason| .{ .turn_end = switch (reason) {
            .failed => |text| .{ .failed = try allocator.dupe(u8, text) },
            else => reason,
        } },
    };
}

fn cloneCall(allocator: std.mem.Allocator, call: Tool.Call) std.mem.Allocator.Error!Tool.Call {
    const id = try allocator.dupe(u8, call.id);
    errdefer allocator.free(id);
    const name = try allocator.dupe(u8, call.name);
    errdefer allocator.free(name);
    const arguments = try allocator.dupe(u8, call.arguments);

    return .{ .id = id, .name = name, .arguments = arguments };
}

pub fn deinitPart(allocator: std.mem.Allocator, part: Part) void {
    switch (part) {
        .input, .reasoning, .assistant => |text| allocator.free(text),
        .tool_call => |call| {
            allocator.free(call.id);
            allocator.free(call.name);
            allocator.free(call.arguments);
        },
        .tool_result => |result| {
            allocator.free(result.call_id);
            allocator.free(result.output);
        },
        .summary => |summary| allocator.free(summary.text),
        .turn_end => |reason| switch (reason) {
            .failed => |text| allocator.free(text),
            else => {},
        },
    }
}

// ---- 测试 ----

fn testEnv() Tool.Env {
    return .{ .io = std.testing.io, .cwd = "." };
}

const FakeModel = struct {
    responses: []const Model.Response,
    index: usize = 0,

    fn request(context: *anyopaque, allocator: std.mem.Allocator, value: Model.Request) Model.CallError!Model.Response {
        _ = value;
        const self: *FakeModel = @ptrCast(@alignCast(context));
        if (self.index >= self.responses.len) return error.Failed;
        const response = self.responses[self.index];
        self.index += 1;
        // Agent 会按调用方所有权释放响应，所以替身也要返回堆上的深拷贝。
        return response.clone(allocator) catch return error.OutOfMemory;
    }
};

test "run：记录 reasoning，空 assistant 不落盘" {
    var fake = FakeModel{ .responses = &.{.{ .text = "", .reasoning = "think" }} };
    const model = Model{ .context = &fake, .request_fn = FakeModel.request };

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    const reason = agent.run(&model, &.{}, "hi", 3, .{}, .{}, testEnv());
    try std.testing.expect(std.meta.activeTag(reason) == .completed);
    try std.testing.expectEqual(@as(usize, 3), agent.records.items.len); // input, reasoning, turn_end
    try std.testing.expectEqualStrings("think", agent.records.items[1].part.reasoning);
    try std.testing.expect(std.meta.activeTag(agent.records.items[2].part) == .turn_end);
}

test "run：模型失败也补 turn_end" {
    var fake = FakeModel{ .responses = &.{} };
    const model = Model{ .context = &fake, .request_fn = FakeModel.request };

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    const reason = agent.run(&model, &.{}, "hi", 3, .{}, .{}, testEnv());
    try std.testing.expect(std.meta.activeTag(reason) == .failed);
    try std.testing.expectEqual(@as(usize, 2), agent.records.items.len); // input, turn_end
    try std.testing.expect(std.meta.activeTag(agent.records.items[1].part) == .turn_end);
}

test "validateArguments：缺必需字段、类型不对、格式不对都返回说明" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tool = Tool{
        .name = "read",
        .description = "",
        .risk = .read,
        .parameters = .{
            .properties = &.{
                .{ .name = "path", .kind = .string, .description = "file path" },
                .{ .name = "limit", .kind = .integer, .description = "max lines" },
            },
            .required = &.{"path"},
        },
    };

    try std.testing.expect(try validateArguments(a, tool, "{\"path\":\"a.txt\"}") == null);

    const missing = (try validateArguments(a, tool, "{}")).?;
    try std.testing.expectEqualStrings("invalid arguments: missing \"path\"", missing);

    const wrong = (try validateArguments(a, tool, "{\"path\":42}")).?;
    try std.testing.expectEqualStrings("invalid arguments: \"path\" must be string", wrong);

    const not_object = (try validateArguments(a, tool, "[1]")).?;
    try std.testing.expectEqualStrings("invalid arguments: must be a JSON object", not_object);

    const not_json = (try validateArguments(a, tool, "nope")).?;
    try std.testing.expectEqualStrings("invalid arguments: not valid JSON", not_json);
}

test "dispatch：参数不合法时回给模型一条 failed 结果，不执行工具" {
    const fake_invoke = struct {
        var called: bool = false;
        fn invoke(context: *anyopaque, allocator: std.mem.Allocator, call: Tool.Call, env: Tool.Env) Tool.Error!Tool.Result {
            _ = context;
            _ = env;
            called = true;
            return .{
                .call_id = allocator.dupe(u8, call.id) catch return error.OutOfMemory,
                .output = allocator.dupe(u8, "ok") catch return error.OutOfMemory,
                .failed = false,
            };
        }
    };

    const tool = Tool{
        .name = "read",
        .description = "",
        .risk = .read,
        .parameters = .{ .required = &.{"path"}, .properties = &.{.{ .name = "path", .kind = .string, .description = "" }} },
        .invoke_fn = fake_invoke.invoke,
    };
    fake_invoke.called = false;

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();
    try agent.append(1, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{}" } });
    try agent.dispatch(&.{tool}, 1, .{ .id = "c1", .name = "read", .arguments = "{}" }, .{}, testEnv());

    try std.testing.expect(!fake_invoke.called);
    try std.testing.expectEqual(@as(usize, 2), agent.records.items.len);
    const result = agent.records.items[1].part.tool_result;
    try std.testing.expect(result.failed);
    try std.testing.expectEqualStrings("invalid arguments: missing \"path\"", result.output);
}

test "dispatch：工具拿得到调度层给的 cwd" {
    const fake_invoke = struct {
        var seen: []const u8 = "";
        fn invoke(context: *anyopaque, allocator: std.mem.Allocator, call: Tool.Call, env: Tool.Env) Tool.Error!Tool.Result {
            _ = context;
            seen = env.cwd;
            return .{
                .call_id = allocator.dupe(u8, call.id) catch return error.OutOfMemory,
                .output = allocator.dupe(u8, "ok") catch return error.OutOfMemory,
                .failed = false,
            };
        }
    };

    const tool = Tool{ .name = "bash", .description = "", .risk = .write, .invoke_fn = fake_invoke.invoke };

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();
    try agent.dispatch(&.{tool}, 1, .{ .id = "c1", .name = "bash", .arguments = "{}" }, .{}, .{ .io = std.testing.io, .cwd = "/tmp/project" });
    try std.testing.expectEqualStrings("/tmp/project", fake_invoke.seen);
}

test "run：超阈值先写压缩检查点，再发本轮请求" {
    // 3 个历史 turn，每轮约 500 token；窗口 1200 → 占比 >80%，触发 S3。
    var turn_buffer: [1_000]u8 = undefined;
    @memset(turn_buffer[0..], 'x');
    var agent = Agent{ .id = 1, .allocator = std.testing.allocator, .context_options = .{ .window_tokens = 1_200 } };
    defer agent.deinit();

    var turn: u64 = 1;
    while (turn <= 3) : (turn += 1) {
        try agent.append(turn, .{ .input = &turn_buffer });
        try agent.append(turn, .{ .assistant = &turn_buffer });
        try agent.append(turn, .{ .turn_end = .completed });
    }

    // 第 1 次请求是摘要调用，第 2 次是本轮主请求。
    var fake = FakeModel{ .responses = &.{ .{ .text = "compacted summary" }, .{ .text = "done" } } };
    const model = Model{ .context = &fake, .request_fn = FakeModel.request };

    const reason = agent.run(&model, &.{}, "继续", 3, .{}, .{}, testEnv());
    try std.testing.expect(std.meta.activeTag(reason) == .completed);

    // 检查点应位于本轮 input 之前，until 是第一轮最后一条记录。
    var summary_index: ?usize = null;
    for (agent.records.items, 0..) |record, i| {
        if (record.part == .summary) {
            summary_index = i;
            break;
        }
    }
    try std.testing.expect(summary_index != null);
    try std.testing.expectEqual(@as(u64, 3), agent.records.items[summary_index.?].part.summary.until);
    try std.testing.expectEqualStrings("compacted summary", agent.records.items[summary_index.?].part.summary.text);
    // 检查点必须在本轮 input 之前（最后一条 input 即本轮）。
    var input_index: usize = 0;
    for (agent.records.items, 0..) |record, i| {
        if (record.part == .input) input_index = i;
    }
    try std.testing.expect(summary_index.? < input_index);
}
