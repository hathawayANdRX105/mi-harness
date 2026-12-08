//! Agent：会话记录历史 + 驱动它的状态机循环。
//! 分层：上方是状态机与记录类型，中间是 Agent 本体，下方是工具调度与记录拷贝
//! 的辅助函数。Storage 与 Model 只读写这些类型，不驱动循环。

const std = @import("std");
const Tool = @import("../tool/root.zig").Tool;
const Model = @import("../model.zig").Model;
const model_contract = @import("../model.zig");
const Context = @import("../context/root.zig");

/// 发给模型的系统提示词。
const system_prompt: []const u8 = "You are a helpful coding agent.";

// ---- 状态机：停止原因、状态、事件 ----

/// turn 的结局原因，落盘成 last_stop，驱动外部状态展示。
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

/// Agent 状态机的转移事件。
/// run 的循环只产生并消费 turn 内的一半：prepared / model_response /
/// tool_result / cancel_requested / turn_stopped，由 run 的双层 switch
/// 按状态 × 事件决定下一状态，会话级的一半 prompt_received / persist_done /
/// persist_failed / archive_requested / unarchive_requested 由公共方法直接
/// 实现，分别是 beginTurn、finishTurn、failPersist、setArchived。
pub const AgentEvent = union(enum) {
    prompt_received,
    prepared,
    model_response: struct { has_tool_calls: bool },
    tool_result,
    cancel_requested,
    turn_stopped,
    persist_done,
    persist_failed,
    archive_requested,
    unarchive_requested,
};

// ---- 会话与记录的载体类型 ----

/// 当前 turn 的执行载体。它不保存状态，状态在 Agent 上。
pub const ActiveTurn = struct {
    /// turn 序号，与 Record.turn_id 同源。
    id: u64,
    /// 取消位。外层置位，Agent 在安全点检查。
    cancel: std.atomic.Value(bool) = .{ .raw = false },
    /// 由外层设置，当前取 0 表示未记录时间。
    started_at: i64 = 0,
};

/// 会话元数据的运行时缓存，持久化仍由 Storage 负责。
pub const SessionMeta = struct {
    title: ?[]const u8 = null,
    archived: bool = false,
    workspace_id: ?u64 = null,
    last_active_at: ?i64 = null,
};

/// 给观察层读的状态快照。
pub const Snapshot = struct {
    state: AgentState,
    last_outcome: ?StopReason,
    archived: bool,
};

/// 压缩检查点：`id ≤ until` 的记录已由 `text` 摘要取代，发送视图跳过，
/// 落盘记录全量保留。
pub const Summary = struct {
    until: u64,
    text: []const u8,
};

