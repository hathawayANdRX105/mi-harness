//! grep：在会话 cwd 下递归搜字面子串（无正则），带行号输出。

const std = @import("std");
const Tool = @import("root.zig").Tool;
const utils = @import("utils.zig");

const max_grep_matches: usize = 200;
const max_grep_output_bytes: usize = 64 * 1024;
const max_grep_file_bytes: usize = 1024 * 1024;

/// 遍历时整棵跳过的目录名。
const skipped_dirs = [_][]const u8{ ".git", "node_modules", "zig-cache", ".zig-cache" };

pub const tool: Tool = .{
    .name = "grep",
    .description = "Search files under the session cwd for a literal substring (no regex).",
    .risk = .read,
    .parameters = .{
        .properties = &.{
            .{ .name = "pattern", .kind = .string, .description = "Literal text to search for, case-sensitive." },
            .{ .name = "path", .kind = .string, .description = "Directory to search, relative to the session cwd. Defaults to the cwd." },
        },
        .required = &.{"pattern"},
    },
    .invoke_fn = invoke,
};

fn invoke(context: *anyopaque, allocator: std.mem.Allocator, call: Tool.Call, env: Tool.Env) Tool.Error!Tool.Result {
    _ = context;
    var args = utils.Args.init(allocator, call) catch return error.Failed;
    defer args.deinit();

    const pattern = args.string("pattern") orelse return error.Failed;
    const path = args.string("path") orelse ".";

    const resolved = utils.resolveInCwd(allocator, env, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutsideCwd => return utils.result(allocator, call, "path is outside the session cwd", true),
    };
    defer allocator.free(resolved);

    // 显示路径的基准必须和 resolved 同一个锚：resolveInCwd 把相对 cwd
    // 锚到进程目录，base 也得走同一条路（传 "." 直接得到锚定后的 cwd）。
    // 不能用 resolveAlloc(&.{env.cwd})——那是纯词法操作，cwd="." 时返回 "."，
    // 显示前缀就整体错位。
    const base = utils.resolveInCwd(allocator, env, ".") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutsideCwd => return utils.result(allocator, call, "path is outside the session cwd", true),
    };
    defer allocator.free(base);

    var dir = std.Io.Dir.cwd().openDir(env.io, resolved, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return utils.result(allocator, call, "no such directory", true),
        else => return utils.result(allocator, call, @errorName(err), true),
    };
    defer dir.close(env.io);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var matches: usize = 0;
    var truncated = false;

    var walker = dir.walk(allocator) catch return error.OutOfMemory;
    defer walker.deinit();

    while (true) {
        const entry = walker.next(env.io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break,
        } orelse break;

        if (entry.kind == .directory) {
            if (isSkippedDir(entry.basename)) walker.leave(env.io);
            continue;
        }
        if (entry.kind != .file) continue;

        const stat = entry.dir.statFile(env.io, entry.basename, .{}) catch continue;
        if (stat.size > max_grep_file_bytes) continue;

        const file = entry.dir.openFile(env.io, entry.basename, .{}) catch continue;
        defer file.close(env.io);

        var reader_buffer: [8 * 1024]u8 = undefined;
        var reader = file.reader(env.io, &reader_buffer);
        const contents = reader.interface.allocRemaining(allocator, .limited(max_grep_file_bytes)) catch continue;
        defer allocator.free(contents);

        // 二进制文件（含 NUL）跳过，避免把图片内容当文本行打出去。
        if (std.mem.indexOfScalar(u8, contents, 0) != null) continue;

        var line_number: usize = 0;
        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            line_number += 1;
            if (std.mem.indexOf(u8, line, pattern) == null) continue;

            if (matches >= max_grep_matches or out.items.len >= max_grep_output_bytes) {
                truncated = true;
                break;
            }
            matches += 1;

            const relative = relativePath(allocator, base, resolved, entry.path) catch return error.OutOfMemory;
            defer allocator.free(relative);
            try out.appendSlice(allocator, relative);
            const suffix = try std.fmt.allocPrint(allocator, ":{d}: {s}\n", .{ line_number, line });
            defer allocator.free(suffix);
            try out.appendSlice(allocator, suffix);
        }
        if (truncated) break;
    }

    if (matches == 0) return utils.result(allocator, call, "no matches", false);
    if (truncated) try out.appendSlice(allocator, "[truncated: more matches exist]\n");

    return .{
        .call_id = try allocator.dupe(u8, call.id),
        .output = try out.toOwnedSlice(allocator),
        .failed = false,
    };
}

fn isSkippedDir(basename: []const u8) bool {
    for (skipped_dirs) |name| if (std.mem.eql(u8, basename, name)) return true;
    return false;
}

/// 把遍历到的相对路径还原成「相对会话 cwd」的显示路径。
/// root 由 resolveInCwd 保证以 base 开头（或相等）；base 可能是 "/"（cwd 为根），
/// 所以剥掉 base 后再去掉一个前导分隔符，两种情形都对。
fn relativePath(allocator: std.mem.Allocator, base: []const u8, root: []const u8, entry_path: []const u8) ![]u8 {
    if (std.mem.eql(u8, root, base)) return allocator.dupe(u8, entry_path);
    var rest = root[base.len..];
    if (rest.len != 0 and rest[0] == std.fs.path.sep) rest = rest[1..];
    return std.fs.path.join(allocator, &.{ rest, entry_path });
}

test "grep：子串命中带行号，跳过二进制与 .git" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);

    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "alpha\nneedle here\nbeta\n" });
    try sandbox.tmp.dir.createDirPath(std.testing.io, ".git");
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/x.txt", .data = "needle\n" });
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin.dat", .data = "needle\x00tail" });

    const res = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"needle\"}" }, sandbox.env());
    defer std.testing.allocator.free(res.call_id);
    defer std.testing.allocator.free(res.output);

    try std.testing.expect(!res.failed);
    try std.testing.expectEqualStrings("a.txt:2: needle here\n", res.output);
}

test "grep：搜子目录时显示路径相对会话 cwd" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);

    try sandbox.tmp.dir.createDirPath(std.testing.io, "sub");
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/b.txt", .data = "needle\n" });

    const res = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\"sub\"}" }, sandbox.env());
    defer std.testing.allocator.free(res.call_id);
    defer std.testing.allocator.free(res.output);

    // 不是绝对路径、也不是 root[base.len+1..] 之类的错位前缀。
    try std.testing.expect(!res.failed);
    try std.testing.expectEqualStrings("sub/b.txt:1: needle\n", res.output);

    const none = try tool.invoke(std.testing.allocator, .{ .id = "c2", .name = "grep", .arguments = "{\"pattern\":\"zzz-no-such-needle\"}" }, sandbox.env());
    defer std.testing.allocator.free(none.call_id);
    defer std.testing.allocator.free(none.output);
    try std.testing.expect(!none.failed);
    try std.testing.expectEqualStrings("no matches", none.output);
}
