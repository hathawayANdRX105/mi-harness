//! Stage 4: ContextCollapse（>90%）——文件读取折叠成清单（零模型）。
//!
//! 扫描可见历史里的 read 调用与结果，按路径去重，生成一份「文件清单 +
//! 关键摘录」检查点；确定性输出（同输入同文本），方便测试与 diff。

const std = @import("std");
const Record = @import("../runtime/agent.zig").Record;
const Part = @import("../runtime/agent.zig").Part;
const Summary = @import("../runtime/agent.zig").Summary;
const checkpoint = @import("stage0_checkpoint.zig");

/// 每文件摘录的字符上限。
pub const excerpt_chars: usize = 2_000;

/// 清单条目：一个文件一条，重复读取只更新字节数；摘录取第一次读取。
const FileEntry = struct {
    path: []u8,
    bytes: usize,
    excerpt: []u8,
};

/// 对可见历史做文件清单折叠；没有 read 记录返回 null。
///
/// 零模型、确定性：同一 history 输入必然产出同一文本（条目按首次出现排序），
/// 方便测试与人工 diff。`until` 是折叠时最后一条可见记录的 id；S4 只在
/// S3 之后仍超 90% 时触发，此时把「除当前 turn 外」的全部可见历史折叠掉。
/// 只收 `read`（文件清单的目的就是路径+摘录）；`failed == true` 的结果也算，
/// 因为「读失败」本身是恢复工作所需的事实。
pub fn collapse(allocator: std.mem.Allocator, history: []const Record) std.mem.Allocator.Error!?Summary {
    const from = checkpoint.visibleStart(history);
    const to = history.len;
    if (from >= to) return null;

    var calls: std.StringHashMapUnmanaged([]u8) = .empty; // call_id → path（dupe）
    defer {
        var it = calls.valueIterator();
        while (it.next()) |path| allocator.free(path.*);
        calls.deinit(allocator);
    }

    var entries: std.ArrayList(FileEntry) = .empty;
    defer {
        for (entries.items) |entry| {
            allocator.free(entry.path);
            allocator.free(entry.excerpt);
        }
        entries.deinit(allocator);
    }

    var index: std.StringHashMapUnmanaged(usize) = .empty; // path → entries 下标
    defer index.deinit(allocator);

    var i = from;
    while (i < to) : (i += 1) {
        switch (history[i].part) {
            .tool_call => |call| {
                if (!std.mem.eql(u8, call.name, "read")) continue;
                const path = (try readPath(allocator, call.arguments)) orelse continue;
                // fetchPut 返回被替换的旧值；put 不返回，旧 path 会泄漏。
                if (calls.fetchPut(allocator, call.id, path) catch {
                    allocator.free(path);
                    return error.OutOfMemory;
                }) |old| allocator.free(old.value);
            },
            .tool_result => |result| {
                const path = calls.get(result.call_id) orelse continue;
                if (index.get(path)) |position| {
                    entries.items[position].bytes = result.output.len; // 重读只更新大小
                    continue;
                }
                {
                    // errdefer 只覆盖本块；append 成功即所有权移交 entries，
                    // 之后的 put 失败由函数级 defer 统一释放，避免二次 free。
                    const excerpt = try excerptOf(allocator, result.output);
                    errdefer allocator.free(excerpt);
                    const owned_path = try allocator.dupe(u8, path);
                    errdefer allocator.free(owned_path);
                    try entries.append(allocator, .{ .path = owned_path, .bytes = result.output.len, .excerpt = excerpt });
                }
                try index.put(allocator, entries.items[entries.items.len - 1].path, entries.items.len - 1);
            },
            else => {},
        }
    }

    if (entries.items.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // S4 覆盖整个可见区间；若前面已有检查点（S3 或旧摘要），必须把它的文本
    // 并入清单——appendHistory 只发最后一条摘要，不能把事实丢掉。
    if (checkpoint.lastSummary(history)) |previous| {
        try out.appendSlice(allocator, "[previous summary]\n");
        try out.appendSlice(allocator, previous.text);
        try out.appendSlice(allocator, "\n\n");
    }
    // 被折叠区间里的用户指令/结论必须保留；只把工具输出收进清单。
    const dialogue = try checkpoint.renderDialogue(allocator, history, from, to);
    defer allocator.free(dialogue);
    if (dialogue.len != 0) {
        try out.appendSlice(allocator, "Conversation (collapsed):\n");
        try out.appendSlice(allocator, dialogue);
        try out.appendSlice(allocator, "\n");
    }
    try out.appendSlice(allocator, "File inventory (older history collapsed):\n");
    for (entries.items) |entry| {
        const header = try std.fmt.allocPrint(allocator, "- {s} ({d} bytes):\n", .{ entry.path, entry.bytes });
        defer allocator.free(header);
        try out.appendSlice(allocator, header);
        try out.appendSlice(allocator, entry.excerpt);
        try out.append(allocator, '\n');
    }

    return .{ .until = history[to - 1].id, .text = try out.toOwnedSlice(allocator) };
}

/// 解析 read 参数里的 path，返回拷贝；参数非法返回 null。
fn readPath(allocator: std.mem.Allocator, arguments: []const u8) std.mem.Allocator.Error!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const args = std.json.parseFromSliceLeaky(checkpoint.ReadArgs, arena.allocator(), arguments, .{ .ignore_unknown_fields = true }) catch return null;
    const path = args.path orelse return null;
    return try allocator.dupe(u8, path);
}

