//! Stage 3: Microcompact（>80%）——较早片段摘要成检查点。
//!
//! 保留最近 `keep_tail_turns` 个 turn 原文，之前的可见记录交给模型摘要，
//! 产出 `Part.summary` 记录。失败时返回 null（保留原历史，不写半截检查点）。

const std = @import("std");
const Record = @import("../runtime/agent.zig").Record;
const Part = @import("../runtime/agent.zig").Part;
const Control = @import("../runtime/agent.zig").Control;
const Summary = @import("../runtime/agent.zig").Summary;
const Model = @import("../model.zig").Model;
const checkpoint = @import("stage0_checkpoint.zig");

/// 摘要调用失败时的处理：Failed 跳过压缩，其余（OOM/取消）上抛。
pub const Error = std.mem.Allocator.Error || Model.CallError;

const summarize_system = "You are a conversation summarization engine.";

const instruction =
    "Summarize the conversation segment above for another model that will continue the task. " ++
    "Keep the user's requests, key decisions, relevant file paths, errors and fixes, and remaining work. " ++
    "Preserve concrete identifiers, names, numbers and values verbatim. " ++
    "Be concise and factual.";

/// 对较早片段做摘要；没有可压缩内容或摘要调用失败返回 null。
///
/// 切点语义：保留最近 `keep_tail_turns` 个 turn 原文，切点之前的可见记录
/// （检查点 `until` 之后）序列化成一条 user 消息发给模型；返回值 `until`
/// 是切点前最后一条记录的 id，保证检查点写入后可见范围无缝衔接。
///
/// 失败语义：模型 `Failed`（上游 4xx/5xx、超时）→ null，调用方保留原历史；
/// `Cancelled`/`OutOfMemory` 上抛，由 Agent 决定终止 turn 还是记录错误。
pub fn summarize(
    allocator: std.mem.Allocator,
    model: *const Model,
    history: []const Record,
    keep_tail_turns: usize,
    control: Control,
) Error!?Summary {
    const cut = checkpoint.cutForTurns(history, keep_tail_turns) orelse return null;
    const from = checkpoint.visibleStart(history);
    if (cut <= from) return null;

    const rendered = try checkpoint.renderForSummary(allocator, history, from, cut);
    defer allocator.free(rendered);

    // 上一检查点若不在 [from, cut) 内（S3 把新摘要追加在末尾，下一次的 cut
    // 会早于它的位置），必须显式并入提示词；否则摘要链断掉，早期事实永久丢失。
    const previous = checkpoint.lastSummary(history);
    var previous_in_range = false;
    for (history[from..cut]) |record| {
        if (record.part == .summary) {
            previous_in_range = true;
            break;
        }
    }
    const prompt = if (previous != null and !previous_in_range)
        try std.fmt.allocPrint(allocator, "{s}\n\nPrevious summary:\n{s}\n\nConversation segment:\n{s}", .{ instruction, previous.?.text, rendered })
    else
        try std.fmt.allocPrint(allocator, "{s}\n\nConversation segment:\n{s}", .{ instruction, rendered });
    defer allocator.free(prompt);

    const single = [_]Record{
        .{ .id = 1, .parent_id = null, .turn_id = 0, .part = .{ .input = prompt } },
    };
    const response = model.request(allocator, .{
        .history = &single,
        .system = summarize_system,
        .tools = &.{},
        .cancel = control.cancel,
    }) catch |err| switch (err) {
        error.Failed => return null,
        else => return err,
    };
    defer response.deinit(allocator);

    const text = std.mem.trim(u8, response.text, " \t\r\n");
    if (text.len == 0) return null;

    return .{ .until = history[cut - 1].id, .text = try allocator.dupe(u8, text) };
}

// ---- 测试 ----

const StubModel = struct {
    reply: []const u8,
    fail: bool = false,
    last_user_message: []u8 = &.{},

    fn request(context: *anyopaque, allocator: std.mem.Allocator, value: Model.Request) Model.CallError!Model.Response {
        const self: *StubModel = @ptrCast(@alignCast(context));
        if (self.fail) return error.Failed;
        // 记录最后一个请求的 input 文本，验证摘要提示词内容。
        for (value.history) |item| {
            switch (item.part) {
                .input => |text| {
                    allocator.free(self.last_user_message);
                    self.last_user_message = allocator.dupe(u8, text) catch return error.OutOfMemory;
                },
                else => {},
            }
        }
        return .{ .text = allocator.dupe(u8, self.reply) catch return error.OutOfMemory };
    }
};

