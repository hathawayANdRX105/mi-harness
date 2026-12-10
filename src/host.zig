//! 嵌入式 Harness：持有会话、模型客户端与本地 profile，协议适配器只调用公开方法。
const std = @import("std");
const Model = @import("model.zig");
const StorageModule = @import("storage/root.zig");
const ProfileModule = StorageModule.profiles;
const ProfileStore = ProfileModule.Store;
const Storage = StorageModule.Storage;
const Context = @import("context/root.zig");
const AgentRuntime = @import("runtime/agent.zig");
const Scheduler = @import("runtime/scheduler.zig").Scheduler;

pub const Error = std.mem.Allocator.Error || Storage.Error || Scheduler.Error || ProfileModule.Error || error{
    Busy,
    InvalidProfile,
    InvalidSession,
    InvalidPath,
    Conflict,
};

pub const Config = struct {
    database_path: []const u8,
    cwd: []const u8,
    home_dir: ?[]const u8 = null,
    tools: []const @import("tool/root.zig").Tool = &.{},
    max_iters: u32 = 8,
    model: Model.OpenAiConfig = .{ .base_url = "", .api_key = "", .model = "" },
    context_options: Context.Options = .initial,
};

pub const Status = struct {
    enabled: bool,
    active: bool,
    session_id: ?u64,
};

pub const PreparedTurn = struct {
    id: u64,
    arena: std.heap.ArenaAllocator,
    config: Model.RequestConfig,
};

