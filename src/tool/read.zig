//! read：读会话 cwd 内的文本文件，超限截断并注明。

const std = @import("std");
const Tool = @import("root.zig").Tool;
const utils = @import("utils.zig");

const max_read_bytes: usize = 256 * 1024;

pub const tool: Tool = .{
    .name = "read",
    .description = "Read a text file inside the session working directory.",
    .risk = .read,
    .parameters = .{
        .properties = &.{
            .{ .name = "path", .kind = .string, .description = "File path, relative to the session cwd." },
        },
        .required = &.{"path"},
    },
    .invoke_fn = invoke,
};

fn invoke(context: *anyopaque, allocator: std.mem.Allocator, call: Tool.Call, env: Tool.Env) Tool.Error!Tool.Result {
    _ = context;
    var args = utils.Args.init(allocator, call) catch return error.Failed;
    defer args.deinit();

    const path = args.string("path") orelse return error.Failed;
    const resolved = utils.resolveInCwd(allocator, env, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutsideCwd => return utils.result(allocator, call, "path is outside the session cwd", true),
    };
    defer allocator.free(resolved);

    const file = std.Io.Dir.cwd().openFile(env.io, resolved, .{}) catch |err| switch (err) {
        error.FileNotFound => return utils.result(allocator, call, "no such file", true),
        else => return utils.result(allocator, call, @errorName(err), true),
    };
    defer file.close(env.io);

    const stat = file.stat(env.io) catch |err| return utils.result(allocator, call, @errorName(err), true);
    if (stat.kind == .directory) return utils.result(allocator, call, "path is a directory", true);

    const want: usize = @intCast(@min(stat.size, max_read_bytes));
    var reader_buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(env.io, &reader_buffer);
    const contents = reader.interface.allocRemaining(allocator, .limited(want)) catch |err| switch (err) {
        error.StreamTooLong => return utils.result(allocator, call, "file grew while reading", true),
        else => return utils.result(allocator, call, @errorName(err), true),
    };
    defer allocator.free(contents);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, contents);
    if (stat.size > max_read_bytes) {
        const note = try std.fmt.allocPrint(allocator, "\n\n[truncated: file exceeds {d} KiB]", .{max_read_bytes / 1024});
        defer allocator.free(note);
        try out.appendSlice(allocator, note);
    }

    return .{
        .call_id = try allocator.dupe(u8, call.id),
        .output = try out.toOwnedSlice(allocator),
        .failed = false,
    };
}

test "read：读出文件内容，越界与不存在都拒绝" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);

    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hello\nworld\n" });

    const ok = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a.txt\"}" }, sandbox.env());
    try utils.expectResult(std.testing.allocator, ok, "hello\nworld\n", false);

    const missing = try tool.invoke(std.testing.allocator, .{ .id = "c2", .name = "read", .arguments = "{\"path\":\"nope.txt\"}" }, sandbox.env());
    try utils.expectResult(std.testing.allocator, missing, "no such file", true);

    const escape = try tool.invoke(std.testing.allocator, .{ .id = "c3", .name = "read", .arguments = "{\"path\":\"../../etc/passwd\"}" }, sandbox.env());
    try utils.expectResult(std.testing.allocator, escape, "path is outside the session cwd", true);
}
