//! 最小 ACP（Agent Client Protocol）服务端：JSON-RPC 2.0 over stdio。
//!
//! 支持 initialize / session/new / session/list / session/load / session/prompt / session/cancel。
//! stdout 只允许出现协议帧；所有日志/诊断必须走 stderr。
//!
//! 并发模型：
//! - 主线程读 stdin、分发请求；session/prompt 把 turn 交给 worker 线程，
//!   主线程不干等，继续读下一行（所以 cancel 读得进来）。
//! - 全局同时只允许一个在途 turn：调度层（Scheduler 与 OpenAiModel 的请求级
//!   arena）是单线程契约，跨 session 并行 turn 会踩坏共享状态。
//!   「一个 session 一个 turn」由这一条全局限制自然覆盖。
//! - 主线程与 worker 共用同一个 stdout writer，所有帧写入由 write_mutex 串行化。
//! - cancel 是一个原子标志：模型层在 SSE 分片之间、Agent 在迭代/工具边界检查。
//!
//! 当前限制（有意为之，不是待修 bug）：
//! - 客户端断开（EOF）时，在途 turn 跑完才退出，不强制中断。
//! - session/load 只回放文本记录。
//! - 不支持批量请求（ACP 不需要）。

const std = @import("std");
const builtin = @import("builtin");
const Record = @import("runtime/agent.zig").Record;
const ToolEvent = @import("runtime/agent.zig").ToolEvent;
const Model = @import("model.zig").Model;
const Tool = @import("tool/root.zig").Tool;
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
    @"session/list",
    @"session/load",
    @"session/prompt",
    @"session/cancel",
};

/// stdout 的帧输出句柄：主线程和 worker 线程共用一个 writer，所有写都串行化。
/// `writer` 的缓冲在 run() 栈上，joinAll 之后才失效，worker 不能跨 turn 持有。
const Out = struct {
    writer: *std.Io.Writer,
    mutex: *std.Io.Mutex,
    io: std.Io,

    fn lock(self: Out) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: Out) void {
        self.mutex.unlock(self.io);
    }

    fn flush(self: Out) !void {
        self.lock();
        defer self.unlock();
        try self.writer.flush();
    }
};

/// 从请求行里解析出来的、跨线程存活的 id 副本。
/// Worker 线程响应时用它重建 Value；none 表示请求没有 id。
const RequestId = union(enum) {
    none,
    string: []u8,
    integer: i64,
    float: f64,

    fn from(allocator: std.mem.Allocator, value: ?Value) !RequestId {
        return switch (value orelse return .none) {
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .integer => |n| .{ .integer = n },
            .float => |n| .{ .float = n },
            else => .none,
        };
    }

    fn toValue(self: RequestId, a: std.mem.Allocator) !Value {
        return switch (self) {
            .none => .null,
            .string => |s| .{ .string = try a.dupe(u8, s) },
            .integer => |n| .{ .integer = n },
            .float => |n| .{ .float = n },
        };
    }

    fn deinit(self: RequestId, allocator: std.mem.Allocator) void {
        switch (self) {
            .string => |s| allocator.free(s),
            else => {},
        }
    }
};

/// 把一个 turn 的上行事件实时转成 session/update 帧：
/// 模型增量 -> agent_message_chunk / agent_thought_chunk，
/// 工具调用 -> tool_call / tool_call_update。
/// 每帧都 flush：stdout 有缓冲，不 flush 客户端就看不到「实时」。
/// 写失败只忽略——stdout 坏了在下一帧或收尾 flush 时自然会暴露。
const SessionObserver = struct {
    out: Out,
    a: std.mem.Allocator,
    session_id: []const u8,

    fn onDelta(context: *anyopaque, delta: Model.Delta) void {
        const self: *SessionObserver = @ptrCast(@alignCast(context));
        const kind: []const u8 = switch (delta) {
            .text => "agent_message_chunk",
            .reasoning => "agent_thought_chunk",
        };
        const text: []const u8 = switch (delta) {
            .text => |t| t,
            .reasoning => |r| r,
        };
        sendContentUpdate(self.out, self.a, self.session_id, kind, text) catch return;
        self.out.flush() catch return;
    }

    fn onToolEvent(context: *anyopaque, event: ToolEvent) void {
        const self: *SessionObserver = @ptrCast(@alignCast(context));
        switch (event) {
            .call => |call| self.toolCall(call) catch return,
            .result => |result| self.toolResult(result) catch return,
        }
        self.out.flush() catch return;
    }

    fn toolCall(self: *SessionObserver, call: Tool.Call) !void {
        var update: Json.ObjectMap = .{};
        try update.put(self.a, "sessionUpdate", .{ .string = "tool_call" });
        try update.put(self.a, "toolCallId", .{ .string = call.id });
        const title = try std.fmt.allocPrint(self.a, "{s} {s}", .{ call.name, previewArg(call.arguments) });
        try update.put(self.a, "title", .{ .string = title });
        try update.put(self.a, "kind", .{ .string = toolKind(call.name) });
        try update.put(self.a, "status", .{ .string = "in_progress" });
        try update.put(self.a, "rawInput", .{ .string = call.arguments });
        try sendUpdate(self.out, self.a, self.session_id, update);
    }

    fn toolResult(self: *SessionObserver, result: Tool.Result) !void {
        var content: Json.ObjectMap = .{};
        try content.put(self.a, "type", .{ .string = "content" });
        var text_block: Json.ObjectMap = .{};
        try text_block.put(self.a, "type", .{ .string = "text" });
        try text_block.put(self.a, "text", .{ .string = result.output });
        try content.put(self.a, "content", .{ .object = text_block });

        var contents: Json.Array = .init(self.a);
        try contents.append(.{ .object = content });

        var update: Json.ObjectMap = .{};
        try update.put(self.a, "sessionUpdate", .{ .string = "tool_call_update" });
        try update.put(self.a, "toolCallId", .{ .string = result.call_id });
        try update.put(self.a, "status", .{ .string = if (result.failed) "failed" else "completed" });
        try update.put(self.a, "content", .{ .array = contents });
        try sendUpdate(self.out, self.a, self.session_id, update);
    }
};

