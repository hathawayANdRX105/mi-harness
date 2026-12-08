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
const AgentState = @import("runtime/agent.zig").AgentState;
const StopReason = @import("runtime/agent.zig").StopReason;
const ToolEvent = @import("runtime/agent.zig").ToolEvent;
const Model = @import("model.zig").Model;
const model_contract = @import("model.zig");
const Tool = @import("tool/root.zig").Tool;
const Scheduler = @import("runtime/scheduler.zig").Scheduler;
const Storage = @import("storage/storage.zig").Storage;
const SessionFilter = @import("storage/storage.zig").SessionFilter;
const SessionSummary = @import("storage/storage.zig").SessionSummary;
const WorkspaceInfo = @import("storage/storage.zig").WorkspaceInfo;

const Json = std.json;
const Value = Json.Value;

/// 打开 ACP 模式的命令行开关。main 只认这两个字符串。
pub const flag = "--acp";
pub const uds_flag = "--acp-uds";

/// ACP 方法名 → 枚举。Zig 不能对字符串直接 switch，先转成枚举再 switch。
/// 带 `/` 的名字要写成 `@"..."`。
const Method = enum {
    initialize,
    @"session/new",
    @"session/list",
    @"session/load",
    @"session/prompt",
    @"session/cancel",
    @"session/rename",
    @"session/archive",
    @"session/unarchive",
    @"session/delete",
    @"session/history",
    @"session/read",
    @"workspace/list",
    @"workspace/create",
    @"workspace/dirs",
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

/// ACP 请求携带的模型覆盖；字符串由本结构持有，turn 结束时释放。
const OwnedRequestConfig = struct {
    base_url: ?[]u8 = null,
    api_key: ?[]u8 = null,
    model: ?[]u8 = null,
    context_window: ?u32 = null,
    thinking_max: u32 = 0,
    supports_vision: bool = false,
    thinking: model_contract.Thinking = .off,

    fn deinit(self: *OwnedRequestConfig, allocator: std.mem.Allocator) void {
        if (self.base_url) |v| allocator.free(v);
        if (self.api_key) |v| allocator.free(v);
        if (self.model) |v| allocator.free(v);
        self.* = .{};
    }

    /// 借用自身字段构造一次请求配置；只在该结构存活期间有效。
    fn request(self: OwnedRequestConfig) model_contract.RequestConfig {
        return .{
            .base_url = self.base_url,
            .api_key = self.api_key,
            .model = self.model,
            .context_window = self.context_window,
            .thinking_max = self.thinking_max,
            .supports_vision = self.supports_vision,
            .thinking = self.thinking,
        };
    }
};

/// 一个正在运行的 turn。
/// worker 线程跑循环，主线程通过 `cancel` 通知取消、通过 `done` 观察完成。
/// session_id / text / request_id 是跨线程存活副本，由 deinit 释放。
const WorkerTurn = struct {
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
    /// 本轮模型覆盖；字符串由本结构持有。
    request_config: ?OwnedRequestConfig = null,

    fn deinit(self: *WorkerTurn, allocator: std.mem.Allocator) void {
        self.request_id.deinit(allocator);
        allocator.free(self.session_id);
        allocator.free(self.text);
        if (self.request_config) |*cfg| cfg.deinit(allocator);
    }
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    scheduler: ?*Scheduler = null,
    /// `workspace/dirs` 默认根路径（由 `main` 传入 `$HOME`；未配置时回落到 `/home` 或 `/`）。
    home_dir: ?[]const u8 = null,
    /// ACP 的 sessionId → Agent 指针。key 由本结构持有；Agent 归 Scheduler 所有。
    sessions: std.StringHashMapUnmanaged(*@import("runtime/agent.zig").Agent) = .empty,
    /// 正在运行的 turn：agent_id -> 运行态。
    /// 主线程读写 map；worker 线程只读自己的 cancel 标志。
    workers: std.AutoHashMapUnmanaged(u64, *WorkerTurn) = .empty,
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
        std.debug.assert(self.workers.count() == 0);
        self.workers.deinit(self.allocator);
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

        try self.pump(&reader.interface, &writer.interface);
    }

    /// 在 Unix Domain Socket 上监听 ACP。socket 只允许本机同用户访问：
    /// 启动前删除陈旧文件，绑定后收紧到 0600，退出时删除。
    ///
    /// 同一时刻只服务一条连接；客户端断开后继续 accept。`Server` 的
    /// session/scheduler 状态跨连接保留，因此客户端可以重连。
    pub fn runUds(self: *Server, path: []const u8) !void {
        const dir = std.Io.Dir.cwd();
        dir.deleteFile(self.io, path) catch {};

        const address = try std.Io.net.UnixAddress.init(path);
        var listener = try address.listen(self.io, .{});
        defer listener.deinit(self.io);
        defer dir.deleteFile(self.io, path) catch {};
        dir.setFilePermissions(
            self.io,
            path,
            std.Io.File.Permissions.fromMode(0o600),
            .{},
        ) catch {};

        while (true) {
            const conn = try listener.accept(self.io);
            defer conn.close(self.io);

            var read_buf: [64 * 1024]u8 = undefined;
            var reader = conn.reader(self.io, &read_buf);
            var write_buf: [64 * 1024]u8 = undefined;
            var writer = conn.writer(self.io, &write_buf);

            self.pump(&reader.interface, &writer.interface) catch |err| {
                std.debug.print("acp uds: {s}\n", .{@errorName(err)});
            };
        }
    }

    /// 两种传输共享的逐行协议循环。writer 的缓冲由调用方持有，
    /// 因此 pump 返回前必须等完所有在途 turn。
    fn pump(self: *Server, reader: *std.Io.Reader, writer: *std.Io.Writer) !void {
        var line: std.Io.Writer.Allocating = .init(self.allocator);
        defer line.deinit();

        while (true) {
            // 复用同一块缓冲，避免每帧都分配。
            line.writer.end = 0;
            const framed = reader.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
                error.EndOfStream => null,
                else => return err,
            };

            if (line.written().len != 0) {
                const out = Out{
                    .writer = writer,
                    .mutex = &self.write_mutex,
                    .io = self.io,
                };
                self.handleLine(line.written(), out) catch |err| {
                    std.debug.print("acp: {s}\n", .{@errorName(err)});
                };
                self.reap();
                try out.flush();
            }

            // EOF：最后一行没有换行符时也会走到这里，处理完就退出。
            if (framed == null) break;
            reader.toss(1); // 丢掉分隔符 '\n'
        }
        // 客户端断开：等所有在途 turn 收尾，再让 writer 失效。
        self.joinAll();
        try writer.flush();
    }

    /// 回收已经跑完的 turn：join 线程并释放资源。
    /// 只在主线程调用；worker 只把自己的 done 置位。
    fn reap(self: *Server) void {
        var finished: std.ArrayList(u64) = .empty;
        defer finished.deinit(self.allocator);

        var it = self.workers.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.done.load(.acquire)) {
                finished.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }

        for (finished.items) |agent_id| {
            if (self.workers.fetchRemove(agent_id)) |removed| {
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
        while (self.workers.count() > 0) {
            var it = self.workers.iterator();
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
            .@"session/rename" => try self.handleSessionRename(out, a, id.?, params),
            .@"session/archive" => try self.handleSessionArchive(out, a, id.?, params, true),
            .@"session/unarchive" => try self.handleSessionArchive(out, a, id.?, params, false),
            .@"session/delete" => try self.handleSessionDelete(out, a, id.?, params),
            .@"session/history" => try self.handleSessionHistory(out, a, id.?, params),
            .@"session/read" => try self.handleSessionRead(out, a, id.?, params),
            .@"workspace/list" => try self.handleWorkspaceList(out, a, id.?),
            .@"workspace/create" => try self.handleWorkspaceCreate(out, a, id.?, params),
            .@"workspace/dirs" => try self.handleWorkspaceDirs(out, a, id.?, params),
        }
    }

    fn handleInitialize(out: Out, a: std.mem.Allocator, id: Value) !void {
        var prompt_caps: Json.ObjectMap = .{};
        try prompt_caps.put(a, "image", .{ .bool = false });
        try prompt_caps.put(a, "audio", .{ .bool = false });
        try prompt_caps.put(a, "embeddedContext", .{ .bool = false });

        var caps: Json.ObjectMap = .{};
        try caps.put(a, "loadSession", .{ .bool = true });
        // 会话列表与生命周期：list 是 ACP 标准能力，其余是本实现扩展。
        var session_caps: Json.ObjectMap = .{};
        try session_caps.put(a, "list", .{ .object = .{} });
        try session_caps.put(a, "rename", .{ .object = .{} });
        try session_caps.put(a, "archive", .{ .object = .{} });
        try session_caps.put(a, "unarchive", .{ .object = .{} });
        try session_caps.put(a, "delete", .{ .object = .{} });
        try session_caps.put(a, "history", .{ .object = .{} });
        try caps.put(a, "sessionCapabilities", .{ .object = session_caps });

        var workspace_caps: Json.ObjectMap = .{};
        try workspace_caps.put(a, "list", .{ .object = .{} });
        try workspace_caps.put(a, "create", .{ .object = .{} });
        try caps.put(a, "workspaceCapabilities", .{ .object = workspace_caps });
        try caps.put(a, "promptCapabilities", .{ .object = prompt_caps });

        var info: Json.ObjectMap = .{};
        try info.put(a, "name", .{ .string = "mi-harness" });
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
        if (stringParam(params, "title")) |title| {
            scheduler.renameSession(agent_id, title) catch |err| return fail(out, a, id, err);
        }
        const session_id = std.fmt.allocPrint(self.allocator, "{d}", .{agent_id}) catch {
            try sendError(out, a, id, -32603, "out of memory");
            return;
        };

        // 只有 put 失败才由这里释放；成功后 key 归 map 所有，由 deinit 统一释放。
        const agent = scheduler.getAgentMut(agent_id) orelse {
            self.allocator.free(session_id);
            try sendError(out, a, id, -32603, "agent disappeared");
            return;
        };
        self.sessions.put(self.allocator, session_id, agent) catch {
            self.allocator.free(session_id);
            try sendError(out, a, id, -32603, "out of memory");
            return;
        };

        var result: Json.ObjectMap = .{};
        try result.put(a, "sessionId", .{ .string = session_id });
        try sendResult(out, a, id, .{ .object = result });
    }

    /// 列出所有有落盘历史且有 cwd 的会话。可选过滤：cwd / archived / workspaceId。
    /// 状态是请求时快照：archived > running > last_stop > idle。
    fn handleSessionList(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        // 投影状态前先回收已结束的 turn，否则已完成的 turn 会一直显示 running，
        // 直到下一次 prompt 才恢复。
        self.reap();
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };

        const workspace_id: ?u64 = blk: {
            if (intParam(params, "workspaceId")) |value| {
                if (value < 0) {
                    try sendError(out, a, id, -32602, "session/list: workspaceId must be positive");
                    return;
                }
                break :blk @intCast(value);
            }
            if (stringParam(params, "workspaceId")) |text| {
                break :blk std.fmt.parseInt(u64, text, 10) catch {
                    try sendError(out, a, id, -32602, "session/list: workspaceId must be a number");
                    return;
                };
            }
            break :blk null;
        };

        const sessions = scheduler.listSessions(a, .{
            .archived = boolParam(params, "archived"),
            .workspace_id = workspace_id,
            .cwd = stringParam(params, "cwd"),
        }) catch |err| return fail(out, a, id, err);

        var listed: Json.Array = .init(a);
        for (sessions) |session| {
            var entry: Json.ObjectMap = .{};
            const session_id = std.fmt.allocPrint(a, "{d}", .{session.id}) catch return oomError(out, a, id);
            entry.put(a, "sessionId", .{ .string = session_id }) catch return oomError(out, a, id);
            entry.put(a, "cwd", .{ .string = session.cwd }) catch return oomError(out, a, id);
            entry.put(a, "archived", .{ .bool = session.archived }) catch return oomError(out, a, id);
            entry.put(a, "status", .{ .string = sessionStatus(self, session) }) catch return oomError(out, a, id);
            entry.put(a, "title", if (session.title) |title| .{ .string = title } else .null) catch return oomError(out, a, id);
            entry.put(a, "lastStop", if (session.last_stop) |stop| .{ .string = stop } else .null) catch return oomError(out, a, id);
            entry.put(a, "lastActiveAt", if (session.last_active_at) |ts| .{ .integer = ts } else .null) catch return oomError(out, a, id);
            if (session.workspace_id) |workspace_id_value| {
                const text = std.fmt.allocPrint(a, "{d}", .{workspace_id_value}) catch return oomError(out, a, id);
                entry.put(a, "workspaceId", .{ .string = text }) catch return oomError(out, a, id);
            } else {
                entry.put(a, "workspaceId", .null) catch return oomError(out, a, id);
            }
            listed.append(.{ .object = entry }) catch return oomError(out, a, id);
        }

        var result: Json.ObjectMap = .{};
        result.put(a, "sessions", .{ .array = listed }) catch return oomError(out, a, id);
        try sendResult(out, a, id, .{ .object = result });
    }

    fn handleSessionRename(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/rename: sessionId is required");
            return;
        };
        const title = stringParam(params, "title") orelse {
            try sendError(out, a, id, -32602, "session/rename: title is required");
            return;
        };
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const agent_id = parseSessionId(session_id) orelse {
            try sendError(out, a, id, -32602, "session/rename: unknown sessionId");
            return;
        };
        scheduler.renameSession(agent_id, title) catch |err| switch (err) {
            error.SessionNotFound => return sendError(out, a, id, -32602, "session/rename: unknown sessionId"),
            else => return fail(out, a, id, err),
        };
        try sendResult(out, a, id, .{ .object = .{} });
    }

    fn handleSessionArchive(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value, archived: bool) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/archive: sessionId is required");
            return;
        };
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const agent_id = parseSessionId(session_id) orelse {
            try sendError(out, a, id, -32602, "session/archive: unknown sessionId");
            return;
        };
        self.reap();
        if (archived) {
            const snapshot = scheduler.agentSnapshot(agent_id);
            if (snapshot != null and snapshot.?.state != .idle and snapshot.?.state != .archived) {
                try sendError(out, a, id, -32603, "session/archive: a turn is running");
                return;
            }
        }
        scheduler.setArchived(agent_id, archived) catch |err| switch (err) {
            error.SessionNotFound => return sendError(out, a, id, -32602, "session/archive: unknown sessionId"),
            else => return fail(out, a, id, err),
        };
        try sendResult(out, a, id, .{ .object = .{} });
    }

    fn handleSessionDelete(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/delete: sessionId is required");
            return;
        };
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const agent_id = parseSessionId(session_id) orelse {
            try sendError(out, a, id, -32602, "session/delete: unknown sessionId");
            return;
        };
        self.reap();
        const snapshot = scheduler.agentSnapshot(agent_id);
        if (snapshot != null and snapshot.?.state != .idle and snapshot.?.state != .archived) {
            try sendError(out, a, id, -32603, "session/delete: a turn is running");
            return;
        }
        // 先按 sessionId 字符串清映射，再让 Scheduler 销毁 Agent；
        // 不能反过来对已释放的 *Agent 解引用。
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(a);
        var it = self.sessions.keyIterator();
        while (it.next()) |key| {
            if (parseSessionId(key.*)) |mapped_id| {
                if (mapped_id == agent_id) stale.append(a, key.*) catch return oomError(out, a, id);
            }
        }
        scheduler.deleteSession(agent_id) catch |err| switch (err) {
            error.SessionNotFound => return sendError(out, a, id, -32602, "session/delete: unknown sessionId"),
            error.SessionNotArchived => return sendError(out, a, id, -32602, "session/delete: session is not archived"),
            else => return fail(out, a, id, err),
        };

        // 删除成功后再清映射；stale 只保存 key 字符串，不再解引用 *Agent。
        for (stale.items) |key| {
            _ = self.sessions.remove(key);
            self.allocator.free(key);
        }

        try sendResult(out, a, id, .{ .object = .{} });
    }

    /// 历史记录：给 UI 重建完整对话（含文本、思考与工具调用/结果）。
    fn handleSessionHistory(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/history: sessionId is required");
            return;
        };
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const agent_id = parseSessionId(session_id) orelse {
            try sendError(out, a, id, -32602, "session/history: unknown sessionId");
            return;
        };
        const records = scheduler.loadHistory(agent_id, a) catch |err| switch (err) {
            error.InvalidHistory => return sendError(out, a, id, -32602, "session/history: session history is corrupted"),
            else => return fail(out, a, id, err),
        };
        defer Storage.freeHistory(a, records);

        var messages: Json.Array = .init(a);
        for (records) |record| {
            var message: Json.ObjectMap = .{};
            message.put(a, "seq", .{ .integer = @intCast(record.id) }) catch return oomError(out, a, id);
            switch (record.part) {
                .input => |value| {
                    message.put(a, "kind", .{ .string = "input" }) catch return oomError(out, a, id);
                    message.put(a, "text", .{ .string = value }) catch return oomError(out, a, id);
                },
                .assistant => |value| {
                    message.put(a, "kind", .{ .string = "assistant" }) catch return oomError(out, a, id);
                    message.put(a, "text", .{ .string = value }) catch return oomError(out, a, id);
                },
                .reasoning => |value| {
                    message.put(a, "kind", .{ .string = "reasoning" }) catch return oomError(out, a, id);
                    message.put(a, "text", .{ .string = value }) catch return oomError(out, a, id);
                },
                .tool_call => |call| {
                    const title = std.fmt.allocPrint(a, "{s} {s}", .{ call.name, previewArg(call.arguments) }) catch return oomError(out, a, id);
                    message.put(a, "kind", .{ .string = "tool_call" }) catch return oomError(out, a, id);
                    message.put(a, "text", .{ .string = "" }) catch return oomError(out, a, id);
                    message.put(a, "toolCallId", .{ .string = call.id }) catch return oomError(out, a, id);
                    message.put(a, "toolName", .{ .string = call.name }) catch return oomError(out, a, id);
                    message.put(a, "toolKind", .{ .string = toolKind(call.name) }) catch return oomError(out, a, id);
                    message.put(a, "toolTitle", .{ .string = title }) catch return oomError(out, a, id);
                    message.put(a, "toolInput", .{ .string = call.arguments }) catch return oomError(out, a, id);
                },
                .tool_result => |result| {
                    message.put(a, "kind", .{ .string = "tool_result" }) catch return oomError(out, a, id);
                    message.put(a, "text", .{ .string = "" }) catch return oomError(out, a, id);
                    message.put(a, "toolCallId", .{ .string = result.call_id }) catch return oomError(out, a, id);
                    message.put(a, "toolOutput", .{ .string = result.output }) catch return oomError(out, a, id);
                    message.put(a, "toolFailed", .{ .bool = result.failed }) catch return oomError(out, a, id);
                },
                else => continue,
            }
            messages.append(.{ .object = message }) catch return oomError(out, a, id);
        }

        var result: Json.ObjectMap = .{};
        result.put(a, "messages", .{ .array = messages }) catch return oomError(out, a, id);
        try sendResult(out, a, id, .{ .object = result });
    }

    /// 用户切换查看会话后确认已读：在非运行状态下将终态清回 idle。
    fn handleSessionRead(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        // 终态响应可能先于 worker 的完成标记到达客户端；先 join 已完成的 worker，
        // 再判断会话是否仍在运行。
        self.reap();
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/read: sessionId is required");
            return;
        };
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const agent_id = parseSessionId(session_id) orelse {
            try sendError(out, a, id, -32602, "session/read: unknown sessionId");
            return;
        };
        const snapshot = scheduler.agentSnapshot(agent_id);
        if (snapshot == null or snapshot.?.state == .idle) {
            scheduler.acknowledgeSession(agent_id) catch |err| return fail(out, a, id, err);
        }
        try sendResult(out, a, id, .{ .object = .{} });
    }

    fn handleWorkspaceList(self: *Server, out: Out, a: std.mem.Allocator, id: Value) !void {
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const workspaces = scheduler.listWorkspaces(a) catch |err| return fail(out, a, id, err);
        defer Storage.freeWorkspaces(a, workspaces);

        var listed: Json.Array = .init(a);
        for (workspaces) |workspace| {
            var entry: Json.ObjectMap = .{};
            const workspace_id = std.fmt.allocPrint(a, "{d}", .{workspace.id}) catch return oomError(out, a, id);
            entry.put(a, "workspaceId", .{ .string = workspace_id }) catch return oomError(out, a, id);
            entry.put(a, "path", .{ .string = workspace.path }) catch return oomError(out, a, id);
            entry.put(a, "title", .{ .string = workspace.title }) catch return oomError(out, a, id);
            listed.append(.{ .object = entry }) catch return oomError(out, a, id);
        }

        var result: Json.ObjectMap = .{};
        result.put(a, "workspaces", .{ .array = listed }) catch return oomError(out, a, id);
        try sendResult(out, a, id, .{ .object = result });
    }

    fn handleWorkspaceCreate(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const path = stringParam(params, "path") orelse {
            try sendError(out, a, id, -32602, "workspace/create: path is required");
            return;
        };
        if (!std.fs.path.isAbsolute(path)) {
            try sendError(out, a, id, -32602, "workspace/create: path must be absolute");
            return;
        }
        const scheduler = self.scheduler orelse {
            try sendError(out, a, id, -32603, "scheduler not configured");
            return;
        };
        const title = stringParam(params, "title");
        const workspace = scheduler.ensureWorkspace(path, title) catch |err| return fail(out, a, id, err);
        defer {
            self.allocator.free(workspace.path);
            self.allocator.free(workspace.title);
        }

        var result: Json.ObjectMap = .{};
        const workspace_id = std.fmt.allocPrint(a, "{d}", .{workspace.id}) catch return oomError(out, a, id);
        result.put(a, "workspaceId", .{ .string = workspace_id }) catch return oomError(out, a, id);
        result.put(a, "path", .{ .string = workspace.path }) catch return oomError(out, a, id);
        result.put(a, "title", .{ .string = workspace.title }) catch return oomError(out, a, id);
        try sendResult(out, a, id, .{ .object = result });
    }

    /// 仅列出指定目录下的直接子目录（不返回文件，减少体积和性能开销）。
    /// 缺省 `path` 时从 `home_dir` 起步，并校验 `path` 落在 `home_dir` 之下。
    fn handleWorkspaceDirs(self: *Server, out: Out, a: std.mem.Allocator, id: Value, params: Value) !void {
        const home = self.home_dir orelse "/";
        const requested = stringParam(params, "path");
        const target = if (requested) |p| blk: {
            if (p.len == 0) break :blk home;
            if (!std.fs.path.isAbsolute(p)) {
                try sendError(out, a, id, -32602, "workspace/dirs: path must be absolute");
                return;
            }
            break :blk p;
        } else home;

        const normalized_home = std.fs.path.resolve(a, &.{home}) catch return fail(out, a, id, error.OutOfMemory);
        const normalized_target = std.fs.path.resolve(a, &.{target}) catch {
            try sendError(out, a, id, -32602, "workspace/dirs: invalid path");
            return;
        };

        if (!isPathWithin(normalized_target, normalized_home)) {
            try sendError(out, a, id, -32602, "workspace/dirs: path must be inside home directory");
            return;
        }

        var dir = std.Io.Dir.openDirAbsolute(self.io, normalized_target, .{ .iterate = true }) catch |err| {
            std.debug.print("acp: workspace/dirs open {s}: {s}\n", .{ normalized_target, @errorName(err) });
            try sendError(out, a, id, -32602, "workspace/dirs: directory unavailable");
            return;
        };
        defer dir.close(self.io);

        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(self.io) catch |err| {
            std.debug.print("acp: workspace/dirs iterate {s}: {s}\n", .{ normalized_target, @errorName(err) });
            try sendError(out, a, id, -32602, "workspace/dirs: failed to read directory");
            return;
        }) |entry| {
            if (entry.kind != .directory) continue;
            // 默认跳过隐藏目录（如 .git/.cache），避免噪音；若需要可后续加参数开关。
            if (entry.name.len > 0 and entry.name[0] == '.') continue;
            const duped = a.dupe(u8, entry.name) catch return oomError(out, a, id);
            names.append(a, duped) catch return oomError(out, a, id);
        }

        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.ascii.lessThanIgnoreCase(lhs, rhs);
            }
        }.lessThan);

        var dirs: Json.Array = .init(a);
        for (names.items) |name| {
            const full_path = std.fs.path.join(a, &.{ normalized_target, name }) catch return oomError(out, a, id);
            const has_children = dirHasSubdirs(self.io, full_path);
            var obj: Json.ObjectMap = .{};
            obj.put(a, "name", .{ .string = name }) catch return oomError(out, a, id);
            obj.put(a, "path", .{ .string = full_path }) catch return oomError(out, a, id);
            obj.put(a, "hasChildren", .{ .bool = has_children }) catch return oomError(out, a, id);
            dirs.append(.{ .object = obj }) catch return oomError(out, a, id);
        }

        var result: Json.ObjectMap = .{};
        result.put(a, "home", .{ .string = normalized_home }) catch return oomError(out, a, id);
        result.put(a, "path", .{ .string = normalized_target }) catch return oomError(out, a, id);
        result.put(a, "dirs", .{ .array = dirs }) catch return oomError(out, a, id);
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

        // 归档状态先于“已加载”短路检查：已加载过的会话被归档后，load 也必须拒绝。
        const parsed_id = std.fmt.parseInt(u64, session_id, 10) catch {
            try sendError(out, a, id, -32602, "session/load: unknown sessionId");
            return;
        };
        const archived = scheduler.isArchived(parsed_id) catch |err| switch (err) {
            error.SessionNotFound => {
                try sendError(out, a, id, -32602, "session/load: unknown sessionId");
                return;
            },
            else => return fail(out, a, id, err),
        };
        if (archived) {
            try sendError(out, a, id, -32602, "session/load: session is archived");
            return;
        }

        // 已经在本进程里加载过：客户端本来就有这份历史，不用再回放。
        const agent_id = blk: {
            if (self.sessions.get(session_id)) |existing| break :blk existing.id;

            // 必须真的存在历史；否则「加载」会静默变成新建，还会为客户端指定的
            // 任意 id 创建历史记录。
            scheduler.restoreExisting(parsed_id) catch |err| switch (err) {
                error.SessionNotFound => {
                    try sendError(out, a, id, -32602, "session/load: unknown sessionId");
                    return;
                },
                else => return fail(out, a, id, err),
            };

            const loaded_agent = scheduler.getAgentMut(parsed_id) orelse {
                try sendError(out, a, id, -32603, "agent disappeared");
                return;
            };
            const key = self.allocator.dupe(u8, session_id) catch {
                try sendError(out, a, id, -32603, "out of memory");
                return;
            };
            self.sessions.put(self.allocator, key, loaded_agent) catch {
                self.allocator.free(key);
                try sendError(out, a, id, -32603, "out of memory");
                return;
            };

            // ACP 要求 load 把历史回放给客户端；否则客户端显示空对话，
            // 而模型却带着全部上下文，两边永久不一致。
            try replayHistory(out, a, session_id, loaded_agent.records.items);
            break :blk parsed_id;
        };

        // 无论本进程是否首次加载，都按本次请求的 cwd 重设工具执行环境
        // （setCwd 本身支持替换旧值）；否则已加载会话传新 cwd 会被静默丢弃。
        scheduler.setCwd(agent_id, cwd) catch |err| return fail(out, a, id, err);

        try sendResult(out, a, id, .{ .object = .{} });
    }

    /// 从请求里提取并复制跨线程存活的数据：request_id / session_id / text /
    /// 可选的模型覆盖。放在 turn 创建之前：失败时各退各的，不会留下半初始化的 WorkerTurn。
    fn prepareTurnData(allocator: std.mem.Allocator, id: Value, session_id: []const u8, text: []const u8, params: Value) !TurnData {
        var data: TurnData = .{
            .request_id = try RequestId.from(allocator, id),
            .session_id = try allocator.dupe(u8, session_id),
            .text = try allocator.dupe(u8, text),
        };
        errdefer data.deinit(allocator);
        data.request_config = try parseRequestConfig(allocator, params);
        return data;
    }

    /// 解析 ACP 的 model 对象与 thinking 字段；字段缺失时回落到进程配置。
    fn parseRequestConfig(allocator: std.mem.Allocator, params: Value) !?OwnedRequestConfig {
        if (params != .object) return null;
        var cfg: OwnedRequestConfig = .{};
        errdefer cfg.deinit(allocator);
        var active = false;

        if (params.object.get("model")) |model_value| {
            if (stringField(model_value, "baseUrl")) |text| {
                cfg.base_url = try allocator.dupe(u8, text);
                active = true;
            }
            if (stringField(model_value, "apiKey")) |text| {
                cfg.api_key = try allocator.dupe(u8, text);
                active = true;
            }
            if (stringField(model_value, "name")) |text| {
                cfg.model = try allocator.dupe(u8, text);
                active = true;
            }
            if (intField(model_value, "contextWindow")) |number| {
                if (number > 0) {
                    if (std.math.cast(u32, number)) |window| cfg.context_window = window;
                    active = true;
                }
            }
            if (intField(model_value, "thinkingMax")) |number| {
                if (number > 0) {
                    cfg.thinking_max = std.math.cast(u32, number) orelse 0;
                    active = true;
                }
            }
            if (boolField(model_value, "supportsVision")) |supports| {
                cfg.supports_vision = supports;
                active = true;
            }
        }
        if (params.object.get("thinking")) |thinking_value| {
            if (thinking_value == .string) {
                cfg.thinking = model_contract.Thinking.parse(thinking_value.string) orelse .off;
                active = true;
            }
        }
        return if (active) cfg else null;
    }

    fn stringField(value: Value, key: []const u8) ?[]const u8 {
        if (value != .object) return null;
        const field = value.object.get(key) orelse return null;
        return if (field == .string) field.string else null;
    }

    fn intField(value: Value, key: []const u8) ?i64 {
        if (value != .object) return null;
        const field = value.object.get(key) orelse return null;
        return if (field == .integer) field.integer else null;
    }

    fn boolField(value: Value, key: []const u8) ?bool {
        if (value != .object) return null;
        const field = value.object.get(key) orelse return null;
        return if (field == .bool) field.bool else null;
    }

    const TurnData = struct {
        request_id: RequestId,
        session_id: []u8,
        text: []u8,
        request_config: ?OwnedRequestConfig = null,

        fn deinit(self: *TurnData, allocator: std.mem.Allocator) void {
            self.request_id.deinit(allocator);
            allocator.free(self.session_id);
            allocator.free(self.text);
            if (self.request_config) |*cfg| cfg.deinit(allocator);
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
        const agent = self.sessions.get(session_id) orelse {
            try sendError(out, a, id, -32602, "session/prompt: unknown sessionId");
            return;
        };
        const agent_id = agent.id;
        // 归档会话不接受新 turn；恢复是显式动作。
        const archived = scheduler.isArchived(agent_id) catch |err| switch (err) {
            error.SessionNotFound => {
                try sendError(out, a, id, -32602, "session/prompt: unknown sessionId");
                return;
            },
            else => return fail(out, a, id, err),
        };
        if (archived) {
            try sendError(out, a, id, -32602, "session/prompt: session is archived");
            return;
        }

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
        scheduler.tryStartAgentTurn(agent_id) catch |err| switch (err) {
            error.Busy => return sendError(out, a, id, -32603, "session/prompt: a turn is already running"),
            else => return fail(out, a, id, err),
        };

        // 跨线程副本：arena 在本函数返回后即释放。
        // 所有权用标志位控制：spawn 成功前任何失败路径都由 defer 清理，
        // 成功后交给 reap/joinAll。不能叠用 errdefer——LIFO 顺序下
        // 两个 errdefer 会在错误路径上重复 deinit（曾导致 double free）。
        var data = prepareTurnData(self.allocator, id, session_id, text, params) catch {
            scheduler.abortAgentTurn(agent_id, .{ .failed = "out of memory" });
            return sendError(out, a, id, -32603, "out of memory");
        };
        var data_owned = true;
        defer if (data_owned) data.deinit(self.allocator);

        const turn = self.allocator.create(WorkerTurn) catch {
            scheduler.abortAgentTurn(agent_id, .{ .failed = "out of memory" });
            return sendError(out, a, id, -32603, "out of memory");
        };
        var turn_owned = true;
        defer if (turn_owned) {
            // put 失败时不在 map 里，remove 是 no-op；spawn 失败时把条目摘掉。
            _ = self.workers.remove(agent_id);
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
            .request_config = data.request_config,
        };
        // 三个堆字段已被 turn 接管：之后的失败路径只由 turn_owned 的 defer 清理。
        data_owned = false;

        self.workers.put(self.allocator, agent_id, turn) catch |err| {
            scheduler.abortAgentTurn(agent_id, .{ .failed = "worker registry full" });
            return fail(out, a, id, err);
        };
        turn.thread = std.Thread.spawn(.{}, turnWorker, .{turn}) catch {
            scheduler.abortAgentTurn(agent_id, .{ .failed = "thread spawn failed" });
            return sendError(out, a, id, -32603, "thread spawn failed");
        };
        turn_owned = false;
    }

    fn handleSessionCancel(self: *Server, out: Out, a: std.mem.Allocator, id: ?Value, params: Value) !void {
        const session_id = stringParam(params, "sessionId") orelse {
            try sendError(out, a, id, -32602, "session/cancel: sessionId is required");
            return;
        };
        const agent = self.sessions.get(session_id) orelse {
            try sendError(out, a, id, -32602, "session/cancel: unknown sessionId");
            return;
        };
        const agent_id = agent.id;
        // 置位两处：Agent 的 ActiveTurn 是会话事实，worker 的 cancel 是线程控制副本。
        if (self.scheduler.?.getAgentMut(agent_id)) |owner| _ = owner.cancel();
        if (self.workers.get(agent_id)) |turn| {
            turn.cancel.store(true, .release);
        }
        if (id) |value| try sendResult(out, a, value, .{ .object = .{} });
    }
};