/// 进程内 Harness 的所有者：存储、模型执行与会话操作都由这里编排。
/// 需要流式的调用方在 worker 上运行 `prompt` 并转发 Observer 事件。
pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    storage: Storage,
    openai: Model.OpenAiModel,
    model: Model.Model,
    scheduler: Scheduler,
    profiles: ProfileStore,
    cwd: []u8,
    home_dir: []u8,
    mutex: std.Io.Mutex = .init,
    idle: std.Io.Condition = .init,
    active: bool = false,
    active_session_id: ?u64 = null,
    closing: bool = false,
    cancellation: std.atomic.Value(bool) = .init(false),

    // ── 生命周期 ─────────────────────────────────────────
    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Config) !*Runtime {
        const self = try allocator.create(Runtime);
        errdefer allocator.destroy(self);

        const cwd = try allocator.dupe(u8, config.cwd);
        errdefer allocator.free(cwd);
        const home_dir = try allocator.dupe(u8, config.home_dir orelse config.cwd);
        errdefer allocator.free(home_dir);
        var storage = try Storage.open(allocator, io, config.database_path);
        errdefer storage.deinit();
        const base_url = try allocator.dupe(u8, config.model.base_url);
        errdefer allocator.free(base_url);
        const api_key = try allocator.dupe(u8, config.model.api_key);
        errdefer allocator.free(api_key);
        const model_name = try allocator.dupe(u8, config.model.model);
        errdefer allocator.free(model_name);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .storage = storage,
            .openai = Model.OpenAiModel.init(allocator, io, .{
                .base_url = base_url,
                .api_key = api_key,
                .model = model_name,
            }),
            .model = undefined,
            .scheduler = undefined,
            .profiles = .{ .storage = &self.storage },
            .cwd = cwd,
            .home_dir = home_dir,
        };
        self.model = self.openai.model();
        self.scheduler = Scheduler.init(
            allocator,
            io,
            &self.storage,
            &self.model,
            config.tools,
            config.max_iters,
        );
        self.scheduler.context_options = config.context_options;
        return self;
    }

    /// 停止接收 turn，取消当前 turn，然后释放借用的运行时资源。
    pub fn deinit(self: *Runtime) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.cancellation.store(true, .release);
        self.openai.cancel();
        while (self.active) self.idle.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);

        self.scheduler.deinit();
        self.openai.deinit();
        self.storage.deinit();
        self.allocator.free(self.cwd);
        self.allocator.free(self.home_dir);
        self.allocator.free(self.openai.config.base_url);
        self.allocator.free(self.openai.config.api_key);
        self.allocator.free(self.openai.config.model);
        self.allocator.destroy(self);
    }

    pub fn status(self: *Runtime) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .enabled = true, .active = self.active, .session_id = self.active_session_id };
    }

    // ── profile 与模型 ───────────────────────────────────
    pub fn listModels(self: *Runtime, allocator: std.mem.Allocator) ProfileModule.Error!ProfileModule.Catalog {
        return self.profiles.list(allocator);
    }

    pub fn saveProfile(self: *Runtime, allocator: std.mem.Allocator, profile: ProfileModule.ProfileSave) ProfileModule.Error!void {
        return self.profiles.saveProfile(allocator, profile);
    }

    pub fn saveModel(self: *Runtime, allocator: std.mem.Allocator, model_config: ProfileModule.ModelSave) ProfileModule.Error!void {
        return self.profiles.saveModel(allocator, model_config);
    }

    pub fn selectModel(self: *Runtime, selection: ProfileModule.ModelSelect) ProfileModule.Error!void {
        return self.profiles.selectModel(selection);
    }

    pub fn importProfile(self: *Runtime, allocator: std.mem.Allocator, profile: ProfileModule.ProfileImport) ProfileModule.Error!bool {
        return self.profiles.importProfile(allocator, profile);
    }

    pub fn discoverModels(self: *Runtime, allocator: std.mem.Allocator, profile_key: []const u8) ![]const []const u8 {
        const credentials = try self.profiles.credentials(allocator, profile_key);
        return @import("model_discovery.zig").fetch(allocator, self.io, credentials);
    }

    // ── 会话与工作区 ────────────────────────────────────
    pub fn createSession(self: *Runtime, cwd: ?[]const u8, title: ?[]const u8) Error!u64 {
        self.lockIdle() catch return error.Busy;
        defer self.mutex.unlock(self.io);

        if (cwd) |path| if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
        const id = try self.scheduler.create();
        const session_cwd = cwd orelse self.cwd;
        try self.scheduler.setCwd(id, session_cwd);
        if (title) |value| if (value.len > 0) try self.scheduler.renameSession(id, value);
        self.active_session_id = id;
        return id;
    }

    pub fn loadSession(self: *Runtime, id: u64) Error!void {
        self.lockIdle() catch return error.Busy;
        defer self.mutex.unlock(self.io);
        try self.scheduler.restoreExisting(id);
        self.active_session_id = id;
    }

    pub fn listSessions(self: *Runtime, allocator: std.mem.Allocator, filter: StorageModule.SessionFilter) Error![]StorageModule.SessionSummary {
        return self.scheduler.listSessions(allocator, filter);
    }

    pub fn loadHistory(self: *Runtime, id: u64, allocator: std.mem.Allocator) Error![]AgentRuntime.Record {
        return self.scheduler.loadHistory(id, allocator);
    }

    pub fn renameSession(self: *Runtime, id: u64, title: []const u8) Error!void {
        self.lockIdle() catch return error.Busy;
        defer self.mutex.unlock(self.io);
        try self.scheduler.renameSession(id, title);
    }

    pub fn acknowledgeSession(self: *Runtime, id: u64) Error!void {
        self.lockIdle() catch return error.Busy;
        defer self.mutex.unlock(self.io);
        try self.scheduler.acknowledgeSession(id);
    }

    pub fn setArchived(self: *Runtime, id: u64, archived: bool) Error!void {
        self.lockIdle() catch return error.Busy;
        defer self.mutex.unlock(self.io);
        try self.scheduler.setArchived(id, archived);
    }

    pub fn isArchived(self: *Runtime, id: u64) Error!bool {
        return self.scheduler.isArchived(id);
    }

    pub fn deleteSession(self: *Runtime, id: u64) Error!void {
        self.lockIdle() catch return error.Busy;
        defer self.mutex.unlock(self.io);
        self.scheduler.deleteSession(id) catch |err| return err;
        if (self.active_session_id == id) self.active_session_id = null;
    }

    pub fn listWorkspaces(self: *Runtime, allocator: std.mem.Allocator) Error![]StorageModule.WorkspaceInfo {
        return self.scheduler.listWorkspaces(allocator);
    }

    pub fn ensureWorkspace(self: *Runtime, path: []const u8, title: ?[]const u8) Error!StorageModule.WorkspaceInfo {
        if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
        return self.scheduler.ensureWorkspace(path, title);
    }

    pub fn listDirectories(self: *Runtime, allocator: std.mem.Allocator, path: ?[]const u8) !@import("workspace.zig").Listing {
        return @import("workspace.zig").list(allocator, self.io, self.home_dir, path);
    }

    // ── turn 准入与执行 ─────────────────────────────────
    /// 在返回 HTTP 响应前完成校验与准入，返回值由 runPrepared 或 abortPrepared 接管。
    pub fn prepareTurn(
        self: *Runtime,
        id: u64,
        cwd: ?[]const u8,
        profile_key: []const u8,
        model_name: []const u8,
        thinking: []const u8,
    ) Error!PreparedTurn {
        if (cwd) |path| if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const catalog = if (profile_key.len == 0 or model_name.len == 0 or thinking.len == 0)
            try self.profiles.list(allocator)
        else
            null;
        const effective_profile = if (profile_key.len > 0) profile_key else if (catalog) |value| value.selected.profile_key else "";
        const effective_model = if (model_name.len > 0) model_name else if (catalog) |value| value.selected.model else "";
        const effective_thinking = if (thinking.len > 0) thinking else if (catalog) |value| value.selected.thinking else "off";
        const request_config = try self.profiles.resolveRequest(
            allocator,
            effective_profile,
            effective_model,
            effective_thinking,
        );

        self.mutex.lockUncancelable(self.io);
        if (self.active or self.closing) {
            self.mutex.unlock(self.io);
            return error.Busy;
        }
        self.scheduler.restoreExisting(id) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        const archived = self.scheduler.isArchived(id) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        if (archived) {
            self.mutex.unlock(self.io);
            return error.Conflict;
        }
        if (cwd) |path| self.scheduler.setCwd(id, path) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        self.scheduler.tryStartAgentTurn(id) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        self.active = true;
        self.active_session_id = id;
        self.cancellation.store(false, .release);
        self.mutex.unlock(self.io);

        return .{ .id = id, .arena = arena, .config = request_config };
    }

    pub fn runPrepared(self: *Runtime, prepared: *PreparedTurn, text: []const u8, observer: AgentRuntime.Observer) Error!Scheduler.Turn {
        defer prepared.arena.deinit();
        defer self.finishTurn();
        return self.scheduler.runTurn(prepared.id, text, observer, .{
            .cancel = &self.cancellation,
            .model_config = prepared.config,
        });
    }

    pub fn abortPrepared(self: *Runtime, prepared: *PreparedTurn) void {
        self.scheduler.abortAgentTurn(prepared.id, .cancelled);
        prepared.arena.deinit();
        self.finishTurn();
    }

    pub fn prompt(self: *Runtime, id: u64, cwd: ?[]const u8, text: []const u8, profile_key: []const u8, model_name: []const u8, thinking: []const u8, observer: AgentRuntime.Observer) Error!Scheduler.Turn {
        var prepared = try self.prepareTurn(id, cwd, profile_key, model_name, thinking);
        return self.runPrepared(&prepared, text, observer);
    }

    fn finishTurn(self: *Runtime) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.scheduler.endTurn();
        self.active = false;
        self.idle.broadcast(self.io);
    }

    pub fn cancel(self: *Runtime, id: u64) Error!bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const active_id = self.active_session_id orelse return false;
        if (!self.active or active_id != id) return false;
        self.cancellation.store(true, .release);
        self.openai.cancel();
        return true;
    }

    fn lockIdle(self: *Runtime) error{Busy}!void {
        self.mutex.lockUncancelable(self.io);
        if (self.active or self.closing) {
            self.mutex.unlock(self.io);
            return error.Busy;
        }
    }
};
