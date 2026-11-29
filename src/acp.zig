//! 最小 ACP（Agent Client Protocol）服务端：JSON-RPC 2.0 over stdio。
//!
//! 支持 initialize / session/new / session/load / session/prompt / session/cancel。
//! stdout 只允许出现协议帧；所有日志/诊断必须走 stderr。
//!
//! 当前限制（都是有意为之，不是待修 bug）：
//! - 单线程同步处理：一个 turn 跑完才读下一行，所以 session/cancel 无法中断在途请求。
//! - 文本与思维链已实时转发（每帧 flush）；工具调用不重建客户端 UI。
//! - session/load 只回放文本记录。
//! - 不支持批量请求（ACP 不需要）；数组请求按单个无效请求处理。

const std = @import("std");
const builtin = @import("builtin");
const Agent = @import("agent.zig");
const Model = @import("model.zig").Model;
const Scheduler = @import("runtime/scheduler.zig").Scheduler;
const Storage = @import("storage/storage.zig").Storage;

const Json = std.json;
const Value = Json.Value;

/// 打开 ACP 模式的命令行开关。main 只认这一个字符串，避免两处各写一遍。
pub const flag = "--acp";

/// ACP 方法名 → 枚举。Zig 不能对字符串直接 switch，先转成枚举再 switch。
/// 带 `/` 的名字要写成 `@"..."`。
const Method = enum {
    initialize,
    @"session/new",
    @"session/load",
    @"session/prompt",
    @"session/cancel",
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    scheduler: ?*Scheduler = null,
    /// ACP 的 sessionId → Scheduler 的 agent id。key 由本结构持有。
    sessions: std.StringHashMapUnmanaged(u64) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, scheduler: *Scheduler) Server {
        return .{ .allocator = allocator, .io = io, .scheduler = scheduler };
    }

    pub fn deinit(self: *Server) void {
        var it = self.sessions.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.sessions.deinit(self.allocator);
    }

    /// 从 stdin 逐行读 JSON-RPC，向 stdout 写响应/通知。
    ///
    /// 行长度不设上限：`takeDelimiter` 受读缓冲（64 KiB）限制，超长行会返回
    /// `StreamTooLong` 且不消费数据，等于一行就把服务打死；`streamDelimiter`
    /// 是流式写进分配缓冲，没有这个限制。
    pub fn run(self: *Server) !void {
        var read_buf: [64 * 1024]u8 = undefined;
        var reader = std.Io.File.stdin().reader(self.io, &read_buf);

        var write_buf: [64 * 1024]u8 = undefined;
        var writer = std.Io.File.stdout().writer(self.io, &write_buf);

        var line: std.Io.Writer.Allocating = .init(self.allocator);
        defer line.deinit();

        while (true) {
            // 复用同一块缓冲，避免每帧都分配。
            line.writer.end = 0;
            const framed = reader.interface.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
                error.EndOfStream => null,
                else => return err,
            };

            if (line.written().len != 0) {
                self.handleLine(line.written(), &writer.interface) catch |err| {
                    std.debug.print("acp: {s}\n", .{@errorName(err)});
                };
                try writer.interface.flush();
            }

            // EOF：最后一行没有换行符时也会走到这里，处理完就退出。
            if (framed == null) break;
            reader.interface.toss(1); // 丢掉分隔符 '\n'
        }
        try writer.interface.flush();
    }

    fn handleLine(self: *Server, line: []const u8, writer: *std.Io.Writer) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const root = Json.parseFromSliceLeaky(Value, a, line, .{}) catch {
            try sendError(writer, a, null, -32700, "parse error");
            return;
        };
        if (root != .object) {
            try sendError(writer, a, null, -32600, "invalid request: expected an object");
            return;
        }

        const id: ?Value = root.object.get("id");
        const method_value = root.object.get("method") orelse {
            try sendError(writer, a, id, -32600, "invalid request: missing method");
            return;
        };
        if (method_value != .string) {
            try sendError(writer, a, id, -32600, "invalid request: method must be a string");
            return;
        }

        // JSON-RPC 2.0 只允许 string / number / null 作为 id，其他类型原样回显会污染协议。
        if (id) |value| switch (value) {
            .string, .integer, .float, .null => {},
            else => {
                try sendError(writer, a, null, -32600, "invalid request: id must be string, number or null");
                return;
            },
        };

        const version = root.object.get("jsonrpc") orelse {
            try sendError(writer, a, id, -32600, "invalid request: missing jsonrpc");
            return;
        };
        if (version != .string or !std.mem.eql(u8, version.string, "2.0")) {
            try sendError(writer, a, id, -32600, "invalid request: jsonrpc must be \"2.0\"");
            return;
        }

        const params: Value = root.object.get("params") orelse .null;
        const method = std.meta.stringToEnum(Method, method_value.string) orelse {
            if (id != null) try sendError(writer, a, id, -32601, "method not found");
            return;
        };

        // session/cancel 本身就是通知；其余方法要响应，所以必须带 id。
        // 缺 id 时既不执行也不回复——通知不能产生响应帧，静默执行更糟。
        if (method != .@"session/cancel" and id == null) {
            if (!builtin.is_test) std.debug.print("acp: 忽略缺少 id 的 {s}\n", .{method_value.string});
            return;
        }

        switch (method) {
            .initialize => try handleInitialize(writer, a, id.?),
            .@"session/new" => try self.handleSessionNew(writer, a, id.?, params),
            .@"session/load" => try self.handleSessionLoad(writer, a, id.?, params),
            .@"session/prompt" => try self.handleSessionPrompt(writer, a, id.?, params),
            .@"session/cancel" => try self.handleSessionCancel(writer, a, id, params),
        }
    }

    fn handleInitialize(writer: *std.Io.Writer, a: std.mem.Allocator, id: Value) !void {
        var prompt_caps: Json.ObjectMap = .{};
        try prompt_caps.put(a, "image", .{ .bool = false });
        try prompt_caps.put(a, "audio", .{ .bool = false });
        try prompt_caps.put(a, "embeddedContext", .{ .bool = false });

        var caps: Json.ObjectMap = .{};
        try caps.put(a, "loadSession", .{ .bool = true });
        try caps.put(a, "promptCapabilities", .{ .object = prompt_caps });

        var info: Json.ObjectMap = .{};
        try info.put(a, "name", .{ .string = "kymido-harness" });
        try info.put(a, "version", .{ .string = "0.0.0" });

        var result: Json.ObjectMap = .{};
        try result.put(a, "protocolVersion", .{ .integer = 1 });
        try result.put(a, "agentCapabilities", .{ .object = caps });
        try result.put(a, "agentInfo", .{ .object = info });

        try sendResult(writer, a, id, .{ .object = result });
    }

    fn handleSessionNew(self: *Server, writer: *std.Io.Writer, a: std.mem.Allocator, id: Value, params: Value) !void {
        const cwd = stringParam(params, "cwd") orelse {
            try sendError(writer, a, id, -32602, "session/new: cwd is required");
            return;
        };
        if (!std.fs.path.isAbsolute(cwd)) {
            try sendError(writer, a, id, -32602, "session/new: cwd must be absolute");
            return;
        }
        const scheduler = self.scheduler orelse {
            try sendError(writer, a, id, -32603, "scheduler not configured");
            return;
        };

        // 新会话的 id 由调度层分配：跳过已占用的编号，避免和旧历史冲突。
        const agent_id = scheduler.create() catch |err| return fail(writer, a, id, err);
        const session_id = std.fmt.allocPrint(self.allocator, "{d}", .{agent_id}) catch {
            try sendError(writer, a, id, -32603, "out of memory");
            return;
        };

        // 只有 put 失败才由这里释放；成功后 key 归 map 所有，由 deinit 统一释放。
        self.sessions.put(self.allocator, session_id, agent_id) catch {
            self.allocator.free(session_id);
            try sendError(writer, a, id, -32603, "out of memory");
            return;
        };

        var result: Json.ObjectMap = .{};
        try result.put(a, "sessionId", .{ .string = session_id });
        try sendResult(writer, a, id, .{ .object = result });
    }

    fn handleSessionLoad(self: *Server, writer: *std.Io.Writer, a: std.mem.Allocator, id: Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(writer, a, id, -32602, "session/load: sessionId is required");
            return;
        };
        const scheduler = self.scheduler orelse {
            try sendError(writer, a, id, -32603, "scheduler not configured");
            return;
        };

        // 已经在本进程里加载过：客户端本来就有这份历史，不用再回放。
        if (self.sessions.get(session_id) == null) {
            const agent_id = std.fmt.parseInt(u64, session_id, 10) catch {
                try sendError(writer, a, id, -32602, "session/load: unknown sessionId");
                return;
            };
            // 必须真的存在历史；否则「加载」会静默变成新建，还会为客户端指定的
            // 任意 id 创建历史文件。
            scheduler.restoreExisting(agent_id) catch |err| switch (err) {
                error.SessionNotFound => {
                    try sendError(writer, a, id, -32602, "session/load: unknown sessionId");
                    return;
                },
                else => return fail(writer, a, id, err),
            };

            const key = self.allocator.dupe(u8, session_id) catch {
                try sendError(writer, a, id, -32603, "out of memory");
                return;
            };
            self.sessions.put(self.allocator, key, agent_id) catch {
                self.allocator.free(key);
                try sendError(writer, a, id, -32603, "out of memory");
                return;
            };

            // ACP 要求 load 把历史回放给客户端；否则客户端显示空对话，
            // 而模型却带着全部上下文，两边永久不一致。
            if (scheduler.getAgent(agent_id)) |agent| {
                try replayHistory(writer, a, session_id, agent.records.items);
            }
        }

        try sendResult(writer, a, id, .{ .object = .{} });
    }

    /// 把模型增量实时转成 session/update 帧的 sink。
    /// 每帧都 flush：stdout 有缓冲，不 flush 客户端就看不到「实时」。
    /// 写失败只忽略——stdout 坏了在下一帧或收尾 flush 时自然会暴露。
    const UpdateSink = struct {
        writer: *std.Io.Writer,
        a: std.mem.Allocator,
        session_id: []const u8,

        fn onDelta(context: *anyopaque, delta: Model.Delta) void {
            const self: *UpdateSink = @ptrCast(@alignCast(context));
            const kind: []const u8 = switch (delta) {
                .text => "agent_message_chunk",
                .reasoning => "agent_thought_chunk",
            };
            const text: []const u8 = switch (delta) {
                .text => |t| t,
                .reasoning => |r| r,
            };
            sendUpdate(self.writer, self.a, self.session_id, kind, text) catch return;
            self.writer.flush() catch return;
        }
    };

    fn handleSessionPrompt(self: *Server, writer: *std.Io.Writer, a: std.mem.Allocator, id: Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(writer, a, id, -32602, "session/prompt: sessionId is required");
            return;
        };
        const scheduler = self.scheduler orelse {
            try sendError(writer, a, id, -32603, "scheduler not configured");
            return;
        };
        const agent_id = self.sessions.get(session_id) orelse {
            try sendError(writer, a, id, -32602, "session/prompt: unknown sessionId");
            return;
        };

        const text = extractPrompt(a, params) catch |err| switch (err) {
            error.MissingPrompt => return sendError(writer, a, id, -32602, "session/prompt: prompt is required"),
            error.InvalidPrompt => return sendError(writer, a, id, -32602, "session/prompt: prompt must be an array"),
            error.EmptyPrompt => return sendError(writer, a, id, -32602, "session/prompt: prompt contains no text"),
            else => return fail(writer, a, id, err),
        };

        // 模型增量实时转成 session/update 帧；每帧 flush，客户端才能看到「实时」。
        var sink_ctx = UpdateSink{ .writer = writer, .a = a, .session_id = session_id };
        const turn = scheduler.runTurn(agent_id, text, .{ .context = &sink_ctx, .onDelta = UpdateSink.onDelta }) catch |err| return fail(writer, a, id, err);
        // 文本与思维链已由 sink 实时发过，不再重发；工具调用暂不重建 UI。

        const stop_reason: []const u8 = switch (turn.reason) {
            .completed => "end_turn",
            .cancelled => "cancelled",
            .max_iters => "max_turn_requests",
            .failed => |message| failure: {
                // turn 已经落盘，再用 JSON-RPC 错误会让客户端丢弃它，
                // 重试就会重复输入；用 ACP 的 refusal 保持两边一致。
                std.debug.print("acp: turn failed: {s}\n", .{message});
                break :failure "refusal";
            },
        };
        var result: Json.ObjectMap = .{};
        try result.put(a, "stopReason", .{ .string = stop_reason });
        try sendResult(writer, a, id, .{ .object = result });
    }

    fn handleSessionCancel(self: *Server, writer: *std.Io.Writer, a: std.mem.Allocator, id: ?Value, params: Value) !void {
        _ = self;
        _ = params;
        // 同步实现下 turn 跑完才会回到读循环，这里没有在途请求可中断。
        // 等 turn 挪到 worker 线程后，改成置位取消标志并等它收尾。
        if (!builtin.is_test) std.debug.print("acp: session/cancel 被忽略（同步实现无法中断在途请求）\n", .{});
        if (id) |value| try sendResult(writer, a, value, .{ .object = .{} });
    }
};