test "session/prompt 解析模型覆盖参数" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const params = try std.json.parseFromSliceLeaky(
        Value,
        a,
        \\{"sessionId":"1","prompt":[{"type":"text","text":"hi"}],
        \\ "model":{"baseUrl":"http://127.0.0.1:8080/v1","apiKey":"sk-x","name":"test-model",
        \\          "contextWindow":64000,"thinkingMax":2048,"supportsVision":true},
        \\ "thinking":"high"}
    ,
        .{},
    );

    var cfg = (try Server.parseRequestConfig(std.testing.allocator, params)).?;
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080/v1", cfg.base_url.?);
    try std.testing.expectEqualStrings("sk-x", cfg.api_key.?);
    try std.testing.expectEqualStrings("test-model", cfg.model.?);
    try std.testing.expectEqual(@as(?u32, 64000), cfg.context_window);
    try std.testing.expectEqual(@as(u32, 2048), cfg.thinking_max);
    try std.testing.expect(cfg.supports_vision);
    try std.testing.expectEqual(model_contract.Thinking.high, cfg.thinking);

    // 没有模型字段时不产生覆盖，harness 继续用自己的配置。
    const bare = try std.json.parseFromSliceLeaky(Value, a, "{\"sessionId\":\"1\"}", .{});
    try std.testing.expect((try Server.parseRequestConfig(std.testing.allocator, bare)) == null);
}