/// 记录的种类与载荷。
pub const Part = union(enum) {
    input: []const u8,
    /// 模型返回的思维链，reasoning_content / reasoning，只展示与落盘。
    reasoning: []const u8,
    assistant: []const u8,
    tool_call: Tool.Call,
    tool_result: Tool.Result,
    /// 压缩检查点，见 `Summary`。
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

/// 一个 turn 期间的上行观察者：模型增量与工具事件。
/// 两者都是观察，不参与控制流，传空结构就是完全不观察。
pub const Observer = struct {
    model: ?Model.Sink = null,
    tool: ?ToolObserver = null,
};

// ---- turn 的观察、控制与上下文 ----

/// turn 级控制：取消标志由外层 ACP worker 持有，Agent 只在安全点检查。
pub const Control = struct {
    cancel: ?*const std.atomic.Value(bool) = null,
    /// 本轮模型覆盖；null 表示使用进程默认配置。
    model_config: ?model_contract.RequestConfig = null,

    fn cancelled(self: Control) bool {
        const flag = self.cancel orelse return false;
        return flag.load(.acquire);
    }
};

/// run 循环的上下文。它不是 FSM 状态，状态在 Agent 上。
/// 只装循环携带的临时量：turn 序号、回滚基线、结局原因、input 是否落盘、
/// 迭代计数、当前响应。响应内存在这里持有，turn 结束后释放。
const TurnCtx = struct {
    allocator: std.mem.Allocator,
    turn_id: u64,
    start_len: usize,
    terminal: ?StopReason = null,
    has_input: bool = false,
    iter: u32 = 0,
    response: ?Model.Response = null,

    fn deinitResponse(self: *TurnCtx) void {
        if (self.response) |response| response.deinit(self.allocator);
        self.response = null;
    }
};

// ---- Agent：记录历史 + 驱动状态机循环 ----

pub const Agent = struct {
    /// 会话 id，与 Storage 的 session 主键一致。
    id: u64,
    /// 会话记录，追加序。热历史在内存，落盘由 Storage 负责。
    records: std.ArrayList(Record) = .empty,
    /// 下一条记录的序号，session 内单调。
    next_id: u64 = 1,
    /// 下一个 turn 的序号。
    next_turn_id: u64 = 1,
    /// 记录内存的分配器。null 时所有写入直接 OutOfMemory。
    allocator: ?std.mem.Allocator = null,
    /// 压缩策略参数，默认值即可，测试注入小窗口验证触发。
    context_options: Context.Options = .initial,
    /// 会话工作目录，由 Scheduler 在 session/new/load 时写入。
    cwd: ?[]u8 = null,
    /// 会话元数据缓存，持久化事实仍以 Storage 为准。
    meta: SessionMeta = .{},
    /// 状态机当前状态。
    state: AgentState = .idle,
    /// 最近一次 turn 的终态，不是 AgentState 的一部分。
    last_outcome: ?StopReason = null,
    /// 当前 turn 载体，非空表示有 turn 正在执行或等待持久化。
    active_turn: ?ActiveTurn = null,

    /// 从已有历史重建会话。records 的所有权转给 Agent。
    pub fn restore(allocator: std.mem.Allocator, id: u64, records: []Record) Agent {
        var next_id: u64 = 1;
        var next_turn: u64 = 1;
        for (records) |record| {
            next_id = nextSeq(next_id, record.id);
            next_turn = nextSeq(next_turn, record.turn_id);
        }

        return .{
            .id = id,
            .records = std.ArrayList(Record).fromOwnedSlice(records),
            .next_id = next_id,
            .allocator = allocator,
            .next_turn_id = next_turn,
        };
    }

    /// 释放记录、cwd 与 title。重复调用安全。
    pub fn deinit(self: *Agent) void {
        const allocator = self.allocator orelse return;

        for (self.records.items) |record| deinitPart(allocator, record.part);
        self.records.deinit(allocator);

        if (self.cwd) |cwd| allocator.free(cwd);
        self.cwd = null;

        if (self.meta.title) |title| allocator.free(title);
        self.meta.title = null;
    }

    /// 设置会话工作目录，替换并释放旧值。
    pub fn setCwd(self: *Agent, cwd: []const u8) !void {
        const allocator = self.allocator orelse return error.OutOfMemory;
        const owned = try allocator.dupe(u8, cwd);
        if (self.cwd) |old| allocator.free(old);
        self.cwd = owned;
    }

    /// 设置会话标题。空串表示清空。
    pub fn setTitle(self: *Agent, title: []const u8) !void {
        const allocator = self.allocator orelse return error.OutOfMemory;
        const owned = if (title.len == 0) null else try allocator.dupe(u8, title);
        if (self.meta.title) |old| allocator.free(old);
        self.meta.title = owned;
    }

    /// 切换归档。归档态禁止开 turn，取消归档时回到 idle。
    pub fn setArchived(self: *Agent, archived: bool) void {
        self.meta.archived = archived;
        if (archived) {
            self.state = .archived;
        } else if (self.state == .archived) {
            self.state = .idle;
        }
    }

    /// 开始一个新 turn。Agent 单并发：只有 idle 能进入 preparing。
    pub fn beginTurn(self: *Agent) !u64 {
        if (self.state != .idle) return error.Busy;
        const turn_id = self.next_turn_id;
        self.next_turn_id += 1;
        self.active_turn = .{ .id = turn_id };
        self.state = .preparing;
        return turn_id;
    }

    /// 持久化成功后回到 idle，并把终态写入 last_outcome。
    pub fn finishTurn(self: *Agent, reason: StopReason) void {
        self.last_outcome = reason;
        self.active_turn = null;
        self.state = .idle;
    }

    /// 持久化失败后也回到 idle，active_turn 必须清空，避免永久 Busy。
    pub fn failPersist(self: *Agent, reason: StopReason) void {
        self.last_outcome = reason;
        self.active_turn = null;
        self.state = .idle;
    }

    /// 置当前 turn 的取消位。没有活动 turn 时返回 false。
    pub fn cancel(self: *Agent) bool {
        if (self.active_turn) |*turn| {
            turn.cancel.store(true, .release);
            return true;
        }
        return false;
    }

    /// 当前 turn 是否已被置取消位。
    pub fn turnCancelled(self: *const Agent) bool {
        if (self.active_turn) |turn| return turn.cancel.load(.acquire);
        return false;
    }

    /// 强制回到 idle，仅用于准入反转。准入成功但 worker 没跑起来时由
    /// Scheduler.abortAgentTurn 调用。run 内部的取消一律走
    /// cancelling→persisting，不经这里。
    pub fn abortTurn(self: *Agent, reason: StopReason) void {
        self.last_outcome = reason;
        self.active_turn = null;
        self.state = .idle;
    }

    /// 清除 last_outcome，表示终态已被上层读取。
    pub fn acknowledge(self: *Agent) void {
        self.last_outcome = null;
    }

    /// 导出状态快照，给观察层读。
    pub fn snapshot(self: *const Agent) Snapshot {
        return .{
            .state = self.state,
            .last_outcome = self.last_outcome,
            .archived = self.meta.archived,
        };
    }

    /// 追加一条记录。内嵌字符串深拷贝为 Agent 所有，记录链到上一条。
    pub fn append(self: *Agent, turn_id: u64, part: Part) std.mem.Allocator.Error!void {
        const allocator = self.allocator orelse return error.OutOfMemory;
        const owned = try deepDupePart(allocator, part);
        errdefer deinitPart(allocator, owned);

        const items = self.records.items;
        const parent_id: ?u64 = if (items.len == 0) null else items[items.len - 1].id;

        const record = Record{
            .id = self.next_id,
            .parent_id = parent_id,
            .turn_id = turn_id,
            .part = owned,
        };
        try self.records.append(allocator, record);
        self.next_id += 1;
    }

    /// 失败时把内存记录回滚到 `len`，保证与磁盘历史一致。
    pub fn rollbackTo(self: *Agent, len: usize) void {
        const allocator = self.allocator orelse return;

        var i = len;
        while (i < self.records.items.len) : (i += 1) {
            deinitPart(allocator, self.records.items[i].part);
        }
        self.records.shrinkRetainingCapacity(len);

        self.next_id = 1;
        self.next_turn_id = 1;
        for (self.records.items) |record| {
            self.next_id = nextSeq(self.next_id, record.id);
            self.next_turn_id = nextSeq(self.next_turn_id, record.turn_id);
        }
    }

    /// 一个 turn：状态机的显式事件循环。
    /// 每轮先做当前状态的工作，工作函数的返回值就是"刚发生了什么"事件，再由
    /// 双层 switch 按状态 × 事件决定下一状态，模型与工具的阻塞调用是各状态的
    /// 工作函数，不另建第二套 Turn 状态。
    pub fn run(
        self: *Agent,
        model: *const Model,
        tools: []const Tool,
        input: []const u8,
        max_iters: u32,
        observer: Observer,
        control: Control,
        env: Tool.Env,
    ) StopReason {
        const allocator = self.allocator orelse return .{ .failed = "no allocator" };

        // 主线程可以先通过 Scheduler.tryStartAgentTurn 原子占用 Agent，
        // 直接调用 run 时仍然自行 beginTurn。
        const turn_id = if (self.state == .preparing and self.active_turn != null)
            self.active_turn.?.id
        else
            self.beginTurn() catch |err| return .{ .failed = @errorName(err) };

        var ctx = TurnCtx{
            .allocator = allocator,
            .turn_id = turn_id,
            .start_len = self.records.items.len,
        };
        defer ctx.deinitResponse();

        while (true) {
            // 先做当前状态的事：工作函数的返回值就是"刚发生了什么"。
            const happened: AgentEvent = switch (self.state) {
                .preparing => self.preparing(&ctx, model, input, control),
                .modeling => self.modeling(&ctx, model, tools, observer, control, max_iters),
                .tooling => self.tooling(&ctx, tools, observer, env, control),
                .cancelling => .turn_stopped,
                .persisting => {
                    const terminal: StopReason = ctx.terminal orelse
                        .{ .failed = "missing terminal reason" };
                    if (ctx.has_input) {
                        self.append(turn_id, .{ .turn_end = terminal }) catch {};
                    }
                    return terminal;
                },
                .idle, .archived => {
                    return ctx.terminal orelse .{ .failed = "invalid agent state" };
                },
            };

            // 转移矩阵：状态 × 事件 → 下一状态
            //   prepared          preparing → modeling
            //   model_response    modeling → tooling 或 persisting
            //   tool_result       tooling → modeling
            //   cancel_requested  preparing/modeling/tooling → cancelling
            //   turn_stopped      preparing/modeling/tooling/cancelling → persisting
            // model_response 的去向由 has_tool_calls 决定，无工具调用时直奔 persisting。
            // turn_stopped 表示本 turn 到此为止，原因是失败或超限，从任何工作状态直达
            // persisting。cancel_requested 先落在 cancelling，等当前阻塞调用回到安全点
            // 后再以 turn_stopped 收尾。persisting 是循环唯一的出口，它据 ctx.terminal
            // 写 turn_end 并返回，所以工作函数返回终态事件前必须先设好 ctx.terminal。
            // 命中 else 说明工作函数回了违章事件。
            switch (self.state) {
                .preparing => switch (happened) {
                    .prepared => self.state = .modeling,
                    .cancel_requested => self.state = .cancelling,
                    .turn_stopped => self.state = .persisting,
                    else => unreachable,
                },
                .modeling => switch (happened) {
                    .model_response => |response| {
                        self.state = if (response.has_tool_calls) .tooling else .persisting;
                    },
                    .cancel_requested => self.state = .cancelling,
                    .turn_stopped => self.state = .persisting,
                    else => unreachable,
                },
                .tooling => switch (happened) {
                    .tool_result => self.state = .modeling,
                    .cancel_requested => self.state = .cancelling,
                    .turn_stopped => self.state = .persisting,
                    else => unreachable,
                },
                .cancelling => switch (happened) {
                    .turn_stopped => self.state = .persisting,
                    else => unreachable,
                },
                .idle, .archived, .persisting => unreachable,
            }
        }
    }

    /// preparing 的工作：压缩上下文、落 input 记录。取消发生在写入记录前时先
    /// 回滚，再交给状态机走 cancelling→persisting，由 has_input 守卫保证不
    /// 产生空 turn。
    fn preparing(
        self: *Agent,
        ctx: *TurnCtx,
        model: *const Model,
        input: []const u8,
        control: Control,
    ) AgentEvent {
        if (control.cancelled() or self.turnCancelled()) {
            self.rollbackTo(ctx.start_len);
            ctx.terminal = .cancelled;
            return .cancel_requested;
        }

        _ = Context.compactIfNeeded(
            ctx.allocator,
            model,
            self,
            ctx.turn_id,
            Context.estimateTokens(input),
            self.context_options,
            control,
        ) catch |err| switch (err) {
            error.Cancelled => {
                self.rollbackTo(ctx.start_len);
                ctx.terminal = .cancelled;
                return .cancel_requested;
            },
            else => blk: {
                std.debug.print("compact: {s}\n", .{@errorName(err)});
                break :blk false;
            },
        };

        self.append(ctx.turn_id, .{ .input = input }) catch |err| {
            ctx.terminal = .{ .failed = @errorName(err) };
            return .turn_stopped;
        };
        ctx.has_input = true;
        return .prepared;
    }

    /// modeling 的工作：请求模型，落 reasoning/assistant/tool_call 记录。
    fn modeling(
        self: *Agent,
        ctx: *TurnCtx,
        model: *const Model,
        tools: []const Tool,
        observer: Observer,
        control: Control,
        max_iters: u32,
    ) AgentEvent {
        if (control.cancelled() or self.turnCancelled()) {
            ctx.terminal = .cancelled;
            return .cancel_requested;
        }

        if (ctx.iter >= max_iters) {
            ctx.terminal = .max_iters;
            return .turn_stopped;
        }
        ctx.iter += 1;

        const response = model.request(ctx.allocator, .{
            .history = self.records.items,
            .sink = observer.model,
            .cancel = control.cancel,
            .system = system_prompt,
            .tools = tools,
            .context_options = self.context_options,
            .request_config = control.model_config,
        }) catch |err| switch (err) {
            error.Cancelled => {
                ctx.terminal = .cancelled;
                return .cancel_requested;
            },
            else => {
                ctx.terminal = .{ .failed = @errorName(err) };
                return .turn_stopped;
            },
        };
        ctx.response = response;

        if (response.reasoning) |reasoning| {
            self.append(ctx.turn_id, .{ .reasoning = reasoning }) catch |err| {
                ctx.terminal = .{ .failed = @errorName(err) };
                return .turn_stopped;
            };
        }
        if (response.text.len != 0) {
            self.append(ctx.turn_id, .{ .assistant = response.text }) catch |err| {
                ctx.terminal = .{ .failed = @errorName(err) };
                return .turn_stopped;
            };
        }
        for (response.tool_calls) |call| {
            self.append(ctx.turn_id, .{ .tool_call = call }) catch |err| {
                ctx.terminal = .{ .failed = @errorName(err) };
                return .turn_stopped;
            };
        }

        if (response.tool_calls.len == 0) {
            ctx.deinitResponse();
            ctx.terminal = .completed;
            return .{ .model_response = .{ .has_tool_calls = false } };
        }
        return .{ .model_response = .{ .has_tool_calls = true } };
    }

    /// tooling 的工作：依次执行工具调用并落结果记录。
    fn tooling(
        self: *Agent,
        ctx: *TurnCtx,
        tools: []const Tool,
        observer: Observer,
        env: Tool.Env,
        control: Control,
    ) AgentEvent {
        const calls = if (ctx.response) |response| response.tool_calls else &.{};
        for (calls) |call| {
            if (control.cancelled() or self.turnCancelled()) {
                ctx.terminal = .cancelled;
                return .cancel_requested;
            }
            self.dispatch(tools, ctx.turn_id, call, observer, env) catch |err| {
                ctx.terminal = .{ .failed = @errorName(err) };
                return .turn_stopped;
            };
        }

        ctx.deinitResponse();
        return .tool_result;
    }

    /// 执行一次工具调用。先给观察者发 call 事件，再把结果事件与记录一起落盘。
    /// 参数先过 schema：模型给错时把错误文本回给它，让它在下一轮纠正，而不是
    /// 让工具实现去猜。校验失败与工具失败都只回写结果，不中断 turn。
    fn dispatch(
        self: *Agent,
        tools: []const Tool,
        turn_id: u64,
        call: Tool.Call,
        observer: Observer,
        env: Tool.Env,
    ) std.mem.Allocator.Error!void {
        const allocator = self.allocator orelse return error.OutOfMemory;

        const tool = findTool(tools, call.name) orelse {
            try self.recordToolResult(turn_id, observer, call.id, "tool not found", true);
            return;
        };

        emitTool(observer, .{ .call = call });

        if (try validateArguments(allocator, tool, call.arguments)) |message| {
            defer allocator.free(message);
            try self.recordToolResult(turn_id, observer, call.id, message, true);
            return;
        }

        const result = tool.invoke(allocator, call, env) catch |err| {
            const output = try std.fmt.allocPrint(
                allocator,
                "tool failed: {s}",
                .{@errorName(err)},
            );
            defer allocator.free(output);
            try self.recordToolResult(turn_id, observer, call.id, output, true);
            return;
        };
        defer allocator.free(result.call_id);
        defer allocator.free(result.output);

        try self.recordToolResult(turn_id, observer, result.call_id, result.output, result.failed);
    }

    /// 把工具结果同时发给观察者并落盘。output 立刻被深拷贝，调用方无需保留。
    fn recordToolResult(
        self: *Agent,
        turn_id: u64,
        observer: Observer,
        call_id: []const u8,
        output: []const u8,
        failed: bool,
    ) std.mem.Allocator.Error!void {
        const result: Tool.Result = .{ .call_id = call_id, .output = output, .failed = failed };
        emitTool(observer, .{ .result = result });
        try self.append(turn_id, .{ .tool_result = result });
    }
};

// ---- 工具调度辅助 ----

fn emitTool(observer: Observer, event: ToolEvent) void {
    if (observer.tool) |tool| tool.onEvent(tool.context, event);
}

fn findTool(tools: []const Tool, name: []const u8) ?Tool {
    for (tools) |tool| if (std.mem.eql(u8, tool.name, name)) return tool;
    return null;
}

/// 按工具的 schema 校验模型给出的 arguments。
/// 返回 null 表示合法，否则返回错误说明，调用方负责 free。
/// 只校验必需字段的缺失与类型。未知字段放行，有的模型会多给，交给工具实现处理。
fn validateArguments(
    allocator: std.mem.Allocator,
    tool: Tool,
    arguments: []const u8,
) std.mem.Allocator.Error!?[]u8 {
    // 解析结果只在本次校验里使用，挂在局部 arena 上。返回的错误文案才用调用方
    // 的 allocator，避免把整棵 JSON 树带进 agent 的长生命周期内存。
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        arguments,
        .{},
    ) catch return try invalidArguments(allocator, "not valid JSON");

    if (parsed != .object)
        return try invalidArguments(allocator, "must be a JSON object");

    for (tool.parameters.required) |name| {
        const value = parsed.object.get(name) orelse {
            const detail = try std.fmt.allocPrint(arena.allocator(), "missing \"{s}\"", .{name});
            return try invalidArguments(allocator, detail);
        };

        // required 里的字段没有对应的 properties 定义：工具 schema 自身写错了。
        // 存在性已经检查过，类型校验只能跳过，打个 stderr 让工具作者看见。
        const property: ?Tool.Parameters.Property = for (tool.parameters.properties) |p| {
            if (std.mem.eql(u8, p.name, name)) break p;
        } else null;
        const kind = (property orelse {
            std.debug.print(
                "tool {s}: required 字段 {s} 缺少 properties 定义，类型校验被跳过\n",
                .{ tool.name, name },
            );
            continue;
        }).kind;

        const matches = switch (kind) {
            .string => value == .string,
            .integer => value == .integer,
            .boolean => value == .bool,
        };
        if (!matches) {
            const detail = try std.fmt.allocPrint(
                arena.allocator(),
                "\"{s}\" must be {s}",
                .{ name, kind.jsonName() },
            );
            return try invalidArguments(allocator, detail);
        }
    }
    return null;
}