/// 一个正在运行的 turn。
/// worker 线程跑循环，主线程通过 `cancel` 通知取消、通过 `done` 观察完成。
/// session_id / text / request_id 是跨线程存活副本，由 deinit 释放。
const RunningTurn = struct {
    server: *Server,
    scheduler: *Scheduler,
    agent_id: u64,
    cancel: std.atomic.Value(bool) = .{ .raw = false },
    done: std.atomic.Value(bool) = .{ .raw = false },
    thread: std.Thread = undefined,
    request_id: RequestId,
    session_id: []u8,
    text: []u8,
    out: Out,

    fn deinit(self: *RunningTurn, allocator: std.mem.Allocator) void {
        self.request_id.deinit(allocator);
        allocator.free(self.session_id);
        allocator.free(self.text);
    }
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    scheduler: ?*Scheduler = null,
    /// ACP 的 sessionId → Scheduler 的 agent id。key 由本结构持有。
    sessions: std.StringHashMapUnmanaged(u64) = .empty,
    /// 正在运行的 turn：agent_id -> 运行态。
    /// 主线程读写 map；worker 线程只读自己的 cancel 标志。
    running: std.AutoHashMapUnmanaged(u64, *RunningTurn) = .empty,
    /// stdout 帧的互斥锁：主线程与 worker 共用同一个 writer。
    write_mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, scheduler: *Scheduler) Server {
        return .{ .allocator = allocator, .io = io, .scheduler = scheduler };
    }

    pub fn deinit(self: *Server) void {
        // worker 可能还没跑完；join 一遍再释放，避免悬挂指针。
        self.joinAll();
        var it = self.sessions.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.sessions.deinit(self.allocator);
        std.debug.assert(self.running.count() == 0);
        self.running.deinit(self.allocator);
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
                const out = Out{ .writer = &writer.interface, .mutex = &self.write_mutex, .io = self.io };
                self.handleLine(line.written(), out) catch |err| {
                    std.debug.print("acp: {s}\n", .{@errorName(err)});
                };
                self.reap();
                try out.flush();
            }

            // EOF：最后一行没有换行符时也会走到这里，处理完就退出。
            if (framed == null) break;
            reader.interface.toss(1); // 丢掉分隔符 '\n'
        }
        // 客户端断开：等所有在途 turn 收尾，再让 writer 失效。
        self.joinAll();
        try writer.interface.flush();
    }

    /// 回收已经跑完的 turn：join 线程并释放资源。
    /// 只在主线程调用；worker 只把自己的 done 置位。
    fn reap(self: *Server) void {
        var finished: std.ArrayList(u64) = .empty;
        defer finished.deinit(self.allocator);

        var it = self.running.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.done.load(.acquire)) {
                finished.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }

        for (finished.items) |agent_id| {
            if (self.running.fetchRemove(agent_id)) |removed| {
                removed.value.thread.join();
                removed.value.deinit(self.allocator);
                self.allocator.destroy(removed.value);
            }
        }
    }

    /// 等所有在途 turn 跑完。EOF / deinit 时调用：writer 栈上缓冲即将失效。
    /// 注意不能在这里直接 join：join 会 munmap 线程栈，reap 再 join 同一个
    /// turn 就是读已释放的内存。这里只等 done 标志，统一由 reap join。
    fn joinAll(self: *Server) void {
        while (self.running.count() > 0) {
            var it = self.running.iterator();
            const turn = it.next().?.value_ptr.*;
            while (!turn.done.load(.acquire)) {
                std.Thread.yield() catch {};
            }
            self.reap();
        }
    }

    fn handleLine(self: *Server, line: []const u8, out: Out) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const root = Json.parseFromSliceLeaky(Value, a, line, .{}) catch {
            try sendError(out, a, null, -32700, "parse error");
            return;
        };
        if (root != .object) {
            try sendError(out, a, null, -32600, "invalid request: expected an object");
            return;
        }

        const id: ?Value = root.object.get("id");
        const method_value = root.object.get("method") orelse {
            try sendError(out, a, id, -32600, "invalid request: missing method");
            return;
        };
        if (method_value != .string) {
            try sendError(out, a, id, -32600, "invalid request: method must be a string");
            return;
        }

        // JSON-RPC 2.0 只允许 string / number / null 作为 id，其他类型原样回显会污染协议。
        if (id) |value| switch (value) {
            .string, .integer, .float, .null => {},
            else => {
                try sendError(out, a, null, -32600, "invalid request: id must be string, number or null");
                return;
            },
        };

        const version = root.object.get("jsonrpc") orelse {
            try sendError(out, a, id, -32600, "invalid request: missing jsonrpc");
            return;
        };
        if (version != .string or !std.mem.eql(u8, version.string, "2.0")) {
            try sendError(out, a, id, -32600, "invalid request: jsonrpc must be \"2.0\"");
            return;
        }

        const params: Value = root.object.get("params") orelse .null;
        const method = std.meta.stringToEnum(Method, method_value.string) orelse {
            if (id != null) try sendError(out, a, id, -32601, "method not found");
            return;
        };

        // session/cancel 本身就是通知；其余方法要响应，所以必须带 id。
        // 缺 id 时既不执行也不回复——通知不能产生响应帧，静默执行更糟。
        if (method != .@"session/cancel" and id == null) {
            std.debug.print("acp: 忽略缺少 id 的 {s}\n", .{method_value.string});
            return;
        }

        switch (method) {
            .initialize => try handleInitialize(out, a, id.?),
            .@"session/new" => try self.handleSessionNew(out, a, id.?, params),
            .@"session/list" => try self.handleSessionList(out, a, id.?, params),
            .@"session/load" => try self.handleSessionLoad(out, a, id.?, params),
            .@"session/prompt" => try self.handleSessionPrompt(out, a, id.?, params),
            .@"session/cancel" => try self.handleSessionCancel(out, a, id, params),
        }
    }

    fn handleInitialize(out: Out, a: std.mem.Allocator, id: Value) !void {
        var prompt_caps: Json.ObjectMap = .{};
        try prompt_caps.put(a, "image", .{ .bool = false });
        try prompt_caps.put(a, "audio", .{ .bool = false });
        try prompt_caps.put(a, "embeddedContext", .{ .bool = false });

        var caps: Json.ObjectMap = .{};
        try caps.put(a, "loadSession", .{ .bool = true });
        // session/list：SessionInfo 的 cwd 由 setCwd 随 session/new、session/load 落盘。
        var session_caps: Json.ObjectMap = .{};
        try session_caps.put(a, "list", .{ .object = .{} });
        try caps.put(a, "sessionCapabilities", .{ .object = session_caps });
        try caps.put(a, "promptCapabilities", .{ .object = prompt_caps });

        var info: Json.ObjectMap = .{};
        try info.put(a, "name", .{ .string = "kymido-harness" });
        try info.put(a, "version", .{ .string = "0.0.0" });

        var result: Json.ObjectMap = .{};
        try result.put(a, "protocolVersion", .{ .integer = 1 });
        try result.put(a, "agentCapabilities", .{ .object = caps });
        try result.put(a, "agentInfo", .{ .object = info });

        try sendResult(out, a, id, .{ .object = result });
    }

    fn handleSessionNew(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const cwd = stringParam(params, "cwd") orelse {
            try sendError(out, a, id, -32602, "session/new: cwd is required");
            return;
        };
        if (!std.fs.path.isAbsolute(cwd)) {
            try sendError(out, a, id, -32602, "session/new: cwd must be absolute");
            return;
        }
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };

        // 新会话的 id 由调度层分配：跳过已占用的编号，避免和旧历史冲突。
        const agent_id = scheduler.create() catch |err| return fail(out, a, id, err);
        // cwd 是工具的执行环境，并由 setCwd 持久化给 session/list。
        scheduler.setCwd(agent_id, cwd) catch |err| return fail(out, a, id, err);
        const session_id = std.fmt.allocPrint(self.allocator, "{d}", .{agent_id}) catch {
            try sendError(out, a, id, -32603, "out of memory");
            return;
        };

        // 只有 put 失败才由这里释放；成功后 key 归 map 所有，由 deinit 统一释放。
        self.sessions.put(self.allocator, session_id, agent_id) catch {
            self.allocator.free(session_id);
            try sendError(out, a, id, -32603, "out of memory");
            return;
        };

        var result: Json.ObjectMap = .{};
        try result.put(a, "sessionId", .{ .string = session_id });
        try sendResult(out, a, id, .{ .object = result });
    }

    /// 列出所有有落盘历史且有 cwd 的会话。可选 `cwd` 参数按工作目录过滤。
    /// Storage 已过滤空 cwd；ACP SessionInfo 必填 sessionId + cwd。
    fn handleSessionList(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const filter = stringParam(params, "cwd");
        const sessions = scheduler.listSessions(a) catch |err| return fail(out, a, id, err);

        var listed: Json.Array = .init(a);
        for (sessions) |session| {
            const cwd = session.cwd;
            if (filter) |f| {
                if (!std.mem.eql(u8, f, cwd)) continue;
            }
            var entry: Json.ObjectMap = .{};
            const session_id = std.fmt.allocPrint(a, "{d}", .{session.id}) catch return oomError(out, a, id);
            entry.put(a, "sessionId", .{ .string = session_id }) catch return oomError(out, a, id);
            entry.put(a, "cwd", .{ .string = cwd }) catch return oomError(out, a, id);
            listed.append(.{ .object = entry }) catch return oomError(out, a, id);
        }

        var result: Json.ObjectMap = .{};
        result.put(a, "sessions", .{ .array = listed }) catch return oomError(out, a, id);
        try sendResult(out, a, id, .{ .object = result });
    }

    fn handleSessionLoad(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/load: sessionId is required");
            return;
        };
        const cwd = stringParam(params, "cwd") orelse {
            try sendError(out, a, id, -32602, "session/load: cwd is required");
            return;
        };
        if (!std.fs.path.isAbsolute(cwd)) {
            try sendError(out, a, id, -32602, "session/load: cwd must be absolute");
            return;
        }
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };

        // 已经在本进程里加载过：客户端本来就有这份历史，不用再回放。
        const agent_id = blk: {
            if (self.sessions.get(session_id)) |existing| break :blk existing;

            const parsed_id = std.fmt.parseInt(u64, session_id, 10) catch {
                try sendError(out, a, id, -32602, "session/load: unknown sessionId");
                return;
            };
            // 必须真的存在历史；否则「加载」会静默变成新建，还会为客户端指定的
            // 任意 id 创建历史记录。
            scheduler.restoreExisting(parsed_id) catch |err| switch (err) {
                error.SessionNotFound => {
                    try sendError(out, a, id, -32602, "session/load: unknown sessionId");
                    return;
                },
                else => return fail(out, a, id, err),
            };

            const key = self.allocator.dupe(u8, session_id) catch {
                try sendError(out, a, id, -32603, "out of memory");
                return;
            };
            self.sessions.put(self.allocator, key, parsed_id) catch {
                self.allocator.free(key);
                try sendError(out, a, id, -32603, "out of memory");
                return;
            };

            // ACP 要求 load 把历史回放给客户端；否则客户端显示空对话，
            // 而模型却带着全部上下文，两边永久不一致。
            if (scheduler.getAgent(parsed_id)) |agent| {
                try replayHistory(out, a, session_id, agent.records.items);
            }
            break :blk parsed_id;
        };

        // 无论本进程是否首次加载，都按本次请求的 cwd 重设工具执行环境
        // （setCwd 本身支持替换旧值）；否则已加载会话传新 cwd 会被静默丢弃。
        scheduler.setCwd(agent_id, cwd) catch |err| return fail(out, a, id, err);

        try sendResult(out, a, id, .{ .object = .{} });
    }

    /// 从请求里提取并复制跨线程存活的数据：request_id / session_id / text。
    /// 放在 turn 创建之前：失败时各退各的，不会留下半初始化的 RunningTurn。
    fn prepareTurnData(allocator: std.mem.Allocator, id: Value, session_id: []const u8, text: []const u8) !TurnData {
        var data: TurnData = .{
            .request_id = try RequestId.from(allocator, id),
            .session_id = try allocator.dupe(u8, session_id),
            .text = try allocator.dupe(u8, text),
        };
        errdefer data.deinit(allocator);
        return data;
    }

    const TurnData = struct {
        request_id: RequestId,
        session_id: []u8,
        text: []u8,

        fn deinit(self: *TurnData, allocator: std.mem.Allocator) void {
            self.request_id.deinit(allocator);
            allocator.free(self.session_id);
            allocator.free(self.text);
        }
    };

    fn handleSessionPrompt(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/prompt: sessionId is required");
            return;
        };
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const agent_id = self.sessions.get(session_id) orelse {
            try sendError(out, a, id, -32602, "session/prompt: unknown sessionId");
            return;
        };

        const text = extractPrompt(a, params) catch |err| switch (err) {
            error.MissingPrompt => return sendError(out, a, id, -32602, "session/prompt: prompt is required"),
            error.InvalidPrompt => return sendError(out, a, id, -32602, "session/prompt: prompt must be an array"),
            error.EmptyPrompt => return sendError(out, a, id, -32602, "session/prompt: prompt contains no text"),
            else => return fail(out, a, id, err),
        };

        // 同一 session 不允许并行的 turn：历史是单写者模型。
        // 先回收已完成的 turn，否则僵尸条目会把下一个 prompt 顶掉
        // （reap 只在 handleLine 返回后跑，而本检查在它之前）。
        self.reap();
        if (self.running.count() != 0) {
            try sendError(out, a, id, -32603, "session/prompt: a turn is already running");
            return;
        }

        // 跨线程副本：arena 在本函数返回后即释放。
        // 所有权用标志位控制：spawn 成功前任何失败路径都由 defer 清理，
        // 成功后交给 reap/joinAll。不能叠用 errdefer——LIFO 顺序下
        // 两个 errdefer 会在错误路径上重复 deinit（曾导致 double free）。
        var data = prepareTurnData(self.allocator, id, session_id, text) catch
            return sendError(out, a, id, -32603, "out of memory");
        var data_owned = true;
        defer if (data_owned) data.deinit(self.allocator);

        const turn = self.allocator.create(RunningTurn) catch
            return sendError(out, a, id, -32603, "out of memory");
        var turn_owned = true;
        defer if (turn_owned) {
            // put 失败时不在 map 里，remove 是 no-op；spawn 失败时把条目摘掉。
            _ = self.running.remove(agent_id);
            turn.deinit(self.allocator);
            self.allocator.destroy(turn);
        };

        turn.* = .{
            .server = self,
            .agent_id = agent_id,
            .scheduler = scheduler,
            .request_id = data.request_id,
            .session_id = data.session_id,
            .text = data.text,
            .out = out,
        };
        // 三个堆字段已被 turn 接管：之后的失败路径只由 turn_owned 的 defer 清理。
        data_owned = false;

        self.running.put(self.allocator, agent_id, turn) catch |err| return fail(out, a, id, err);
        turn.thread = std.Thread.spawn(.{}, turnWorker, .{turn}) catch
            return sendError(out, a, id, -32603, "thread spawn failed");
        turn_owned = false;
    }

    fn handleSessionCancel(self: *Server, out: Out, a: std.mem.Allocator, id: ?Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/cancel: sessionId is required");
            return;
        };
        const agent_id = self.sessions.get(session_id) orelse {
            try sendError(out, a, id, -32602, "session/cancel: unknown sessionId");
            return;
        };
        // 置位即可：worker 在下一个 SSE 分片 / 工具边界看见并收尾。
        if (self.running.get(agent_id)) |turn| {
            turn.cancel.store(true, .release);
        }
        if (id) |value| try sendResult(out, a, value, .{ .object = .{} });
    }
};