/// 历史回放：目前只重建文本（输入 / 回答 / 思维链），工具调用不重建 UI。
fn replayHistory(writer: *std.Io.Writer, a: std.mem.Allocator, session_id: []const u8, records: []const Agent.Record) !void {
    for (records) |record| {
        switch (record.part) {
            .input => |text| try sendUpdate(writer, a, session_id, "user_message_chunk", text),
            .reasoning => |text| try sendUpdate(writer, a, session_id, "agent_thought_chunk", text),
            .assistant => |text| try sendUpdate(writer, a, session_id, "agent_message_chunk", text),
            .tool_call, .tool_result, .turn_end => {},
        }
    }
}

fn sendUpdate(writer: *std.Io.Writer, a: std.mem.Allocator, session_id: []const u8, kind: []const u8, text: []const u8) !void {
    var content: Json.ObjectMap = .{};
    try content.put(a, "type", .{ .string = "text" });
    try content.put(a, "text", .{ .string = text });

    var update: Json.ObjectMap = .{};
    try update.put(a, "sessionUpdate", .{ .string = kind });
    try update.put(a, "content", .{ .object = content });

    var params: Json.ObjectMap = .{};
    try params.put(a, "sessionId", .{ .string = session_id });
    try params.put(a, "update", .{ .object = update });

    var obj: Json.ObjectMap = .{};
    try obj.put(a, "jsonrpc", .{ .string = "2.0" });
    try obj.put(a, "method", .{ .string = "session/update" });
    try obj.put(a, "params", .{ .object = params });

    try writeFrame(writer, a, obj);
}