/// 拼出 validateArguments 的错误文案，统一前缀。
fn invalidArguments(allocator: std.mem.Allocator, detail: []const u8) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "invalid arguments: {s}", .{detail});
}

// ---- 记录辅助：序号续排、深拷贝、释放 ----

/// 序列号按已见最大值续排。加法溢出时落到 maxInt，历史重建不因单条溢出而崩。
fn nextSeq(current: u64, seen: u64) u64 {
    return @max(current, std.math.add(u64, seen, 1) catch std.math.maxInt(u64));
}

/// 复制 Part 的全部内嵌字符串为 `allocator` 拥有。turn_end 的 failed 文案
/// 可能来自 @errorName 的静态串，复制后才能被 deinitPart 正常释放。
fn deepDupePart(allocator: std.mem.Allocator, part: Part) std.mem.Allocator.Error!Part {
    return switch (part) {
        .input => |text| .{ .input = try allocator.dupe(u8, text) },
        .reasoning => |text| .{ .reasoning = try allocator.dupe(u8, text) },
        .assistant => |text| .{ .assistant = try allocator.dupe(u8, text) },
        .tool_call => |call| .{ .tool_call = try deepDupeCall(allocator, call) },
        .tool_result => |result| blk: {
            const call_id = try allocator.dupe(u8, result.call_id);
            errdefer allocator.free(call_id);

            const output = try allocator.dupe(u8, result.output);
            break :blk .{
                .tool_result = .{ .call_id = call_id, .output = output, .failed = result.failed },
            };
        },
        .summary => |summary| .{
            .summary = .{ .until = summary.until, .text = try allocator.dupe(u8, summary.text) },
        },
        .turn_end => |reason| .{ .turn_end = switch (reason) {
            .failed => |text| .{ .failed = try allocator.dupe(u8, text) },
            else => reason,
        } },
    };
}

