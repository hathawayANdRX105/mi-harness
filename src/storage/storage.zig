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

/// 历史可能含敏感 prompt/工具输出；数据库文件先以 0600 创建。
const secret_file_permissions: std.Io.Dir.Permissions = if (builtin.os.tag == .windows) .default_file else @fromBackingInt(@intCast(0o600));

const schema_version: i64 = 1;

/// v1 直接建完整表；未来加列/表必须在同一次改动里递增 schema_version 并实现
/// 旧版本迁移分支；当前 open() 拒绝任何非 1 版本（不会静默升级）。
const schema_sql =
    \\CREATE TABLE IF NOT EXISTS sessions (
    \\    id          INTEGER PRIMARY KEY,
    \\    cwd         TEXT,
    \\    created_at  INTEGER NOT NULL,
    \\    updated_at  INTEGER NOT NULL,
    \\    head_branch TEXT NOT NULL DEFAULT 'main',
    \\    head_epoch  INTEGER NOT NULL DEFAULT 1,
    \\    head_seq    INTEGER,
    \\    next_seq    INTEGER NOT NULL DEFAULT 1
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
;

/// `listSessions` 的一个会话条目。cwd 由调用方释放。
pub const SessionInfo = struct {
    id: u64,
    cwd: []u8,
};

/// 恢复 Agent 时需要的下一个 seq / turn id；定义在 tree.zig。
pub const NextIds = tree.NextIds;

pub const Storage = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    conn: sqlite.Conn,
    mutex: std.Io.Mutex = .init,

    pub const Error = std.mem.Allocator.Error || sqlite.Error || error{
        InvalidHistory,
        HistoryConflict,
        DbSchemaMismatch,
    };

    /// 打开（不存在则创建）数据库并确保 schema 是当前版本。
    /// 文件先以 0600 创建；SQLite 创建 WAL/SHM 时会沿用主文件权限。
    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) Error!Storage {
        var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = secret_file_permissions }) catch null;
        if (file) |*f| f.close(io);

        var conn = try sqlite.Conn.open(path);
        errdefer conn.close();

        const version = try conn.userVersion();
        if (version == 0) {
            try conn.exec(schema_sql);
            try conn.setUserVersion(schema_version);
        } else if (version != schema_version) {
            return error.DbSchemaMismatch;
        }
        return .{ .allocator = allocator, .io = io, .conn = conn };
    }

    pub fn deinit(self: *Storage) void {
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
            var update = try self.conn.prepare(
                "UPDATE sessions SET head_seq = ?2, next_seq = ?3, updated_at = unixepoch('subsec') * 1000 WHERE id = ?1",
            );
            defer update.deinit();
            try update.bindInt(1, try toI64(agent_id));
            try update.bindOptionalInt(2, if (parent) |p| try toI64(p) else null);
            try update.bindInt(3, try toI64(expected));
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

    /// 有 entries 且有 cwd 的会话；按 id 升序。空会话（只 session/new 过）
    /// 和没有 cwd 的 CLI 会话不列出，与旧的 session/list 行为一致。
    pub fn listSessions(self: *Storage, allocator: std.mem.Allocator) Error![]SessionInfo {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stmt = try self.conn.prepare(
            "SELECT s.id, s.cwd FROM sessions s " ++
                "WHERE s.cwd IS NOT NULL AND s.cwd <> '' " ++
                "AND EXISTS (SELECT 1 FROM entries e WHERE e.session_id = s.id) " ++
                "ORDER BY s.id ASC",
        );
        defer stmt.deinit();

        var sessions: std.ArrayList(SessionInfo) = .empty;
        errdefer {
            for (sessions.items) |session| allocator.free(session.cwd);
            sessions.deinit(allocator);
        }
        while (try stmt.step()) {
            const id = try toU64(stmt.columnInt(0));
            const cwd = try stmt.columnText(allocator, 1);
            errdefer allocator.free(cwd);
            try sessions.append(allocator, .{ .id = id, .cwd = cwd });
        }
        return sessions.toOwnedSlice(allocator);
    }

    pub fn freeSessions(allocator: std.mem.Allocator, sessions: []const SessionInfo) void {
        for (sessions) |session| allocator.free(session.cwd);
        allocator.free(sessions);
    }

    /// 写入/替换会话 cwd；没有 entries 的会话也可以先有行，session/new 用。
    pub fn saveCwd(self: *Storage, agent_id: u64, cwd: []const u8) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var stmt = try self.conn.prepare(
            "INSERT INTO sessions (id, cwd, created_at, updated_at) " ++
                "VALUES (?1, ?2, unixepoch('subsec') * 1000, unixepoch('subsec') * 1000) " ++
                "ON CONFLICT(id) DO UPDATE SET cwd = excluded.cwd, updated_at = excluded.updated_at",
        );
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(agent_id));
        try stmt.bindText(2, cwd);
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

test "listSessions：升序返回有 entries 且有 cwd 的会话" {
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

    const sessions = try storage.listSessions(std.testing.allocator);
    defer Storage.freeSessions(std.testing.allocator, sessions);

    try std.testing.expectEqual(@as(usize, 2), sessions.len);
    try std.testing.expectEqual(@as(u64, 1), sessions[0].id);
    try std.testing.expectEqualStrings("/tmp/one", sessions[0].cwd);
    try std.testing.expectEqual(@as(u64, 3), sessions[1].id);
    try std.testing.expectEqualStrings("/tmp/three", sessions[1].cwd);
}

test "listSessions：saveCwd 覆盖旧值" {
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

    const sessions = try storage.listSessions(std.testing.allocator);
    defer Storage.freeSessions(std.testing.allocator, sessions);
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expectEqualStrings("/new", sessions[0].cwd);
}

test "listSessions：空目录返回空切片" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(&tmp);
    defer storage.deinit();

    const sessions = try storage.listSessions(std.testing.allocator);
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
