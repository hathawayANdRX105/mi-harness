//! SQLite 会话存储：`sessions` + `entries` + `history_markers`。
//!
//! 条目粒度沿用 `Part`：一个 `Part` 一行，既不细到 SSE 分片，也不粗到
//! 一个 turn 一行。`entries.parent_seq` 构成树，`sessions.head_seq` 指向活动
//! 叶子；加载时从 head 回溯到根再反转，得到与记录顺序一致的列表。
//!
//! 压缩检查点仍是 `Part.summary`（`kind = "summary"`），`until` 按 `seq` 过滤；
//! 记录只追加，不删除。`history_markers` 只审计 rewind，不参与加载。
//!
//! 并发：一个连接 + `std.Io.Mutex` 串行化所有公开方法；写路径用
//! `BEGIN IMMEDIATE`，跨进程由 SQLite 的 WAL + busy_timeout 处理。
//! 当前调度器仍是全局单 turn，但 `session/list` 可以和 turn 并发。

const std = @import("std");
const builtin = @import("builtin");
const Record = @import("../runtime/agent.zig").Record;
const deinitPart = @import("../runtime/agent.zig").deinitPart;
const sqlite = @import("sqlite.zig");
const codec = @import("codec.zig");
const tree = @import("tree.zig");
const archive = @import("archive.zig");

/// 历史可能含敏感 prompt/工具输出；数据库文件先以 0600 创建。
const secret_file_permissions: std.Io.Dir.Permissions = if (builtin.os.tag == .windows) .default_file else @fromBackingInt(@intCast(0o600));

const schema_version: i64 = 5;

