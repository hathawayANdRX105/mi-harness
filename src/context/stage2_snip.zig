//! Stage 2: Snip（>70%）——过期文件读取只留 path + hash。
//!
//! 纯发送视图：tool_result 的内容替换成一行 stub。路径从先前的 `tool_call`
//! 参数反查；hash 用 records 里仍保留的全文现算，不依赖工具执行期记录。

const std = @import("std");
const Record = @import("../runtime/agent.zig").Record;
const Part = @import("../runtime/agent.zig").Part;
const Tool = @import("../tool/root.zig").Tool;
const checkpoint = @import("stage0_checkpoint.zig");

/// 只 snip 超过此长度的输出（太短没有收益）。
pub const min_chars: usize = 2_000;

/// 生成单行 stub；不适用（非 read / 参数缺 path / 输出不够长）返回 null。
///
/// 规则边界：
/// - 只处理 `read` 且 `failed == false`：grep/bash 的输出留在 S1 预算里裁剪；
/// - 输出不超过 `min_chars` 不处理（stub 本身也有成本）；
/// - `call_id → tool_call` 只在当前 history 里反查，找不到就放弃；
/// - hash 取全文 blake3 前 8 字节，让模型能判断「读过的内容是否变过」。
pub fn stub(allocator: std.mem.Allocator, history: []const Record, result_index: usize) std.mem.Allocator.Error!?[]u8 {
    if (result_index >= history.len) return null;
    const result = switch (history[result_index].part) {
        .tool_result => |result| result,
        else => return null,
    };
    if (result.failed) return null;
    if (result.output.len <= min_chars) return null;

    // 只在结果之前找对应调用：call_id 被上游复用（每次请求从 call_0 编号）时，
    // 从后往前扫全历史会命中更晚的同名 id，stub 的 path 就错位了。
    const call = findCall(history[0..result_index], result.call_id) orelse return null;
    if (!std.mem.eql(u8, call.name, "read")) return null;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const args = std.json.parseFromSliceLeaky(checkpoint.ReadArgs, arena.allocator(), call.arguments, .{ .ignore_unknown_fields = true }) catch return null;
    const path = args.path orelse return null;

    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(result.output, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);

    return try std.fmt.allocPrint(allocator, "[snipped read: path={s}, bytes={d}, hash={s}]", .{ path, result.output.len, hex });
}

/// 在 [0, end) 内按 call_id 找最近的 tool_call 记录。
fn findCall(history: []const Record, call_id: []const u8) ?Tool.Call {
    var i = history.len;
    while (i > 0) {
        i -= 1;
        switch (history[i].part) {
            .tool_call => |call| {
                if (std.mem.eql(u8, call.id, call_id)) return call;
            },
            else => {},
        }
    }
    return null;
}

// ---- 测试 ----

fn testRecord(id: u64, part: Part) Record {
    return .{ .id = id, .parent_id = if (id == 0) null else id - 1, .turn_id = 1, .part = part };
}

test "stub：read 结果替换为 path/bytes/hash" {
    var big_buffer: [5_000]u8 = undefined;
    @memset(big_buffer[0..], 'x');
    const big = &big_buffer;

    const history = [_]Record{
        testRecord(1, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"src/main.zig\"}" } }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c1", .output = big, .failed = false } }),
    };

    const result = (try stub(std.testing.allocator, &history, 1)).?;
    defer std.testing.allocator.free(result);

    try std.testing.expect(std.mem.indexOf(u8, result, "path=src/main.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "bytes=5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "hash=") != null);
}

test "stub：短输出/非 read/缺 path 都不处理" {
    var big_buffer: [5_000]u8 = undefined;
    @memset(big_buffer[0..], 'x');
    const big = &big_buffer;

    const short = [_]Record{
        testRecord(1, .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a\"}" } }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c1", .output = "tiny", .failed = false } }),
    };
    try std.testing.expectEqual(@as(?[]u8, null), try stub(std.testing.allocator, &short, 1));

    const grep = [_]Record{
        testRecord(1, .{ .tool_call = .{ .id = "c2", .name = "grep", .arguments = "{}" } }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c2", .output = big, .failed = false } }),
    };
    try std.testing.expectEqual(@as(?[]u8, null), try stub(std.testing.allocator, &grep, 1));

    const bad_args = [_]Record{
        testRecord(1, .{ .tool_call = .{ .id = "c3", .name = "read", .arguments = "not json" } }),
        testRecord(2, .{ .tool_result = .{ .call_id = "c3", .output = big, .failed = false } }),
    };
    try std.testing.expectEqual(@as(?[]u8, null), try stub(std.testing.allocator, &bad_args, 1));
}

test "stub：call_id 复用时只认结果之前的调用" {
    var big_buffer: [5_000]u8 = undefined;
    @memset(big_buffer[0..], 'x');

    const history = [_]Record{
        testRecord(1, .{ .tool_call = .{ .id = "call_0", .name = "read", .arguments = "{\"path\":\"early.txt\"}" } }),
        testRecord(2, .{ .tool_result = .{ .call_id = "call_0", .output = &big_buffer, .failed = false } }),
        // 更晚的同名 id（上游每次请求重新编号的典型情况）。
        testRecord(3, .{ .tool_call = .{ .id = "call_0", .name = "read", .arguments = "{\"path\":\"later.txt\"}" } }),
    };

    const result = (try stub(std.testing.allocator, &history, 1)).?;
    defer std.testing.allocator.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "path=early.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "later.txt") == null);
}