/// worker 线程：跑一个 turn，把停止原因作为响应发回客户端。
/// turn 期间的所有 stdout 输出（observer 的帧 + 结果帧）都由它发出；
/// 与主线程的帧输出通过 Server.write_mutex 串行化。
fn turnWorker(turn: *RunningTurn) void {
    const self = turn.server;

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var observer = SessionObserver{ .out = turn.out, .a = a, .session_id = turn.session_id };
    const run_result = turn.scheduler.runTurn(turn.agent_id, turn.text, .{
        .model = .{ .context = &observer, .onDelta = SessionObserver.onDelta },
        .tool = .{ .context = &observer, .onEvent = SessionObserver.onToolEvent },
    }, .{ .cancel = &turn.cancel });

    // 收尾顺序：先发结果帧，再标记完成（主线程 reap 时 join 并释放）。
    defer turn.done.store(true, .release);

    const request_value = turn.request_id.toValue(a) catch .null;

    const stop_reason: []const u8 = if (run_result) |t| switch (t.reason) {
        .completed => "end_turn",
        .cancelled => "cancelled",
        .max_iters => "max_turn_requests",
        .failed => |message| failure: {
            // turn 已经落盘，再用 JSON-RPC 错误会让客户端丢弃它，
            // 重试就会重复输入；用 ACP 的 refusal 保持两边一致。
            std.debug.print("acp: turn failed: {s}\n", .{message});
            break :failure "refusal";
        },
    } else |err| blk: {
        // 两种失败在协议上故意不同：.failed 是「turn 跑完并落盘了，但结果
        // 是失败」→ refusal，历史保留；runTurn 抛 error 是「turn 没跑完
        // （或没落盘）」→ JSON-RPC error，客户端可重试。
        // 取消比错误优先：客户端要的就是 cancelled。
        if (turn.cancel.load(.acquire)) break :blk "cancelled";
        fail(turn.out, a, request_value, err) catch {};
        return;
    };

    var result: Json.ObjectMap = .{};
    result.put(a, "stopReason", .{ .string = stop_reason }) catch return;
    sendResult(turn.out, a, request_value, .{ .object = result }) catch {};
    turn.out.flush() catch {};
}

