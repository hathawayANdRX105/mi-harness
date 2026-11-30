//! Scheduler：持有 Agent，每个 Agent 通过自己的循环跑一个 turn。
//! 工作流（Agent.run）与调度（本结构）保持分离。
//! 当前是单进程、单线程调度器；agents map 与 Agent.records 不做跨线程同步。

const std = @import("std");
const Model = @import("../model.zig").Model;
const Tool = @import("../tool/root.zig").Tool;
const Agent = @import("../agent.zig");
const Storage = @import("../storage/storage.zig");
const Context = @import("../context/root.zig");

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    storage: *Storage.Storage,
    model: *const Model,
    tools: []const Tool,
    max_iters: u32,
    /// 压缩策略（窗口/阈值），由 main 从 Config 注入；默认值供测试。
    context_options: Context.Options = .initial,
    /// 已注册的 Agent，key 是 agent id。ACP 的 sessionId 就映射到这里的 id。
    agents: std.AutoHashMapUnmanaged(u64, *Agent.Agent) = .empty,
    /// 下一个候选 id；新建 Agent 时从这里开始找空位。
    next_agent_id: u64 = 1,
    /// 每个会话的工作目录（工具的执行环境）。ACP 由 session/new、session/load
    /// 传入；CLI 用进程 cwd（默认 "."）。不落盘：ACP 的 load 请求本来就带 cwd。
    cwds: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,

    pub const Error = std.mem.Allocator.Error || Storage.Storage.Error || error{
        AgentExists,
        AgentNotFound,
        SessionNotFound,
        IdSpaceExhausted,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, storage: *Storage.Storage, model: *const Model, tools: []const Tool, max_iters: u32) Scheduler {
        return .{ .allocator = allocator, .io = io, .storage = storage, .model = model, .tools = tools, .max_iters = max_iters };
    }

    pub fn deinit(self: *Scheduler) void {
        var it = self.agents.valueIterator();
        while (it.next()) |agent| {
            agent.*.deinit();
            self.allocator.destroy(agent.*);
        }
        self.agents.deinit(self.allocator);

        var cwd_it = self.cwds.valueIterator();
        while (cwd_it.next()) |cwd| self.allocator.free(cwd.*);
        self.cwds.deinit(self.allocator);
    }

    /// 设置会话的工作目录（工具的执行环境）并落盘。重复设置时替换旧值。
    /// 落盘给 session/list 用：ACP 的 SessionInfo 必须带 cwd，重启后也要给得出。
    /// 先写盘再改内存：写盘失败就整体失败，调用方看到的两者始终一致。
    pub fn setCwd(self: *Scheduler, agent_id: u64, cwd: []const u8) Error!void {
        try self.storage.saveCwd(agent_id, cwd);
        const owned = try self.allocator.dupe(u8, cwd);
        errdefer self.allocator.free(owned);
        if (self.cwds.fetchPut(self.allocator, agent_id, owned) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        }) |old| self.allocator.free(old.value);
    }

    /// 未设置的会话回落到进程 cwd。
    pub fn cwdOf(self: *Scheduler, agent_id: u64) []const u8 {
        return self.cwds.get(agent_id) orelse ".";
    }

    pub fn register(self: *Scheduler, agent: Agent.Agent) Error!void {
        // 约定：无论成功失败，agent 的所有权都交给 Scheduler，调用方不要再 deinit。
        var pending = agent;
        errdefer pending.deinit();

        if (self.agents.contains(pending.id)) return error.AgentExists;

        const owned = try self.allocator.create(Agent.Agent);
        errdefer self.allocator.destroy(owned);

        owned.* = pending;
        // put 失败时 owned 还没进 map，记录要由它释放（先于 destroy 执行）。
        errdefer owned.deinit();
        // 记录已交给 owned，把 pending 变成空壳，避免 errdefer 二次释放。
        pending = .{ .id = pending.id };
        try self.agents.put(self.allocator, owned.id, owned);
    }

    /// 只读访问已注册的 Agent，给上层（CLI 打印、ACP 通知）看记录用。
    pub fn getAgent(self: *Scheduler, agent_id: u64) ?*const Agent.Agent {
        return self.agents.get(agent_id);
    }

    /// 从磁盘历史恢复 Agent 并注册；已注册则直接返回（幂等）。
    /// CLI 启动用这个：没有历史就是新会话。
    pub fn restore(self: *Scheduler, agent_id: u64) Error!void {
        if (self.agents.contains(agent_id)) return;
        const records = try self.storage.loadHistory(agent_id, self.allocator);
        try self.register(Agent.Agent.restore(self.allocator, agent_id, records));
    }

    /// 只恢复「确实存在历史」的 Agent；没有历史返回 `SessionNotFound`。
    /// ACP 的 session/load 用这个：加载一个不存在的会话必须报错，
    /// 不能静默变成新建，更不能为客户端指定的任意 id 创建历史文件。
    pub fn restoreExisting(self: *Scheduler, agent_id: u64) Error!void {
        if (self.agents.contains(agent_id)) return;
        if (!try self.storage.hasHistory(agent_id)) return error.SessionNotFound;
        try self.restore(agent_id);
    }

    /// 列出所有有落盘历史的会话（升序），附各自落盘的 cwd。给 UI 的会话列表用。
    /// 只能在主线程调用（Dir.iterate 游标共享 + 要求 .iterate=true 的目录）。
    pub fn listSessions(self: *Scheduler, allocator: std.mem.Allocator) Error![]Storage.SessionInfo {
        return self.storage.listSessions(allocator);
    }
    /// 新建一个空 Agent 并注册，返回它的 id。
    /// 跳过已注册或已有历史文件的 id，避免新会话与旧历史共用编号。
    pub fn create(self: *Scheduler) Error!u64 {
        var agent_id = self.next_agent_id;
        while (true) {
            const taken = self.agents.contains(agent_id) or try self.storage.hasHistory(agent_id);
            if (!taken) {
                try self.register(Agent.Agent{ .id = agent_id, .allocator = self.allocator });
                self.next_agent_id = if (agent_id == std.math.maxInt(u64)) agent_id else agent_id + 1;
                return agent_id;
            }
            // 从 1 到 maxInt 都占满了才放弃；maxInt 本身也可以是合法 id。
            if (agent_id == std.math.maxInt(u64)) return error.IdSpaceExhausted;
            agent_id += 1;
        }
    }

    pub const Turn = struct {
        reason: Agent.StopReason,
        /// 本 turn 新追加的记录（`Agent.records` 的后缀），调用方只读。
        added: []const Agent.Record,
    };

    /// 跑一个 turn：Agent 的循环往 records 里追加，然后把新增部分落盘。
    /// 返回新增的记录，避免调用方自己记 start 下标再去翻 Agent 内部。
    pub fn runTurn(self: *Scheduler, agent_id: u64, input: []const u8, observer: Agent.Observer, control: Agent.Control) Error!Turn {
        const agent = self.agents.get(agent_id) orelse return error.AgentNotFound;
        // 压缩策略统一由调度层注入，Agent 不感知配置来源。
        agent.context_options = self.context_options;
        const history_start = agent.records.items.len;
        const reason = agent.run(self.model, self.tools, input, self.max_iters, observer, control, .{ .io = self.io, .cwd = self.cwdOf(agent_id) });

        self.storage.appendTurn(agent_id, agent.records.items[history_start..]) catch |err| {
            agent.rollbackTo(history_start);
            return err;
        };
        return .{ .reason = reason, .added = agent.records.items[history_start..] };
    }
};

