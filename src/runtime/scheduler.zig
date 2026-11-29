//! Scheduler：持有 Agent，每个 Agent 通过自己的循环跑一个 turn。
//! 工作流（Agent.run）与调度（本结构）保持分离。
//! 当前是单进程、单线程调度器；agents map 与 Agent.records 不做跨线程同步。

const std = @import("std");
const Model = @import("../model.zig").Model;
const Tool = @import("../tool.zig").Tool;
const Agent = @import("../agent.zig");
const Storage = @import("../storage/storage.zig").Storage;

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    storage: *Storage,
    model: *const Model,
    tools: []const Tool,
    max_iters: u32,
    agents: std.AutoHashMapUnmanaged(u64, *Agent.Agent) = .empty,

    pub const Error = std.mem.Allocator.Error || Storage.Error || error{ AgentExists, AgentNotFound };

    pub fn init(allocator: std.mem.Allocator, storage: *Storage, model: *const Model, tools: []const Tool, max_iters: u32) Scheduler {
        return .{ .allocator = allocator, .storage = storage, .model = model, .tools = tools, .max_iters = max_iters };
    }

    pub fn deinit(self: *Scheduler) void {
        var it = self.agents.valueIterator();
        while (it.next()) |agent| {
            agent.*.deinit();
            self.allocator.destroy(agent.*);
        }
        self.agents.deinit(self.allocator);
    }

    pub fn register(self: *Scheduler, agent: Agent.Agent) Error!void {
        if (self.agents.contains(agent.id)) return error.AgentExists;
        const owned = try self.allocator.create(Agent.Agent);
        errdefer self.allocator.destroy(owned);

        owned.* = agent;
        errdefer owned.deinit();
        try self.agents.put(self.allocator, agent.id, owned);
    }

    /// Runs one turn: the Agent's loop appends records, then the new slice is persisted.
    pub fn runTurn(self: *Scheduler, agent_id: u64, input: []const u8) Error!Agent.StopReason {
        const agent = self.agents.get(agent_id) orelse return error.AgentNotFound;
        const history_start = agent.records.items.len;
        const reason = agent.run(self.model, self.tools, input, self.max_iters);

        self.storage.appendTurn(agent_id, agent.records.items[history_start..]) catch |err| {
            agent.rollbackTo(history_start);
            return err;
        };
        return reason;
    }
};