fn sendResult(writer: *std.Io.Writer, a: std.mem.Allocator, id: Value, result: Value) !void {
    var obj: Json.ObjectMap = .{};
    try obj.put(a, "jsonrpc", .{ .string = "2.0" });
    try obj.put(a, "id", id);
    try obj.put(a, "result", result);

    try writeFrame(writer, a, obj);
}

fn sendError(writer: *std.Io.Writer, a: std.mem.Allocator, id: ?Value, code: i64, message: []const u8) !void {
    var err_obj: Json.ObjectMap = .{};
    try err_obj.put(a, "code", .{ .integer = code });
    try err_obj.put(a, "message", .{ .string = message });

    var obj: Json.ObjectMap = .{};
    try obj.put(a, "jsonrpc", .{ .string = "2.0" });
    try obj.put(a, "id", id orelse .null);
    try obj.put(a, "error", .{ .object = err_obj });

    try writeFrame(writer, a, obj);
}

/// 三种帧只有外层字段不同，序列化和换行只写一次。
fn writeFrame(writer: *std.Io.Writer, a: std.mem.Allocator, obj: Json.ObjectMap) !void {
    const out = try Json.Stringify.valueAlloc(a, Value{ .object = obj }, .{});
    try writer.writeAll(out);
    try writer.writeAll("\n");
}

