//! 模型契约与 OpenAI 兼容 Chat Completions 适配器。
//! 端点 / 密钥 / 模型名来自 Config（src/config/root.zig）。

const std = @import("std");
const Tool = @import("tool.zig").Tool;
const Agent = @import("agent.zig");

const Json = std.json;
const Value = Json.Value;

pub const Model = struct {
    context: *anyopaque,
    request_fn: *const fn (context: *anyopaque, allocator: std.mem.Allocator, request: Request) CallError!Response,

    pub const Request = struct { history: []const Agent.Record, system: []const u8, tools: []const Tool };
    pub const Response = struct {
        text: []const u8,
        /// 思维链（reasoning_content 或 reasoning）。只展示与落盘，不回传。
        /// 内存由调用方 allocator 拥有，用完调用 deinit。
        reasoning: ?[]const u8 = null,
        tool_calls: []const Tool.Call = &.{},

        /// 释放 text / reasoning / tool_calls 及其字段。调用方 allocator 必须与 request 时一致。
        pub fn deinit(self: Response, allocator: std.mem.Allocator) void {
            allocator.free(self.text);
            if (self.reasoning) |reasoning| allocator.free(reasoning);
            for (self.tool_calls) |call| {
                allocator.free(call.id);
                allocator.free(call.name);
                allocator.free(call.arguments);
            }
            allocator.free(self.tool_calls);
        }

        /// 深拷贝到 `allocator`，用于把借用内存转成调用方所有权（测试替身也用它）。
        pub fn clone(self: Response, allocator: std.mem.Allocator) !Response {
            const text = try allocator.dupe(u8, self.text);
            errdefer allocator.free(text);

            const reasoning = if (self.reasoning) |r| try allocator.dupe(u8, r) else null;
            errdefer if (reasoning) |r| allocator.free(r);

            const calls = try allocator.alloc(Tool.Call, self.tool_calls.len);
            var filled: usize = 0;
            errdefer {
                for (calls[0..filled]) |call| {
                    allocator.free(call.id);
                    allocator.free(call.name);
                    allocator.free(call.arguments);
                }
                allocator.free(calls);
            }
            for (self.tool_calls, 0..) |call, i| {
                const id = try allocator.dupe(u8, call.id);
                errdefer allocator.free(id);
                const name = try allocator.dupe(u8, call.name);
                errdefer allocator.free(name);
                const arguments = try allocator.dupe(u8, call.arguments);
                calls[i] = .{ .id = id, .name = name, .arguments = arguments };
                filled = i + 1;
            }

            return .{ .text = text, .reasoning = reasoning, .tool_calls = calls };
        }
    };
    pub const CallError = error{ OutOfMemory, Failed, Cancelled };

    pub fn request(self: *const Model, allocator: std.mem.Allocator, value: Request) CallError!Response {
        return self.request_fn(self.context, allocator, value);
    }
};

pub const OpenAiConfig = struct { base_url: []const u8, api_key: []const u8, model: []const u8 };

/// 持有 HTTP 客户端与一个请求级 arena。响应内存在下一次 request 前有效；
/// 调用方必须在下次请求前把需要保留的内容 copy 出去（Agent 会 clone 进 history）。
pub const OpenAiModel = struct {
    allocator: std.mem.Allocator,
    client: std.http.Client,
    config: OpenAiConfig,
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: OpenAiConfig) OpenAiModel {
        return .{
            .allocator = allocator,
            .client = .{ .allocator = allocator, .io = io },
            .config = config,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *OpenAiModel) void {
        self.arena.deinit();
        self.client.deinit();
    }

    /// 返回的 Model 借用 self，调用方必须保证 OpenAiModel 地址稳定。
    pub fn model(self: *OpenAiModel) Model {
        return .{ .context = @ptrCast(self), .request_fn = request };
    }
};

