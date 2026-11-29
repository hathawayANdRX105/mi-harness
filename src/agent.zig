//! Agent：记录历史 + 驱动它的循环。
//! 循环就是 Agent 上的一个方法，直接读写自身 records —— 最小的 pi-from-scratch 形态。
//! Storage 与 Model 只读写这些类型。

const std = @import("std");
const Tool = @import("tool.zig").Tool;
const Model = @import("model.zig").Model;

const system_prompt = "You are a helpful coding agent.";

pub const StopReason = union(enum) {
    completed,
    cancelled,
    max_iters,
    failed: []const u8,
};

pub const Part = union(enum) {
    input: []const u8,
    /// 模型返回的思维链（reasoning_content / reasoning），只展示与落盘。
    reasoning: []const u8,
    assistant: []const u8,
    tool_call: Tool.Call,
    tool_result: Tool.Result,
    turn_end: StopReason,
};

pub const Record = struct { id: u64, parent_id: ?u64, turn_id: u64, part: Part };

pub const Agent = struct {
    id: u64,
    records: std.ArrayList(Record) = .empty,
    next_id: u64 = 1,
    next_turn_id: u64 = 1,
    allocator: ?std.mem.Allocator = null,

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
    /// `sink` 可选：把模型的增量输出实时交给上层（ACP 写帧、CLI 打印）。
    /// 循环本身不变——流式是观察，不是控制流。
    pub fn run(self: *Agent, model: *const Model, tools: []const Tool, input: []const u8, max_iters: u32, sink: ?Model.Sink) StopReason {
        const allocator = self.allocator orelse return .{ .failed = "no allocator" };
        const turn_id = self.next_turn_id;

        self.next_turn_id += 1;
        self.append(turn_id, .{ .input = input }) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });

        var iter: u32 = 0;
        while (iter < max_iters) : (iter += 1) {
            const response = model.request(allocator, .{
                .history = self.records.items,
                .sink = sink,
                .system = system_prompt,
                .tools = tools,
            }) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });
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
                self.dispatch(tools, turn_id, call) catch |err| return self.failTurn(turn_id, .{ .failed = @errorName(err) });
            }
        }

        return self.failTurn(turn_id, .max_iters);
    }

    /// 失败也要补 turn_end，避免历史停在 input/tool_result 上导致下一轮消息非法。
    fn failTurn(self: *Agent, turn_id: u64, reason: StopReason) StopReason {
        self.append(turn_id, .{ .turn_end = reason }) catch {};
        return reason;
    }

    fn dispatch(self: *Agent, tools: []const Tool, turn_id: u64, call: Tool.Call) std.mem.Allocator.Error!void {
        const allocator = self.allocator orelse return error.OutOfMemory;
        const tool = findTool(tools, call.name) orelse {
            try self.append(turn_id, .{ .tool_result = .{ .call_id = call.id, .output = "tool not found", .failed = true } });
            return;
        };
        const result = tool.invoke(allocator, call) catch |err| {
            const output = try std.fmt.allocPrint(allocator, "tool failed: {s}", .{@errorName(err)});
            defer allocator.free(output);
            try self.append(turn_id, .{ .tool_result = .{ .call_id = call.id, .output = output, .failed = true } });
            return;
        };
        defer allocator.free(result.call_id);
        defer allocator.free(result.output);

        try self.append(turn_id, .{ .tool_result = .{ .call_id = result.call_id, .output = result.output, .failed = result.failed } });
    }
};

fn findTool(tools: []const Tool, name: []const u8) ?Tool {
    for (tools) |tool| if (std.mem.eql(u8, tool.name, name)) return tool;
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
        .turn_end => |reason| switch (reason) {
            .failed => |text| allocator.free(text),
            else => {},
        },
    }
}

// ---- 测试 ----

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

    const reason = agent.run(&model, &.{}, "hi", 3, null);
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

    const reason = agent.run(&model, &.{}, "hi", 3, null);
    try std.testing.expect(std.meta.activeTag(reason) == .failed);
    try std.testing.expectEqual(@as(usize, 2), agent.records.items.len); // input, turn_end
    try std.testing.expect(std.meta.activeTag(agent.records.items[1].part) == .turn_end);
}