/// worker 线程：跑一个 turn，把停止原因作为响应发回客户端。
/// turn 期间的所有 stdout 输出（observer 的帧 + 结果帧）都由它发出；
/// 与主线程的帧输出通过 Server.write_mutex 串行化。
fn turnWorker(turn: *WorkerTurn) void {
    const self = turn.server;
    defer turn.scheduler.endTurn();
    defer turn.done.store(true, .release);

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var observer = SessionObserver{ .out = turn.out, .a = a, .session_id = turn.session_id };
    const run_result = turn.scheduler.runTurn(turn.agent_id, turn.text, .{
        .model = .{ .context = &observer, .onDelta = SessionObserver.onDelta },
        .tool = .{ .context = &observer, .onEvent = SessionObserver.onToolEvent },
    }, .{
        .cancel = &turn.cancel,
        .model_config = if (turn.request_config) |cfg| cfg.request() else null,
    });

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
    // 列表/读取请求可能紧接终态响应到达；先发布完成标记，
    // 主线程随后通过 join 回收 worker。
    turn.done.store(true, .release);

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
/// 单位是 UTF-8 字节；120 字节足以显示常用路径或命令的首段。
const title_preview_byte_budget: usize = 120;

fn previewArg(arguments: []const u8) []const u8 {
    return arguments[0..@min(arguments.len, title_preview_byte_budget)];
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
        error.SessionNotArchived => "session is not archived",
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

/// 可选布尔参数；非布尔按缺省处理。
fn boolParam(params: Value, key: []const u8) ?bool {
    if (params != .object) return null;
    const value = params.object.get(key) orelse return null;
    return switch (value) {
        .bool => |enabled| enabled,
        else => null,
    };
}

/// 可选整数参数；非整数按缺省处理。
fn intParam(params: Value, key: []const u8) ?i64 {
    if (params != .object) return null;
    const value = params.object.get(key) orelse return null;
    return switch (value) {
        .integer => |number| number,
        else => null,
    };
}

fn parseSessionId(session_id: []const u8) ?u64 {
    return std.fmt.parseInt(u64, session_id, 10) catch null;
}

fn isPathWithin(path: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, path, root)) return true;
    if (std.mem.eql(u8, root, "/")) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len > root.len and path[root.len] == '/';
}