fn request(context: *anyopaque, caller_allocator: std.mem.Allocator, value: Model.Request) Model.CallError!Model.Response {
    const self: *OpenAiModel = @ptrCast(@alignCast(context));
    _ = self.arena.reset(.retain_capacity);
    const allocator = self.arena.allocator();

    var messages: Json.Array = .init(allocator);
    if (value.system.len != 0) try messages.append(try message(allocator, "system", value.system));
    try appendHistory(allocator, &messages, value.history);

    var body: Json.ObjectMap = .{};
    try body.put(allocator, "model", .{ .string = self.config.model });
    try body.put(allocator, "messages", .{ .array = messages });
    if (try buildTools(allocator, value.tools)) |tools| try body.put(allocator, "tools", tools);

    const payload = Json.Stringify.valueAlloc(allocator, Value{ .object = body }, .{}) catch return error.OutOfMemory;

    const base_url = std.mem.trimEnd(u8, self.config.base_url, "/");
    const url = std.fmt.allocPrint(allocator, "{s}/chat/completions", .{base_url}) catch return error.OutOfMemory;
    const auth = std.fmt.allocPrint(allocator, "Bearer {s}", .{self.config.api_key}) catch return error.OutOfMemory;

    var response_body: std.Io.Writer.Allocating = .init(allocator);
    const result = self.client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = payload,
        .response_writer = &response_body.writer,
        .extra_headers = &.{
            .{ .name = "Authorization", .value = auth },
            .{ .name = "Content-Type", .value = "application/json" },
        },
    }) catch |err| {
        std.debug.print("model request failed: {s}\n", .{@errorName(err)});
        return error.Failed;
    };

    if (result.status != .ok) {
        std.debug.print("model HTTP {d}: {s}\n", .{ @backingInt(result.status), preview(response_body.written()) });
        return error.Failed;
    }
    const parsed = parseResponse(allocator, response_body.written()) catch |err| {
        std.debug.print("model response invalid: {s}: {s}\n", .{ @errorName(err), preview(response_body.written()) });
        return err;
    };
    // 解析用请求 arena；返回给调用方的内存必须由 caller_allocator 拥有，
    // 这样工具重入模型（subagent）时不会因 arena reset 变成悬垂指针。
    return parsed.clone(caller_allocator) catch return error.OutOfMemory;
}

fn preview(bytes: []const u8) []const u8 {
    return bytes[0..@min(bytes.len, 300)];
}

/// 把记录历史转成 OpenAI messages。
/// 同一次 assistant 响应里的 content 与多个 tool_calls 必须合成一条消息，
/// 否则并行工具调用回放不符合协议。单独的 reasoning 记录不回传。
fn appendHistory(allocator: std.mem.Allocator, messages: *Json.Array, history: []const Agent.Record) !void {
    var i: usize = 0;
    while (i < history.len) : (i += 1) {
        switch (history[i].part) {
            .input => |text| try messages.append(try message(allocator, "user", text)),
            .reasoning => {},
            .assistant => |text| {
                var calls: std.ArrayList(Tool.Call) = .empty;
                var j = i + 1;
                while (j < history.len) : (j += 1) {
                    switch (history[j].part) {
                        .tool_call => |call| try calls.append(allocator, call),
                        else => break,
                    }
                }
                if (text.len != 0 or calls.items.len != 0) {
                    try messages.append(try assistantMessage(allocator, text, calls.items));
                }
                i = j - 1;
            },
            .tool_call => {
                // 没有 assistant 前缀的孤立 tool_call：合并连续记录成一条消息。
                var calls: std.ArrayList(Tool.Call) = .empty;
                var j = i;
                while (j < history.len) : (j += 1) {
                    switch (history[j].part) {
                        .tool_call => |call| try calls.append(allocator, call),
                        else => break,
                    }
                }
                try messages.append(try assistantMessage(allocator, "", calls.items));
                i = j - 1;
            },
            .tool_result => |result| try messages.append(try toolResultMessage(allocator, result)),
            .turn_end => {},
        }
    }
}

fn buildTools(allocator: std.mem.Allocator, specs: []const Tool) !?Value {
    if (specs.len == 0) return null;
    var array: Json.Array = .init(allocator);
    for (specs) |spec| {
        var function_obj: Json.ObjectMap = .{};
        try function_obj.put(allocator, "name", .{ .string = spec.name });
        try function_obj.put(allocator, "description", .{ .string = spec.description });
        try function_obj.put(allocator, "parameters", .{ .object = .{} });
        var tool_obj: Json.ObjectMap = .{};
        try tool_obj.put(allocator, "type", .{ .string = "function" });
        try tool_obj.put(allocator, "function", .{ .object = function_obj });
        try array.append(.{ .object = tool_obj });
    }
    return .{ .array = array };
}