/// 历史回放：目前只重建文本（输入 / 回答 / 思维链），工具调用不重建 UI。
fn replayHistory(out: Out, a: std.mem.Allocator, session_id: []const u8, records: []const Record) !void {
    for (records) |record| {
        switch (record.part) {
            .input => |text| try sendContentUpdate(out, a, session_id, "user_message_chunk", text),
            .reasoning => |text| try sendContentUpdate(out, a, session_id, "agent_thought_chunk", text),
            .assistant => |text| try sendContentUpdate(out, a, session_id, "agent_message_chunk", text),
            .tool_call, .tool_result, .summary, .turn_end => {},
        }
    }
}

/// 文本/思维链增量：内容块形式的 update。
fn sendContentUpdate(out: Out, a: std.mem.Allocator, session_id: []const u8, kind: []const u8, text: []const u8) !void {
    var content: Json.ObjectMap = .{};
    try content.put(a, "type", .{ .string = "text" });
    try content.put(a, "text", .{ .string = text });

    var update: Json.ObjectMap = .{};
    try update.put(a, "sessionUpdate", .{ .string = kind });
    try update.put(a, "content", .{ .object = content });

    try sendUpdate(out, a, session_id, update);
}

/// 任意 session/update 负载（工具事件等）。
fn sendUpdate(out: Out, a: std.mem.Allocator, session_id: []const u8, update: Json.ObjectMap) !void {
    var params: Json.ObjectMap = .{};
    try params.put(a, "sessionId", .{ .string = session_id });
    try params.put(a, "update", .{ .object = update });

    var obj: Json.ObjectMap = .{};
    try obj.put(a, "jsonrpc", .{ .string = "2.0" });
    try obj.put(a, "method", .{ .string = "session/update" });
    try obj.put(a, "params", .{ .object = params });

    try writeFrame(out, a, obj);
}

