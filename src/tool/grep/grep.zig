//! grep owns the session path boundary and response limits; ripgrep's Rust libraries scan files.
//! A borrowed callback keeps the ABI synchronous and avoids a subprocess or query index.

const std = @import("std");
const builtin = @import("builtin");
const Tool = @import("../root.zig").Tool;
const utils = @import("../utils.zig");
const grep_ffi = @import("grep_ffi.zig");

const max_grep_matches: usize = 200;
const max_grep_output_bytes: usize = 64 * 1024;
const max_grep_file_bytes: usize = 1024 * 1024;
const max_grep_matches_per_file: usize = 20;
const max_grep_line_bytes: usize = 2000;
const max_grep_workers: usize = 8;
const max_context_lines: i64 = 100;
const max_record_bytes: usize = std.fs.max_path_bytes + max_grep_line_bytes + 96;
const max_glob_wildcards: usize = 1;
const error_buffer_bytes: usize = 1024;
const search_time_limit_ms: u64 = 180_000;

pub const tool: Tool = .{
    .name = "grep",
    .description = "Search file contents to locate symbols, references, imports, configuration keys, errors, or TODOs; use read to inspect a known file. Every call MUST include pattern (regex), path (file or directory inside the session cwd), and glob (candidate-file filter). Directories are searched recursively; glob filters files, not directory traversal, so narrow path first. Example: {\"pattern\":\"TODO\",\"path\":\"src/tool\",\"glob\":\"*.zig\"}. Optional: fixed_strings=true matches literal text; context=N adds surrounding lines; matching is case-insensitive by default, with case_insensitive=false for exact case. Directory traversal skips hidden and ignore-excluded entries by default; include_hidden_and_ignored=true includes both within the same path/glob, without lifting binary, size, or fixed directory exclusions. Example: {\"pattern\":\"timeout\",\"path\":\"src/.config\",\"glob\":\"*.toml\",\"include_hidden_and_ignored\":true}. Each search has a 3-minute cooperative budget, 100,000 traversal entries, 10,000 files, and 64 MiB total input; one blocking filesystem or regex operation may overrun the budget. Limits produce incomplete or truncated results, not proof of no matches. Narrow path/glob and check hidden/ignore filtering before retrying; enable inclusion only in that narrowed scope when needed.",
    .risk = .read,
    .parameters = .{
        .properties = &.{
            .{ .name = "pattern", .kind = .string, .description = "Required regular expression to search for; set fixed_strings=true for literal text." },
            .{ .name = "path", .kind = .string, .description = "Required. A single file, or a directory scanned recursively inside the session cwd; keep it narrow." },
            .{ .name = "glob", .kind = .string, .description = "Required. Filter paths relative to a directory path, or relative to session cwd for a single-file path. * can cross directory separators; at most one **; prefix ! to exclude. Does not prune directory traversal." },
            .{ .name = "fixed_strings", .kind = .boolean, .description = "Optional. Treat pattern as literal text instead of a regex." },
            .{ .name = "context", .kind = .integer, .description = "Optional. Include this many surrounding lines on each side; defaults to 0, maximum 100." },
            .{ .name = "case_insensitive", .kind = .boolean, .description = "Match without case sensitivity; defaults to true." },
            .{ .name = "include_hidden_and_ignored", .kind = .boolean, .description = "Optional. Include hidden paths and ignore-excluded files together; still confined to the required path and glob. Defaults to false." },
        },
        .required = &.{ "pattern", "path", "glob" },
    },
    .invoke_fn = invoke,
};

const SearchOutput = struct {
    allocator: std.mem.Allocator,
    output: std.ArrayList(u8) = .empty,
    record_buffer: [max_record_bytes]u8 = undefined,
    entries: usize = 0,
    more: bool = false,
    truncated: bool = false,
    timed_out: bool = false,
    out_of_memory: bool = false,
};