/// 当前 schema 为 v5。会话历史和 provider profiles 共享同一个用户私有文件。
/// 新版本在现有表之后追加迁移，不重写历史记录。
///
/// v2 增加会话元数据和 workspaces；v3 增加压缩归档；v4 增加 Harness-owned
/// provider profiles、模型能力和单实例选择。API 密钥仅保存在 0600 文件里，
/// profile 目录投影不包含密钥内容。
const schema_sql =
    \\CREATE TABLE IF NOT EXISTS workspaces (
    \\    id          INTEGER PRIMARY KEY,
    \\    path        TEXT NOT NULL UNIQUE,
    \\    title       TEXT NOT NULL,
    \\    created_at  INTEGER NOT NULL,
    \\    updated_at  INTEGER NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS sessions (
    \\    id             INTEGER PRIMARY KEY,
    \\    cwd            TEXT,
    \\    created_at     INTEGER NOT NULL,
    \\    updated_at     INTEGER NOT NULL,
    \\    head_branch    TEXT NOT NULL DEFAULT 'main',
    \\    head_epoch     INTEGER NOT NULL DEFAULT 1,
    \\    head_seq       INTEGER,
    \\    next_seq       INTEGER NOT NULL DEFAULT 1,
    \\    title          TEXT,
    \\    archived_at    INTEGER,
    \\    last_active_at INTEGER,
    \\    last_stop      TEXT,
    \\    workspace_id   INTEGER REFERENCES workspaces(id) ON DELETE SET NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS entries (
    \\    session_id   INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    \\    seq          INTEGER NOT NULL,
    \\    parent_seq   INTEGER,
    \\    branch_id    TEXT NOT NULL,
    \\    epoch        INTEGER NOT NULL,
    \\    turn_id      INTEGER NOT NULL,
    \\    kind         TEXT NOT NULL,
    \\    payload      TEXT NOT NULL,
    \\    tool_call_id TEXT,
    \\    created_at   INTEGER NOT NULL,
    \\    PRIMARY KEY (session_id, seq),
    \\    FOREIGN KEY (session_id, parent_seq) REFERENCES entries(session_id, seq)
    \\);
    \\CREATE INDEX IF NOT EXISTS entries_turn ON entries(session_id, turn_id);
    \\CREATE INDEX IF NOT EXISTS entries_tool ON entries(session_id, tool_call_id)
    \\    WHERE tool_call_id IS NOT NULL;
    \\CREATE TABLE IF NOT EXISTS history_markers (
    \\    session_id   INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    \\    branch_id    TEXT NOT NULL,
    \\    from_epoch   INTEGER NOT NULL,
    \\    to_epoch     INTEGER NOT NULL,
    \\    cutoff_seq   INTEGER,
    \\    boundary     TEXT NOT NULL,
    \\    occurred_at  INTEGER NOT NULL,
    \\    PRIMARY KEY (session_id, branch_id, to_epoch)
    \\);
    \\CREATE TABLE IF NOT EXISTS session_archives (
    \\    session_id     INTEGER PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
    \\    codec          TEXT NOT NULL,
    \\    entry_count    INTEGER NOT NULL,
    \\    raw_bytes      INTEGER NOT NULL,
    \\    archived_bytes INTEGER NOT NULL,
    \\    sha256         TEXT NOT NULL,
    \\    file_path      TEXT NOT NULL,
    \\    created_at     INTEGER NOT NULL
    \\);
;

/// v2 → v3：归档快照表。v2 的 archived_at 只是标记；v3 起归档会把
/// entries 压缩进 session_archives，恢复时再写回。
const migration_v2_to_v3 =
    \\CREATE TABLE IF NOT EXISTS workspaces (
    \\    id          INTEGER PRIMARY KEY,
    \\    path        TEXT NOT NULL UNIQUE,
    \\    title       TEXT NOT NULL,
    \\    created_at  INTEGER NOT NULL,
    \\    updated_at  INTEGER NOT NULL
    \\);
    \\CREATE TABLE IF NOT EXISTS session_archives (
    \\    session_id     INTEGER PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
    \\    codec          TEXT NOT NULL,
    \\    entry_count    INTEGER NOT NULL,
    \\    raw_bytes      INTEGER NOT NULL,
    \\    archived_bytes INTEGER NOT NULL,
    \\    sha256         TEXT NOT NULL,
    \\    file_path      TEXT NOT NULL,
    \\    created_at     INTEGER NOT NULL
    \\);
;

/// v1 → v2：只加表/列，不重写既有条目。`workspaces` 必须先建，
/// 后面 `sessions.workspace_id` 的外键才有目标。
const migration_v1_to_v2 =
    \\CREATE TABLE IF NOT EXISTS workspaces (
    \\    id          INTEGER PRIMARY KEY,
    \\    path        TEXT NOT NULL UNIQUE,
    \\    title       TEXT NOT NULL,
    \\    created_at  INTEGER NOT NULL,
    \\    updated_at  INTEGER NOT NULL
    \\);
    \\ALTER TABLE sessions ADD COLUMN title TEXT;
    \\ALTER TABLE sessions ADD COLUMN archived_at INTEGER;
    \\ALTER TABLE sessions ADD COLUMN last_active_at INTEGER;
    \\ALTER TABLE sessions ADD COLUMN last_stop TEXT;
    \\ALTER TABLE sessions ADD COLUMN workspace_id INTEGER REFERENCES workspaces(id) ON DELETE SET NULL;
    \\UPDATE sessions SET last_active_at = updated_at WHERE last_active_at IS NULL;
;

/// v3 → v4：Harness 拥有的 provider profile、模型能力与实例选择。
const migration_v3_to_v4 = @embedFile("profiles.sql");

fn applyMigration(conn: *sqlite.Conn, sql: []const u8, version: i64) !void {
    try conn.exec("BEGIN IMMEDIATE");
    errdefer conn.exec("ROLLBACK") catch {};

    try conn.exec(sql);
    try conn.setUserVersion(version);
    try conn.exec("COMMIT");
}

/// `listSessions` 的一条会话。字符串字段由调用方释放。
pub const SessionSummary = struct {
    id: u64,
    cwd: []u8,
    /// 用户标题；缺省时 UI 用 id/cwd 兜底。
    title: ?[]u8 = null,
    archived: bool = false,
    /// 最后一次 turn 落盘时间（毫秒）；旧库回填为 updated_at。
    last_active_at: ?i64 = null,
    /// 最后一次 turn 的停止原因：completed/cancelled/failed/max_iters。
    last_stop: ?[]u8 = null,
    workspace_id: ?u64 = null,
};

/// 会话列表过滤。`null` 表示不过滤。
pub const SessionFilter = struct {
    archived: ?bool = null,
    workspace_id: ?u64 = null,
    cwd: ?[]const u8 = null,
};

/// 一个工作区：规范化目录路径的稳定分组。
pub const WorkspaceInfo = struct {
    id: u64,
    path: []u8,
    title: []u8,
};

/// 恢复 Agent 时需要的下一个 seq / turn id；定义在 tree.zig。
pub const NextIds = tree.NextIds;

pub const Storage = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    conn: sqlite.Conn,
    archive_dir: []u8,
    mutex: std.Io.Mutex = .init,
    pub const Error = std.mem.Allocator.Error || sqlite.Error || error{
        InvalidHistory,
        HistoryConflict,
        DbSchemaMismatch,
        SessionNotFound,
        SessionNotArchived,
    };

    /// 打开数据库并按单调版本升级 Harness-owned schema。
    /// 文件先以 0600 创建；SQLite 创建 WAL/SHM 时会沿用主文件权限。
    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) Error!Storage {
        var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = secret_file_permissions }) catch null;
        if (file) |*f| f.close(io);

        var conn = try sqlite.Conn.open(path);
        errdefer conn.close();

        const version = try conn.userVersion();
        if (version == 0) {
            try applyMigration(&conn, schema_sql, 3);
            try applyMigration(&conn, migration_v3_to_v4, 4);
        } else if (version == 1) {
            try applyMigration(&conn, migration_v1_to_v2, 2);
            try applyMigration(&conn, migration_v2_to_v3, 3);
            try applyMigration(&conn, migration_v3_to_v4, 4);
        } else if (version == 2) {
            try applyMigration(&conn, migration_v2_to_v3, 3);
            try applyMigration(&conn, migration_v3_to_v4, 4);
        } else if (version == 3) {
            try applyMigration(&conn, migration_v3_to_v4, 4);
        } else if (version == 4 or version == schema_version) {
            try conn.exec(migration_v3_to_v4);
        } else {
            return error.DbSchemaMismatch;
        }
        if (version < 5) try applyMigration(&conn, "ALTER TABLE harness_models ADD COLUMN configured INTEGER NOT NULL DEFAULT 1;", 5);

        const archive_dir = if (std.fs.path.dirname(path)) |dir|
            try std.fs.path.join(allocator, &.{ dir, "archives" })
        else
            try allocator.dupe(u8, "archives");
        errdefer allocator.free(archive_dir);

        var storage = Storage{ .allocator = allocator, .io = io, .conn = conn, .archive_dir = archive_dir };
        try storage.backfillWorkspaces();
        return storage;
    }

    /// 给没有 workspace_id 但有 cwd 的会话补工作区。open() 时单线程执行，
    /// 不拿互斥锁；失败会让 open() 整体失败，避免留下半迁移状态。
    fn backfillWorkspaces(self: *Storage) Error!void {
        const Pending = struct { id: u64, cwd: []u8 };
        var pending: std.ArrayList(Pending) = .empty;
        defer {
            for (pending.items) |entry| self.allocator.free(entry.cwd);
            pending.deinit(self.allocator);
        }

        {
            var stmt = try self.conn.prepare(
                "SELECT id, cwd FROM sessions " ++
                    "WHERE workspace_id IS NULL AND cwd IS NOT NULL AND cwd <> ''",
            );
            defer stmt.deinit();
            while (try stmt.step()) {
                const id = try toU64(stmt.columnInt(0));
                const cwd = try stmt.columnText(self.allocator, 1);
                errdefer self.allocator.free(cwd);
                try pending.append(self.allocator, .{ .id = id, .cwd = cwd });
            }
        }

        for (pending.items) |entry| {
            const workspace_id = try self.ensureWorkspaceLocked(entry.cwd, null);
            var stmt = try self.conn.prepare("UPDATE sessions SET workspace_id = ?2 WHERE id = ?1");
            defer stmt.deinit();
            try stmt.bindInt(1, try toI64(entry.id));
            try stmt.bindInt(2, try toI64(workspace_id));
            _ = try stmt.step();
        }
    }

    pub fn deinit(self: *Storage) void {
        self.allocator.free(self.archive_dir);
        self.conn.close();
    }

    /// 追加一个 turn 的记录：校验链、插入 entries、推进 head/next_seq。
    /// 整个批次在一个事务里，失败时数据库保持追加前的状态；调用方随后
    /// 用 `Agent.rollbackTo` 回滚内存记录。
    pub fn appendTurn(self: *Storage, agent_id: u64, records: []const Record) Error!void {
        if (records.len == 0) return;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.conn.exec("BEGIN IMMEDIATE");
        errdefer self.conn.exec("ROLLBACK") catch {};

        try self.ensureSession(agent_id);

        const head = (try tree.readHead(&self.conn, self.allocator, agent_id)) orelse return error.InvalidHistory;
        defer tree.freeHead(self.allocator, head);

        // 调用方必须在恢复时把 Agent.next_id 对齐到 nextIds().seq；这里只接受
        // 从 next_seq 开始的连续 id，任何跳号/重复都说明有第二个写者。
        var expected = head.next_seq;
        var parent = head.seq;

        for (records) |record| {
            if (record.id != expected) return error.HistoryConflict;
            if (record.parent_id != parent) return error.InvalidHistory;
            expected += 1;
            parent = record.id;
        }

        var insert = try self.conn.prepare(
            "INSERT INTO entries " ++
                "(session_id, seq, parent_seq, branch_id, epoch, turn_id, kind, payload, tool_call_id, created_at) " ++
                "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, unixepoch('subsec') * 1000)",
        );
        defer insert.deinit();

        for (records) |record| {
            const encoded = try codec.encodePart(self.allocator, record.part);
            defer self.allocator.free(encoded.payload);

            try insert.reset();
            try insert.bindInt(1, try toI64(agent_id));
            try insert.bindInt(2, try toI64(record.id));
            try insert.bindOptionalInt(3, if (record.parent_id) |p| try toI64(p) else null);
            try insert.bindText(4, head.branch);
            try insert.bindInt(5, try toI64(head.epoch));
            try insert.bindInt(6, try toI64(record.turn_id));
            try insert.bindText(7, encoded.kind);
            try insert.bindText(8, encoded.payload);
            try insert.bindOptionalText(9, encoded.tool_call_id);
            _ = try insert.step();
        }

        {
            // 同一批里的最后一条通常是 turn_end；只有它才更新 last_stop。
            // 测试会追加不完整批次，此时保留上一次的停止原因。
            const last_stop: ?[]const u8 = switch (records[records.len - 1].part) {
                .turn_end => |reason| switch (reason) {
                    .completed => "completed",
                    .cancelled => "cancelled",
                    .max_iters => "max_iters",
                    .failed => "failed",
                },
                else => null,
            };

            var update = try self.conn.prepare(
                "UPDATE sessions SET head_seq = ?2, next_seq = ?3, " ++
                    "updated_at = unixepoch('subsec') * 1000, " ++
                    "last_active_at = unixepoch('subsec') * 1000, " ++
                    "last_stop = COALESCE(?4, last_stop) " ++
                    "WHERE id = ?1",
            );
            defer update.deinit();
            try update.bindInt(1, try toI64(agent_id));
            try update.bindOptionalInt(2, if (parent) |p| try toI64(p) else null);
            try update.bindInt(3, try toI64(expected));
            try update.bindOptionalText(4, last_stop);
            _ = try update.step();
        }

        try self.conn.exec("COMMIT");
    }

    /// 从当前 head 回溯到根，按 seq 升序返回活动路径。
    pub fn loadHistory(self: *Storage, agent_id: u64, allocator: std.mem.Allocator) Error![]Record {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return tree.loadHistory(&self.conn, allocator, agent_id);
    }

    pub fn freeHistory(allocator: std.mem.Allocator, records: []const Record) void {
        for (records) |record| deinitPart(allocator, record.part);
        allocator.free(records);
    }

    /// 列出已保存工作目录的会话（包括刚新建尚未发首条消息的会话）；默认按最近活动倒序。
    /// 过滤条件走绑定参数，SQL 本身固定，不拼接用户输入。
    pub fn listSessions(self: *Storage, allocator: std.mem.Allocator, filter: SessionFilter) Error![]SessionSummary {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stmt = try self.conn.prepare(
            "SELECT s.id, s.cwd, s.title, s.archived_at IS NOT NULL, " ++
                "s.last_active_at, s.last_stop, s.workspace_id " ++
                "FROM sessions s " ++
                "WHERE s.cwd IS NOT NULL AND s.cwd <> '' " ++
                "AND (?1 IS NULL OR (s.archived_at IS NOT NULL) = ?1) " ++
                "AND (?2 IS NULL OR s.workspace_id = ?2) " ++
                "AND (?3 IS NULL OR s.cwd = ?3) " ++
                "ORDER BY COALESCE(s.last_active_at, s.updated_at) DESC, s.id DESC",
        );
        defer stmt.deinit();

        try stmt.bindOptionalInt(1, if (filter.archived) |flag| @as(i64, if (flag) 1 else 0) else null);
        try stmt.bindOptionalInt(2, if (filter.workspace_id) |id| try toI64(id) else null);
        try stmt.bindOptionalText(3, filter.cwd);

        var sessions: std.ArrayList(SessionSummary) = .empty;
        errdefer {
            for (sessions.items) |session| freeSession(allocator, session);
            sessions.deinit(allocator);
        }
        while (try stmt.step()) {
            const id = try toU64(stmt.columnInt(0));
            const cwd = try stmt.columnText(allocator, 1);
            errdefer allocator.free(cwd);
            const title = try stmt.columnOptionalText(allocator, 2);
            errdefer if (title) |value| allocator.free(value);
            const archived = stmt.columnInt(3) != 0;
            const last_active_at: ?i64 = if (stmt.columnIsNull(4)) null else stmt.columnInt(4);
            const last_stop = try stmt.columnOptionalText(allocator, 5);
            errdefer if (last_stop) |value| allocator.free(value);
            const workspace_id: ?u64 = if (stmt.columnIsNull(6)) null else try toU64(stmt.columnInt(6));

            try sessions.append(allocator, .{
                .id = id,
                .cwd = cwd,
                .title = title,
                .archived = archived,
                .last_active_at = last_active_at,
                .last_stop = last_stop,
                .workspace_id = workspace_id,
            });
        }
        return sessions.toOwnedSlice(allocator);
    }

    pub fn freeSessions(allocator: std.mem.Allocator, sessions: []const SessionSummary) void {
        for (sessions) |session| freeSession(allocator, session);
        allocator.free(sessions);
    }

    fn freeSession(allocator: std.mem.Allocator, session: SessionSummary) void {
        allocator.free(session.cwd);
        if (session.title) |title| allocator.free(title);
        if (session.last_stop) |stop| allocator.free(stop);
    }

    /// 改会话标题。空标题按“清除标题”处理，列表回落到 id/cwd 兜底。
    pub fn renameSession(self: *Storage, agent_id: u64, title: []const u8) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stmt = try self.conn.prepare(
            "UPDATE sessions SET title = ?2, updated_at = unixepoch('subsec') * 1000 WHERE id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        try stmt.bindOptionalText(2, if (title.len == 0) null else title);
        _ = try stmt.step();
        if (self.conn.changes() == 0) return error.SessionNotFound;
    }

    /// 用户切换查看某会话后，将终态（completed/failed/cancelled/max_iters）清除为 idle，
    /// 避免侧边栏持续保留已读的完成/报错高亮色。
    pub fn acknowledgeSession(self: *Storage, agent_id: u64) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stmt = try self.conn.prepare(
            "UPDATE sessions SET last_stop = NULL WHERE id = ?1 AND last_stop IS NOT NULL",
        );
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        _ = try stmt.step();
    }

    /// 归档/恢复会话。
    ///
    /// 归档是用户显式动作：把全部 entries 序列化成行分隔 JSON，zstd (level 3)
    /// 压缩写入冷文件 `<archive_dir>/<id>.jsonl.zst`，`session_archives` 仅存元数据与 sha256，
    /// 再删除 entries——历史不再占 SQLite 页面。
    /// 恢复时读取冷文件、校验 sha256 后解压并按原 seq/parent_seq/branch 写回。
    ///
    /// 幂等：已归档再归档 = no-op；v2 迁移来的归档行没有快照时，归档会补一次压缩。
    pub fn setArchived(self: *Storage, agent_id: u64, archived: bool) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const currently_archived = try self.archivedLocked(agent_id);
        if (archived) {
            if (currently_archived and try self.snapshotExistsLocked(agent_id)) return;
            try self.archiveLocked(agent_id);
        } else {
            if (!currently_archived) return;
            try self.unarchiveLocked(agent_id);
        }
    }

    fn archiveLocked(self: *Storage, agent_id: u64) Error!void {
        try self.conn.exec("BEGIN IMMEDIATE");
        errdefer self.conn.exec("ROLLBACK") catch {};

        // 行字符串借用 arena：压缩完成后才随 arena 释放。
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var entries: std.ArrayList(archive.Entry) = .empty;
        defer entries.deinit(a);
        {
            var read = try self.conn.prepare(
                "SELECT seq, parent_seq, branch_id, epoch, turn_id, kind, payload, tool_call_id, created_at " ++
                    "FROM entries WHERE session_id = ?1 ORDER BY seq ASC",
            );
            defer read.deinit();
            try read.bindInt(1, try toI64(agent_id));
            while (try read.step()) {
                try entries.append(a, .{
                    .seq = try toU64(read.columnInt(0)),
                    .parent_seq = if (read.columnIsNull(1)) null else try toU64(read.columnInt(1)),
                    .branch_id = try read.columnText(a, 2),
                    .epoch = try toU64(read.columnInt(3)),
                    .turn_id = try toU64(read.columnInt(4)),
                    .kind = try read.columnText(a, 5),
                    .payload = try read.columnText(a, 6),
                    .tool_call_id = try read.columnOptionalText(a, 7),
                    .created_at = read.columnInt(8),
                });
            }
        }

        const raw_json = archive.encode(a, entries.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DbExecFailed,
        };
        const checksum = archive.sha256Hex(raw_json);
        const compressed = archive.compress(self.allocator, raw_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DbExecFailed,
        };
        defer self.allocator.free(compressed);

        std.Io.Dir.cwd().createDirPath(self.io, self.archive_dir) catch return error.DbExecFailed;
        const file_name = std.fmt.allocPrint(a, "{d}.jsonl.zst", .{agent_id}) catch return error.OutOfMemory;
        const cold_path = std.fs.path.join(a, &.{ self.archive_dir, file_name }) catch return error.OutOfMemory;
        const tmp_path = std.fmt.allocPrint(a, "{s}.tmp", .{cold_path}) catch return error.OutOfMemory;

        {
            var cold_file = std.Io.Dir.cwd().createFile(self.io, tmp_path, .{
                .truncate = true,
                .permissions = secret_file_permissions,
            }) catch return error.DbExecFailed;
            var closed = false;
            errdefer if (!closed) cold_file.close(self.io);
            cold_file.writeStreamingAll(self.io, compressed) catch {
                cold_file.close(self.io);
                closed = true;
                std.Io.Dir.cwd().deleteFile(self.io, tmp_path) catch {};
                return error.DbExecFailed;
            };
            cold_file.close(self.io);
            closed = true;
        }
        std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), cold_path, self.io) catch {
            std.Io.Dir.cwd().deleteFile(self.io, tmp_path) catch {};
            return error.DbExecFailed;
        };
        errdefer std.Io.Dir.cwd().deleteFile(self.io, cold_path) catch {};

        {
            var insert = try self.conn.prepare(
                "INSERT INTO session_archives " ++
                    "(session_id, codec, entry_count, raw_bytes, archived_bytes, sha256, file_path, created_at) " ++
                    "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, unixepoch('subsec') * 1000) " ++
                    "ON CONFLICT(session_id) DO UPDATE SET codec = excluded.codec, " ++
                    "entry_count = excluded.entry_count, raw_bytes = excluded.raw_bytes, " ++
                    "archived_bytes = excluded.archived_bytes, sha256 = excluded.sha256, " ++
                    "file_path = excluded.file_path, created_at = excluded.created_at",
            );
            defer insert.deinit();
            try insert.bindInt(1, try toI64(agent_id));
            try insert.bindText(2, archive.codec);
            try insert.bindInt(3, @intCast(entries.items.len));
            try insert.bindInt(4, @intCast(raw_json.len));
            try insert.bindInt(5, @intCast(compressed.len));
            try insert.bindText(6, &checksum);
            try insert.bindText(7, cold_path);
            _ = try insert.step();
        }

        // entries 之间有自引用外键：同一事务里一次删全部，检查推迟到 COMMIT。
        try self.conn.exec("PRAGMA defer_foreign_keys = ON");
        {
            var del = try self.conn.prepare("DELETE FROM entries WHERE session_id = ?1");
            defer del.deinit();
            try del.bindInt(1, try toI64(agent_id));
            _ = try del.step();
        }

        try self.setArchivedFlagLocked(agent_id, true);
        try self.conn.exec("COMMIT");
    }

    fn unarchiveLocked(self: *Storage, agent_id: u64) Error!void {
        try self.conn.exec("BEGIN IMMEDIATE");
        errdefer self.conn.exec("ROLLBACK") catch {};

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var expected_count: usize = 0;
        var expected_sha256: ?[]const u8 = null;
        var cold_path: ?[]const u8 = null;
        {
            var read = try self.conn.prepare(
                "SELECT entry_count, sha256, file_path FROM session_archives WHERE session_id = ?1",
            );
            defer read.deinit();
            try read.bindInt(1, try toI64(agent_id));
            if (try read.step()) {
                expected_count = @intCast(read.columnInt(0));
                expected_sha256 = try read.columnText(a, 1);
                cold_path = try read.columnText(a, 2);
            }
        }

        if (cold_path) |path| {
            const compressed = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited64(archive.max_compressed_bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidHistory,
            };
            defer self.allocator.free(compressed);

            const raw = archive.decompress(self.allocator, compressed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidHistory,
            };
            defer self.allocator.free(raw);

            if (expected_sha256) |expected_sum| {
                const actual_sum = archive.sha256Hex(raw);
                if (!std.mem.eql(u8, &actual_sum, expected_sum)) return error.InvalidHistory;
            }

            const restored = archive.decode(a, raw) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidHistory,
            };
            if (restored.len != expected_count) return error.InvalidHistory;

            // 父行先写（seq 升序即拓扑序）；自引用外键检查推迟到 COMMIT。
            try self.conn.exec("PRAGMA defer_foreign_keys = ON");
            var insert = try self.conn.prepare(
                "INSERT INTO entries " ++
                    "(session_id, seq, parent_seq, branch_id, epoch, turn_id, kind, payload, tool_call_id, created_at) " ++
                    "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            );
            defer insert.deinit();
            for (restored) |entry| {
                try insert.reset();
                try insert.bindInt(1, try toI64(agent_id));
                try insert.bindInt(2, try toI64(entry.seq));
                try insert.bindOptionalInt(3, if (entry.parent_seq) |parent| try toI64(parent) else null);
                try insert.bindText(4, entry.branch_id);
                try insert.bindInt(5, try toI64(entry.epoch));
                try insert.bindInt(6, try toI64(entry.turn_id));
                try insert.bindText(7, entry.kind);
                try insert.bindText(8, entry.payload);
                try insert.bindOptionalText(9, entry.tool_call_id);
                try insert.bindInt(10, entry.created_at);
                _ = try insert.step();
            }
        }

        {
            var drop = try self.conn.prepare("DELETE FROM session_archives WHERE session_id = ?1");
            defer drop.deinit();
            try drop.bindInt(1, try toI64(agent_id));
            _ = try drop.step();
        }

        try self.setArchivedFlagLocked(agent_id, false);
        try self.conn.exec("COMMIT");

        if (cold_path) |path| {
            std.Io.Dir.cwd().deleteFile(self.io, path) catch |err|
                std.debug.print("storage: 删除归档冷文件失败 {s}: {s}\n", .{ path, @errorName(err) });
        }
    }

    /// V2 迁移来的归档会话没有快照，恢复时只清标记。
    fn setArchivedFlagLocked(self: *Storage, agent_id: u64, archived: bool) Error!void {
        var stmt = try self.conn.prepare(
            "UPDATE sessions SET " ++
                "archived_at = CASE WHEN ?2 THEN unixepoch('subsec') * 1000 ELSE NULL END, " ++
                "updated_at = unixepoch('subsec') * 1000 WHERE id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        try stmt.bindInt(2, if (archived) 1 else 0);
        _ = try stmt.step();
        if (self.conn.changes() == 0) return error.SessionNotFound;
    }

    fn archivedLocked(self: *Storage, agent_id: u64) Error!bool {
        var stmt = try self.conn.prepare("SELECT archived_at IS NOT NULL FROM sessions WHERE id = ?1");
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        if (!try stmt.step()) return error.SessionNotFound;
        return stmt.columnInt(0) != 0;
    }

    fn snapshotExistsLocked(self: *Storage, agent_id: u64) Error!bool {
        var stmt = try self.conn.prepare("SELECT EXISTS(SELECT 1 FROM session_archives WHERE session_id = ?1)");
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        if (!try stmt.step()) return false;
        return stmt.columnInt(0) != 0;
    }

    /// 会话是否已归档。没有这一行时返回 SessionNotFound。
    pub fn sessionArchived(self: *Storage, agent_id: u64) Error!bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.archivedLocked(agent_id);
    }

    /// 删除已归档会话（含 entries/history_markers，由外键级联）。
    /// 未归档时拒绝：删除是不可逆动作，必须先显式归档。
    pub fn deleteSession(self: *Storage, agent_id: u64) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        {
            var check = try self.conn.prepare("SELECT archived_at IS NOT NULL FROM sessions WHERE id = ?1");
            defer check.deinit();
            try check.bindInt(1, try toI64(agent_id));
            if (!try check.step()) return error.SessionNotFound;
            if (check.columnInt(0) == 0) return error.SessionNotArchived;
        }
        var cold_path: ?[]u8 = null;
        defer if (cold_path) |path| self.allocator.free(path);
        {
            var read = try self.conn.prepare("SELECT file_path FROM session_archives WHERE session_id = ?1");
            defer read.deinit();
            try read.bindInt(1, try toI64(agent_id));
            if (try read.step()) cold_path = try read.columnText(self.allocator, 0);
        }

        {
            var stmt = try self.conn.prepare("DELETE FROM sessions WHERE id = ?1");
            defer stmt.deinit();
            try stmt.bindInt(1, try toI64(agent_id));
            _ = try stmt.step();
        }

        if (cold_path) |path| {
            std.Io.Dir.cwd().deleteFile(self.io, path) catch |err|
                std.debug.print("storage: 删除会话冷文件失败 {s}: {s}\n", .{ path, @errorName(err) });
        }
    }

    /// 按规范化路径创建/复用工作区，返回它的 id。并发写入由互斥锁串行化。
    pub fn ensureWorkspace(self: *Storage, path: []const u8, title: ?[]const u8) Error!WorkspaceInfo {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const id = try self.ensureWorkspaceLocked(path, title);
        return self.workspaceByIdLocked(id);
    }

    pub fn listWorkspaces(self: *Storage, allocator: std.mem.Allocator) Error![]WorkspaceInfo {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stmt = try self.conn.prepare(
            "SELECT id, path, title FROM workspaces ORDER BY updated_at DESC, id DESC",
        );
        defer stmt.deinit();

        var workspaces: std.ArrayList(WorkspaceInfo) = .empty;
        errdefer {
            for (workspaces.items) |workspace| {
                allocator.free(workspace.path);
                allocator.free(workspace.title);
            }
            workspaces.deinit(allocator);
        }
        while (try stmt.step()) {
            const id = try toU64(stmt.columnInt(0));
            const path = try stmt.columnText(allocator, 1);
            errdefer allocator.free(path);
            const title = try stmt.columnText(allocator, 2);
            errdefer allocator.free(title);
            try workspaces.append(allocator, .{ .id = id, .path = path, .title = title });
        }
        return workspaces.toOwnedSlice(allocator);
    }

    pub fn freeWorkspaces(allocator: std.mem.Allocator, workspaces: []const WorkspaceInfo) void {
        for (workspaces) |workspace| {
            allocator.free(workspace.path);
            allocator.free(workspace.title);
        }
        allocator.free(workspaces);
    }

    fn workspaceByIdLocked(self: *Storage, id: u64) Error!WorkspaceInfo {
        var stmt = try self.conn.prepare("SELECT path, title FROM workspaces WHERE id = ?1");
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(id));
        if (!try stmt.step()) return error.SessionNotFound;
        const path = try stmt.columnText(self.allocator, 0);
        errdefer self.allocator.free(path);
        const title = try stmt.columnText(self.allocator, 1);
        errdefer self.allocator.free(title);
        return .{ .id = id, .path = path, .title = title };
    }

    /// 插入或复用工作区。调用方必须已持有互斥锁。
    /// 路径用 `std.fs.path.resolve` 做词法规范化（不读盘），因此同一路径的不同
    /// 拼写（`..`、重复分隔符）会落到同一行；符号链接不解析。
    fn ensureWorkspaceLocked(self: *Storage, path: []const u8, title: ?[]const u8) Error!u64 {
        const canonical = try std.fs.path.resolve(self.allocator, &.{path});
        defer self.allocator.free(canonical);

        const resolved_title = title orelse blk: {
            const base = std.fs.path.basename(canonical);
            break :blk if (base.len == 0) canonical else base;
        };

        {
            var insert = try self.conn.prepare(
                "INSERT INTO workspaces (path, title, created_at, updated_at) " ++
                    "VALUES (?1, ?2, unixepoch('subsec') * 1000, unixepoch('subsec') * 1000) " ++
                    "ON CONFLICT(path) DO NOTHING",
            );
            defer insert.deinit();
            try insert.bindText(1, canonical);
            try insert.bindText(2, resolved_title);
            _ = try insert.step();
        }

        var select = try self.conn.prepare("SELECT id FROM workspaces WHERE path = ?1");
        defer select.deinit();
        try select.bindText(1, canonical);
        if (!try select.step()) return error.DbExecFailed;
        return toU64(select.columnInt(0));
    }

    /// 写入/替换会话 cwd；没有 entries 的会话也可以先有行，session/new 用。
    /// 同时按规范化 cwd 归属工作区：同一目录的会话落在同一个 workspace。
    pub fn saveCwd(self: *Storage, agent_id: u64, cwd: []const u8) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const workspace_id = try self.ensureWorkspaceLocked(cwd, null);

        var stmt = try self.conn.prepare(
            "INSERT INTO sessions (id, cwd, workspace_id, created_at, updated_at) " ++
                "VALUES (?1, ?2, ?3, unixepoch('subsec') * 1000, unixepoch('subsec') * 1000) " ++
                "ON CONFLICT(id) DO UPDATE SET cwd = excluded.cwd, " ++
                "workspace_id = excluded.workspace_id, updated_at = excluded.updated_at",
        );
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        try stmt.bindText(2, cwd);
        try stmt.bindInt(3, try toI64(workspace_id));
        _ = try stmt.step();
    }

    /// 该 agent 是否已有落盘条目。空 session 行不算历史：新会话可以复用 id。
    pub fn hasHistory(self: *Storage, agent_id: u64) Error!bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stmt = try self.conn.prepare("SELECT EXISTS(SELECT 1 FROM entries WHERE session_id = ?1)");
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        if (!try stmt.step()) return false;
        return stmt.columnInt(0) != 0;
    }

    /// 恢复 Agent 时用：整个 session 的下一个 seq/turn，而不是当前路径的 max+1。
    pub fn nextIds(self: *Storage, agent_id: u64) Error!NextIds {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return tree.nextIds(&self.conn, agent_id);
    }

    /// 把 head 退到 `cutoff_seq`（必须是当前路径上的条目），epoch+1 并写审计
    /// marker。旧条目全部保留；之后的追加从 cutoff 长出新的分支。
    pub fn rewind(self: *Storage, agent_id: u64, cutoff_seq: u64, boundary: []const u8) Error!u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.conn.exec("BEGIN IMMEDIATE");
        errdefer self.conn.exec("ROLLBACK") catch {};

        const head = (try tree.readHead(&self.conn, self.allocator, agent_id)) orelse return error.InvalidHistory;
        defer tree.freeHead(self.allocator, head);
        const head_seq = head.seq orelse return error.InvalidHistory;
        if (!try tree.isOnPath(&self.conn, agent_id, head_seq, cutoff_seq)) return error.InvalidHistory;

        const new_epoch = head.epoch + 1;
        {
            var stmt = try self.conn.prepare(
                "UPDATE sessions SET head_epoch = ?2, head_seq = ?3, updated_at = unixepoch('subsec') * 1000 WHERE id = ?1",
            );
            defer stmt.deinit();
            try stmt.bindInt(1, try toI64(agent_id));
            try stmt.bindInt(2, try toI64(new_epoch));
            try stmt.bindInt(3, try toI64(cutoff_seq));
            _ = try stmt.step();
        }
        {
            var stmt = try self.conn.prepare(
                "INSERT INTO history_markers " ++
                    "(session_id, branch_id, from_epoch, to_epoch, cutoff_seq, boundary, occurred_at) " ++
                    "VALUES (?1, ?2, ?3, ?4, ?5, ?6, unixepoch('subsec') * 1000)",
            );
            defer stmt.deinit();
            try stmt.bindInt(1, try toI64(agent_id));
            try stmt.bindText(2, head.branch);
            try stmt.bindInt(3, try toI64(head.epoch));
            try stmt.bindInt(4, try toI64(new_epoch));
            try stmt.bindInt(5, try toI64(cutoff_seq));
            try stmt.bindText(6, boundary);
            _ = try stmt.step();
        }

        try self.conn.exec("COMMIT");
        return new_epoch;
    }

    fn ensureSession(self: *Storage, agent_id: u64) Error!void {
        var stmt = try self.conn.prepare(
            "INSERT INTO sessions (id, cwd, created_at, updated_at, head_branch, head_epoch, head_seq, next_seq) " ++
                "VALUES (?1, NULL, unixepoch('subsec') * 1000, unixepoch('subsec') * 1000, 'main', 1, NULL, 1) " ++
                "ON CONFLICT(id) DO NOTHING",
        );
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        _ = try stmt.step();
    }
};