fn testRecord(id: u64, part: Part) Record {
    return .{ .id = id, .parent_id = if (id == 0) null else id - 1, .turn_id = 1, .part = part };
}

fn testHistory() [7]Record {
    return .{
        testRecord(1, .{ .input = "把 bug 修掉" }),
        testRecord(2, .{ .assistant = "先读文件" }),
        testRecord(3, .{ .input = "继续" }),
        testRecord(4, .{ .assistant = "改好了" }),
        testRecord(5, .{ .input = "跑测试" }),
        testRecord(6, .{ .assistant = "通过了" }),
        testRecord(7, .{ .input = "下一个任务" }),
    };
}

test "summarize：摘要较早片段，until 是切点前最后一条 id" {
    var stub = StubModel{ .reply = "summary text" };
    defer std.testing.allocator.free(stub.last_user_message);
    const model = Model{ .context = &stub, .request_fn = StubModel.request };

    const h = testHistory();
    const summary = (try summarize(std.testing.allocator, &model, &h, 2, .{})).?;
    defer std.testing.allocator.free(summary.text);

    // 保留最后 2 个 turn（5、7 起），切点在 id 5，until = 4。
    try std.testing.expectEqual(@as(u64, 4), summary.until);
    try std.testing.expectEqualStrings("summary text", summary.text);
    try std.testing.expect(std.mem.indexOf(u8, stub.last_user_message, "把 bug 修掉") != null);
    try std.testing.expect(std.mem.indexOf(u8, stub.last_user_message, "跑测试") == null);
}

test "summarize：模型失败返回 null，不写检查点" {
    var stub = StubModel{ .reply = "ignored", .fail = true };
    const model = Model{ .context = &stub, .request_fn = StubModel.request };

    const h = testHistory();
    try std.testing.expectEqual(@as(?Summary, null), try summarize(std.testing.allocator, &model, &h, 2, .{}));
}

test "summarize：turn 太少没有可压缩内容" {
    var stub = StubModel{ .reply = "ignored" };
    const model = Model{ .context = &stub, .request_fn = StubModel.request };

    const h = [_]Record{
        testRecord(1, .{ .input = "只有一轮" }),
        testRecord(2, .{ .assistant = "好" }),
    };
    try std.testing.expectEqual(@as(?Summary, null), try summarize(std.testing.allocator, &model, &h, 2, .{}));
}

test "summarize：第二次摘要把上一检查点文本带进提示词" {
    var stub = StubModel{ .reply = "merged summary" };
    defer std.testing.allocator.free(stub.last_user_message);
    const model = Model{ .context = &stub, .request_fn = StubModel.request };

    // 3 个旧 turn → 检查点 → 又 2 个 turn：切点落在检查点之后的 turn 上，
    // 上一摘要不在 [from, cut) 内，必须显式并入。
    const history = [_]Record{
        testRecord(1, .{ .input = "t1" }),
        testRecord(2, .{ .assistant = "a1" }),
        testRecord(3, .{ .turn_end = .completed }),
        testRecord(4, .{ .input = "t2" }),
        testRecord(5, .{ .assistant = "a2" }),
        testRecord(6, .{ .turn_end = .completed }),
        testRecord(7, .{ .input = "t3" }),
        testRecord(8, .{ .assistant = "a3" }),
        testRecord(9, .{ .turn_end = .completed }),
        testRecord(10, .{ .summary = .{ .until = 6, .text = "FIRST-SUMMARY" } }),
        testRecord(11, .{ .input = "t4" }),
        testRecord(12, .{ .assistant = "a4" }),
        testRecord(13, .{ .turn_end = .completed }),
        testRecord(14, .{ .input = "t5" }),
        testRecord(15, .{ .assistant = "a5" }),
        testRecord(16, .{ .turn_end = .completed }),
    };

    const summary = (try summarize(std.testing.allocator, &model, &history, 2, .{})).?;
    defer std.testing.allocator.free(summary.text);
    try std.testing.expect(std.mem.indexOf(u8, stub.last_user_message, "FIRST-SUMMARY") != null);
}