/// 工具名 -> ACP 的 ToolKind（客户端据此选图标/展示方式）。
fn toolKind(name: []const u8) []const u8 {
    const known = .{
        .{ "read", "read" },
        .{ "grep", "search" },
        .{ "write", "edit" },
        .{ "bash", "execute" },
    };
    inline for (known) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return "other";
}

/// tool_call 的 title 里塞一版短参数，长参数截断，避免整帧过长。
const title_preview_bytes: usize = 120;

fn previewArg(arguments: []const u8) []const u8 {
    return arguments[0..@min(arguments.len, title_preview_bytes)];
}

fn sendResult(out: Out, a: std.mem.Allocator, id: Value, result: Value) !void {
    var obj: Json.ObjectMap = .{};
    try obj.put(a, "jsonrpc", .{ .string = "2.0" });
    try obj.put(a, "id", id);
    try obj.put(a, "result", result);

    try writeFrame(out, a, obj);
}

fn sendError(out: Out, a: std.mem.Allocator, id: ?Value, code: i64, message: []const u8) !void {
    var err_obj: Json.ObjectMap = .{};
    try err_obj.put(a, "code", .{ .integer = code });
    try err_obj.put(a, "message", .{ .string = message });

    var obj: Json.ObjectMap = .{};
    try obj.put(a, "jsonrpc", .{ .string = "2.0" });
    try obj.put(a, "id", id orelse .null);
    try obj.put(a, "error", .{ .object = err_obj });

    try writeFrame(out, a, obj);
}