/// SQLite INTEGER 是有符号 64 位；u64 id 越界视为损坏数据。
/// 不用裸 @intCast：越界会 panic；这里显式检查后再转换。
fn toI64(value: u64) Storage.Error!i64 {
    if (value > std.math.maxInt(i64)) return error.InvalidHistory;
    return @intCast(value);
}

fn toU64(value: i64) Storage.Error!u64 {
    if (value < 0) return error.InvalidHistory;
    return @intCast(value);
}

// ---- 测试 ----

fn testStorage(tmp: *std.testing.TmpDir) !Storage {
    const path = try std.fs.path.resolve(std.testing.allocator, &.{ std.testing.TmpDir.parent_dir_path, tmp.sub_path[0..], "sessions.db" });
    defer std.testing.allocator.free(path);
    return Storage.open(std.testing.allocator, std.testing.io, path);
}

test "appendTurn/loadHistory：reasoning 往返" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .reasoning = "think" } },
        .{ .id = 3, .parent_id = 2, .turn_id = 1, .part = .{ .assistant = "hello" } },
        .{ .id = 4, .parent_id = 3, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(1, &records);

    const loaded = try storage.loadHistory(1, std.testing.allocator);
    defer Storage.freeHistory(std.testing.allocator, loaded);

    try std.testing.expectEqual(@as(usize, 4), loaded.len);
    try std.testing.expectEqualStrings("think", loaded[1].part.reasoning);
    try std.testing.expectEqualStrings("hello", loaded[2].part.assistant);
}

