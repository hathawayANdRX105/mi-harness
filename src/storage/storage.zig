//! 每个 Agent 一份 JSONL 快照：临时文件 + fsync + rename 原子提交。
//! 约定：同一 agent 同一时刻只有一个写者；.lock 只串行化 append，
//! 不覆盖「读取历史 -> 调用模型 -> 追加」这段长事务。

const std = @import("std");
const builtin = @import("builtin");
const Agent = @import("../agent.zig");

/// 历史可能含敏感 prompt/工具输出，新文件用 0600。
const secret_file_permissions: std.Io.Dir.Permissions = if (builtin.os.tag == .windows) .default_file else @fromBackingInt(@intCast(0o600));

pub const Storage = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,

    pub const Error = std.mem.Allocator.Error || error{ OpenFailed, ReadFailed, WriteFailed, LockFailed, InvalidHistory, HistoryConflict };

    pub fn appendTurn(self: *Storage, agent_id: u64, records: []const Agent.Record) Error!void {
        const filename = try std.fmt.allocPrint(self.allocator, "agent-{d}.jsonl", .{agent_id});
        defer self.allocator.free(filename);
        const temp_name = try std.fmt.allocPrint(self.allocator, "agent-{d}.jsonl.tmp", .{agent_id});
        defer self.allocator.free(temp_name);
        const lock_name = try std.fmt.allocPrint(self.allocator, "agent-{d}.lock", .{agent_id});
        defer self.allocator.free(lock_name);

        var lock_file = self.dir.createFile(self.io, lock_name, .{ .truncate = false, .permissions = secret_file_permissions }) catch return error.OpenFailed;
        defer lock_file.close(self.io);
        lock_file.lock(self.io, .exclusive) catch return error.LockFailed;
        defer lock_file.unlock(self.io);

        const previous = self.dir.readFileAlloc(self.io, filename, self.allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => &.{},
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ReadFailed,
        };
        defer if (previous.len != 0) self.allocator.free(previous);
        if (previous.len != 0 and previous[previous.len - 1] != '\n') return error.InvalidHistory;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var last_id: u64 = 0;
        var previous_lines = std.mem.splitScalar(u8, previous, '\n');
        while (previous_lines.next()) |line| {
            if (line.len == 0) continue;
            const record = parseRecord(arena.allocator(), line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidHistory,
            };
            try validateRecord(&last_id, record);
        }
        for (records) |record| {
            // 新记录与已落盘历史冲突：不是文件损坏，而是另一个写者已经追加过。
            if (record.id <= last_id) return error.HistoryConflict;
            try validateRecord(&last_id, record);
        }

        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(self.allocator);
        encoded.appendSlice(self.allocator, previous) catch return error.OutOfMemory;
        for (records) |record| {
            const line = std.json.Stringify.valueAlloc(self.allocator, record, .{}) catch return error.OutOfMemory;
            defer self.allocator.free(line);
            encoded.appendSlice(self.allocator, line) catch return error.OutOfMemory;
            encoded.append(self.allocator, '\n') catch return error.OutOfMemory;
        }

        {
            var temp = self.dir.createFile(self.io, temp_name, .{ .permissions = secret_file_permissions }) catch return error.WriteFailed;
            errdefer self.dir.deleteFile(self.io, temp_name) catch {};
            defer temp.close(self.io);
            temp.writeStreamingAll(self.io, encoded.items) catch return error.WriteFailed;
            temp.sync(self.io) catch return error.WriteFailed;
        }
        self.dir.rename(temp_name, self.dir, filename, self.io) catch {
            self.dir.deleteFile(self.io, temp_name) catch {};
            return error.WriteFailed;
        };
    }

    pub fn loadHistory(self: *Storage, agent_id: u64, allocator: std.mem.Allocator) Error![]Agent.Record {
        const filename = try std.fmt.allocPrint(self.allocator, "agent-{d}.jsonl", .{agent_id});
        defer self.allocator.free(filename);
        const bytes = self.dir.readFileAlloc(self.io, filename, self.allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return try allocator.alloc(Agent.Record, 0),
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ReadFailed,
        };
        defer self.allocator.free(bytes);
        if (bytes.len != 0 and bytes[bytes.len - 1] != '\n') return error.InvalidHistory;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var records: std.ArrayList(Agent.Record) = .empty;
        errdefer {
            for (records.items) |record| Agent.deinitPart(allocator, record.part);
            records.deinit(allocator);
        }
        var last_id: u64 = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const parsed = parseRecord(arena.allocator(), line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidHistory,
            };
            try validateRecord(&last_id, parsed);
            const owned = Agent.clonePart(allocator, parsed.part) catch return error.OutOfMemory;
            errdefer Agent.deinitPart(allocator, owned);
            try records.append(allocator, .{ .id = parsed.id, .parent_id = parsed.parent_id, .turn_id = parsed.turn_id, .part = owned });
        }
        return records.toOwnedSlice(allocator);
    }

    pub fn freeHistory(allocator: std.mem.Allocator, records: []const Agent.Record) void {
        for (records) |record| Agent.deinitPart(allocator, record.part);
        allocator.free(records);
    }

    /// 该 agent 是否已有落盘历史。用来给新会话挑一个没被占用的 id，
    /// 否则新会话的 turn_id 会和旧历史撞上（appendTurn 返回 HistoryConflict）。
    pub fn hasHistory(self: *Storage, agent_id: u64) Error!bool {
        const filename = try std.fmt.allocPrint(self.allocator, "agent-{d}.jsonl", .{agent_id});
        defer self.allocator.free(filename);
        const file = self.dir.openFile(self.io, filename, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return error.OpenFailed,
        };
        file.close(self.io);
        return true;
    }
};