/// 三种帧只有外层字段不同，序列化和换行只写一次。
fn writeFrame(out: Out, a: std.mem.Allocator, obj: Json.ObjectMap) !void {
    out.lock();
    defer out.unlock();

    const text = try Json.Stringify.valueAlloc(a, Value{ .object = obj }, .{});
    try out.writer.writeAll(text);
    try out.writer.writeAll("\n");
}

/// 内部错误：细节写 stderr，客户端只看到稳定文案。
fn fail(out: Out, a: std.mem.Allocator, id: Value, err: anyerror) !void {
    std.debug.print("acp: {s}\n", .{@errorName(err)});
    try sendError(out, a, id, -32603, errorMessage(err));
}

/// 构造响应过程中 OOM：与 session/new 等其他 handler 一致，回 -32603 而不是让请求悬空。
fn oomError(out: Out, a: std.mem.Allocator, id: Value) !void {
    try sendError(out, a, id, -32603, "out of memory");
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.SessionNotFound => "session not found",
        error.AgentExists => "agent already registered",
        error.IdSpaceExhausted => "no free agent id",
        error.OutOfMemory => "out of memory",
        error.InvalidHistory => "session history is corrupted",
        error.HistoryConflict => "session history changed underneath us",
        error.DbOpenFailed, error.DbPrepareFailed, error.DbExecFailed, error.DbBusy, error.DbSchemaMismatch => "session storage unavailable",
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
    /// 按顺序返回的响应；用完后回落到 `text`。
    responses: []const Model.Response = &.{},
    index: usize = 0,

    fn request(context: *anyopaque, allocator: std.mem.Allocator, value: Model.Request) Model.CallError!Model.Response {
        const self: *FakeModel = @ptrCast(@alignCast(context));
        if (value.sink) |sink| {
            if (self.emit_text) |chunk| sink.emit(.{ .text = chunk });
        }
        const response = if (self.index < self.responses.len) blk: {
            const next = self.responses[self.index];
            self.index += 1;
            break :blk next;
        } else Model.Response{ .text = self.text };
        return response.clone(allocator) catch return error.OutOfMemory;
    }
};

/// 无状态假工具：把参数原样回显，测试用。
fn echoInvoke(context: *anyopaque, allocator: std.mem.Allocator, call: Tool.Call, env: Tool.Env) Tool.Error!Tool.Result {
    _ = context;
    _ = env;
    return .{
        .call_id = try allocator.dupe(u8, call.id),
        .output = try allocator.dupe(u8, "echoed"),
        .failed = false,
    };
}

const echo_tool: Tool = .{
    .name = "echo",
    .description = "Echo back the arguments.",
    .risk = .read,
    .parameters = .{
        .properties = &.{.{ .name = "text", .kind = .string, .description = "Text to echo." }},
        .required = &.{"text"},
    },
    .invoke_fn = echoInvoke,
};

/// 测试里注册的工具表。
const test_tools = [_]Tool{echo_tool};

/// 一个完整的 Server + Scheduler + Storage，全部落在临时目录里。
const Fixture = struct {
    tmp: std.testing.TmpDir = undefined,
    storage: Storage = undefined,
    fake: FakeModel = .{},
    model: Model = undefined,
    scheduler: Scheduler = undefined,
    server: Server = undefined,

    fn init(self: *Fixture) !void {
        try self.initWith(.{ .emit_text = "hi" }, 2); // 模拟流式：先发一个增量
    }

    fn initWith(self: *Fixture, fake: FakeModel, max_iters: u32) !void {
        self.tmp = std.testing.tmpDir(.{});
        const db_path = try std.fs.path.resolve(std.testing.allocator, &.{ std.testing.TmpDir.parent_dir_path, self.tmp.sub_path[0..], "sessions.db" });
        defer std.testing.allocator.free(db_path);
        self.storage = try Storage.open(std.testing.allocator, std.testing.io, db_path);
        self.fake = fake;
        self.model = .{ .context = &self.fake, .request_fn = FakeModel.request };
        self.scheduler = Scheduler.init(std.testing.allocator, std.testing.io, &self.storage, &self.model, &test_tools, max_iters);
        self.server = Server.init(std.testing.allocator, std.testing.io, &self.scheduler);
    }

    fn deinit(self: *Fixture) void {
        self.server.deinit();
        self.scheduler.deinit();
        self.storage.deinit();
        self.tmp.cleanup();
    }

    /// 发一行请求，返回 stdout 里的完整输出。
    /// prompt 会起 worker 线程，这里等它跑完再返回，保持测试同步语义。
    fn call(self: *Fixture, line: []const u8) ![]u8 {
        return callOn(&self.server, line);
    }
};