test "appendTurn/loadHistory：summary 记录往返" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .summary = .{ .until = 1, .text = "old" } } },
        .{ .id = 3, .parent_id = 2, .turn_id = 1, .part = .{ .input = "next" } },
    };
    try storage.appendTurn(1, &records);

    const loaded = try storage.loadHistory(1, std.testing.allocator);
    defer Storage.freeHistory(std.testing.allocator, loaded);

    try std.testing.expectEqual(@as(usize, 3), loaded.len);
    try std.testing.expectEqual(@as(u64, 1), loaded[1].part.summary.until);
    try std.testing.expectEqualStrings("old", loaded[1].part.summary.text);
}

test "appendTurn：重复追加同一批记录返回 HistoryConflict" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(4, &records);
    try std.testing.expectError(error.HistoryConflict, storage.appendTurn(4, &records));
}

test "appendTurn：parent 链断裂返回 InvalidHistory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 99, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try std.testing.expectError(error.InvalidHistory, storage.appendTurn(1, &records));
}

test "hasHistory：只有 entries 才算历史" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    try std.testing.expect(!try storage.hasHistory(1));
    try storage.saveCwd(1, "/tmp/empty");
    try std.testing.expect(!try storage.hasHistory(1));

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(1, &records);

    try std.testing.expect(try storage.hasHistory(1));
    try std.testing.expect(!try storage.hasHistory(2));
}