fn message(allocator: std.mem.Allocator, role: []const u8, content: []const u8) !Value {
    var obj: Json.ObjectMap = .{};
    try obj.put(allocator, "role", .{ .string = role });
    try obj.put(allocator, "content", .{ .string = content });

    return .{ .object = obj };
}

fn assistantMessage(allocator: std.mem.Allocator, text: []const u8, calls: []const Tool.Call) !Value {
    var obj: Json.ObjectMap = .{};
    try obj.put(allocator, "role", .{ .string = "assistant" });
    if (text.len != 0) {
        try obj.put(allocator, "content", .{ .string = text });
    } else {
        try obj.put(allocator, "content", .null);
    }
    if (calls.len != 0) {
        var array: Json.Array = .init(allocator);
        for (calls) |call| try array.append(try toolCallObject(allocator, call));
        try obj.put(allocator, "tool_calls", .{ .array = array });
    }
    return .{ .object = obj };
}

fn toolCallObject(allocator: std.mem.Allocator, call: Tool.Call) !Value {
    var function_obj: Json.ObjectMap = .{};
    try function_obj.put(allocator, "name", .{ .string = call.name });
    try function_obj.put(allocator, "arguments", .{ .string = call.arguments });

    var call_obj: Json.ObjectMap = .{};
    try call_obj.put(allocator, "id", .{ .string = call.id });
    try call_obj.put(allocator, "type", .{ .string = "function" });
    try call_obj.put(allocator, "function", .{ .object = function_obj });

    return .{ .object = call_obj };
}

fn toolResultMessage(allocator: std.mem.Allocator, result: Tool.Result) !Value {
    var obj: Json.ObjectMap = .{};
    try obj.put(allocator, "role", .{ .string = "tool" });
    try obj.put(allocator, "tool_call_id", .{ .string = result.call_id });
    try obj.put(allocator, "content", .{ .string = result.output });

    return .{ .object = obj };
}

fn parseResponse(allocator: std.mem.Allocator, bytes: []const u8) Model.CallError!Model.Response {
    const root = Json.parseFromSliceLeaky(Value, allocator, bytes, .{}) catch return error.Failed;
    if (root != .object) return error.Failed;

    const choices = root.object.get("choices") orelse return error.Failed;
    if (choices != .array or choices.array.items.len == 0) return error.Failed;

    // 外部 JSON：先确认元素是 object，再取字段；否则 tagged union 会 panic。
    const choice = choices.array.items[0];
    if (choice != .object) return error.Failed;
    const msg = choice.object.get("message") orelse return error.Failed;
    if (msg != .object) return error.Failed;

    const text = if (msg.object.get("content")) |c| switch (c) {
        .string => |s| try allocator.dupe(u8, s),
        else => try allocator.dupe(u8, ""),
    } else try allocator.dupe(u8, "");

    // 思维链字段：reasoning_content 优先；为空时回退到 reasoning。
    const reasoning: ?[]const u8 = blk: {
        if (nonEmptyString(msg, "reasoning_content")) |s| break :blk try allocator.dupe(u8, s);
        if (nonEmptyString(msg, "reasoning")) |s| break :blk try allocator.dupe(u8, s);
        break :blk null;
    };

    var calls: std.ArrayList(Tool.Call) = .empty;
    if (msg.object.get("tool_calls")) |tc| {
        // 部分兼容服务会显式返回 "tool_calls": null，等同于没有工具调用。
        if (tc != .null) {
            if (tc != .array) return error.Failed;
            for (tc.array.items) |item| {
                if (item != .object) return error.Failed;

                const id = stringField(item, "id") orelse return error.Failed;
                const function = item.object.get("function") orelse return error.Failed;
                if (function != .object) return error.Failed;

                const name = stringField(function, "name") orelse return error.Failed;
                const arguments = stringField(function, "arguments") orelse "{}";
                try calls.append(allocator, .{
                    .id = try allocator.dupe(u8, id),
                    .name = try allocator.dupe(u8, name),
                    .arguments = try allocator.dupe(u8, arguments),
                });
            }
        }
    }

    return .{ .text = text, .reasoning = reasoning, .tool_calls = try calls.toOwnedSlice(allocator) };
}

