//! Stage 0 策略层：窗口预算、token 粗估、窗口占比与阶段判定。
//!
//! 阈值集中在 `Thresholds` 一个结构体里（harness-rs 原版是 `required_stages`
//! 里的内联字面量；这里收拢成单一事实源），阶段实现只消费 `Options`。
//! 没有 tokenizer，先用「字符数 ÷ 4」近似；等 SSE usage 落盘后只换本文件。

const std = @import("std");
const Agent = @import("../agent.zig");
const checkpoint = @import("stage0_checkpoint.zig");

/// 字符数 → token 的粗估除数。
pub const chars_per_token: usize = 4;

pub fn estimateTokens(text: []const u8) usize {
    return text.len / chars_per_token;
}

/// harness-rs 的五个压缩阶段，按阈值从低到高。
pub const Stage = enum { budget_reduce, snip, microcompact, context_collapse, auto_compact };

pub const stage_count: usize = 5;

/// 各阶段的窗口占比阈值（harness-rs CompactionStage 注释：60/70/80/90/95%）。
pub const Thresholds = struct {
    budget_reduce: f32 = 0.60,
    snip: f32 = 0.70,
    microcompact: f32 = 0.80,
    context_collapse: f32 = 0.90,
    auto_compact: f32 = 0.95,
};

/// 压缩策略参数：窗口大小、尾部保留轮数、阈值组。
pub const Options = struct {
    /// 模型上下文窗口（token）。粗估值，真实计数接入 usage 后替换。
    window_tokens: usize = 128_000,
    /// S3 保留的尾部 turn 数。
    keep_tail_turns: usize = 2,
    thresholds: Thresholds = .{},

    pub const initial: Options = .{};
};

/// S1/S2 的启用状态（由当前可见历史的窗口占比决定）。
pub const ViewPlan = struct {
    budget_reduce: bool = false,
    snip: bool = false,
};

/// 按占比给出应当启用的阶段（低阶段在前），结果写入调用方数组。
pub fn requiredStages(ratio: f32, thresholds: Thresholds, out: *[stage_count]Stage) []const Stage {
    var n: usize = 0;
    if (ratio > thresholds.budget_reduce) {
        out[n] = .budget_reduce;
        n += 1;
    }
    if (ratio > thresholds.snip) {
        out[n] = .snip;
        n += 1;
    }
    if (ratio > thresholds.microcompact) {
        out[n] = .microcompact;
        n += 1;
    }
    if (ratio > thresholds.context_collapse) {
        out[n] = .context_collapse;
        n += 1;
    }
    if (ratio > thresholds.auto_compact) {
        out[n] = .auto_compact;
        n += 1;
    }
    return out[0..n];
}

/// 估算可见记录的 token 数（字符/4）：检查点边界之后的内容 + 最后一条摘要。
pub fn estimateVisibleTokens(history: []const Agent.Record) usize {
    const until = if (checkpoint.lastSummary(history)) |summary| summary.until else 0;
    var total: usize = 0;
    // 发送视图只发最后一条摘要，历史里被取代的旧摘要不能重复计数。
    var last_summary_text: ?[]const u8 = null;
    for (history) |record| {
        if (record.id <= until) continue;
        switch (record.part) {
            .input, .assistant => |text| total += estimateTokens(text),
            .reasoning => {},
            .tool_call => |call| total += estimateTokens(call.name) + estimateTokens(call.arguments),
            .tool_result => |result| total += estimateTokens(result.output),
            .summary => |summary| last_summary_text = summary.text,
            .turn_end => {},
        }
    }
    if (last_summary_text) |text| total += estimateTokens(text);
    return total;
}

/// 窗口占比；窗口为 0 时视为无限（返回 0，不触发压缩）。
pub fn visibleRatio(history: []const Agent.Record, options: Options) f32 {
    if (options.window_tokens == 0) return 0;
    const used = estimateVisibleTokens(history);
    return @as(f32, @floatFromInt(used)) / @as(f32, @floatFromInt(options.window_tokens));
}