test "listSessions：按最近活动倒序返回已设置 cwd 的会话（含新建空会话）" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(3, &records);
    try storage.saveCwd(3, "/tmp/three");
    try storage.appendTurn(1, &records);
    try storage.saveCwd(1, "/tmp/one");
    try storage.saveCwd(9, "/tmp/ghost");
    // 时间戳显式固定，避免同一毫秒内排序不确定。
    try storage.conn.exec("UPDATE sessions SET last_active_at = 1000, updated_at = 1000 WHERE id = 1");
    try storage.conn.exec("UPDATE sessions SET last_active_at = 2000, updated_at = 2000 WHERE id = 3");
    try storage.conn.exec("UPDATE sessions SET updated_at = 500 WHERE id = 9");

    const sessions = try storage.listSessions(std.testing.allocator, .{});
    defer Storage.freeSessions(std.testing.allocator, sessions);

    try std.testing.expectEqual(@as(usize, 3), sessions.len);
    try std.testing.expectEqual(@as(u64, 3), sessions[0].id);
    try std.testing.expectEqualStrings("/tmp/three", sessions[0].cwd);
    try std.testing.expectEqual(@as(u64, 1), sessions[1].id);
    try std.testing.expectEqualStrings("/tmp/one", sessions[1].cwd);
    try std.testing.expectEqual(@as(u64, 9), sessions[2].id);
    try std.testing.expectEqualStrings("/tmp/ghost", sessions[2].cwd);
}

