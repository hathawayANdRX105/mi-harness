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

/// Agent 的会话状态。Turn 只是 `active_turn` 的执行载体，不拥有状态。
pub const AgentState = enum {
    idle,
    preparing,
    modeling,
    tooling,
    cancelling,
    persisting,
    archived,
};

/// 驱动 Agent 状态转移的事件。状态本身被动，事件由 runtime/ACP 适配器送入。
pub const AgentEvent = union(enum) {
    prompt_received,
    prepared,
    model_delta,
    model_response: struct { has_tool_calls: bool },
    tool_result,
    cancel_requested,
    turn_stopped,
    persist_done,
    persist_failed,
    archive_requested,
    unarchive_requested,
};

/// 纯转移表：返回 null 表示当前状态下该事件非法。
pub fn transition(state: AgentState, event: AgentEvent) ?AgentState {
    return switch (state) {
        .idle => switch (event) {
            .prompt_received => .preparing,
            .archive_requested => .archived,
            else => null,
        },
        .preparing => switch (event) {
            .prepared => .modeling,
            .cancel_requested => .cancelling,
            .turn_stopped => .persisting,
            else => null,
        },
        .modeling => switch (event) {
            .model_delta => .modeling,
            .model_response => |response| if (response.has_tool_calls) .tooling else .persisting,
            .cancel_requested => .cancelling,
            .turn_stopped => .persisting,
            else => null,
        },
        .tooling => switch (event) {
            .tool_result => .modeling,
            .cancel_requested => .cancelling,
            .turn_stopped => .persisting,
            else => null,
        },
        .cancelling => switch (event) {
            .turn_stopped => .persisting,
            else => null,
        },
        .persisting => switch (event) {
            .persist_done, .persist_failed => .idle,
            else => null,
        },
        .archived => switch (event) {
            .unarchive_requested => .idle,
            else => null,
        },
    };
}

/// 当前 turn 的执行载体。它不保存状态；状态在 Agent 上。
pub const ActiveTurn = struct {
    id: u64,
    cancel: std.atomic.Value(bool) = .{ .raw = false },
    /// 由外层设置；当前取 0 表示未记录时间。
    started_at: i64 = 0,
};

/// 会话元数据的运行时缓存；持久化仍由 Storage 负责。
pub const SessionMeta = struct {
    title: ?[]u8 = null,
    archived: bool = false,
    workspace_id: ?u64 = null,
    last_active_at: ?i64 = null,
};