fn deepDupeCall(allocator: std.mem.Allocator, call: Tool.Call) std.mem.Allocator.Error!Tool.Call {
    const id = try allocator.dupe(u8, call.id);
    errdefer allocator.free(id);

    const name = try allocator.dupe(u8, call.name);
    errdefer allocator.free(name);

    const arguments = try allocator.dupe(u8, call.arguments);
    return .{ .id = id, .name = name, .arguments = arguments };
}

/// 释放 Part 拥有的全部字符串。codec 的 decodePart 与 rollbackTo 都经它回收。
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

    fn request(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        value: Model.Request,
    ) Model.CallError!Model.Response {
        _ = value;
        const self: *FakeModel = @ptrCast(@alignCast(context));
        if (self.index >= self.responses.len) return error.Failed;
        const response = self.responses[self.index];
        self.index += 1;
        // Agent 会按调用方所有权释放响应，所以替身也要返回堆上的深拷贝。
        return response.deepDupe(allocator) catch return error.OutOfMemory;
    }
};

/// 翻取消位的假工具：invoke 时把共享标志置位。
const Flip = struct {
    cancel: *std.atomic.Value(bool),

    fn invoke(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        call: Tool.Call,
        env: Tool.Env,
    ) Tool.Error!Tool.Result {
        _ = env;
        const self: *Flip = @ptrCast(@alignCast(context));
        self.cancel.store(true, .release);
        return .{
            .call_id = allocator.dupe(u8, call.id) catch return error.OutOfMemory,
            .output = allocator.dupe(u8, "ok") catch return error.OutOfMemory,
            .failed = false,
        };
    }
};