fn invoke(context: *anyopaque, allocator: std.mem.Allocator, call: Tool.Call, env: Tool.Env) Tool.Error!Tool.Result {
    _ = context;
    var args = utils.Args.init(allocator, call) catch return error.Failed;
    defer args.deinit();

    const pattern = args.string("pattern") orelse return error.Failed;
    if (pattern.len == 0) {
        return utils.result(allocator, call, "pattern must not be empty", true);
    }
    const path = args.string("path") orelse return error.Failed;
    const glob = args.string("glob") orelse return error.Failed;
    if (path.len == 0) {
        return utils.result(allocator, call, "path must be a file or directory within the session cwd", true);
    }
    if (glob.len == 0) {
        return utils.result(allocator, call, "glob must not be empty", true);
    }
    if (std.mem.count(u8, glob, "**") > max_glob_wildcards) {
        return utils.result(allocator, call, "glob may contain at most one ** wildcard; narrow the search scope", true);
    }

    const case_insensitive = args.boolean("case_insensitive") orelse true;
    const fixed_strings = args.boolean("fixed_strings") orelse false;
    const include_hidden_and_ignored = args.boolean("include_hidden_and_ignored") orelse false;
    const context_lines = clampContext(args.integer("context") orelse 0);

    const resolved = utils.resolveInCwd(allocator, env, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutsideCwd => return utils.result(allocator, call, "path is outside the session cwd", true),
    };
    defer allocator.free(resolved);

    const base = utils.resolveInCwd(allocator, env, ".") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OutsideCwd => return utils.result(allocator, call, "path is outside the session cwd", true),
    };
    defer allocator.free(base);

    const root_stat = std.Io.Dir.cwd().statFile(env.io, resolved, .{}) catch |err| switch (err) {
        error.FileNotFound => return utils.result(allocator, call, "no such path", true),
        else => return utils.result(allocator, call, @errorName(err), true),
    };
    const is_file = root_stat.kind == .file;
    const search_root = if (is_file) (std.fs.path.dirname(resolved) orelse ".") else resolved;
    var directory = std.Io.Dir.cwd().openDir(env.io, search_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return utils.result(allocator, call, "no such directory", true),
        else => return utils.result(allocator, call, @errorName(err), true),
    };
    defer directory.close(env.io);

    var output: SearchOutput = .{ .allocator = allocator };
    defer output.output.deinit(allocator);
    const request: grep_ffi.Request = .{
        .root = resolved.ptr,
        .root_len = resolved.len,
        .base = base.ptr,
        .base_len = base.len,
        .pattern = pattern.ptr,
        .pattern_len = pattern.len,
        .glob = glob.ptr,
        .glob_len = glob.len,
        .fixed_strings = @intFromBool(fixed_strings),
        .case_insensitive = @intFromBool(case_insensitive),
        .include_hidden_and_ignored = @intFromBool(include_hidden_and_ignored),
        .worker_count = if (builtin.single_threaded) 1 else @intCast(@min(std.Thread.getCpuCount() catch 1, max_grep_workers)),
        .time_limit_ms = search_time_limit_ms,
        .context = context_lines,
        .max_matches_per_file = max_grep_matches_per_file,
        .max_file_bytes = max_grep_file_bytes,
        .batch_size = 16,
    };
    const sink: grep_ffi.Sink = .{ .context = &output, .emit = emitRecord };
    var error_buffer: [error_buffer_bytes]u8 = undefined;
    var error_len: usize = 0;
    const status = grep_ffi.mi_harness_grep(&request, &sink, &error_buffer, error_buffer.len, &error_len);
    if (output.out_of_memory) return error.OutOfMemory;
    if (status < 0) {
        return utils.result(allocator, call, error_buffer[0..error_len], true);
    }

    if (output.entries == 0 and !output.timed_out and !output.truncated and !output.more) {
        return utils.result(allocator, call, "no matches", false);
    }
    if (output.timed_out or output.truncated or output.more) {
        if (output.timed_out) try output.output.appendSlice(allocator, "[incomplete: search time or work budget reached]\n");
        if (output.truncated or output.more) try output.output.appendSlice(allocator, "[truncated: more matches exist]\n");

        const advice = if (include_hidden_and_ignored)
            "Recovery: narrow path or glob and retry; hidden and ignored entries are already included subject to fixed exclusions, so inspect the target hidden/ignored subtree instead of widening the search.\n"
        else
            "Recovery: narrow path or glob and retry; check whether hidden paths or ignore rules skip the target files, and use include_hidden_and_ignored=true only within that narrowed scope if needed.\n";
        try output.output.appendSlice(allocator, advice);
    }
    const call_id = try allocator.dupe(u8, call.id);
    errdefer allocator.free(call_id);
    return .{
        .call_id = call_id,
        .output = try output.output.toOwnedSlice(allocator),
        .failed = false,
    };
}