/// 内部错误：细节写 stderr，客户端只看到稳定文案。
fn fail(writer: *std.Io.Writer, a: std.mem.Allocator, id: Value, err: anyerror) !void {
    std.debug.print("acp: {s}\n", .{@errorName(err)});
    try sendError(writer, a, id, -32603, errorMessage(err));
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.SessionNotFound => "session not found",
        error.AgentExists => "agent already registered",
        error.IdSpaceExhausted => "no free agent id",
        error.OutOfMemory => "out of memory",
        error.InvalidHistory => "session history is corrupted",
        error.HistoryConflict => "session history changed underneath us",
        error.OpenFailed, error.ReadFailed, error.WriteFailed, error.LockFailed => "session storage unavailable",
        else => "internal error",
    };
}

fn stringParam(params: Value, key: []const u8) ?[]const u8 {
    if (params != .object) return null;
    const value = params.object.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// 只接受 text 内容块；resource_link 等暂不支持。空提示词报错。
fn extractPrompt(allocator: std.mem.Allocator, params: Value) ![]const u8 {
    const prompt = if (params == .object) params.object.get("prompt") orelse return error.MissingPrompt else return error.InvalidPrompt;
    if (prompt != .array) return error.InvalidPrompt;

    var text: std.ArrayList(u8) = .empty;
    for (prompt.array.items) |block| {
        if (block != .object) continue;
        const kind = block.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text")) continue;
        const content = block.object.get("text") orelse continue;
        if (content != .string) continue;
        if (text.items.len != 0) try text.append(allocator, '\n');
        try text.appendSlice(allocator, content.string);
    }
    if (text.items.len == 0) return error.EmptyPrompt;
    return text.toOwnedSlice(allocator);
}

// ---- 测试 ----

/// 固定回答的模型替身：prompt 测试不碰网络。
/// `emit_text` 非空时先通过 sink 发一个增量，模拟流式。
const FakeModel = struct {
    text: []const u8 = "hi",
    emit_text: ?[]const u8 = null,

    fn request(context: *anyopaque, allocator: std.mem.Allocator, value: Model.Request) Model.CallError!Model.Response {
        const self: *FakeModel = @ptrCast(@alignCast(context));
        if (value.sink) |sink| {
            if (self.emit_text) |chunk| sink.emit(.{ .text = chunk });
        }
        const response = Model.Response{ .text = self.text };
        return response.clone(allocator) catch return error.OutOfMemory;
    }
};

/// 一个完整的 Server + Scheduler + Storage，全部落在临时目录里。
const Fixture = struct {
    tmp: std.testing.TmpDir = undefined,
    storage: Storage = undefined,
    fake: FakeModel = .{},
    model: Model = undefined,
    scheduler: Scheduler = undefined,
    server: Server = undefined,

    fn init(self: *Fixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.storage = .{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = self.tmp.dir };
        self.fake = .{ .emit_text = "hi" }; // 模拟流式：先发一个增量
        self.model = .{ .context = &self.fake, .request_fn = FakeModel.request };
        self.scheduler = Scheduler.init(std.testing.allocator, &self.storage, &self.model, &.{}, 2);
        self.server = Server.init(std.testing.allocator, std.testing.io, &self.scheduler);
    }

    fn deinit(self: *Fixture) void {
        self.server.deinit();
        self.scheduler.deinit();
        self.tmp.cleanup();
    }

    /// 发一行请求，返回 stdout 里的完整输出。
    fn call(self: *Fixture, line: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        errdefer out.deinit();
        try self.server.handleLine(line, &out.writer);
        return out.toOwnedSlice();
    }
};

fn expectJson(out: []const u8, a: std.mem.Allocator) !Value {
    return Json.parseFromSliceLeaky(Value, a, out, .{});
}

test "initialize 返回 protocolVersion 1" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer std.testing.allocator.free(out);
    const parsed = try expectJson(out, a);
    try std.testing.expectEqual(@as(i64, 1), parsed.object.get("result").?.object.get("protocolVersion").?.integer);
}

