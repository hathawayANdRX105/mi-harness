//! 每个 Agent 一份 JSONL 快照：临时文件 + fsync + rename 原子提交。
//! 约定：同一 agent 同一时刻只有一个写者；.lock 只串行化 append，
//! 不覆盖「读取历史 -> 调用模型 -> 追加」这段长事务。

const std = @import("std");
const builtin = @import("builtin");
const Agent = @import("../agent.zig");

/// 历史可能含敏感 prompt/工具输出，新文件用 0600。
const secret_file_permissions: std.Io.Dir.Permissions = if (builtin.os.tag == .windows) .default_file else @fromBackingInt(@intCast(0o600));

/// `listSessions` 的一个会话条目。cwd 是 `saveCwd` 落盘的值，调用方负责释放。
pub const SessionInfo = struct {
    id: u64,
    cwd: ?[]u8,
};

/// `agent-{id}.meta.json` 的内容。只存 cwd 一项；要加字段时走 optional + 默认值。
const CwdMeta = struct { cwd: []const u8 };

/// meta 文件大小上限：cwd 是绝对路径，几 KB 绰绰有余，挡住被塞爆的坏文件。
const cwd_meta_max_bytes = 64 * 1024;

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

    /// 列出存储目录里所有有落盘历史的会话（按 id 升序），附各自的 cwd。
    /// 只认 `agent-<纯数字>.jsonl`；`.tmp`/`.lock` 与名字不合的文件一律跳过：
    /// 列表是给 UI 展示用的，个别坏文件不该把整个列表打死。
    /// cwd 来自 `saveCwd` 写的 meta 文件，没写过就是 null（老会话/CLI 会话）。
    /// 只能在主线程调用：`Dir.iterate` 用目录 fd 上的游标，并发遍历会互相干扰；
    /// 且要求 `dir` 以 `.iterate = true` 打开，否则 getdents 直接报错。
    pub fn listSessions(self: *Storage, allocator: std.mem.Allocator) Error![]SessionInfo {
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(allocator);
        var cwds: std.AutoHashMapUnmanaged(u64, []u8) = .empty;
        errdefer {
            var it = cwds.valueIterator();
            while (it.next()) |cwd| allocator.free(cwd.*);
            cwds.deinit(allocator);
        }

        var it = self.dir.iterate();
        while (true) {
            const entry = (it.next(self.io) catch return error.ReadFailed) orelse break;
            if (entry.kind != .file) continue;
            if (parseAgentFilename(entry.name, ".jsonl")) |id| {
                ids.append(allocator, id) catch return error.OutOfMemory;
            } else if (parseAgentFilename(entry.name, ".meta.json")) |id| {
                const cwd = self.readCwdMeta(entry.name, allocator) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // meta 坏了/读不了：会话还在，只是列不出来 cwd，别拖垮整个列表。
                    else => null,
                };
                if (cwd) |owned| cwds.put(allocator, id, owned) catch {
                    allocator.free(owned);
                    return error.OutOfMemory;
                };
            }
        }

        std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));
        var sessions: std.ArrayList(SessionInfo) = .empty;
        errdefer sessions.deinit(allocator);
        for (ids.items) |id| {
            const cwd = if (cwds.fetchRemove(id)) |kv| kv.value else null; // 所有权移交给 SessionInfo
            sessions.append(allocator, .{ .id = id, .cwd = cwd }) catch {
                if (cwd) |c| allocator.free(c);
                return error.OutOfMemory;
            };
        }
        // 有 meta 没有历史文件的：不是会话，释放残留。
        var rest = cwds.valueIterator();
        while (rest.next()) |cwd| allocator.free(cwd.*);
        cwds.deinit(allocator);
        return sessions.toOwnedSlice(allocator);
    }

    /// 释放 `listSessions` 返回的内存。
    pub fn freeSessions(allocator: std.mem.Allocator, sessions: []const SessionInfo) void {
        for (sessions) |session| if (session.cwd) |cwd| allocator.free(cwd);
        allocator.free(sessions);
    }

    /// 把会话的 cwd 落盘成 `agent-{id}.meta.json`。给 session/list 用：
    /// ACP 的 SessionInfo 要求 cwd，而历史文件本身不记 cwd。
    /// 调用方（setCwd）只在主线程跑，单写者，不需要 .lock；tmp+rename 保证
    /// 读到的一定是完整内容。
    pub fn saveCwd(self: *Storage, agent_id: u64, cwd: []const u8) Error!void {
        const meta = CwdMeta{ .cwd = cwd };
        const encoded = std.json.Stringify.valueAlloc(self.allocator, meta, .{}) catch return error.OutOfMemory;
        defer self.allocator.free(encoded);

        const filename = std.fmt.allocPrint(self.allocator, "agent-{d}.meta.json", .{agent_id}) catch return error.OutOfMemory;
        defer self.allocator.free(filename);
        const temp_name = std.fmt.allocPrint(self.allocator, "agent-{d}.meta.json.tmp", .{agent_id}) catch return error.OutOfMemory;
        defer self.allocator.free(temp_name);

        {
            var temp = self.dir.createFile(self.io, temp_name, .{ .truncate = true }) catch return error.WriteFailed;
            errdefer self.dir.deleteFile(self.io, temp_name) catch {};
            defer temp.close(self.io);
            temp.writeStreamingAll(self.io, encoded) catch return error.WriteFailed;
        }
        self.dir.rename(temp_name, self.dir, filename, self.io) catch {
            self.dir.deleteFile(self.io, temp_name) catch {};
            return error.WriteFailed;
        };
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

    /// 读 meta 文件里的 cwd；返回值由调用方释放。文件缺失或内容损坏返回错误。
    fn readCwdMeta(self: *Storage, name: []const u8, allocator: std.mem.Allocator) ![]u8 {
        const bytes = try self.dir.readFileAlloc(self.io, name, allocator, .limited(cwd_meta_max_bytes));
        defer allocator.free(bytes);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const meta = try std.json.parseFromSliceLeaky(CwdMeta, arena.allocator(), bytes, .{ .ignore_unknown_fields = true });
        return allocator.dupe(u8, meta.cwd);
    }
};