// ---- 测试 ----

fn unusedRequest(context: *anyopaque, allocator: std.mem.Allocator, request: Model.Request) Model.CallError!Model.Response {
    _ = context;
    _ = allocator;
    _ = request;
    return error.Failed;
}

test "create：跳过已注册和已有历史的 id" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = Storage.Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    // agent 1 已有历史文件，agent 2 已被注册，所以新会话从 3 开始。
    const records = [_]Agent.Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(1, &records);

    const model: Model = .{ .context = undefined, .request_fn = unusedRequest };
    var scheduler = Scheduler.init(std.testing.allocator, std.testing.io, &storage, &model, &.{}, 1);
    defer scheduler.deinit();
    try scheduler.register(Agent.Agent{ .id = 2, .allocator = std.testing.allocator });

    try std.testing.expectEqual(@as(u64, 3), try scheduler.create());
    try std.testing.expectEqual(@as(u64, 4), try scheduler.create());
}

test "runTurn：把调度层的压缩配置注入 Agent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = Storage.Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    const model: Model = .{ .context = undefined, .request_fn = unusedRequest };
    var scheduler = Scheduler.init(std.testing.allocator, std.testing.io, &storage, &model, &.{}, 1);
    defer scheduler.deinit();

    scheduler.context_options = .{ .window_tokens = 4_096, .thresholds = .{ .budget_reduce = 0.65 } };

    const agent_id = try scheduler.create();
    _ = scheduler.runTurn(agent_id, "hi", .{}, .{}) catch {};

    const agent = scheduler.getAgent(agent_id).?;
    try std.testing.expectEqual(@as(usize, 4_096), agent.context_options.window_tokens);
    try std.testing.expectEqual(@as(f32, 0.65), agent.context_options.thresholds.budget_reduce);
}