test "非法 JSON 返回 -32700" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const out = try f.call("not json");
    defer std.testing.allocator.free(out);
    const parsed = try expectJson(out, arena.allocator());
    try std.testing.expectEqual(@as(i64, -32700), parsed.object.get("error").?.object.get("code").?.integer);
}

test "通知（无 id）不产生响应帧" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const out = try f.call("{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(usize, 0), out.len);
}

test "缺少 jsonrpc 或版本不对返回 -32600" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const missing = try f.call("{\"id\":1,\"method\":\"initialize\"}");
    defer std.testing.allocator.free(missing);
    try std.testing.expectEqual(@as(i64, -32600), (try expectJson(missing, arena.allocator())).object.get("error").?.object.get("code").?.integer);

    const wrong = try f.call("{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"initialize\"}");
    defer std.testing.allocator.free(wrong);
    try std.testing.expectEqual(@as(i64, -32600), (try expectJson(wrong, arena.allocator())).object.get("error").?.object.get("code").?.integer);
}

test "id 不是 string/number/null 时返回 -32600" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"initialize\"}");
    defer std.testing.allocator.free(out);
    const parsed = try expectJson(out, arena.allocator());
    try std.testing.expectEqual(@as(i64, -32600), parsed.object.get("error").?.object.get("code").?.integer);
}