fn parseRecord(allocator: std.mem.Allocator, line: []const u8) std.json.ParseError(std.json.Scanner)!Agent.Record {
    return std.json.parseFromSliceLeaky(Agent.Record, allocator, line, .{ .ignore_unknown_fields = true });
}

/// `agent-{d}{suffix}` → agent id；其他名字（含 `.tmp`/`.lock` 与非数字编号）返回 null。
/// 只接受纯十进制、无前导零（与 `{d}` 写出的规范名一致）：`parseInt` 会放行
/// `+10`/`1_1`/`007`，外来文件名会被误并进已有会话，列表出现重复 id。
fn parseAgentFilename(name: []const u8, suffix: []const u8) ?u64 {
    const prefix = "agent-";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    if (name.len < prefix.len + suffix.len + 1) return null;
    const digits = name[prefix.len .. name.len - suffix.len];
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    if (digits.len > 1 and digits[0] == '0') return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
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

test "appendTurn/loadHistory：summary 记录往返" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    const records = [_]Agent.Record{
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

test "listSessions：只认 agent-{d}.jsonl，升序返回，cwd 来自 meta" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-3.jsonl", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-1.jsonl", .data = "" });
    try storage.saveCwd(1, "/tmp/work");
    // 这些都不能算会话：临时文件、锁文件、名字不合、编号非法（前导零/带符号/目录）。
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-2.jsonl.tmp", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-2.lock", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-x.jsonl", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other.jsonl", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-007.jsonl", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-+7.jsonl", .data = "" });
    try tmp.dir.createDir(std.testing.io, "agent-4.jsonl", .default_dir);
    // meta 没有对应历史文件：不算会话。
    try storage.saveCwd(9, "/tmp/ghost");

    const sessions = try storage.listSessions(std.testing.allocator);
    defer Storage.freeSessions(std.testing.allocator, sessions);

    try std.testing.expectEqual(@as(usize, 2), sessions.len);
    try std.testing.expectEqual(@as(u64, 1), sessions[0].id);
    try std.testing.expectEqualStrings("/tmp/work", sessions[0].cwd.?);
    try std.testing.expectEqual(@as(u64, 3), sessions[1].id);
    try std.testing.expectEqual(@as(?[]u8, null), sessions[1].cwd);
}

test "listSessions：meta 损坏按无 cwd 处理，不拖垮列表" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-5.jsonl", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-5.meta.json", .data = "not json" });

    const sessions = try storage.listSessions(std.testing.allocator);
    defer Storage.freeSessions(std.testing.allocator, sessions);

    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expectEqual(@as(u64, 5), sessions[0].id);
    try std.testing.expectEqual(@as(?[]u8, null), sessions[0].cwd);
}

test "listSessions：saveCwd 覆盖旧值，原子替换" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent-1.jsonl", .data = "" });
    try storage.saveCwd(1, "/old");
    try storage.saveCwd(1, "/new");

    const sessions = try storage.listSessions(std.testing.allocator);
    defer Storage.freeSessions(std.testing.allocator, sessions);

    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expectEqualStrings("/new", sessions[0].cwd.?);
}

test "listSessions：空目录返回空切片" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var storage = Storage{ .io = std.testing.io, .allocator = std.testing.allocator, .dir = tmp.dir };

    const sessions = try storage.listSessions(std.testing.allocator);
    defer Storage.freeSessions(std.testing.allocator, sessions);

    try std.testing.expectEqual(@as(usize, 0), sessions.len);
}