fn dirHasSubdirs(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return false) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        return true;
    }
    return false;
}

/// 会话列表状态枚举。
pub const SessionStatus = enum {
    idle,
    running,
    completed,
    cancelled,
    failed,
    max_iters,
    archived,
};

/// 列表里的状态是快照：归档优先，其次在途 turn，再取最后停止原因。
fn sessionStatus(self: *Server, session: SessionSummary) []const u8 {
    if (session.archived) return @tagName(SessionStatus.archived);
    if (self.scheduler) |scheduler| {
        if (scheduler.agentSnapshot(session.id)) |snapshot| {
            if (snapshot.archived or snapshot.state == .archived) return @tagName(SessionStatus.archived);
            if (snapshot.state != .idle) return @tagName(SessionStatus.running);
            if (snapshot.last_outcome) |outcome| return stopReasonStatus(outcome);
        }
    }
    if (session.last_stop) |stop| {
        if (std.meta.stringToEnum(SessionStatus, stop)) |parsed| return @tagName(parsed);
        return stop;
    }
    return @tagName(SessionStatus.idle);
}

fn stopReasonStatus(reason: StopReason) []const u8 {
    return switch (reason) {
        .completed => @tagName(SessionStatus.completed),
        .cancelled => @tagName(SessionStatus.cancelled),
        .max_iters => @tagName(SessionStatus.max_iters),
        .failed => @tagName(SessionStatus.failed),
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
        return response.deepDupe(allocator) catch return error.OutOfMemory;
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
    // 列表按最近活动倒序；固定时间戳让断言不依赖追加顺序与毫秒精度。
    try f.storage.conn.exec("UPDATE sessions SET last_active_at = 1000 WHERE id = 3");
    try f.storage.conn.exec("UPDATE sessions SET last_active_at = 2000 WHERE id = 5");

    // 不过滤：两个都列，最近活动在前，且都带 SessionInfo 必填的 sessionId + cwd。
    const out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/list\"}");
    defer std.testing.allocator.free(out);
    const parsed = try expectJson(out, a);
    const listed = parsed.object.get("result").?.object.get("sessions").?.array;
    try std.testing.expectEqual(@as(usize, 2), listed.items.len);
    try std.testing.expectEqualStrings("5", listed.items[0].object.get("sessionId").?.string);
    try std.testing.expectEqualStrings("/tmp/beta", listed.items[0].object.get("cwd").?.string);
    try std.testing.expectEqualStrings("idle", listed.items[0].object.get("status").?.string);
    try std.testing.expectEqualStrings("3", listed.items[1].object.get("sessionId").?.string);
    try std.testing.expectEqualStrings("/tmp/alpha", listed.items[1].object.get("cwd").?.string);
    try std.testing.expectEqual(false, listed.items[1].object.get("archived").?.bool);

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

test "session/rename：标题进入 session/list" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try f.storage.appendTurn(1, &records);
    try f.scheduler.setCwd(1, "/tmp/title");

    const renamed_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/rename\",\"params\":{\"sessionId\":\"1\",\"title\":\"Fix bug\"}}");
    defer std.testing.allocator.free(renamed_out);
    const renamed = try expectJson(renamed_out, a);
    try std.testing.expect(renamed.object.get("result") != null);

    const list_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/list\"}");
    defer std.testing.allocator.free(list_out);
    const listed = (try expectJson(list_out, a)).object.get("result").?.object.get("sessions").?.array;
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
    try std.testing.expectEqualStrings("Fix bug", listed.items[0].object.get("title").?.string);
}

