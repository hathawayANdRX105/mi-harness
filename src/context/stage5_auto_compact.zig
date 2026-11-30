//! Stage 5: AutoCompact（>95%）——主模型整体重写对话。
//!
//! 最后一搏：把当前检查点之后的全部历史交给主模型改写成一份交接文档；
//! 不留尾部原文（与 S3 的差别）。失败返回 null，由调用方决定是否接受失败。

const std = @import("std");
const Record = @import("../runtime/agent.zig").Record;
const Part = @import("../runtime/agent.zig").Part;
const Control = @import("../runtime/agent.zig").Control;
const Summary = @import("../runtime/agent.zig").Summary;
const Model = @import("../model.zig").Model;
const checkpoint = @import("stage0_checkpoint.zig");

const rewrite_system = "You are performing a context checkpoint compaction.";

const instruction =
    "Create a handoff summary for another model that will resume the task. " ++
    "Cover: current progress and key decisions; important context and constraints; " ++
    "what remains to be done; critical data or references. Be concise and structured.";

/// 把可见历史整体重写入一份检查点；没有可见内容或调用失败返回 null。
///
/// 与 S3 的差别：S3 保留尾部 turn 原文、只摘要较早片段；S5 是最后一搏，
/// 当前 turn 之外（可见范围全部）都交给主模型改写，不再保留任何尾部原文。
/// `until` = 可见范围最后一条记录 id；失败语义同 S3（Failed→null，
/// Cancelled/OutOfMemory 上抛），保证失败时历史保持原样可继续使用。
pub fn rewrite(
    allocator: std.mem.Allocator,
    model: *const Model,
    history: []const Record,
    control: Control,
) (std.mem.Allocator.Error || Model.CallError)!?Summary {
    const from = checkpoint.visibleStart(history);
    const to = history.len;
    if (from >= to) return null;

    const rendered = try checkpoint.renderForSummary(allocator, history, from, to);
    defer allocator.free(rendered);
    const prompt = try std.fmt.allocPrint(allocator, "{s}\n\nConversation:\n{s}", .{ instruction, rendered });
    defer allocator.free(prompt);

    const single = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 0, .part = .{ .input = prompt } },
    };
    const response = model.request(allocator, .{
        .history = &single,
        .system = rewrite_system,
        .tools = &.{},
        .cancel = control.cancel,
    }) catch |err| switch (err) {
        error.Failed => return null,
        else => return err,
    };
    defer response.deinit(allocator);

    const text = std.mem.trim(u8, response.text, " \t\r\n");
    if (text.len == 0) return null;

    return .{ .until = history[to - 1].id, .text = try allocator.dupe(u8, text) };
}

// ---- 测试 ----

const StubModel = struct {
    reply: []const u8,
    fail: bool = false,

    fn request(context: *anyopaque, allocator: std.mem.Allocator, value: Model.Request) Model.CallError!Model.Response {
        _ = value;
        const self: *StubModel = @ptrCast(@alignCast(context));
        if (self.fail) return error.Failed;
        return .{ .text = allocator.dupe(u8, self.reply) catch return error.OutOfMemory };
    }
};

fn testRecord(id: u64, part: Part) Record {
    return .{ .id = id, .parent_id = if (id == 0) null else id - 1, .turn_id = 1, .part = part };
}

test "rewrite：整体替换为检查点，until 是最后一条 id" {
    var stub = StubModel{ .reply = "handoff summary" };
    const model = Model{ .context = &stub, .request_fn = StubModel.request };

    const history = [_]Record{
        testRecord(1, .{ .input = "任务" }),
        testRecord(2, .{ .assistant = "进展" }),
        testRecord(3, .{ .summary = .{ .until = 1, .text = "旧摘要" } }),
        testRecord(4, .{ .input = "继续推进" }),
    };
    const summary = (try rewrite(std.testing.allocator, &model, &history, .{})).?;
    defer std.testing.allocator.free(summary.text);

    try std.testing.expectEqual(@as(u64, 4), summary.until);
    try std.testing.expectEqualStrings("handoff summary", summary.text);
}

test "rewrite：模型失败返回 null；没有可见内容也返回 null" {
    var stub = StubModel{ .reply = "ignored", .fail = true };
    const model = Model{ .context = &stub, .request_fn = StubModel.request };

    const history = [_]Record{
        testRecord(1, .{ .input = "任务" }),
        testRecord(2, .{ .assistant = "进展" }),
    };
    try std.testing.expectEqual(@as(?Summary, null), try rewrite(std.testing.allocator, &model, &history, .{}));

    const empty = [_]Record{};
    try std.testing.expectEqual(@as(?Summary, null), try rewrite(std.testing.allocator, &model, &empty, .{}));
}
