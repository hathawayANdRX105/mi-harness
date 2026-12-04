//! SQLite C API 的最小封装：连接、单语句执行、预编译语句与列读取。
//!
//! Zig 0.17 移除了 @cImport；`sqlite_c.zig` 是
//! `zig translate-c /usr/include/sqlite3.h` 的产物（从 worktree/kymido 复用）。
//! 链接使用系统 libsqlite3（`linkSystemLibrary("sqlite3")`）。
//!
//! 线程模型：一个 `Conn` 不是线程安全的；调用方（Storage）用互斥锁串行化。

const std = @import("std");
const c = @import("sqlite_c.zig");

pub const Error = error{ DbOpenFailed, DbPrepareFailed, DbExecFailed, DbBusy };

fn mapStepError(rc: c_int) Error {
    return switch (rc) {
        c.SQLITE_BUSY, c.SQLITE_LOCKED => error.DbBusy,
        else => error.DbExecFailed,
    };
}

/// 一个 SQLite 连接。`open` 之后由 `close` 释放；中间的所有语句都借用它。
pub const Conn = struct {
    handle: *c.sqlite3,

    pub fn open(path: []const u8) Error!Conn {
        const cpath = std.heap.page_allocator.allocSentinel(u8, path.len, 0) catch return error.DbOpenFailed;
        defer std.heap.page_allocator.free(cpath);
        @memcpy(cpath, path);

        var handle: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_URI;
        if (c.sqlite3_open_v2(cpath.ptr, &handle, flags, null) != c.SQLITE_OK) {
            if (handle) |h| _ = c.sqlite3_close_v2(h);
            return error.DbOpenFailed;
        }
        const h = handle.?;
        _ = c.sqlite3_busy_timeout(h, 5_000);

        // WAL：读者不阻塞写者；FULL：每次提交 fsync，保持崩溃一致性。
        // foreign_keys 按连接生效，必须显式打开。
        const pragmas =
            \\PRAGMA journal_mode=WAL;
            \\PRAGMA synchronous=FULL;
            \\PRAGMA foreign_keys=ON;
            \\PRAGMA busy_timeout=5000;
        ;
        if (c.sqlite3_exec(h, pragmas.ptr, null, null, null) != c.SQLITE_OK) {
            _ = c.sqlite3_close_v2(h);
            return error.DbOpenFailed;
        }
        return .{ .handle = h };
    }

    pub fn close(self: *Conn) void {
        _ = c.sqlite3_close_v2(self.handle);
        self.handle = undefined;
    }

    pub fn errmsg(self: *Conn) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }

    /// 执行不带绑定参数的 SQL；允许一次包含多条语句（DDL / 事务控制）。
    pub fn exec(self: *Conn, sql: []const u8) Error!void {
        const csql = std.heap.page_allocator.allocSentinel(u8, sql.len, 0) catch return error.DbExecFailed;
        defer std.heap.page_allocator.free(csql);
        @memcpy(csql, sql);

        const rc = c.sqlite3_exec(self.handle, csql.ptr, null, null, null);
        if (rc != c.SQLITE_OK) {
            std.debug.print("sqlite exec failed: {s}\n", .{self.errmsg()});
            return mapStepError(rc);
        }
    }

    pub fn prepare(self: *Conn, sql: []const u8) Error!Stmt {
        const csql = std.heap.page_allocator.allocSentinel(u8, sql.len, 0) catch return error.DbPrepareFailed;
        defer std.heap.page_allocator.free(csql);
        @memcpy(csql, sql);

        var handle: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.handle, csql.ptr, @intCast(csql.len), &handle, null) != c.SQLITE_OK) {
            std.debug.print("sqlite prepare failed: {s}\nsql: {s}\n", .{ self.errmsg(), sql });
            return error.DbPrepareFailed;
        }
        return .{ .handle = handle orelse return error.DbPrepareFailed };
    }

    pub fn userVersion(self: *Conn) Error!i64 {
        var stmt = try self.prepare("PRAGMA user_version");
        defer stmt.deinit();
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    /// 上一条 INSERT/UPDATE/DELETE 实际影响的行数。
    /// 用来区分“没有这一行”和“写成功但值相同”的场景。
    pub fn changes(self: *Conn) usize {
        const count = c.sqlite3_changes(self.handle);
        return if (count <= 0) 0 else @intCast(count);
    }

    pub fn setUserVersion(self: *Conn, version: i64) Error!void {
        var buffer: [64]u8 = undefined;
        const sql = std.fmt.bufPrint(&buffer, "PRAGMA user_version = {d}", .{version}) catch return error.DbExecFailed;
        try self.exec(sql);
    }
};