test "session/archive：未归档不可删除，归档后 prompt/load 被拒绝，可恢复再删除" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try f.storage.appendTurn(1, &records);
    try f.scheduler.setCwd(1, "/tmp/archive");

    // 先成功加载，让 ACP 的 sessionId -> agentId 映射存在；后续 prompt 才能走到归档检查。
    // load 会先回放 session/update 帧，再发 result，因此逐行解析而不是整段当单个 JSON。
    const loaded_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"session/load\",\"params\":{\"sessionId\":\"1\",\"cwd\":\"/tmp/archive\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(loaded_out);
    var load_saw_result = false;
    var load_lines = std.mem.splitScalar(u8, loaded_out, '\n');
    while (load_lines.next()) |line| {
        if (line.len == 0) continue;
        const frame = try expectJson(line, a);
        if (frame.object.get("result") != null) load_saw_result = true;
    }
    try std.testing.expect(load_saw_result);

    const early_delete = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/delete\",\"params\":{\"sessionId\":\"1\"}}");
    defer std.testing.allocator.free(early_delete);
    const early_error = (try expectJson(early_delete, a)).object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), early_error.get("code").?.integer);
    try std.testing.expectEqualStrings("session/delete: session is not archived", early_error.get("message").?.string);

    const archived_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/archive\",\"params\":{\"sessionId\":\"1\"}}");
    defer std.testing.allocator.free(archived_out);
    try std.testing.expect((try expectJson(archived_out, a)).object.get("result") != null);

    const list_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/list\",\"params\":{\"archived\":true}}");
    defer std.testing.allocator.free(list_out);
    const listed = (try expectJson(list_out, a)).object.get("result").?.object.get("sessions").?.array;
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
    try std.testing.expectEqualStrings("archived", listed.items[0].object.get("status").?.string);

    const prompt_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"1\",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}]}}");
    defer std.testing.allocator.free(prompt_out);
    const prompt_error = (try expectJson(prompt_out, a)).object.get("error").?.object;
    try std.testing.expectEqualStrings("session/prompt: session is archived", prompt_error.get("message").?.string);

    const load_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/load\",\"params\":{\"sessionId\":\"1\",\"cwd\":\"/tmp/archive\",\"mcpServers\":[]}}");
    defer std.testing.allocator.free(load_out);
    const load_error = (try expectJson(load_out, a)).object.get("error").?.object;
    try std.testing.expectEqualStrings("session/load: session is archived", load_error.get("message").?.string);

    const unarchived_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/unarchive\",\"params\":{\"sessionId\":\"1\"}}");
    defer std.testing.allocator.free(unarchived_out);
    try std.testing.expect((try expectJson(unarchived_out, a)).object.get("result") != null);

    const archived_again = try f.call("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/archive\",\"params\":{\"sessionId\":\"1\"}}");
    defer std.testing.allocator.free(archived_again);
    const deleted_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"session/delete\",\"params\":{\"sessionId\":\"1\"}}");
    defer std.testing.allocator.free(deleted_out);
    try std.testing.expect((try expectJson(deleted_out, a)).object.get("result") != null);
    try std.testing.expect(!try f.storage.hasHistory(1));
}