/// 对任意 Server 发一行请求；prompt 会起 worker，这里等它跑完再返回。
fn callOn(server: *Server, line: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    const o = Out{ .writer = &out.writer, .mutex = &server.write_mutex, .io = server.io };
    try server.handleLine(line, o);
    server.joinAll();
    return out.toOwnedSlice();
}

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

    const records = [_]Record{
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

test "session/list：返回 sessionId + cwd，支持 cwd 过滤与能力声明" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // initialize 必须声明 sessionCapabilities.list，否则合规客户端不会调 session/list。
    const init_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer std.testing.allocator.free(init_out);
    const init_parsed = try expectJson(init_out, a);
    const session_caps = init_parsed.object.get("result").?.object.get("agentCapabilities").?.object.get("sessionCapabilities").?.object;
    try std.testing.expect(session_caps.get("list") != null);

    // 两个会话各自落盘历史与 cwd。
    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try f.storage.appendTurn(3, &records);
    try f.storage.appendTurn(5, &records);
    try f.scheduler.setCwd(3, "/tmp/alpha");
    try f.scheduler.setCwd(5, "/tmp/beta");

    // 不过滤：两个都列，升序，且都是 SessionInfo 必填的 sessionId + cwd。
    const out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/list\"}");
    defer std.testing.allocator.free(out);
    const parsed = try expectJson(out, a);
    const listed = parsed.object.get("result").?.object.get("sessions").?.array;
    try std.testing.expectEqual(@as(usize, 2), listed.items.len);
    try std.testing.expectEqualStrings("3", listed.items[0].object.get("sessionId").?.string);
    try std.testing.expectEqualStrings("/tmp/alpha", listed.items[0].object.get("cwd").?.string);
    try std.testing.expectEqualStrings("5", listed.items[1].object.get("sessionId").?.string);
    try std.testing.expectEqualStrings("/tmp/beta", listed.items[1].object.get("cwd").?.string);

    // cwd 过滤：只留匹配的那个。
    const filtered_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/list\",\"params\":{\"cwd\":\"/tmp/beta\"}}");
    defer std.testing.allocator.free(filtered_out);
    const filtered = try expectJson(filtered_out, a);
    const filtered_listed = filtered.object.get("result").?.object.get("sessions").?.array;
    try std.testing.expectEqual(@as(usize, 1), filtered_listed.items.len);
    try std.testing.expectEqualStrings("5", filtered_listed.items[0].object.get("sessionId").?.string);
}

test "session/list：cwd 未落盘的会话跳过，不进列表" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    // 只落盘历史，没有 setCwd：cwd 无法给出，SessionInfo 不完整。
    try f.storage.appendTurn(2, &records);

    const out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/list\"}");
    defer std.testing.allocator.free(out);
    const parsed = try expectJson(out, a);
    const listed = parsed.object.get("result").?.object.get("sessions").?.array;
    try std.testing.expectEqual(@as(usize, 0), listed.items.len);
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
    const o = Out{ .writer = &writer, .mutex = &f.server.write_mutex, .io = f.server.io };
    f.server.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}", o) catch {};

    // key 仍然归 sessions 所有；deinit 时若再释放一次，testing allocator 会 panic。
    try std.testing.expectEqual(@as(usize, 1), f.server.sessions.count());
}

test "session/prompt：工具调用实时发 tool_call 与 tool_call_update 帧" {
    var f: Fixture = undefined;
    try f.initWith(.{
        .responses = &.{
            .{ .text = "", .tool_calls = &.{.{ .id = "call_1", .name = "echo", .arguments = "{\"text\":\"hi\"}" }} },
            .{ .text = "done" },
        },
    }, 3);
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(new_out);
    const session_id = (try expectJson(new_out, a)).object.get("result").?.object.get("sessionId").?.string;

    const prompt = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"go\"}}]}}}}", .{session_id});
    const out = try f.call(prompt);
    defer std.testing.allocator.free(out);

    var kinds: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try expectJson(line, a);
        if (parsed.object.get("params")) |params| {
            const update = params.object.get("update").?;
            try kinds.append(a, update.object.get("sessionUpdate").?.string);
        }
    }

    // 顺序：tool_call -> tool_call_update -> assistant chunk -> result
    var saw_call = false;
    var saw_update = false;
    for (kinds.items) |kind| {
        if (std.mem.eql(u8, kind, "tool_call")) saw_call = true;
        if (std.mem.eql(u8, kind, "tool_call_update")) {
            try std.testing.expect(saw_call); // 必须先有 tool_call
            saw_update = true;
        }
    }
    try std.testing.expect(saw_call);
    try std.testing.expect(saw_update);

    // 最后一帧是 stopReason end_turn
    try std.testing.expect(std.mem.indexOf(u8, out, "\"stopReason\":\"end_turn\"") != null);

    // 落库粒度：input -> tool_call -> tool_result -> assistant -> turn_end。
    const persisted = try f.storage.loadHistory(1, a);
    var part_kinds: std.ArrayList([]const u8) = .empty;
    for (persisted) |record| {
        try part_kinds.append(a, @tagName(std.meta.activeTag(record.part)));
    }
    try std.testing.expectEqual(@as(usize, 5), part_kinds.items.len);
    try std.testing.expectEqualStrings("input", part_kinds.items[0]);
    try std.testing.expectEqualStrings("tool_call", part_kinds.items[1]);
    try std.testing.expectEqualStrings("tool_result", part_kinds.items[2]);
    try std.testing.expectEqualStrings("assistant", part_kinds.items[3]);
    try std.testing.expectEqualStrings("turn_end", part_kinds.items[4]);
}