/// 一条预编译语句。所有 bind/column 索引从 0 开始（调用方用列号），
/// bind 参数从 1 开始（SQLite 约定），由 storage 层传 1-based 索引。
pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn deinit(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
    }

    pub fn bindNull(self: *Stmt, index: c_int) Error!void {
        if (c.sqlite3_bind_null(self.handle, index) != c.SQLITE_OK) return error.DbExecFailed;
    }

    pub fn bindInt(self: *Stmt, index: c_int, value: i64) Error!void {
        if (c.sqlite3_bind_int64(self.handle, index, value) != c.SQLITE_OK) return error.DbExecFailed;
    }

    pub fn bindOptionalInt(self: *Stmt, index: c_int, value: ?i64) Error!void {
        if (value) |v| return self.bindInt(index, v);
        return self.bindNull(index);
    }

    pub fn bindText(self: *Stmt, index: c_int, value: []const u8) Error!void {
        if (c.sqlite3_bind_text(self.handle, index, value.ptr, @intCast(value.len), c.SQLITE_TRANSIENT) != c.SQLITE_OK)
            return error.DbExecFailed;
    }

    pub fn bindOptionalText(self: *Stmt, index: c_int, value: ?[]const u8) Error!void {
        if (value) |v| return self.bindText(index, v);
        return self.bindNull(index);
    }

    /// 绑定 BLOB 参数；SQLite 会复制（SQLITE_TRANSIENT），调用方可以释放原切片。
    pub fn bindBlob(self: *Stmt, index: c_int, value: []const u8) Error!void {
        if (c.sqlite3_bind_blob(self.handle, index, value.ptr, @intCast(value.len), c.SQLITE_TRANSIENT) != c.SQLITE_OK)
            return error.DbExecFailed;
    }

    /// 复用同一条 INSERT：清掉上一轮的执行状态；绑定参数会全部重设。
    pub fn reset(self: *Stmt) Error!void {
        if (c.sqlite3_reset(self.handle) != c.SQLITE_OK) return error.DbExecFailed;
    }

    /// 返回 true 表示有一行，false 表示 SQLITE_DONE。
    pub fn step(self: *Stmt) Error!bool {
        const rc = c.sqlite3_step(self.handle);
        return switch (rc) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => mapStepError(rc),
        };
    }

    pub fn columnIsNull(self: *Stmt, index: c_int) bool {
        return c.sqlite3_column_type(self.handle, index) == c.SQLITE_NULL;
    }

    pub fn columnInt(self: *Stmt, index: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, index);
    }

    pub fn columnText(self: *Stmt, allocator: std.mem.Allocator, index: c_int) (Error || std.mem.Allocator.Error)![]u8 {
        if (self.columnIsNull(index)) return error.DbExecFailed;
        const ptr = c.sqlite3_column_text(self.handle, index);
        const len: usize = @intCast(c.sqlite3_column_bytes(self.handle, index));
        return allocator.dupe(u8, ptr[0..len]);
    }

    pub fn columnOptionalText(self: *Stmt, allocator: std.mem.Allocator, index: c_int) (Error || std.mem.Allocator.Error)!?[]u8 {
        if (self.columnIsNull(index)) return null;
        return try self.columnText(allocator, index);
    }

    /// 读取 BLOB 列；调用方负责释放。
    pub fn columnBlob(self: *Stmt, allocator: std.mem.Allocator, index: c_int) (Error || std.mem.Allocator.Error)![]u8 {
        if (self.columnIsNull(index)) return error.DbExecFailed;
        const ptr = c.sqlite3_column_blob(self.handle, index);
        const len: usize = @intCast(c.sqlite3_column_bytes(self.handle, index));
        return allocator.dupe(u8, @as([*]const u8, @ptrCast(ptr))[0..len]);
    }
};

// ---- 测试 ----

test "Conn：打开、建表、查询往返" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.resolve(std.testing.allocator, &.{ std.testing.TmpDir.parent_dir_path, tmp.sub_path[0..], "test.db" });
    defer std.testing.allocator.free(path);

    var conn = try Conn.open(path);
    defer conn.close();

    try conn.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL)");

    var insert = try conn.prepare("INSERT INTO t (id, name) VALUES (?1, ?2)");
    defer insert.deinit();
    try insert.bindInt(1, 7);
    try insert.bindText(2, "hello");
    try std.testing.expect(!try insert.step());

    var select = try conn.prepare("SELECT id, name FROM t WHERE id = ?1");
    defer select.deinit();
    try select.bindInt(1, 7);
    try std.testing.expect(try select.step());
    try std.testing.expectEqual(@as(i64, 7), select.columnInt(0));
    const name = try select.columnText(std.testing.allocator, 1);
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("hello", name);
    try std.testing.expect(!try select.step());
}