fn emitRecord(context: *anyopaque, record: *const grep_ffi.Record) callconv(.c) i32 {
    const output: *SearchOutput = @ptrCast(@alignCast(context));
    const kind = record.kind;
    if (kind == .file_limit) {
        output.more = true;
        return 0;
    }
    if (kind == .time_limit) {
        output.timed_out = true;
        return 1;
    }
    if (kind == .context_break) {
        if (output.output.items.len == 0) return 0;
        if (output.output.items.len + 3 > max_grep_output_bytes) {
            output.truncated = true;
            return 1;
        }
        output.output.appendSlice(output.allocator, "--\n") catch {
            output.out_of_memory = true;
            return -1;
        };
        return 0;
    }

    const path = record.path[0..record.path_len];
    const line = if (record.line_len == 0) "" else record.line[0..record.line_len];
    const display_line = clampLine(line);
    const ellipsis = if (display_line.len < line.len) "…" else "";
    const formatted = switch (kind) {
        .match => std.fmt.bufPrint(&output.record_buffer, "{s}:{d}: {s}{s}\n", .{ path, record.line_number, display_line, ellipsis }),
        .context => std.fmt.bufPrint(&output.record_buffer, "{s}-{d}- {s}{s}\n", .{ path, record.line_number, display_line, ellipsis }),
        .context_break, .file_limit, .time_limit => unreachable,
    } catch {
        output.truncated = true;
        return 1;
    };
    if (output.entries >= max_grep_matches or formatted.len > max_grep_output_bytes - output.output.items.len) {
        output.truncated = true;
        return 1;
    }
    output.output.appendSlice(output.allocator, formatted) catch {
        output.out_of_memory = true;
        return -1;
    };
    output.entries += 1;
    return 0;
}

fn clampContext(value: i64) usize {
    if (value <= 0) return 0;
    return @intCast(@min(value, max_context_lines));
}

fn clampLine(text: []const u8) []const u8 {
    if (text.len <= max_grep_line_bytes) return text;
    var end = max_grep_line_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

// 必填范围参数共同限制搜索树，默认匹配保留大小写不同的行。
test "grep：path 和 glob 限定范围，默认大小写不敏感" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    try sandbox.tmp.dir.createDirPath(std.testing.io, "src");
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/a.zig", .data = "Needle here\n" });
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/b.txt", .data = "needle elsewhere\n" });
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.zig", .data = "needle outside path\n" });
    const result = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\"src\",\"glob\":\"*.zig\"}" }, sandbox.env());
    defer std.testing.allocator.free(result.call_id);
    defer std.testing.allocator.free(result.output);
    try std.testing.expectEqualStrings("src/a.zig:1: Needle here\n", result.output);
}

// 显式关闭 case_insensitive 可精确搜索大小写敏感的标识符。
test "grep：case_insensitive 可关闭" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "Needle\nneedle\n" });
    const exact = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"NEEDLE\",\"path\":\".\",\"glob\":\"*.zig\",\"case_insensitive\":false}" }, sandbox.env());
    defer std.testing.allocator.free(exact.call_id);
    defer std.testing.allocator.free(exact.output);
    try std.testing.expectEqualStrings("no matches", exact.output);
}

// fixed_strings 将元字符按字面量匹配，context 便于检查命中处代码。
test "grep：fixed_strings 和 context" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "before\na.b\nafter\naxb\n" });
    const result = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"a.b\",\"path\":\".\",\"glob\":\"*.zig\",\"fixed_strings\":true,\"context\":1}" }, sandbox.env());
    defer std.testing.allocator.free(result.call_id);
    defer std.testing.allocator.free(result.output);
    try std.testing.expectEqualStrings("a.zig-1- before\na.zig:2: a.b\na.zig-3- after\n", result.output);
}

// include_hidden_and_ignored 一次同时关闭两种默认过滤。
test "grep：include_hidden_and_ignored 扩展搜索范围" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".gitignore", .data = "ignored/\n" });
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "visible.zig", .data = "needle visible\n" });
    try sandbox.tmp.dir.createDirPath(std.testing.io, "ignored");
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ignored/hidden.zig", .data = "needle ignored\n" });
    try sandbox.tmp.dir.createDirPath(std.testing.io, ".hidden");
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".hidden/hidden.zig", .data = "needle hidden\n" });
    const ordinary = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\".\",\"glob\":\"*.zig\"}" }, sandbox.env());
    defer std.testing.allocator.free(ordinary.call_id);
    defer std.testing.allocator.free(ordinary.output);
    try std.testing.expectEqualStrings("visible.zig:1: needle visible\n", ordinary.output);
    const expanded = try tool.invoke(std.testing.allocator, .{ .id = "c2", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\".\",\"glob\":\"*.zig\",\"include_hidden_and_ignored\":true}" }, sandbox.env());
    defer std.testing.allocator.free(expanded.call_id);
    defer std.testing.allocator.free(expanded.output);
    try std.testing.expect(std.mem.indexOf(u8, expanded.output, ".hidden/hidden.zig:1: needle hidden\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded.output, "ignored/hidden.zig:1: needle ignored\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded.output, "visible.zig:1: needle visible\n") != null);
}

// glob 排除匹配文件，但不会越过 .gitignore 纳入被忽略的文件。
test "grep：glob exclusion 和 ignore 同时生效" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".gitignore", .data = "ignored.zig\n" });
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ignored.zig", .data = "needle ignored\n" });
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "needle a\n" });
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.zig", .data = "needle b\n" });
    const result = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\".\",\"glob\":\"!a.zig\"}" }, sandbox.env());
    defer std.testing.allocator.free(result.call_id);
    defer std.testing.allocator.free(result.output);
    try std.testing.expectEqualStrings("b.zig:1: needle b\n", result.output);
}