test "session/history：只返回文本记录" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .reasoning = "think" } },
        .{ .id = 3, .parent_id = 2, .turn_id = 1, .part = .{ .assistant = "hello" } },
        .{ .id = 4, .parent_id = 3, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try f.storage.appendTurn(1, &records);

    const out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/history\",\"params\":{\"sessionId\":\"1\"}}");
    defer std.testing.allocator.free(out);
    const messages = (try expectJson(out, a)).object.get("result").?.object.get("messages").?.array;
    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqualStrings("input", messages.items[0].object.get("kind").?.string);
    try std.testing.expectEqualStrings("hi", messages.items[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("reasoning", messages.items[1].object.get("kind").?.string);
    try std.testing.expectEqualStrings("assistant", messages.items[2].object.get("kind").?.string);
    try std.testing.expectEqualStrings("hello", messages.items[2].object.get("text").?.string);
}

test "workspace/create 与 workspace/list" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const created_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"workspace/create\",\"params\":{\"path\":\"/tmp/kymido-ws\",\"title\":\"Demo\"}}");
    defer std.testing.allocator.free(created_out);
    const created = (try expectJson(created_out, a)).object.get("result").?.object;
    try std.testing.expectEqualStrings("/tmp/kymido-ws", created.get("path").?.string);
    try std.testing.expectEqualStrings("Demo", created.get("title").?.string);

    const list_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"workspace/list\"}");
    defer std.testing.allocator.free(list_out);
    const workspaces = (try expectJson(list_out, a)).object.get("result").?.object.get("workspaces").?.array;
    try std.testing.expectEqual(@as(usize, 1), workspaces.items.len);
    try std.testing.expectEqualStrings("Demo", workspaces.items[0].object.get("title").?.string);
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
        return response.deepDupe(allocator) catch return error.OutOfMemory;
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
    try std.testing.expectEqual(@as(usize, 0), f.server.workers.count());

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
    if (f.server.workers.get(1)) |turn| {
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
    try std.testing.expectEqual(@as(usize, 0), f.server.workers.count());
}

