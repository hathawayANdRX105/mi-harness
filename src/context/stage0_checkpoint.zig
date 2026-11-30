//! Stage 0 数据层：检查点契约与历史读取规则（S1~S5 共享）。
//!
//! 检查点是一条 `Part.summary{until,text}` 记录：`id ≤ until` 的记录已由
//! 摘要取代，发给模型时跳过；records 本身永远保留（回放/审计用）。

const std = @import("std");
const Agent = @import("../agent.zig");

/// 最后一条检查点的内容视图。
pub const SummaryRef = struct {
    until: u64,
    text: []const u8,
};

/// read 工具参数里只关心的字段（S2/S4 共用）。
pub const ReadArgs = struct {
    path: ?[]const u8 = null,
};

/// 单条记录在摘要提示词里的最大字符数：工具输出最容易撑爆摘要请求。
pub const entry_max_chars: usize = 4_000;
/// 文本类（input/assistant）条目的上限。
pub const text_max_chars: usize = 2_000;

/// 最后一条检查点；没有返回 null。
pub fn lastSummary(history: []const Agent.Record) ?SummaryRef {
    var i = history.len;
    while (i > 0) {
        i -= 1;
        switch (history[i].part) {
            .summary => |summary| return .{ .until = summary.until, .text = summary.text },
            else => {},
        }
    }
    return null;
}

/// 可见记录的起始下标：第一条 `id > until` 的记录；没有检查点时是 0。
/// 注意可见记录不一定从最后一条 summary 之后开始——检查点写入前保留的
/// 最近 turn 记录 id 也大于 until，必须按 id 过滤而不是按位置过滤。
pub fn visibleStart(history: []const Agent.Record) usize {
    const last = lastSummary(history) orelse return 0;
    for (history, 0..) |record, i| {
        if (record.id > last.until) return i;
    }
    return history.len;
}

/// 当前 turn 的起点：最后一条 `.input` 记录的下标；没有 input 时是 history.len。
/// 「当前 turn 不截断」等规则都以它为界。
pub fn currentTurnStart(history: []const Agent.Record) usize {
    var i = history.len;
    while (i > 0) {
        i -= 1;
        switch (history[i].part) {
            .input => return i,
            else => {},
        }
    }
    return history.len;
}

/// 计算压缩切点：保留最近 `keep_turns` 个 turn，返回这些 turn 的第一条
/// `.input` 下标；切点之前的可见记录都进摘要。返回值一定 > visibleStart，
/// 否则（没有更旧的可压缩内容）返回 null。
pub fn cutForTurns(history: []const Agent.Record, keep_turns: usize) ?usize {
    if (keep_turns == 0) return null;
    const from = visibleStart(history);
    const turn_start = currentTurnStart(history);

    var seen: usize = 0;
    // currentTurnStart 允许返回 history.len（没有 input），起点必须夹到切片内，
    // 否则空历史 / 只有 assistant 的历史会越界读。
    var i = @min(turn_start + 1, history.len);
    while (i > from) {
        i -= 1;
        switch (history[i].part) {
            .input => {
                seen += 1;
                if (seen == keep_turns) {
                    if (i == from) return null; // 切点前没有内容，摘要无意义
                    return i;
                }
            },
            else => {},
        }
    }
    return null;
}

/// 把 [from, to) 的记录渲染成摘要提示词用的纯文本。
/// reasoning/turn_end 不进提示词；单条超长时按上限截断并标记。
pub fn renderForSummary(allocator: std.mem.Allocator, history: []const Agent.Record, from: usize, to: usize) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const end = @min(to, history.len);
    var i = from;
    while (i < end) : (i += 1) {
        switch (history[i].part) {
            .input => |text| try appendEntry(&out, allocator, "user: ", text, text_max_chars),
            .assistant => |text| try appendEntry(&out, allocator, "assistant: ", text, text_max_chars),
            .reasoning => {},
            .tool_call => |call| {
                try out.appendSlice(allocator, "tool_call ");
                try out.appendSlice(allocator, call.name);
                try out.appendSlice(allocator, ": ");
                try appendCapped(&out, allocator, call.arguments, entry_max_chars);
                try out.append(allocator, '\n');
            },
            .tool_result => |result| try appendEntry(&out, allocator, "tool_result: ", result.output, entry_max_chars),
            .summary => |summary| try appendEntry(&out, allocator, "summary: ", summary.text, entry_max_chars),
            .turn_end => {},
        }
    }
    return out.toOwnedSlice(allocator);
}

/// 只渲染对话文本（input/assistant）：S4 折叠时保留用户指令与结论，
/// 工具输出交给文件清单处理。
pub fn renderDialogue(allocator: std.mem.Allocator, history: []const Agent.Record, from: usize, to: usize) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const end = @min(to, history.len);
    var i = from;
    while (i < end) : (i += 1) {
        switch (history[i].part) {
            .input => |text| try appendEntry(&out, allocator, "user: ", text, text_max_chars),
            .assistant => |text| try appendEntry(&out, allocator, "assistant: ", text, text_max_chars),
            else => {},
        }
    }
    return out.toOwnedSlice(allocator);
}