// 每次调用读取当前文件，超大文件仍不会被搜索。
test "grep：读取最新文件且跳过超大文件" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "ordinary\n" });
    const before = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\".\",\"glob\":\"*.txt\"}" }, sandbox.env());
    defer std.testing.allocator.free(before.call_id);
    defer std.testing.allocator.free(before.output);
    try std.testing.expectEqualStrings("no matches", before.output);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "needle\n" });
    const after = try tool.invoke(std.testing.allocator, .{ .id = "c2", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\".\",\"glob\":\"*.txt\"}" }, sandbox.env());
    defer std.testing.allocator.free(after.call_id);
    defer std.testing.allocator.free(after.output);
    try std.testing.expectEqualStrings("a.txt:1: needle\n", after.output);
    var large: std.ArrayList(u8) = .empty;
    defer large.deinit(std.testing.allocator);
    try large.appendSlice(std.testing.allocator, "needle\n");
    for (0..max_grep_file_bytes) |_| try large.append(std.testing.allocator, 'x');
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "large.txt", .data = large.items });
    const oversized = try tool.invoke(std.testing.allocator, .{ .id = "c3", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\".\",\"glob\":\"large.txt\"}" }, sandbox.env());
    defer std.testing.allocator.free(oversized.call_id);
    defer std.testing.allocator.free(oversized.output);
    try std.testing.expectEqualStrings("no matches", oversized.output);
}

// 全局命中数超过配额时返回有序前缀并标记结果不完整。
test "grep：超过全局输出配额时截断" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    for (0..max_grep_matches_per_file) |_| try body.appendSlice(std.testing.allocator, "needle\n");
    var name_buffer: [16]u8 = undefined;
    for (0..11) |index| {
        const name = try std.fmt.bufPrint(&name_buffer, "f{d:0>2}.txt", .{index});
        try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = body.items });
    }
    const result = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\".\",\"glob\":\"*.txt\"}" }, sandbox.env());
    defer std.testing.allocator.free(result.call_id);
    defer std.testing.allocator.free(result.output);
    var lines = std.mem.splitScalar(u8, result.output, '\n');
    var record_buffer: [64]u8 = undefined;
    for (0..max_grep_matches) |index| {
        const expected = try std.fmt.bufPrint(&record_buffer, "f{d:0>2}.txt:{d}: needle", .{
            index / max_grep_matches_per_file,
            index % max_grep_matches_per_file + 1,
        });
        try std.testing.expectEqualStrings(expected, lines.next() orelse return error.TestUnexpectedResult);
    }
    try std.testing.expect(std.mem.indexOf(u8, result.output, "f10.txt:") == null);
}

// 非法正则或超出会话 cwd 的路径必须显式失败。
test "grep：拒绝非法正则和 cwd 越界" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    const invalid = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"(?=needle)\",\"path\":\".\",\"glob\":\"**/*\"}" }, sandbox.env());
    defer std.testing.allocator.free(invalid.call_id);
    defer std.testing.allocator.free(invalid.output);
    try std.testing.expect(invalid.failed);
    const outside = try tool.invoke(std.testing.allocator, .{ .id = "c2", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\"../outside\",\"glob\":\"**/*\"}" }, sandbox.env());
    defer std.testing.allocator.free(outside.call_id);
    defer std.testing.allocator.free(outside.output);
    try std.testing.expectEqualStrings("path is outside the session cwd", outside.output);
}

// 空路径和过多 globstar 不得扩大到没有明确边界的递归搜索。
test "grep：拒绝空路径和过宽 glob" {
    var sandbox = try utils.Sandbox.init(std.testing.allocator);
    defer sandbox.deinit(std.testing.allocator);
    const empty_path = try tool.invoke(std.testing.allocator, .{ .id = "c1", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\"\",\"glob\":\"*.zig\"}" }, sandbox.env());
    defer std.testing.allocator.free(empty_path.call_id);
    defer std.testing.allocator.free(empty_path.output);
    try std.testing.expect(empty_path.failed);
    const broad_glob = try tool.invoke(std.testing.allocator, .{ .id = "c2", .name = "grep", .arguments = "{\"pattern\":\"needle\",\"path\":\".\",\"glob\":\"**/**/**/**/**\"}" }, sandbox.env());
    defer std.testing.allocator.free(broad_glob.call_id);
    defer std.testing.allocator.free(broad_glob.output);
    try std.testing.expect(broad_glob.failed);
    try std.testing.expect(std.mem.indexOf(u8, broad_glob.output, "one") != null);
}