/// 按占比决定 S1/S2 是否启用。
pub fn viewPlan(history: []const Agent.Record, options: Options) ViewPlan {
    const ratio = visibleRatio(history, options);
    return .{
        .budget_reduce = ratio > options.thresholds.budget_reduce,
        .snip = ratio > options.thresholds.snip,
    };
}

// ---- 测试 ----

fn testRecord(id: u64, part: Agent.Part) Agent.Record {
    return .{ .id = id, .parent_id = if (id == 0) null else id - 1, .turn_id = 1, .part = part };
}

test "requiredStages：阈值逐级启用，边界值不启用" {
    var out: [stage_count]Stage = undefined;
    const thresholds = Thresholds{};

    try std.testing.expectEqual(@as(usize, 0), requiredStages(0.5, thresholds, &out).len);
    try std.testing.expectEqual(@as(usize, 0), requiredStages(thresholds.budget_reduce, thresholds, &out).len);

    const one = requiredStages(0.61, thresholds, &out);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expect(one[0] == .budget_reduce);

    const all = requiredStages(0.99, thresholds, &out);
    try std.testing.expectEqual(stage_count, all.len);
    try std.testing.expect(all[0] == .budget_reduce);
    try std.testing.expect(all[stage_count - 1] == .auto_compact);
}

test "viewPlan：按占比启用 S1/S2" {
    // 4000 字符 ≈ 1000 token。
    var text_buffer: [4_000]u8 = undefined;
    @memset(text_buffer[0..], 'x');
    const history = [_]Agent.Record{
        testRecord(1, .{ .assistant = &text_buffer }),
    };
    // 1000/1600 = 0.625：只启用 S1。
    const half = viewPlan(&history, .{ .window_tokens = 1_600 });
    try std.testing.expect(half.budget_reduce);
    try std.testing.expect(!half.snip);

    // 1000/1250 = 0.8：跨过 S2 阈值。
    const most = viewPlan(&history, .{ .window_tokens = 1_250 });
    try std.testing.expect(most.budget_reduce);
    try std.testing.expect(most.snip);

    // 1000/4000 = 0.25：都不启用。
    const quiet = viewPlan(&history, .{ .window_tokens = 4_000 });
    try std.testing.expect(!quiet.budget_reduce);
    try std.testing.expect(!quiet.snip);
}

test "custom Thresholds：阈值可整体覆盖" {
    var out: [stage_count]Stage = undefined;
    const relaxed = Thresholds{
        .budget_reduce = 0.30,
        .snip = 0.40,
        .microcompact = 0.50,
        .context_collapse = 0.60,
        .auto_compact = 0.70,
    };
    const stages = requiredStages(0.65, relaxed, &out);
    try std.testing.expectEqual(@as(usize, 4), stages.len);
    try std.testing.expect(stages[3] == .context_collapse);
}

test "estimateVisibleTokens：跳过检查点前的记录，计入摘要" {
    var old_text: [4_000]u8 = undefined;
    @memset(old_text[0..], 'a');
    var summary_text: [400]u8 = undefined;
    @memset(summary_text[0..], 'b');

    const history = [_]Agent.Record{
        testRecord(1, .{ .assistant = &old_text }),
        testRecord(2, .{ .summary = .{ .until = 1, .text = &summary_text } }),
    };
    // 只有摘要按可见内容计入：400/4 = 100 token。
    try std.testing.expectEqual(@as(usize, 100), estimateVisibleTokens(&history));
}

test "estimateVisibleTokens：只计最后一条摘要，旧摘要不重复计数" {
    const first = try std.testing.allocator.alloc(u8, 400);
    defer std.testing.allocator.free(first);
    @memset(first, 'a');
    const second = try std.testing.allocator.alloc(u8, 800);
    defer std.testing.allocator.free(second);
    @memset(second, 'b');

    const history = [_]Agent.Record{
        testRecord(1, .{ .input = "x" }),
        testRecord(2, .{ .summary = .{ .until = 1, .text = first } }),
        testRecord(3, .{ .input = "y" }),
        testRecord(4, .{ .summary = .{ .until = 3, .text = second } }),
    };
    // 只有最后一条摘要（800/4=200 token）计入；前一条被取代。
    try std.testing.expectEqual(@as(usize, 200), estimateVisibleTokens(&history));
}