test "listSessions：archived 与 workspace 过滤" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(1, &records);
    try storage.saveCwd(1, "/tmp/alpha");
    try storage.appendTurn(2, &records);
    try storage.saveCwd(2, "/tmp/beta");

    try storage.setArchived(2, true);

    const active = try storage.listSessions(std.testing.allocator, .{ .archived = false });
    defer Storage.freeSessions(std.testing.allocator, active);
    try std.testing.expectEqual(@as(usize, 1), active.len);
    try std.testing.expectEqual(@as(u64, 1), active[0].id);
    try std.testing.expect(active[0].title == null);
    try std.testing.expect(active[0].workspace_id != null);

    const archived = try storage.listSessions(std.testing.allocator, .{ .archived = true });
    defer Storage.freeSessions(std.testing.allocator, archived);
    try std.testing.expectEqual(@as(usize, 1), archived.len);
    try std.testing.expectEqual(@as(u64, 2), archived[0].id);
    try std.testing.expect(archived[0].archived);

    const workspace_id = archived[0].workspace_id.?;
    const in_workspace = try storage.listSessions(std.testing.allocator, .{ .workspace_id = workspace_id });
    defer Storage.freeSessions(std.testing.allocator, in_workspace);
    try std.testing.expectEqual(@as(usize, 1), in_workspace.len);
    try std.testing.expectEqual(@as(u64, 2), in_workspace[0].id);
}