test "session/prompt：两轮会话落库，session/load 按顺序回放" {
    var f: Fixture = undefined;
    try f.initWith(.{ .responses = &.{ .{ .text = "first" }, .{ .text = "second" } } }, 2);
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(new_out);
    const session_id = (try expectJson(new_out, a)).object.get("result").?.object.get("sessionId").?.string;

    for ([_][]const u8{ "one", "two" }, 2..) |text, id| {
        const prompt = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{ id, session_id, text });
        const out = try f.call(prompt);
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"stopReason\":\"end_turn\"") != null);
    }

    const persisted = try f.storage.loadHistory(1, a);
    try std.testing.expectEqual(@as(usize, 6), persisted.len);
    try std.testing.expectEqualStrings("one", persisted[0].part.input);
    try std.testing.expectEqualStrings("first", persisted[1].part.assistant);
    try std.testing.expectEqual(@as(u64, 1), persisted[0].turn_id);
    try std.testing.expectEqualStrings("two", persisted[3].part.input);
    try std.testing.expectEqualStrings("second", persisted[4].part.assistant);
    try std.testing.expectEqual(@as(u64, 2), persisted[3].turn_id);

    // 新 Server 模拟客户端重连：同一 scheduler/storage，但 sessions map 为空。
    var server2 = Server.init(std.testing.allocator, std.testing.io, &f.scheduler);
    defer server2.deinit();

    const load_out = try callOn(&server2, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/load\",\"params\":{\"sessionId\":\"1\",\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(load_out);

    var kinds: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, load_out, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try expectJson(line, a);
        if (parsed.object.get("params")) |params| {
            const update = params.object.get("update").?;
            try kinds.append(a, update.object.get("sessionUpdate").?.string);
        }
    }
    try std.testing.expectEqual(@as(usize, 4), kinds.items.len);
    try std.testing.expectEqualStrings("user_message_chunk", kinds.items[0]);
    try std.testing.expectEqualStrings("agent_message_chunk", kinds.items[1]);
    try std.testing.expectEqualStrings("user_message_chunk", kinds.items[2]);
    try std.testing.expectEqualStrings("agent_message_chunk", kinds.items[3]);
}

/// 阻塞型模型替身：第一个请求会一直等 cancel 标志置位，模拟在途的长请求。
const HangingModel = struct {
    started: std.atomic.Value(bool) = .init(false),

    fn request(context: *anyopaque, allocator: std.mem.Allocator, value: Model.Request) Model.CallError!Model.Response {
        const self: *HangingModel = @ptrCast(@alignCast(context));
        self.started.store(true, .release);
        if (value.cancel) |cancel_flag| {
            var spins: usize = 0;
            while (!cancel_flag.load(.acquire)) : (spins += 1) {
                if (spins > 200_000) break; // 保险：cancel 没来就当普通请求处理
                std.Thread.yield() catch {};
            }
            if (cancel_flag.load(.acquire)) return error.Cancelled;
        }
        const response = Model.Response{ .text = "no cancel" };
        return response.clone(allocator) catch return error.OutOfMemory;
    }
};

test "session/cancel：在途 turn 以 cancelled 收尾" {
    var f: Fixture = undefined;
    try f.initWith(.{ .text = "no cancel" }, 3);
    // 换成阻塞型模型
    var hanging = HangingModel{};
    f.model = .{ .context = &hanging, .request_fn = HangingModel.request };
    f.scheduler.model = &f.model;
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(new_out);
    const session_id = (try expectJson(new_out, a)).object.get("result").?.object.get("sessionId").?.string;

    // prompt 起 worker 后立刻 cancel，然后等它收尾。
    var prompt_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer prompt_out.deinit();
    const o = Out{ .writer = &prompt_out.writer, .mutex = &f.server.write_mutex, .io = f.server.io };
    const prompt = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"go\"}}]}}}}", .{session_id});
    try f.server.handleLine(prompt, o);

    // 等 worker 真正进入模型请求：此时 input 已经追加，cancel 必然留下 turn_end。
    while (!hanging.started.load(.acquire)) std.Thread.yield() catch {};

    const cancel = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/cancel\",\"params\":{{\"sessionId\":\"{s}\"}}}}", .{session_id});
    var cancel_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer cancel_out.deinit();
    const o2 = Out{ .writer = &cancel_out.writer, .mutex = &f.server.write_mutex, .io = f.server.io };
    try f.server.handleLine(cancel, o2);

    // cancel 响应立即返回
    const cancel_text = cancel_out.written();
    try std.testing.expect(std.mem.indexOf(u8, cancel_text, "\"id\":3") != null);

    f.server.joinAll();
    const out = prompt_out.written();
    // turn 以 cancelled 收尾；历史里也有一条 turn_end(cancelled)
    try std.testing.expect(std.mem.indexOf(u8, out, "\"stopReason\":\"cancelled\"") != null);
    try std.testing.expectEqual(@as(usize, 0), f.server.running.count());

    const persisted = try f.storage.loadHistory(1, a);
    try std.testing.expect(persisted.len >= 2);
    switch (persisted[persisted.len - 1].part.turn_end) {
        .cancelled => {},
        else => return error.TestUnexpectedResult,
    }
}

test "turn 已完成但 reap 未跑时，下一个 prompt 不被僵尸条目挡住" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(new_out);
    const session_id = (try expectJson(new_out, a)).object.get("result").?.object.get("sessionId").?.string;

    // 第一个 prompt：只 handleLine 不 joinAll，模拟 run() 循环里
    // 「worker 已跑完、reap 还没轮到」的真实窗口。
    var out1: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out1.deinit();
    const o1 = Out{ .writer = &out1.writer, .mutex = &f.server.write_mutex, .io = f.server.io };
    const prompt = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}}}", .{session_id});
    try f.server.handleLine(prompt, o1);

    // 等 worker 跑完（不调 joinAll，条目留在 map 里当僵尸）。
    if (f.server.running.get(1)) |turn| {
        while (!turn.done.load(.acquire)) std.Thread.yield() catch {};
    } else return error.SkipZigTest;

    // 旧代码这里会被 contains(agent_id) 误拒；修后由 reap 兜住。
    var out2: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out2.deinit();
    const o2 = Out{ .writer = &out2.writer, .mutex = &f.server.write_mutex, .io = f.server.io };
    const prompt2 = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"again\"}}]}}}}", .{session_id});
    try f.server.handleLine(prompt2, o2);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), "already running") == null);

    f.server.joinAll();
    try std.testing.expectEqual(@as(usize, 0), f.server.running.count());
}