pub const Snapshot = struct {
    state: AgentState,
    last_outcome: ?StopReason,
    archived: bool,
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
    /// 会话工作目录；由 Scheduler 在 session/new/load 时写入。
    cwd: ?[]u8 = null,
    /// 会话元数据缓存；持久化事实仍以 Storage 为准。
    meta: SessionMeta = .{},
    state: AgentState = .idle,
    /// 最近一次 turn 的终态；不是 AgentState 的一部分。
    last_outcome: ?StopReason = null,
    /// 当前 turn 载体；非空表示有 turn 正在执行或等待持久化。
    active_turn: ?ActiveTurn = null,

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
        if (self.cwd) |cwd| allocator.free(cwd);
        self.cwd = null;
        if (self.meta.title) |title| allocator.free(title);
        self.meta.title = null;
    }

    pub fn setCwd(self: *Agent, cwd: []const u8) !void {
        const allocator = self.allocator orelse return error.OutOfMemory;
        const owned = try allocator.dupe(u8, cwd);
        if (self.cwd) |old| allocator.free(old);
        self.cwd = owned;
    }

    pub fn setTitle(self: *Agent, title: []const u8) !void {
        const allocator = self.allocator orelse return error.OutOfMemory;
        const owned = if (title.len == 0) null else try allocator.dupe(u8, title);
        if (self.meta.title) |old| allocator.free(old);
        self.meta.title = owned;
    }

    pub fn setArchived(self: *Agent, archived: bool) void {
        self.meta.archived = archived;
        if (archived) {
            self.state = .archived;
        } else if (self.state == .archived) {
            self.state = .idle;
        }
    }

    /// 接受一个事件并推进状态；非法事件返回 null 且不改变状态。
    pub fn step(self: *Agent, event: AgentEvent) ?AgentState {
        const next = transition(self.state, event) orelse return null;
        self.state = next;
        return next;
    }

    /// `applyEvent` 是测试/兼容别名；控制流统一走 `step`。
    pub fn applyEvent(self: *Agent, event: AgentEvent) ?AgentState {
        return self.step(event);
    }

    /// 开始一个新 turn。Agent 单并发：只有 idle 能进入 preparing。
    pub fn beginTurn(self: *Agent) !u64 {
        if (self.state != .idle) return error.Busy;
        const turn_id = self.next_turn_id;
        self.next_turn_id += 1;
        self.active_turn = .{ .id = turn_id };
        if (self.step(.prompt_received) == null) return error.InvalidState;
        return turn_id;
    }

    /// 持久化成功后回到 idle，并把终态写入 last_outcome。
    pub fn finishTurn(self: *Agent, reason: StopReason) void {
        self.last_outcome = reason;
        self.active_turn = null;
        _ = self.step(.persist_done);
    }

    /// 持久化失败后也回到 idle；active_turn 必须清空，避免永久 Busy。
    pub fn failPersist(self: *Agent, reason: StopReason) void {
        self.last_outcome = reason;
        self.active_turn = null;
        _ = self.step(.persist_failed);
    }

    pub fn cancel(self: *Agent) bool {
        if (self.active_turn) |*turn| {
            turn.cancel.store(true, .release);
            return true;
        }
        return false;
    }

    pub fn turnCancelled(self: *const Agent) bool {
        if (self.active_turn) |turn| return turn.cancel.load(.acquire);
        return false;
    }

    /// 在写入任何记录前取消：直接回到 idle，不产生空 turn 或半截 summary。
    pub fn abortTurn(self: *Agent, reason: StopReason) void {
        self.last_outcome = reason;
        self.active_turn = null;
        self.state = .idle;
    }

    pub fn acknowledge(self: *Agent) void {
        self.last_outcome = null;
    }

    pub fn snapshot(self: *const Agent) Snapshot {
        return .{
            .state = self.state,
            .last_outcome = self.last_outcome,
            .archived = self.meta.archived,
        };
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

    /// 一个 turn：以 AgentState 驱动的显式事件循环。
    /// 每个状态分支只产生一个事件并交给 `step`，由转移表决定下一状态；
    /// 模型/工具的阻塞调用是状态的 entry action，不另建第二套 Turn 状态。
    pub fn run(self: *Agent, model: *const Model, tools: []const Tool, input: []const u8, max_iters: u32, observer: Observer, control: Control, env: Tool.Env) StopReason {
        const allocator = self.allocator orelse return .{ .failed = "no allocator" };
        const start_len = self.records.items.len;
        // 主线程可以先通过 Scheduler.tryStartAgentTurn 原子占用 Agent；
        // 直接调用 run 时仍然自行 beginTurn。
        const turn_id = if (self.state == .preparing and self.active_turn != null)
            self.active_turn.?.id
        else
            self.beginTurn() catch |err| return .{ .failed = @errorName(err) };

        var terminal: ?StopReason = null;
        var has_input = false;
        var iter: u32 = 0;
        var response_holder: ?Model.Response = null;
        defer if (response_holder) |response| response.deinit(allocator);

        while (true) {
            switch (self.state) {
                .preparing => {
                    if (control.cancelled() or self.turnCancelled()) {
                        self.rollbackTo(start_len);
                        self.abortTurn(.cancelled);
                        return .cancelled;
                    }
                    _ = Context.compactIfNeeded(allocator, model, self, turn_id, Context.estimateTokens(input), self.context_options, control) catch |err| switch (err) {
                        error.Cancelled => {
                            self.rollbackTo(start_len);
                            self.abortTurn(.cancelled);
                            return .cancelled;
                        },
                        else => blk: {
                            std.debug.print("compact: {s}\n", .{@errorName(err)});
                            break :blk false;
                        },
                    };
                    self.append(turn_id, .{ .input = input }) catch |err| {
                        terminal = .{ .failed = @errorName(err) };
                        _ = self.step(.turn_stopped);
                        continue;
                    };
                    has_input = true;
                    _ = self.step(.prepared);
                },
                .modeling => {
                    if (control.cancelled() or self.turnCancelled()) {
                        terminal = .cancelled;
                        _ = self.step(.cancel_requested);
                        continue;
                    }
                    if (iter >= max_iters) {
                        terminal = .max_iters;
                        _ = self.step(.turn_stopped);
                        continue;
                    }
                    iter += 1;

                    const response = model.request(allocator, .{
                        .history = self.records.items,
                        .sink = observer.model,
                        .cancel = control.cancel,
                        .system = system_prompt,
                        .tools = tools,
                        .context_options = self.context_options,
                    }) catch |err| switch (err) {
                        error.Cancelled => {
                            terminal = .cancelled;
                            _ = self.step(.cancel_requested);
                            continue;
                        },
                        else => {
                            terminal = .{ .failed = @errorName(err) };
                            _ = self.step(.turn_stopped);
                            continue;
                        },
                    };
                    response_holder = response;

                    if (response.reasoning) |reasoning| {
                        self.append(turn_id, .{ .reasoning = reasoning }) catch |err| {
                            terminal = .{ .failed = @errorName(err) };
                            _ = self.step(.turn_stopped);
                            continue;
                        };
                    }
                    if (response.text.len != 0) {
                        self.append(turn_id, .{ .assistant = response.text }) catch |err| {
                            terminal = .{ .failed = @errorName(err) };
                            _ = self.step(.turn_stopped);
                            continue;
                        };
                    }
                    for (response.tool_calls) |call| {
                        self.append(turn_id, .{ .tool_call = call }) catch |err| {
                            terminal = .{ .failed = @errorName(err) };
                            _ = self.step(.turn_stopped);
                            break;
                        };
                    }
                    if (terminal != null) continue;

                    if (response.tool_calls.len == 0) {
                        if (response_holder) |held| held.deinit(allocator);
                        response_holder = null;
                        terminal = .completed;
                        _ = self.step(.{ .model_response = .{ .has_tool_calls = false } });
                        continue;
                    }
                    _ = self.step(.{ .model_response = .{ .has_tool_calls = true } });
                },
                .tooling => {
                    const calls = if (response_holder) |response| response.tool_calls else &.{};
                    for (calls) |call| {
                        if (control.cancelled() or self.turnCancelled()) {
                            terminal = .cancelled;
                            _ = self.step(.cancel_requested);
                            break;
                        }
                        self.dispatch(tools, turn_id, call, observer, env) catch |err| {
                            terminal = .{ .failed = @errorName(err) };
                            _ = self.step(.turn_stopped);
                            break;
                        };
                    }
                    if (terminal != null) continue;
                    if (response_holder) |response| response.deinit(allocator);
                    response_holder = null;
                    _ = self.step(.tool_result);
                },
                .cancelling => {
                    _ = self.step(.turn_stopped);
                },
                .persisting => {
                    if (has_input) {
                        self.append(turn_id, .{ .turn_end = terminal orelse .{ .failed = "missing terminal reason" } }) catch {};
                    }
                    return terminal orelse .{ .failed = "missing terminal reason" };
                },
                .idle, .archived => return terminal orelse .{ .failed = "invalid agent state" },
            }
        }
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

test "Agent 状态机：状态平铺在 Agent，Turn 只保留载体" {
    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    try std.testing.expectEqual(AgentState.idle, agent.state);

    const turn_id = try agent.beginTurn();
    try std.testing.expectError(error.Busy, agent.beginTurn());
    try std.testing.expectEqual(AgentState.preparing, agent.state);
    try std.testing.expectEqual(turn_id, agent.active_turn.?.id);
    try std.testing.expect(agent.applyEvent(.model_delta) == null);

    try std.testing.expectEqual(AgentState.modeling, agent.applyEvent(.prepared).?);
    try std.testing.expectEqual(AgentState.tooling, agent.applyEvent(.{ .model_response = .{ .has_tool_calls = true } }).?);
    try std.testing.expectEqual(AgentState.modeling, agent.applyEvent(.tool_result).?);
    try std.testing.expectEqual(AgentState.persisting, agent.applyEvent(.{ .model_response = .{ .has_tool_calls = false } }).?);

    agent.finishTurn(.completed);
    try std.testing.expectEqual(AgentState.idle, agent.state);
    try std.testing.expect(agent.active_turn == null);
    try std.testing.expect(agent.last_outcome != null and std.meta.activeTag(agent.last_outcome.?) == .completed);
}

test "Agent 状态机：取消与归档路径" {
    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    _ = try agent.beginTurn();
    try std.testing.expect(agent.cancel());
    try std.testing.expectEqual(AgentState.cancelling, agent.applyEvent(.cancel_requested).?);
    try std.testing.expectEqual(AgentState.persisting, agent.applyEvent(.turn_stopped).?);
    agent.finishTurn(.cancelled);
    try std.testing.expectEqual(AgentState.idle, agent.state);

    try std.testing.expectEqual(AgentState.archived, agent.applyEvent(.archive_requested).?);
    try std.testing.expect(agent.applyEvent(.prompt_received) == null);
    try std.testing.expectEqual(AgentState.idle, agent.applyEvent(.unarchive_requested).?);
}

test "Agent 状态机：所有状态/事件组合都有明确结果" {
    const states = [_]AgentState{
        .idle, .preparing, .modeling, .tooling, .cancelling, .persisting, .archived,
    };
    const events = [_]AgentEvent{
        .prompt_received, .prepared, .model_delta, .{ .model_response = .{ .has_tool_calls = true } }, .tool_result, .cancel_requested, .turn_stopped, .persist_done, .persist_failed, .archive_requested, .unarchive_requested,
    };
    for (states) |state| {
        for (events) |event| {
            const next = transition(state, event);
            if (next) |value| {
                try std.testing.expect(@backingInt(value) <= @backingInt(AgentState.archived));
            }
        }
    }
}

test "run：压缩前取消不产生空 turn" {
    var cancel_flag: std.atomic.Value(bool) = .{ .raw = true };
    var fake = FakeModel{ .responses = &.{} };
    const model = Model{ .context = &fake, .request_fn = FakeModel.request };
    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    const reason = agent.run(&model, &.{}, "cancelled before input", 3, .{}, .{ .cancel = &cancel_flag }, testEnv());
    try std.testing.expect(std.meta.activeTag(reason) == .cancelled);
    try std.testing.expectEqual(@as(usize, 0), agent.records.items.len);
    try std.testing.expectEqual(AgentState.idle, agent.state);
    try std.testing.expect(agent.active_turn == null);
}