test "listSessions：saveCwd 覆盖旧值并切换工作区" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(1, &records);
    try storage.saveCwd(1, "/old");
    try storage.saveCwd(1, "/new");

    const sessions = try storage.listSessions(std.testing.allocator, .{});
    defer Storage.freeSessions(std.testing.allocator, sessions);
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expectEqualStrings("/new", sessions[0].cwd);
}

test "listSessions：空目录返回空切片" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const sessions = try storage.listSessions(std.testing.allocator, .{});
    defer Storage.freeSessions(std.testing.allocator, sessions);
    try std.testing.expectEqual(@as(usize, 0), sessions.len);
}

test "数据库重开后历史仍在" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.resolve(std.testing.allocator, &.{ std.testing.TmpDir.parent_dir_path, tmp.sub_path[0..], "sessions.db" });
    defer std.testing.allocator.free(path);

    {
        var storage = try Storage.open(std.testing.allocator, std.testing.io, path);
        defer storage.deinit();
        const records = [_]Record{
            .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "persisted" } },
            .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .turn_end = .completed } },
        };
        try storage.appendTurn(1, &records);
    }

    {
        var storage = try Storage.open(std.testing.allocator, std.testing.io, path);
        defer storage.deinit();
        const loaded = try storage.loadHistory(1, std.testing.allocator);
        defer Storage.freeHistory(std.testing.allocator, loaded);
        try std.testing.expectEqual(@as(usize, 2), loaded.len);
        try std.testing.expectEqualStrings("persisted", loaded[0].part.input);
    }
}