fn appendEntry(out: *std.ArrayList(u8), allocator: std.mem.Allocator, prefix: []const u8, text: []const u8, cap: usize) std.mem.Allocator.Error!void {
    try out.appendSlice(allocator, prefix);
    try appendCapped(out, allocator, text, cap);
    try out.append(allocator, '\n');
}

fn appendCapped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8, cap: usize) std.mem.Allocator.Error!void {
    if (text.len <= cap) {
        try out.appendSlice(allocator, text);
        return;
    }
    // cap 是字节数，可能落在多字节码点中间；非法 UTF-8 会被 JSON 序列化成
    // 数字数组（上游 4xx → 压缩静默失效），必须对齐到下一个字符起点。
    var end = cap;
    while (end < text.len and (text[end] & 0xC0) == 0x80) end += 1;
    try out.appendSlice(allocator, text[0..end]);
    try out.appendSlice(allocator, " [...truncated]");
}

// ---- 测试 ----

fn testRecord(id: u64, part: Agent.Part) Agent.Record {
    return .{ .id = id, .parent_id = if (id == 0) null else id - 1, .turn_id = 1, .part = part };
}

test "lastSummary：返回最后一条检查点" {
    const history = [_]Agent.Record{
        testRecord(1, .{ .input = "a" }),
        testRecord(2, .{ .summary = .{ .until = 1, .text = "s1" } }),
        testRecord(3, .{ .input = "b" }),
        testRecord(4, .{ .summary = .{ .until = 3, .text = "s2" } }),
    };
    const last = lastSummary(&history).?;
    try std.testing.expectEqual(@as(u64, 3), last.until);
    try std.testing.expectEqualStrings("s2", last.text);
}

test "visibleStart：按 id 过滤，跳过检查点前的保留尾部" {
    // 记录顺序：1..2 被摘要；3/4 是保留尾部（id > until 但在 summary 之前）。
    const history = [_]Agent.Record{
        testRecord(1, .{ .input = "old" }),
        testRecord(2, .{ .assistant = "old reply" }),
        testRecord(3, .{ .input = "kept" }),
        testRecord(4, .{ .assistant = "kept reply" }),
        testRecord(5, .{ .summary = .{ .until = 2, .text = "old summary" } }),
        testRecord(6, .{ .input = "new" }),
    };
    try std.testing.expectEqual(@as(usize, 2), visibleStart(&history));
    try std.testing.expectEqual(@as(usize, 5), currentTurnStart(&history));
}

test "cutForTurns：保留最近两个 turn，切点在 turn 边界" {
    const history = [_]Agent.Record{
        testRecord(1, .{ .input = "t1" }),
        testRecord(2, .{ .assistant = "a1" }),
        testRecord(3, .{ .input = "t2" }),
        testRecord(4, .{ .assistant = "a2" }),
        testRecord(5, .{ .input = "t3" }),
        testRecord(6, .{ .assistant = "a3" }),
        testRecord(7, .{ .input = "t4" }),
    };
    // 保留 t3/t4 两个 turn，切点是 t3 的 input（下标 4）。
    try std.testing.expectEqual(@as(?usize, 4), cutForTurns(&history, 2));

    // 只有 1 个 turn 时没有可压缩内容。
    const short = [_]Agent.Record{
        testRecord(1, .{ .input = "only" }),
        testRecord(2, .{ .assistant = "a" }),
    };
    try std.testing.expectEqual(@as(?usize, null), cutForTurns(&short, 2));
}

test "renderForSummary：跳过 reasoning/turn_end，超长条目截断" {
    var long_buffer: [5_000]u8 = undefined;
    @memset(long_buffer[0..], 'z');

    const history = [_]Agent.Record{
        testRecord(1, .{ .input = "ask" }),
        testRecord(2, .{ .reasoning = "hidden" }),
        testRecord(3, .{ .assistant = &long_buffer }),
        testRecord(4, .{ .turn_end = .completed }),
    };
    const text = try renderForSummary(std.testing.allocator, &history, 0, history.len);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "user: ask") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "hidden") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[...truncated]") != null);
}

test "cutForTurns：空历史与无 input 历史返回 null，不越界" {
    const empty = [_]Agent.Record{};
    try std.testing.expectEqual(@as(?usize, null), cutForTurns(&empty, 2));

    const no_input = [_]Agent.Record{
        testRecord(1, .{ .assistant = "a" }),
        testRecord(2, .{ .turn_end = .completed }),
    };
    try std.testing.expectEqual(@as(?usize, null), cutForTurns(&no_input, 2));
}

test "renderForSummary：中文截断保持合法 UTF-8" {
    var buffer: [3_000]u8 = undefined;
    for (0..1_000) |i| @memcpy(buffer[i * 3 ..][0..3], "汉");

    const history = [_]Agent.Record{
        testRecord(1, .{ .assistant = &buffer }),
    };
    const text = try renderForSummary(std.testing.allocator, &history, 0, history.len);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.indexOf(u8, text, "[...truncated]") != null);
}