test "session/list reaps a finished turn before reporting status" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\"}}");
    defer std.testing.allocator.free(new_out);

    var prompt_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer prompt_out.deinit();
    const out = Out{ .writer = &prompt_out.writer, .mutex = &f.server.write_mutex, .io = f.server.io };
    try f.server.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"1\",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}]}}", out);

    const turn = f.server.workers.get(1) orelse return error.TestUnexpectedResult;
    while (!turn.done.load(.acquire)) std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(usize, 1), f.server.workers.count());

    const list_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/list\",\"params\":{}}");
    defer std.testing.allocator.free(list_out);
    const sessions = (try expectJson(list_out, a)).object.get("result").?.object.get("sessions").?.array.items;
    try std.testing.expectEqualStrings("completed", sessions[0].object.get("status").?.string);
    try std.testing.expectEqual(@as(usize, 0), f.server.workers.count());
}

test "workspace/dirs 仅返回子目录并限制在 home_dir 内" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "alpha/nested");
    try tmp.dir.createDir(std.testing.io, "beta", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".hidden", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note.txt", .data = "ignored" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    f.server.home_dir = home_path;

    const root_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"workspace/dirs\",\"params\":{}}");
    defer std.testing.allocator.free(root_out);
    const root_res = (try expectJson(root_out, a)).object.get("result").?.object;
    try std.testing.expectEqualStrings(home_path, root_res.get("home").?.string);
    const dirs = root_res.get("dirs").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), dirs.len);
    try std.testing.expectEqualStrings("alpha", dirs[0].object.get("name").?.string);
    try std.testing.expect(dirs[0].object.get("hasChildren").?.bool);
    try std.testing.expectEqualStrings("beta", dirs[1].object.get("name").?.string);
    try std.testing.expect(!dirs[1].object.get("hasChildren").?.bool);

    const escape_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"workspace/dirs\",\"params\":{\"path\":\"/etc\"}}");
    defer std.testing.allocator.free(escape_out);
    try std.testing.expect(std.mem.indexOf(u8, escape_out, "\"error\"") != null);
}