/// 计数型假工具：记录是否被真正调用。
const InvokeCounter = struct {
    var called: bool = false;

    fn invoke(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        call: Tool.Call,
        env: Tool.Env,
    ) Tool.Error!Tool.Result {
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

/// 捕获调度层传入 cwd 的假工具。
const CwdCapture = struct {
    var seen: []const u8 = "";

    fn invoke(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        call: Tool.Call,
        env: Tool.Env,
    ) Tool.Error!Tool.Result {
        _ = context;
        seen = env.cwd;
        return .{
            .call_id = allocator.dupe(u8, call.id) catch return error.OutOfMemory,
            .output = allocator.dupe(u8, "ok") catch return error.OutOfMemory,
            .failed = false,
        };
    }
};

test "run：记录 reasoning，空 assistant 不落盘" {
    var fake = FakeModel{ .responses = &.{.{ .text = "", .reasoning = "think" }} };
    const model = Model{ .context = &fake, .request_fn = FakeModel.request };

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    const reason = agent.run(&model, &.{}, "hi", 3, .{}, .{}, testEnv());
    try std.testing.expect(std.meta.activeTag(reason) == .completed);
    // input, reasoning, turn_end
    try std.testing.expectEqual(@as(usize, 3), agent.records.items.len);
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
    const tool = Tool{
        .name = "read",
        .description = "",
        .risk = .read,
        .parameters = .{
            .required = &.{"path"},
            .properties = &.{.{ .name = "path", .kind = .string, .description = "" }},
        },
        .invoke_fn = InvokeCounter.invoke,
    };
    InvokeCounter.called = false;

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();
    try agent.append(1, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{}" } });
    try agent.dispatch(
        &.{tool},
        1,
        .{ .id = "c1", .name = "read", .arguments = "{}" },
        .{},
        testEnv(),
    );

    try std.testing.expect(!InvokeCounter.called);
    try std.testing.expectEqual(@as(usize, 2), agent.records.items.len);
    const result = agent.records.items[1].part.tool_result;
    try std.testing.expect(result.failed);
    try std.testing.expectEqualStrings("invalid arguments: missing \"path\"", result.output);
}

test "dispatch：工具拿得到调度层给的 cwd" {
    const tool = Tool{
        .name = "bash",
        .description = "",
        .risk = .write,
        .invoke_fn = CwdCapture.invoke,
    };

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();
    try agent.dispatch(
        &.{tool},
        1,
        .{ .id = "c1", .name = "bash", .arguments = "{}" },
        .{},
        .{ .io = std.testing.io, .cwd = "/tmp/project" },
    );
    try std.testing.expectEqualStrings("/tmp/project", CwdCapture.seen);
}

test "run：超阈值先写压缩检查点，再发本轮请求" {
    // 3 个历史 turn，每轮约 500 token，窗口 1200 → 占比 >80%，触发 S3。
    var turn_buffer: [1_000]u8 = undefined;
    @memset(turn_buffer[0..], 'x');
    var agent = Agent{
        .id = 1,
        .allocator = std.testing.allocator,
        .context_options = .{ .window_tokens = 1_200 },
    };
    defer agent.deinit();

    var turn: u64 = 1;
    while (turn <= 3) : (turn += 1) {
        try agent.append(turn, .{ .input = &turn_buffer });
        try agent.append(turn, .{ .assistant = &turn_buffer });
        try agent.append(turn, .{ .turn_end = .completed });
    }

    // 第 1 次请求是摘要调用，第 2 次是本轮主请求。
    var fake = FakeModel{ .responses = &.{
        .{ .text = "compacted summary" },
        .{ .text = "done" },
    } };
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
    const summary = agent.records.items[summary_index.?].part.summary;
    try std.testing.expectEqual(@as(u64, 3), summary.until);
    try std.testing.expectEqualStrings("compacted summary", summary.text);
    // 检查点必须在本轮 input 之前（最后一条 input 即本轮）。
    var input_index: usize = 0;
    for (agent.records.items, 0..) |record, i| {
        if (record.part == .input) input_index = i;
    }
    try std.testing.expect(summary_index.? < input_index);
}

test "Agent 状态机：tool_call 往返后 completed，Turn 只保留载体" {
    const calls = [_]Tool.Call{.{ .id = "c1", .name = "echo", .arguments = "{}" }};
    var fake = FakeModel{ .responses = &.{
        .{ .text = "calling", .tool_calls = &calls },
        .{ .text = "done" },
    } };
    const model = Model{ .context = &fake, .request_fn = FakeModel.request };

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    try std.testing.expectEqual(AgentState.idle, agent.state);

    const turn_id = try agent.beginTurn();
    try std.testing.expectError(error.Busy, agent.beginTurn());
    try std.testing.expectEqual(AgentState.preparing, agent.state);
    try std.testing.expectEqual(turn_id, agent.active_turn.?.id);

    const reason = agent.run(&model, &.{}, "hi", 3, .{}, .{}, testEnv());
    try std.testing.expect(std.meta.activeTag(reason) == .completed);
    // 返回时停在 persisting，idle 由 finishTurn 收尾，Scheduler 也这么做。
    agent.finishTurn(.completed);
    try std.testing.expectEqual(AgentState.idle, agent.state);
    try std.testing.expect(agent.active_turn == null);
    try std.testing.expect(agent.last_outcome != null);
    try std.testing.expect(std.meta.activeTag(agent.last_outcome.?) == .completed);

    // input → assistant → tool_call → tool_result → assistant → turn_end。
    try std.testing.expectEqual(@as(usize, 6), agent.records.items.len);
    try std.testing.expect(std.meta.activeTag(agent.records.items[0].part) == .input);
    try std.testing.expect(std.meta.activeTag(agent.records.items[1].part) == .assistant);
    try std.testing.expect(std.meta.activeTag(agent.records.items[2].part) == .tool_call);
    try std.testing.expect(std.meta.activeTag(agent.records.items[3].part) == .tool_result);
    try std.testing.expect(std.meta.activeTag(agent.records.items[4].part) == .assistant);
    try std.testing.expect(std.meta.activeTag(agent.records.items[5].part) == .turn_end);
}

test "Agent 状态机：取消与归档路径" {
    var cancel_flag: std.atomic.Value(bool) = .{ .raw = false };
    var flipper = Flip{ .cancel = &cancel_flag };
    const tool = Tool{
        .name = "bash",
        .description = "",
        .risk = .write,
        .context = &flipper,
        .invoke_fn = Flip.invoke,
    };

    const calls = [_]Tool.Call{.{ .id = "c1", .name = "bash", .arguments = "{}" }};
    var fake = FakeModel{ .responses = &.{.{ .text = "calling", .tool_calls = &calls }} };
    const model = Model{ .context = &fake, .request_fn = FakeModel.request };

    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    // 工具执行时翻取消位：本轮 tooling 走完，下一轮 modeling 看到
    // cancel_requested → cancelling → persisting，并有 turn_end 落盘。
    const reason = agent.run(
        &model,
        &.{tool},
        "hi",
        3,
        .{},
        .{ .cancel = &cancel_flag },
        testEnv(),
    );
    try std.testing.expect(std.meta.activeTag(reason) == .cancelled);
    // input, assistant, tool_call, tool_result, turn_end
    try std.testing.expectEqual(@as(usize, 5), agent.records.items.len);
    agent.finishTurn(.cancelled);
    try std.testing.expectEqual(AgentState.idle, agent.state);
    try std.testing.expect(agent.active_turn == null);

    // archived 下开不了 turn。
    agent.setArchived(true);
    try std.testing.expectEqual(AgentState.archived, agent.state);
    const blocked = agent.run(&model, &.{}, "while archived", 3, .{}, .{}, testEnv());
    try std.testing.expect(std.meta.activeTag(blocked) == .failed);
    try std.testing.expectEqual(AgentState.archived, agent.state);
    agent.setArchived(false);
    try std.testing.expectEqual(AgentState.idle, agent.state);
}

test "run：压缩前取消不产生空 turn" {
    var cancel_flag: std.atomic.Value(bool) = .{ .raw = true };
    var fake = FakeModel{ .responses = &.{} };
    const model = Model{ .context = &fake, .request_fn = FakeModel.request };
    var agent = Agent{ .id = 1, .allocator = std.testing.allocator };
    defer agent.deinit();

    const reason = agent.run(
        &model,
        &.{},
        "cancelled before input",
        3,
        .{},
        .{ .cancel = &cancel_flag },
        testEnv(),
    );
    try std.testing.expect(std.meta.activeTag(reason) == .cancelled);
    try std.testing.expectEqual(@as(usize, 0), agent.records.items.len);
    // 取消发生在写入任何记录前：状态机走 preparing→cancelling→persisting，
    // has_input 守卫挡掉空 turn_end，run 返回时停在 persisting，由 finishTurn 收尾。
    agent.finishTurn(.cancelled);
    try std.testing.expectEqual(AgentState.idle, agent.state);
    try std.testing.expect(agent.active_turn == null);
}
