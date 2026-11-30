//! Stage 0 视图层：把检查点与阶段改写规则落到 OpenAI messages。
//!
//! model.appendHistory（发送路径）只调用本文件的两个函数，不直接碰
//! S1/S2 的实现；records 一律不改。

const std = @import("std");
const Record = @import("../runtime/agent.zig").Record;
const Part = @import("../runtime/agent.zig").Part;
const budget = @import("stage0_budget.zig");
const checkpoint = @import("stage0_checkpoint.zig");
const s1 = @import("stage1_budget_reduce.zig");
const s2 = @import("stage2_snip.zig");

/// 把最后一条检查点写成一条 user 消息，放在消息列表最前面；
/// 没有检查点时什么都不做。
pub fn addSummaryPrefix(allocator: std.mem.Allocator, messages: *std.json.Array, history: []const Record) std.mem.Allocator.Error!void {
    const summary = checkpoint.lastSummary(history) orelse return;
    const text = try std.fmt.allocPrint(allocator, "[context summary]\n{s}", .{summary.text});
    errdefer allocator.free(text); // 调用方若传 gpa 而不是请求级 arena，失败路径不能泄漏。
    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "role", .{ .string = "user" });
    try obj.put(allocator, "content", .{ .string = text });
    try messages.append(.{ .object = obj });
}

/// 检查点边界：`id ≤ until` 的记录不再进消息。没有检查点时返回 null。
pub fn summaryBoundary(history: []const Record) ?u64 {
    return if (checkpoint.lastSummary(history)) |summary| summary.until else null;
}

/// 发送视图：对 `history[index]` 的 tool_result 输出做改写；null = 用原文。
///
/// 优先级：S2（snip，替换为 stub）先于 S1（truncate）——S2 信息损失更大，
/// 只有 S2 不适用（非 read / 缺 path / 不够长）时才退到 S1 截断。
/// 当前 turn（最后一条 input 起）内的输出永不改写：可能正是模型下一步要用的。
pub fn viewToolResult(
    allocator: std.mem.Allocator,
    history: []const Record,
    plan: budget.ViewPlan,
    index: usize,
) std.mem.Allocator.Error!?[]u8 {
    if (index >= checkpoint.currentTurnStart(history)) return null;
    if (history[index].part != .tool_result) return null;

    if (plan.snip) {
        if (try s2.stub(allocator, history, index)) |stub| return stub;
    }
    if (plan.budget_reduce) {
        return s1.trimmed(allocator, history[index].part.tool_result.output);
    }
    return null;
}

// ---- 测试 ----

fn testRecord(id: u64, part: Part) Record {
    return .{ .id = id, .parent_id = if (id == 0) null else id - 1, .turn_id = 1, .part = part };
}

test "addSummaryPrefix：只有检查点存在时才加消息" {
    // 摘要文本与消息都挂 arena：Array.deinit 不释放嵌套字符串。
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var messages: std.json.Array = .init(a);
    defer messages.deinit();

    const empty_history = [_]Record{};
    try addSummaryPrefix(a, &messages, &empty_history);
    try std.testing.expectEqual(@as(usize, 0), messages.items.len);

    const history = [_]Record{
        testRecord(1, .{ .input = "x" }),
        testRecord(2, .{ .summary = .{ .until = 1, .text = "old" } }),
    };
    try addSummaryPrefix(a, &messages, &history);
    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expect(std.mem.indexOf(u8, messages.items[0].object.get("content").?.string, "[context summary]") != null);
}

test "viewToolResult：当前 turn 不改写，旧 turn 按 S1 截断" {
    var big_buffer: [10_000]u8 = undefined;
    @memset(big_buffer[0..], 'y');

    const history = [_]Record{
        testRecord(1, .{ .input = "旧 turn" }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c0", .output = &big_buffer, .failed = false } }),
        testRecord(3, .{ .input = "当前 turn" }),
        testRecord(4, .{ .tool_result = .{ .call_id = "c1", .output = &big_buffer, .failed = false } }),
    };
    const plan = budget.ViewPlan{ .budget_reduce = true, .snip = false };

    const old = try viewToolResult(std.testing.allocator, &history, plan, 1);
    try std.testing.expect(old != null);
    std.testing.allocator.free(old.?);

    try std.testing.expectEqual(@as(?[]u8, null), try viewToolResult(std.testing.allocator, &history, plan, 3));
}

test "viewToolResult：未启用任何阶段时用原文" {
    var big_buffer: [10_000]u8 = undefined;
    @memset(big_buffer[0..], 'y');

    const history = [_]Record{
        testRecord(1, .{ .input = "旧 turn" }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c0", .output = &big_buffer, .failed = false } }),
        testRecord(3, .{ .input = "当前 turn" }),
    };
    try std.testing.expectEqual(@as(?[]u8, null), try viewToolResult(std.testing.allocator, &history, .{}, 1));
}