test "session/new 分配 id，session/prompt 返回 end_turn" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(new_out);
    const new_json = try expectJson(new_out, a);
    const session_id = new_json.object.get("result").?.object.get("sessionId").?.string;
    try std.testing.expectEqualStrings("1", session_id);

    const prompt = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}}}", .{session_id});
    const out = try f.call(prompt);
    defer std.testing.allocator.free(out);

    // 先一帧 session/update（sink 实时发的增量），再一帧 prompt 响应。
    var lines = std.mem.splitScalar(u8, out, '\n');
    const update = try expectJson(lines.next().?, a);
    try std.testing.expectEqualStrings("session/update", update.object.get("method").?.string);
    try std.testing.expectEqualStrings("agent_message_chunk", update.object.get("params").?.object.get("update").?.object.get("sessionUpdate").?.string);
    const final = try expectJson(lines.next().?, a);
    try std.testing.expectEqualStrings("end_turn", final.object.get("result").?.object.get("stopReason").?.string);
}

test "session/load 未知 id 返回 -32602，且不创建历史" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/load\",\"params\":{\"sessionId\":\"42\",\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(out);
    const parsed = try expectJson(out, arena.allocator());
    try std.testing.expectEqual(@as(i64, -32602), parsed.object.get("error").?.object.get("code").?.integer);
    try std.testing.expect(!try f.storage.hasHistory(42));
}

test "session/load 回放历史文本" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const records = [_]Agent.Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .assistant = "hello" } },
    };
    try f.storage.appendTurn(7, &records);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/load\",\"params\":{\"sessionId\":\"7\",\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(out);

    var kinds: std.ArrayList([]const u8) = .empty;
    var saw_result = false;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try expectJson(line, a);
        if (parsed.object.get("method")) |method| {
            try std.testing.expectEqualStrings("session/update", method.string);
            const update = parsed.object.get("params").?.object.get("update").?;
            try kinds.append(a, update.object.get("sessionUpdate").?.string);
        } else {
            saw_result = parsed.object.get("result") != null;
        }
    }

    // 两帧回放 + 一帧结果；回放顺序与历史一致。
    try std.testing.expectEqual(@as(usize, 2), kinds.items.len);
    try std.testing.expectEqualStrings("user_message_chunk", kinds.items[0]);
    try std.testing.expectEqualStrings("agent_message_chunk", kinds.items[1]);
    try std.testing.expect(saw_result);
}

test "extractPrompt 合并 text 块并忽略非 text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const params = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"},{\"type\":\"resource_link\",\"uri\":\"file:///x\"},{\"type\":\"text\",\"text\":\"world\"}]}", .{});
    const text = try extractPrompt(arena.allocator(), params);
    try std.testing.expectEqualStrings("hello\nworld", text);
}

test "session/new 响应写失败时 session key 不会被二次释放" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // 固定小缓冲：一写就失败，模拟 stdout 被客户端关掉（EPIPE）。
    var buf: [1]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    f.server.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}", &writer) catch {};

    // key 仍然归 sessions 所有；deinit 时若再释放一次，testing allocator 会 panic。
    try std.testing.expectEqual(@as(usize, 1), f.server.sessions.count());
}