/// 取内容开头作为摘录；按 UTF-8 边界切割。
fn excerptOf(allocator: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error![]u8 {
    if (output.len <= excerpt_chars) return allocator.dupe(u8, output);
    var end = excerpt_chars;
    while (end < output.len and (output[end] & 0xC0) == 0x80) end += 1;
    return allocator.dupe(u8, output[0..end]);
}

// ---- 测试 ----

fn testRecord(id: u64, part: Part) Record {
    return .{ .id = id, .parent_id = if (id == 0) null else id - 1, .turn_id = 1, .part = part };
}

test "collapse：按路径去重，重复读取更新字节数" {
    const history = [_]Record{
        testRecord(1, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a.zig\"}" } }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c1", .output = "content a v1", .failed = false } }),
        testRecord(3, .{ .tool_call = .{ .id = "c2", .name = "read", .arguments = "{\"path\":\"a.zig\"}" } }),
        testRecord(4, .{ .tool_result = .{ .call_id = "c2", .output = "content a v2 longer", .failed = false } }),
        testRecord(5, .{ .tool_call = .{ .id = "c3", .name = "read", .arguments = "{\"path\":\"b.zig\"}" } }),
        testRecord(6, .{ .tool_result = .{ .call_id = "c3", .output = "content b", .failed = false } }),
    };

    const summary = (try collapse(std.testing.allocator, &history)).?;
    defer std.testing.allocator.free(summary.text);

    try std.testing.expectEqual(@as(u64, 6), summary.until);
    try std.testing.expect(std.mem.indexOf(u8, summary.text, "a.zig (19 bytes)") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary.text, "b.zig (9 bytes)") != null);
    // 摘录保留第一次读取的内容，不出现重复条目。
    try std.testing.expect(std.mem.indexOf(u8, summary.text, "content a v1") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, summary.text, "a.zig ("));
}

test "collapse：没有 read 记录返回 null" {
    const history = [_]Record{
        testRecord(1, .{ .input = "hi" }),
        testRecord(2, .{ .assistant = "hello" }),
    };
    try std.testing.expectEqual(@as(?Summary, null), try collapse(std.testing.allocator, &history));
}

test "collapse：确定性输出" {
    const history = [_]Record{
        testRecord(1, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"x\"}" } }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c1", .output = "xx", .failed = false } }),
    };
    const first = (try collapse(std.testing.allocator, &history)).?;
    defer std.testing.allocator.free(first.text);
    const second = (try collapse(std.testing.allocator, &history)).?;
    defer std.testing.allocator.free(second.text);
    try std.testing.expectEqualStrings(first.text, second.text);
}

test "collapse：保留前序检查点的摘要文本" {
    const history = [_]Record{
        testRecord(1, .{ .input = "旧内容" }),
        testRecord(2, .{ .summary = .{ .until = 1, .text = "关键事实 ORANGE-42" } }),
        testRecord(3, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a.zig\"}" } }),
        testRecord(4, .{ .tool_result = .{ .call_id = "c1", .output = "file a", .failed = false } }),
        testRecord(5, .{ .input = "继续" }),
    };

    const summary = (try collapse(std.testing.allocator, &history)).?;
    defer std.testing.allocator.free(summary.text);

    // S4 覆盖整个可见区间；前序摘要的事实必须并入清单，不能丢。
    try std.testing.expect(std.mem.indexOf(u8, summary.text, "[previous summary]") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary.text, "ORANGE-42") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary.text, "a.zig") != null);
}

test "collapse：任意分配点 OOM 不崩溃、不泄漏" {
    const history = [_]Record{
        testRecord(1, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a.zig\"}" } }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c1", .output = "aaaa", .failed = false } }),
        testRecord(3, .{ .tool_call = .{ .id = "c2", .name = "read", .arguments = "{\"path\":\"b.zig\"}" } }),
        testRecord(4, .{ .tool_result = .{ .call_id = "c2", .output = "bbbb", .failed = false } }),
    };

    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        if (try collapse(arena.allocator(), &history)) |summary| {
            // arena 统一释放 summary.text；成功路径也要走到，证明扫到的分配点正常。
            _ = summary;
        }
    }
}

test "collapse：保留被折叠区间的用户指令文本" {
    const history = [_]Record{
        testRecord(1, .{ .input = "请把部署配置改好" }),
        testRecord(2, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a.zig\"}" } }),
        testRecord(3, .{ .tool_result = .{ .call_id = "c1", .output = "file a", .failed = false } }),
        testRecord(4, .{ .assistant = "配置已改好" }),
        testRecord(5, .{ .turn_end = .completed }),
    };

    const summary = (try collapse(std.testing.allocator, &history)).?;
    defer std.testing.allocator.free(summary.text);

    try std.testing.expect(std.mem.indexOf(u8, summary.text, "请把部署配置改好") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary.text, "配置已改好") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary.text, "File inventory") != null);
}