test "session/read 将非运行终态清除为 idle" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\"}}");
    defer std.testing.allocator.free(new_out);
    const prompt_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"1\",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}]}}");
    defer std.testing.allocator.free(prompt_out);

    const before = try f.call("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/list\",\"params\":{}}");
    defer std.testing.allocator.free(before);
    const before_status = (try expectJson(before, a)).object.get("result").?.object.get("sessions").?.array.items[0].object.get("status").?.string;
    try std.testing.expectEqualStrings("completed", before_status);

    const read_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/read\",\"params\":{\"sessionId\":\"1\"}}");
    defer std.testing.allocator.free(read_out);

    const after = try f.call("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/list\",\"params\":{}}");
    defer std.testing.allocator.free(after);
    const after_status = (try expectJson(after, a)).object.get("result").?.object.get("sessions").?.array.items[0].object.get("status").?.string;
    try std.testing.expectEqualStrings("idle", after_status);
}

test "session/history 返回 tool_call 与 tool_result 记录" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\"}}");
    defer std.testing.allocator.free(new_out);

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "check" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a.txt\"}" } } },
        .{ .id = 3, .parent_id = 2, .turn_id = 1, .part = .{ .tool_result = .{ .call_id = "c1", .output = "ok", .failed = false } } },
        .{ .id = 4, .parent_id = 3, .turn_id = 1, .part = .{ .assistant = "done" } },
        .{ .id = 5, .parent_id = 4, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try f.storage.appendTurn(1, &records);

    const hist_out = try f.call("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/history\",\"params\":{\"sessionId\":\"1\"}}");
    defer std.testing.allocator.free(hist_out);
    const msgs = (try expectJson(hist_out, a)).object.get("result").?.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), msgs.len);
    try std.testing.expectEqualStrings("tool_call", msgs[1].object.get("kind").?.string);
    try std.testing.expectEqualStrings("c1", msgs[1].object.get("toolCallId").?.string);
    try std.testing.expectEqualStrings("tool_result", msgs[2].object.get("kind").?.string);
    try std.testing.expectEqualStrings("ok", msgs[2].object.get("toolOutput").?.string);
}