fn parseRecord(allocator: std.mem.Allocator, line: []const u8) std.json.ParseError(std.json.Scanner)!Agent.Record {
    return std.json.parseFromSliceLeaky(Agent.Record, allocator, line, .{ .ignore_unknown_fields = true });
}

fn validateRecord(last_id: *u64, record: Agent.Record) error{InvalidHistory}!void {
    if (record.id <= last_id.*) return error.InvalidHistory;
    const expected_parent: ?u64 = if (last_id.* == 0) null else last_id.*;

    if (record.parent_id != expected_parent) return error.InvalidHistory;
    last_id.* = record.id;
}

// ---- 测试 ----

test "appendTurn/loadHistory：reasoning 往返" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    const records = [_]Agent.Record{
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

test "appendTurn：重复追加同一批记录返回 HistoryConflict" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    const records = [_]Agent.Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
        .{ .id = 2, .parent_id = 1, .turn_id = 1, .part = .{ .turn_end = .completed } },
    };
    try storage.appendTurn(4, &records);
    try std.testing.expectError(error.HistoryConflict, storage.appendTurn(4, &records));
}

test "loadHistory：损坏 JSONL 返回 InvalidHistory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-2.jsonl", .data = "not json\n" });
    try std.testing.expectError(error.InvalidHistory, storage.loadHistory(2, std.testing.allocator));
}

test "loadHistory：重复 id 返回 InvalidHistory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    const line = "{\"id\":1,\"parent_id\":null,\"turn_id\":1,\"part\":{\"input\":\"a\"}}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-3.jsonl", .data = line ++ line });
    try std.testing.expectError(error.InvalidHistory, storage.loadHistory(3, std.testing.allocator));
}

test "hasHistory：只有落盘过才为 true" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    try std.testing.expect(!try storage.hasHistory(1));

    const records = [_]Agent.Record{
        .{ .id = 1, .parent_id = null, .turn_id = 1, .part = .{ .input = "hi" } },
    };
    try storage.appendTurn(1, &records);

    try std.testing.expect(try storage.hasHistory(1));
    try std.testing.expect(!try storage.hasHistory(2));
}
