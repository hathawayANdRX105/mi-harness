//! write：写会话 cwd 内的文件，父目录不存在就补齐，整文件覆盖。

const std = @import("std");
const Tool = @import("root.zig").Tool;
const utils = @import("utils.zig");

pub const tool: Tool = .{
    .name = "write",
    .description = "Write a file inside the session working directory, creating parent directories.",
    .risk = .write,
    .parameters = .{
        .properties = &.{
            .{ .name = "path", .kind = .string, .description = "File path, relative to the session cwd." },
            .{ .name = "content", .kind = .string, .description = "Full file content (overwrites)." },
        },
        .required = &.{ "path", "content" },
    },
    .invoke_fn = invoke,
};

fn invoke(context: *anyopaque, allocator: std.mem.Allocator, call: Tool.Call, env: Tool.Env) Tool.Error!Tool.Result {
    _ = context;
    var args = utils.Args.init(allocator, call) catch return error.Failed;
    defer args.deinit();

    const path = args.string("path") orelse return error.Failed;
    const content = args.string("content") orelse return error.Failed;

    const resolved = utils.resolveInCwd(allocator, env, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutsideCwd => return utils.result(allocator, call, "path is outside the session cwd", true),
    };
    defer allocator.free(resolved);

    if (std.fs.path.dirname(resolved)) |parent| {
        std.Io.Dir.cwd().createDirPath(env.io, parent) catch |err| return utils.result(allocator, call, @errorName(err), true);
    }

    const file = std.Io.Dir.createFileAbsolute(env.io, resolved, .{}) catch |err| return utils.result(allocator, call, @errorName(err), true);
    defer file.close(env.io);
    file.writeStreamingAll(env.io, content) catch |err| return utils.result(allocator, call, @errorName(err), true);

    const output = try std.fmt.allocPrint(allocator, "wrote {d} bytes to {s}", .{ content.len, path });
    return .{ .call_id = try allocator.dupe(u8, call.id), .output = output, .failed = false };
}

test "write：写入并补父目录，越界拒绝" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);

    const res = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "write", .arguments = "{\"path\":\"sub/dir/b.txt\",\"content\":\"hi\"}" }, sandbox.env());
    try utils.expectResult(std.testing.allocator, res, "wrote 2 bytes to sub/dir/b.txt", false);

    const written = try sandbox.tmp.dir.readFileAlloc(std.testing.io, "sub/dir/b.txt", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(written);
    try std.testing.expectEqualStrings("hi", written);

    const escape = try tool.invoke(std.testing.allocator, .{ .id = "c2", .name = "write", .arguments = "{\"path\":\"../x.txt\",\"content\":\"no\"}" }, sandbox.env());
    try utils.expectResult(std.testing.allocator, escape, "path is outside the session cwd", true);
}