test "rewind：head 退回旧节点，新分支从该节点生长，旧分支仍在库里" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const first = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "a" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .assistant = "b" } },
        .{ .id = 3, .parent_id = 2, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(1, &first);

    const second = [_]Record{
        .{ .id = 4, .parent_id = 3, .turn_id = 2, .part = .{ .input = "old branch" } },
        .{ .id = 5, .parent_id = 4, .turn_id = 2, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(1, &second);

    const new_epoch = try storage.rewind(1, 3, "rewind");
    try std.testing.expectEqual(@as(u64, 2), new_epoch);

    const branch = [_]Record{
        .{ .id = 6, .parent_id = 3, .turn_id = 3, .part = .{ .input = "new branch" } },
        .{ .id = 7, .parent_id = 6, .turn_id = 3, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(1, &branch);

    const loaded = try storage.loadHistory(1, std.testing.allocator);
    defer Storage.freeHistory(std.testing.allocator, loaded);
    try std.testing.expectEqual(@as(usize, 5), loaded.len);
    try std.testing.expectEqualStrings("a", loaded[0].part.input);
    try std.testing.expectEqualStrings("new branch", loaded[3].part.input);
    try std.testing.expectEqual(@as(u64, 6), loaded[3].id);

    const ids = try storage.nextIds(1);
    try std.testing.expectEqual(@as(u64, 8), ids.seq);
    try std.testing.expectEqual(@as(u64, 4), ids.turn);

    var marker_count: i64 = 0;
    var stmt = try storage.conn.prepare("SELECT COUNT(*) FROM history_markers WHERE session_id = 1");
    defer stmt.deinit();
    if (try stmt.step()) marker_count = stmt.columnInt(0);
    try std.testing.expectEqual(@as(i64, 1), marker_count);
}

test "rewind：cutoff 不在当前路径上返回 InvalidHistory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const first = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "a" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(1, &first);
    const old_branch = [_]Record{
        .{ .id = 3, .parent_id = 2, .turn_id = 2, .part = .{ .input = "old" } },
    };
    try storage.appendTurn(1, &old_branch);
    _ = try storage.rewind(1, 2, "rewind");

    try std.testing.expectError(error.InvalidHistory, storage.rewind(1, 3, "rewind"));
}

test "loadHistory：损坏 payload 返回 InvalidHistory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(1, &records);
    try storage.conn.exec("UPDATE entries SET payload = 'not json' WHERE session_id = 1 AND seq = 1");

    try std.testing.expectError(error.InvalidHistory, storage.loadHistory(1, std.testing.allocator));
}

test "setArchived：zstd 冷文件压缩 entries，unarchive 校验 sha256 并原样恢复" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    // 长 payload 才能证明压缩真的发生，而不是只删了行。
    var long: [4096]u8 = undefined;
    @memset(&long, 'x');

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "问题" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .assistant = long[0..] } },
        .{ .id = 3, .parent_id = 2, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(1, &records);
    try storage.saveCwd(1, "/tmp/archive-roundtrip");

    try storage.setArchived(1, true);
    try std.testing.expect(try storage.sessionArchived(1));
    try std.testing.expect(!try storage.hasHistory(1));

    var cold_path: []u8 = &.{};
    defer if (cold_path.len > 0) std.testing.allocator.free(cold_path);
    {
        var stmt = try storage.conn.prepare(
            "SELECT codec, entry_count, raw_bytes, archived_bytes, file_path FROM session_archives WHERE session_id = 1",
        );
        defer stmt.deinit();
        try std.testing.expect(try stmt.step());
        const codec_name = try stmt.columnText(std.testing.allocator, 0);
        defer std.testing.allocator.free(codec_name);
        try std.testing.expectEqualStrings("zstd", codec_name);
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt(1));
        try std.testing.expect(stmt.columnInt(2) > @as(i64, long.len));
        try std.testing.expect(stmt.columnInt(3) < @as(i64, long.len));
        cold_path = try stmt.columnText(std.testing.allocator, 4);
        try std.testing.expect(std.mem.endsWith(u8, cold_path, "1.jsonl.zst"));
        _ = try std.Io.Dir.cwd().statFile(std.testing.io, cold_path, .{});
    }

    // 幂等：归档后再次归档不重写快照。
    try storage.setArchived(1, true);

    try storage.setArchived(1, false);
    try std.testing.expect(!try storage.sessionArchived(1));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, cold_path, .{}));
    {
        var stmt = try storage.conn.prepare("SELECT COUNT(*) FROM session_archives WHERE session_id = 1");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step());
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt(0));
    }

    const loaded = try storage.loadHistory(1, std.testing.allocator);
    defer Storage.freeHistory(std.testing.allocator, loaded);
    try std.testing.expectEqual(@as(usize, 3), loaded.len);
    try std.testing.expectEqualStrings("问题", loaded[0].part.input);
    try std.testing.expectEqualSlices(u8, &long, loaded[1].part.assistant);
}

test "setArchived：冷文件损坏或被篡改时 unarchive 返回 InvalidHistory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(1, &records);
    try storage.saveCwd(1, "/tmp/archive-corrupt");
    try storage.setArchived(1, true);

    var stmt = try storage.conn.prepare("SELECT file_path FROM session_archives WHERE session_id = 1");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step());
    const cold_path = try stmt.columnText(std.testing.allocator, 0);
    defer std.testing.allocator.free(cold_path);

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = cold_path, .data = "corrupted-zst" });
    try std.testing.expectError(error.InvalidHistory, storage.setArchived(1, false));
}

test "setArchived：删除已归档会话时冷文件与元数据一起消失" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(1, &records);
    try storage.saveCwd(1, "/tmp/archive-delete");
    try storage.setArchived(1, true);

    var cold_path: []u8 = &.{};
    defer if (cold_path.len > 0) std.testing.allocator.free(cold_path);
    {
        var stmt = try storage.conn.prepare("SELECT file_path FROM session_archives WHERE session_id = 1");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step());
        cold_path = try stmt.columnText(std.testing.allocator, 0);
    }

    try storage.deleteSession(1);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, cold_path, .{}));

    {
        var stmt = try storage.conn.prepare("SELECT COUNT(*) FROM session_archives");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step());
        try std.testing.expectEqual(@as(i64, 0), stmt.columnInt(0));
    }
}

test "loadHistory：head 指向不存在的条目返回 InvalidHistory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const records = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(1, &records);
    try storage.conn.exec("UPDATE sessions SET head_seq = 99 WHERE id = 1");

    try std.testing.expectError(error.InvalidHistory, storage.loadHistory(1, std.testing.allocator));
}
