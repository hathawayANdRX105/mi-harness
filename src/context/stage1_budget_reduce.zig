//! Stage 1: BudgetReduce（harness-rs >60%）——裁剪冗余工具结果。
//!
//! 纯发送视图：只改写发给模型的文本，records 不动；当前 turn 由调用方拦截。
//! 超长输出裁成「头部 + 省略标记 + 尾部」，中间部分直接丢弃。

const std = @import("std");

/// 输出不超过此长度就不裁剪。
pub const min_chars: usize = 2_000;
/// 保留的头部字符数。
pub const head_chars: usize = 1_500;
/// 保留的尾部字符数。
pub const tail_chars: usize = 300;

/// 裁剪单条工具输出；不够长返回 null（调用方用原文）。
/// 切割点对齐 UTF-8 字符边界，不会切出半个码点。
pub fn trimmed(allocator: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error!?[]u8 {
    if (output.len <= min_chars) return null;

    const head_end = codepointStart(output, head_chars);
    const tail_start = codepointStart(output, output.len - tail_chars);
    if (tail_start <= head_end) return null; // 防御：参数异常时不产生空裁剪

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, output[0..head_end]);

    const marker = try std.fmt.allocPrint(allocator, "\n[... truncated {d} chars ...]\n", .{tail_start - head_end});
    defer allocator.free(marker);
    try out.appendSlice(allocator, marker);
    try out.appendSlice(allocator, output[tail_start..]);

    return try out.toOwnedSlice(allocator);
}

/// 把下标推进到下一个 UTF-8 字符起点（跳过续字节）。
fn codepointStart(text: []const u8, index: usize) usize {
    var i = index;
    while (i < text.len and (text[i] & 0xC0) == 0x80) i += 1;
    return i;
}

// ---- 测试 ----

test "trimmed：短输出不裁剪" {
    var short_buffer: [1_000]u8 = undefined;
    for (&short_buffer, 0..) |*c, i| c.* = "0123456789"[i % 10];
    const short = &short_buffer;
    try std.testing.expectEqual(@as(?[]u8, null), try trimmed(std.testing.allocator, short));
}

test "trimmed：超长输出保留头尾并标记省略量" {
    var output_buffer: [10_000]u8 = undefined;
    @memset(output_buffer[0..], 'a');
    const output = &output_buffer;

    const result = (try trimmed(std.testing.allocator, output)).?;
    defer std.testing.allocator.free(result);

    const marker = "\n[... truncated 8200 chars ...]\n";
    try std.testing.expectEqual(head_chars + tail_chars + marker.len, result.len);
    try std.testing.expect(std.mem.startsWith(u8, result, output[0..head_chars]));
    try std.testing.expect(std.mem.endsWith(u8, result, output[10_000 - tail_chars ..]));
    try std.testing.expect(std.mem.indexOf(u8, result, "truncated 8200 chars") != null);
}

test "trimmed：多字节字符边界不被切开" {
    // 每个「字」3 字节；head_chars=1500 不在字符边界时，切割点要向后对齐。
    var output_buffer: [3_000]u8 = undefined;
    for (0..1_000) |i| @memcpy(output_buffer[i * 3 ..][0..3], "汉");
    const output = &output_buffer; // 3000 字节

    const result = (try trimmed(std.testing.allocator, output)).?;
    defer std.testing.allocator.free(result);

    try std.testing.expect(std.unicode.utf8ValidateSlice(result));
}