fn nonEmptyString(object: Value, key: []const u8) ?[]const u8 {
    const s = stringField(object, key) orelse return null;
    return if (s.len == 0) null else s;
}

fn stringField(object: Value, key: []const u8) ?[]const u8 {
    if (object != .object) return null;
    const value = object.object.get(key) orelse return null;

    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

// ---- 测试 ----

test "parseResponse：普通文本" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try parseResponse(arena.allocator(), "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"hello\"}}]}");
    try std.testing.expectEqualStrings("hello", r.text);
    try std.testing.expect(r.reasoning == null);
    try std.testing.expectEqual(@as(usize, 0), r.tool_calls.len);
}

test "parseResponse：reasoning_content 优先，空时回退 reasoning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r1 = try parseResponse(a, "{\"choices\":[{\"message\":{\"content\":\"hi\",\"reasoning_content\":\"think\"}}]}");
    try std.testing.expectEqualStrings("think", r1.reasoning.?);

    const r2 = try parseResponse(a, "{\"choices\":[{\"message\":{\"content\":\"hi\",\"reasoning_content\":\"\",\"reasoning\":\"fallback\"}}]}");
    try std.testing.expectEqualStrings("fallback", r2.reasoning.?);

    const r3 = try parseResponse(a, "{\"choices\":[{\"message\":{\"content\":\"hi\"}}]}");
    try std.testing.expect(r3.reasoning == null);
}

test "parseResponse：畸形 choices 返回 Failed 而不是 panic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.Failed, parseResponse(a, "{\"choices\":[\"not-an-object\"]}"));
    try std.testing.expectError(error.Failed, parseResponse(a, "{\"choices\":[null]}"));
    try std.testing.expectError(error.Failed, parseResponse(a, "{\"choices\":[]}"));
    try std.testing.expectError(error.Failed, parseResponse(a, "not json"));
}

test "parseResponse：多个 tool_calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try parseResponse(arena.allocator(), "{\"choices\":[{\"message\":{\"content\":null,\"tool_calls\":[" ++
        "{\"id\":\"c1\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}," ++
        "{\"id\":\"c2\",\"function\":{\"name\":\"g\",\"arguments\":\"{}\"}}]}}]}");
    try std.testing.expectEqualStrings("", r.text);
    try std.testing.expectEqual(@as(usize, 2), r.tool_calls.len);
    try std.testing.expectEqualStrings("c1", r.tool_calls[0].id);
    try std.testing.expectEqualStrings("g", r.tool_calls[1].name);
}

test "历史回放：content 与多个 tool_calls 合并成一条 assistant 消息" {
    const records = [_]Agent.Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .assistant = "plan" } },
        .{ .id = 3, .parent_id = 2, .turn_id = 1, .part = .{ .tool_call = .{ .id = "c1", .name = "f", .arguments = "{}" } } },
        .{ .id = 4, .parent_id = 3, .turn_id = 1, .part = .{ .tool_call = .{ .id = "c2", .name = "g", .arguments = "{}" } } },
        .{ .id = 5, .parent_id = 4, .turn_id = 1, .part = .{ .tool_result = .{ .call_id = "c1", .output = "ok", .failed = false } } },
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var messages: Json.Array = .init(a);
    try appendHistory(a, &messages, &records);

    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    const assistant = messages.items[1];
    try std.testing.expect(assistant == .object);
    try std.testing.expectEqualStrings("plan", assistant.object.get("content").?.string);
    try std.testing.expectEqual(@as(usize, 2), assistant.object.get("tool_calls").?.array.items.len);
    try std.testing.expectEqualStrings("tool", messages.items[2].object.get("role").?.string);
}

test "parseResponse：tool_calls 为 null 时视为无工具调用" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try parseResponse(arena.allocator(), "{\"choices\":[{\"message\":{\"content\":\"hi\",\"tool_calls\":null}}]}");
    try std.testing.expectEqualStrings("hi", r.text);
    try std.testing.expectEqual(@as(usize, 0), r.tool_calls.len);
}
