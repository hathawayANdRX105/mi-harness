//! `Part` 与数据库 `kind`/`payload`/`tool_call_id` 列的编解码。
//!
//! `tool_call_id` 单独存列，payload 里不重复；其他字段按 kind 编码成 JSON。
//! 该模块不碰 SQL 连接，也不决定事务边界。

const std = @import("std");
const Part = @import("../runtime/agent.zig").Part;
const StopReason = @import("../runtime/agent.zig").StopReason;
const deinitPart = @import("../runtime/agent.zig").deinitPart;

pub const Error = std.mem.Allocator.Error || error{InvalidHistory};

const PartKind = std.meta.Tag(Part);

const TextPayload = struct { text: []const u8 };
const ToolCallPayload = struct { name: []const u8, arguments: []const u8 };
const ToolResultPayload = struct { output: []const u8, failed: bool };
const SummaryPayload = struct { until: u64, text: []const u8 };
const TurnEndPayload = struct { status: []const u8, err: ?[]const u8 = null };

pub const EncodedPart = struct {
    kind: []const u8,
    payload: []u8,
    tool_call_id: ?[]const u8,
};

pub fn encodePart(allocator: std.mem.Allocator, part: Part) std.mem.Allocator.Error!EncodedPart {
    return switch (part) {
        .input => |text| .{
            .kind = "input",
            .payload = try std.json.Stringify.valueAlloc(allocator, TextPayload{ .text = text }, .{}),
            .tool_call_id = null,
        },
        .reasoning => |text| .{
            .kind = "reasoning",
            .payload = try std.json.Stringify.valueAlloc(allocator, TextPayload{ .text = text }, .{}),
            .tool_call_id = null,
        },
        .assistant => |text| .{
            .kind = "assistant",
            .payload = try std.json.Stringify.valueAlloc(allocator, TextPayload{ .text = text }, .{}),
            .tool_call_id = null,
        },
        .tool_call => |call| .{
            .kind = "tool_call",
            .payload = try std.json.Stringify.valueAlloc(allocator, ToolCallPayload{ .name = call.name, .arguments = call.arguments }, .{}),
            .tool_call_id = call.id,
        },
        .tool_result => |result| .{
            .kind = "tool_result",
            .payload = try std.json.Stringify.valueAlloc(allocator, ToolResultPayload{ .output = result.output, .failed = result.failed }, .{}),
            .tool_call_id = result.call_id,
        },
        .summary => |summary| .{
            .kind = "summary",
            .payload = try std.json.Stringify.valueAlloc(allocator, SummaryPayload{ .until = summary.until, .text = summary.text }, .{}),
            .tool_call_id = null,
        },
        .turn_end => |reason| blk: {
            const status: []const u8 = switch (reason) {
                .completed => "completed",
                .cancelled => "cancelled",
                .max_iters => "max_iters",
                .failed => "failed",
            };
            const err_text: ?[]const u8 = switch (reason) {
                .failed => |text| text,
                else => null,
            };
            break :blk .{
                .kind = "turn_end",
                .payload = try std.json.Stringify.valueAlloc(allocator, TurnEndPayload{ .status = status, .err = err_text }, .{}),
                .tool_call_id = null,
            };
        },
    };
}

