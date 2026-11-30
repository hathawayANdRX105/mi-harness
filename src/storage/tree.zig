//! 会话树查询：head、活动路径、祖先判断与全局 next id。
//!
//! 这里只做“读图”和分配；事务、schema、session 元数据、rewind 的写操作
//! 都在 `storage.zig`。调用方负责在同一个锁/事务边界内使用这些函数。

const std = @import("std");
const Record = @import("../runtime/agent.zig").Record;
const deinitPart = @import("../runtime/agent.zig").deinitPart;
const codec = @import("codec.zig");
const sqlite = @import("sqlite.zig");

pub const Error = std.mem.Allocator.Error || sqlite.Error || error{InvalidHistory};

/// 当前活动 head。`branch` 由调用方释放。
pub const Head = struct {
    branch: []u8,
    epoch: u64,
    seq: ?u64,
    next_seq: u64,
};

pub const NextIds = struct {
    seq: u64,
    turn: u64,
};

pub fn freeHead(allocator: std.mem.Allocator, head: Head) void {
    allocator.free(head.branch);
}

/// 没有 session 行时返回 null；空会话返回 seq=null。
pub fn readHead(conn: *sqlite.Conn, allocator: std.mem.Allocator, session_id: u64) Error!?Head {
    var stmt = try conn.prepare("SELECT head_branch, head_epoch, head_seq, next_seq FROM sessions WHERE id = ?1");
    defer stmt.deinit();
    try stmt.bindInt(1, try toI64(session_id));
    if (!try stmt.step()) return null;

    const branch = try stmt.columnText(allocator, 0);
    errdefer allocator.free(branch);
    const epoch = try toU64(stmt.columnInt(1));
    const seq: ?u64 = if (stmt.columnIsNull(2)) null else try toU64(stmt.columnInt(2));
    const next_seq = try toU64(stmt.columnInt(3));
    return .{ .branch = branch, .epoch = epoch, .seq = seq, .next_seq = next_seq };
}

/// 从当前 head 回溯到根，按 seq 升序返回活动路径。
pub fn loadHistory(conn: *sqlite.Conn, allocator: std.mem.Allocator, session_id: u64) Error![]Record {
    const head = try readHead(conn, allocator, session_id);
    if (head == null) return allocator.alloc(Record, 0);
    defer freeHead(allocator, head.?);
    const head_seq = head.?.seq orelse return allocator.alloc(Record, 0);

    var records: std.ArrayList(Record) = .empty;
    errdefer {
        for (records.items) |record| deinitPart(allocator, record.part);
        records.deinit(allocator);
    }

    var stmt = try conn.prepare(
        "WITH RECURSIVE path(seq, parent_seq, turn_id, kind, payload, tool_call_id) AS (" ++
            " SELECT seq, parent_seq, turn_id, kind, payload, tool_call_id" ++
            " FROM entries WHERE session_id = ?1 AND seq = ?2" ++
            " UNION ALL" ++
            " SELECT e.seq, e.parent_seq, e.turn_id, e.kind, e.payload, e.tool_call_id" ++
            " FROM entries e JOIN path p ON e.session_id = ?1 AND e.seq = p.parent_seq" ++
            ") SELECT seq, parent_seq, turn_id, kind, payload, tool_call_id FROM path ORDER BY seq ASC",
    );
    defer stmt.deinit();
    try stmt.bindInt(1, try toI64(session_id));
    try stmt.bindInt(2, try toI64(head_seq));

    while (try stmt.step()) {
        const seq = try toU64(stmt.columnInt(0));
        const parent: ?u64 = if (stmt.columnIsNull(1)) null else try toU64(stmt.columnInt(1));
        const turn = try toU64(stmt.columnInt(2));
        const kind = try stmt.columnText(allocator, 3);
        defer allocator.free(kind);
        const payload = try stmt.columnText(allocator, 4);
        defer allocator.free(payload);
        const call_id = try stmt.columnOptionalText(allocator, 5);
        defer if (call_id) |id| allocator.free(id);

        const part = codec.decodePart(allocator, kind, payload, call_id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidHistory,
        };
        errdefer deinitPart(allocator, part);
        try records.append(allocator, .{ .id = seq, .parent_id = parent, .turn_id = turn, .part = part });
    }

    // 路径必须完整：根没有 parent，最后一条是 head，且每条 parent 指向前一条。
    if (records.items.len == 0 or
        records.items[0].parent_id != null or
        records.items[records.items.len - 1].id != head_seq)
    {
        return error.InvalidHistory;
    }
    for (records.items[1..], 1..) |record, i| {
        if (record.parent_id != records.items[i - 1].id) return error.InvalidHistory;
    }
    return records.toOwnedSlice(allocator);
}

/// `cutoff_seq` 是否在当前 head 到根的路径上。
pub fn isOnPath(conn: *sqlite.Conn, session_id: u64, head_seq: u64, cutoff_seq: u64) Error!bool {
    var stmt = try conn.prepare(
        "WITH RECURSIVE path(seq, parent_seq) AS (" ++
            " SELECT seq, parent_seq FROM entries WHERE session_id = ?1 AND seq = ?2" ++
            " UNION ALL" ++
            " SELECT e.seq, e.parent_seq FROM entries e" ++
            " JOIN path p ON e.session_id = ?1 AND e.seq = p.parent_seq" ++
            ") SELECT 1 FROM path WHERE seq = ?3 LIMIT 1",
    );
    defer stmt.deinit();
    try stmt.bindInt(1, try toI64(session_id));
    try stmt.bindInt(2, try toI64(head_seq));
    try stmt.bindInt(3, try toI64(cutoff_seq));
    return try stmt.step();
}

/// 整个 session 的下一个 seq/turn，而不是当前路径的 max+1。
pub fn nextIds(conn: *sqlite.Conn, session_id: u64) Error!NextIds {
    var next_seq: u64 = 1;
    {
        var stmt = try conn.prepare("SELECT next_seq FROM sessions WHERE id = ?1");
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(session_id));
        if (try stmt.step()) next_seq = try toU64(stmt.columnInt(0));
    }

    var max_seq: u64 = 0;
    var max_turn: u64 = 0;
    {
        var stmt = try conn.prepare(
            "SELECT COALESCE(MAX(seq), 0), COALESCE(MAX(turn_id), 0) FROM entries WHERE session_id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindInt(1, try toI64(session_id));
        if (try stmt.step()) {
            max_seq = try toU64(stmt.columnInt(0));
            max_turn = try toU64(stmt.columnInt(1));
        }
    }

    return .{ .seq = @max(next_seq, max_seq + 1), .turn = max_turn + 1 };
}

/// SQLite INTEGER 是有符号 64 位；u64 id 越界视为损坏数据。
/// 不用裸 @intCast：越界会 panic；这里显式检查后再转换。
fn toI64(value: u64) Error!i64 {
    if (value > std.math.maxInt(i64)) return error.InvalidHistory;
    return @intCast(value);
}

fn toU64(value: i64) Error!u64 {
    if (value < 0) return error.InvalidHistory;
    return @intCast(value);
}
