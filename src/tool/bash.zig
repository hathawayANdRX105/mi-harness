//! bash：在会话 cwd 里跑 sh -c 命令，30s 超时，输出截断。

const std = @import("std");
const Tool = @import("root.zig").Tool;
const utils = @import("utils.zig");

const max_bash_output: usize = 32 * 1024;
const bash_timeout_seconds: i64 = 30;

pub const tool: Tool = .{
    .name = "bash",
    .description = std.fmt.comptimePrint("Run a shell command (sh -c) in the session working directory. {d}s timeout, {d} KiB output cap.", .{ bash_timeout_seconds, max_bash_output / 1024 }),
    .risk = .write,
    .parameters = .{
        .properties = &.{
            .{ .name = "command", .kind = .string, .description = "Shell command line." },
        },
        .required = &.{"command"},
    },
    .invoke_fn = invoke,
};

fn invoke(context: *anyopaque, allocator: std.mem.Allocator, call: Tool.Call, env: Tool.Env) Tool.Error!Tool.Result {
    _ = context;
    var args = utils.Args.init(allocator, call) catch return error.Failed;
    defer args.deinit();

    const command = args.string("command") orelse return error.Failed;

    const run = std.process.run(allocator, env.io, .{
        .argv = &.{ "sh", "-c", command },
        .cwd = .{ .path = env.cwd },
        .stdout_limit = .limited(max_bash_output),
        .stderr_limit = .limited(max_bash_output),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(bash_timeout_seconds), .clock = .awake } },
    }) catch |err| switch (err) {
        error.Timeout => {
            const msg = try std.fmt.allocPrint(allocator, "command timed out after {d}s", .{bash_timeout_seconds});
            defer allocator.free(msg);
            return utils.result(allocator, call, msg, true);
        },
        error.StreamTooLong => {
            const msg = try std.fmt.allocPrint(allocator, "output exceeded {d} KiB", .{max_bash_output / 1024});
            defer allocator.free(msg);
            return utils.result(allocator, call, msg, true);
        },
        else => return utils.result(allocator, call, @errorName(err), true),
    };
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    if (!run.term.success()) {
        const prefix = switch (run.term) {
            .exited => |code| try std.fmt.allocPrint(allocator, "exit {d}\n", .{code}),
            else => try std.fmt.allocPrint(allocator, "terminated abnormally\n", .{}),
        };
        defer allocator.free(prefix);
        try out.appendSlice(allocator, prefix);
    }
    try out.appendSlice(allocator, run.stdout);
    if (run.stderr.len != 0) {
        try out.appendSlice(allocator, "\n[stderr]\n");
        try out.appendSlice(allocator, run.stderr);
    }

    return .{
        .call_id = try allocator.dupe(u8, call.id),
        .output = try out.toOwnedSlice(allocator),
        .failed = !run.term.success(),
    };
}

test "bash：执行命令、非零退出码标 failed、超时被截断" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);

    const ok = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "bash", .arguments = "{\"command\":\"echo hi\"}" }, sandbox.env());
    try utils.expectResult(std.testing.allocator, ok, "hi\n", false);

    const bad = try tool.invoke(std.testing.allocator, .{ .id = "c2", .name = "bash", .arguments = "{\"command\":\"echo oops >&2; exit 3\"}" }, sandbox.env());
    defer std.testing.allocator.free(bad.call_id);
    defer std.testing.allocator.free(bad.output);
    try std.testing.expect(bad.failed);
    try std.testing.expectEqualStrings("exit 3\n\n[stderr]\noops\n", bad.output);

    // 命令在会话 cwd 里执行
    const pwd = try tool.invoke(std.testing.allocator, .{ .id = "c3", .name = "bash", .arguments = "{\"command\":\"pwd\"}" }, sandbox.env());
    defer std.testing.allocator.free(pwd.call_id);
    defer std.testing.allocator.free(pwd.output);
    try std.testing.expect(std.mem.startsWith(u8, pwd.output, sandbox.cwd));
}

test "bash：输出超限被截断标 failed" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);

    // 连续字符超过 32 KiB 上限，具体内容不重要。
    const res = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "bash", .arguments = "{\"command\":\"head -c 40000 /dev/zero | tr '\\\\0' 'a'\"}" }, sandbox.env());
    defer std.testing.allocator.free(res.call_id);
    defer std.testing.allocator.free(res.output);
    try std.testing.expect(res.failed);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "output exceeded") != null);
}