pub fn decodePart(allocator: std.mem.Allocator, kind: []const u8, payload: []const u8, tool_call_id: ?[]const u8) Error!Part {
    const tag = std.meta.stringToEnum(PartKind, kind) orelse return error.InvalidHistory;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    return switch (tag) {
        .input => .{ .input = try allocator.dupe(u8, (try parsePayload(TextPayload, a, payload)).text) },
        .reasoning => .{ .reasoning = try allocator.dupe(u8, (try parsePayload(TextPayload, a, payload)).text) },
        .assistant => .{ .assistant = try allocator.dupe(u8, (try parsePayload(TextPayload, a, payload)).text) },
        .tool_call => blk: {
            const p = try parsePayload(ToolCallPayload, a, payload);
            const id = tool_call_id orelse return error.InvalidHistory;
            const owned_id = try allocator.dupe(u8, id);
            errdefer allocator.free(owned_id);
            const name = try allocator.dupe(u8, p.name);
            errdefer allocator.free(name);
            const arguments = try allocator.dupe(u8, p.arguments);
            break :blk .{ .tool_call = .{ .id = owned_id, .name = name, .arguments = arguments } };
        },
        .tool_result => blk: {
            const p = try parsePayload(ToolResultPayload, a, payload);
            const id = tool_call_id orelse return error.InvalidHistory;
            const call_id = try allocator.dupe(u8, id);
            errdefer allocator.free(call_id);
            const output = try allocator.dupe(u8, p.output);
            break :blk .{ .tool_result = .{ .call_id = call_id, .output = output, .failed = p.failed } };
        },
        .summary => blk: {
            const p = try parsePayload(SummaryPayload, a, payload);
            break :blk .{ .summary = .{ .until = p.until, .text = try allocator.dupe(u8, p.text) } };
        },
        .turn_end => blk: {
            const p = try parsePayload(TurnEndPayload, a, payload);
            const reason: StopReason = if (std.mem.eql(u8, p.status, "completed"))
                .completed
            else if (std.mem.eql(u8, p.status, "cancelled"))
                .cancelled
            else if (std.mem.eql(u8, p.status, "max_iters"))
                .max_iters
            else if (std.mem.eql(u8, p.status, "failed"))
                .{ .failed = try allocator.dupe(u8, p.err orelse return error.InvalidHistory) }
            else
                return error.InvalidHistory;
            break :blk .{ .turn_end = reason };
        },
    };
}

fn parsePayload(comptime T: type, allocator: std.mem.Allocator, text: []const u8) Error!T {
    return std.json.parseFromSliceLeaky(T, allocator, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidHistory,
    };
}

// ---- 测试 ----

test "encodePart/decodePart：tool_call 与 turn_end(failed) 往返" {
    const allocator = std.testing.allocator;

    const call = Part{ .tool_call = .{ .id = "call_1", .name = "read", .arguments = "{\"path\":\"a\"}" } };
    const encoded_call = try encodePart(allocator, call);
    defer allocator.free(encoded_call.payload);
    try std.testing.expectEqualStrings("tool_call", encoded_call.kind);
    const decoded_call = try decodePart(allocator, encoded_call.kind, encoded_call.payload, encoded_call.tool_call_id);
    defer deinitPart(allocator, decoded_call);
    try std.testing.expectEqualStrings("call_1", decoded_call.tool_call.id);
    try std.testing.expectEqualStrings("read", decoded_call.tool_call.name);
    try std.testing.expectEqualStrings("{\"path\":\"a\"}", decoded_call.tool_call.arguments);

    const end = Part{ .turn_end = .{ .failed = "boom" } };
    const encoded_end = try encodePart(allocator, end);
    defer allocator.free(encoded_end.payload);
    const decoded_end = try decodePart(allocator, encoded_end.kind, encoded_end.payload, encoded_end.tool_call_id);
    defer deinitPart(allocator, decoded_end);
    try std.testing.expectEqualStrings("boom", decoded_end.turn_end.failed);

    const result = Part{ .tool_result = .{ .call_id = "call_2", .output = "out", .failed = true } };
    const encoded_result = try encodePart(allocator, result);
    defer allocator.free(encoded_result.payload);
    const decoded_result = try decodePart(allocator, encoded_result.kind, encoded_result.payload, encoded_result.tool_call_id);
    defer deinitPart(allocator, decoded_result);
    try std.testing.expectEqualStrings("call_2", decoded_result.tool_result.call_id);
    try std.testing.expectEqualStrings("out", decoded_result.tool_result.output);
    try std.testing.expect(decoded_result.tool_result.failed);
}
