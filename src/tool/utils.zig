//! 工具实现共用的辅助：参数解析、结果构造、路径边界、测试夹具。
//! read / write / grep / bash 都从这里取 helper，不重复造。

const std = @import("std");
const Tool = @import("root.zig").Tool;

const Json = std.json;
const Value = Json.Value;

// ---- 参数解析 ----

/// 每次调用解析一次 arguments（必需字段已由 dispatch 按 schema 校验）。
pub const Args = struct {
    parsed: std.json.Parsed(Value),

    pub fn init(allocator: std.mem.Allocator, call: Tool.Call) !Args {
        const parsed = std.json.parseFromSlice(Value, allocator, call.arguments, .{}) catch return error.Failed;
        return .{ .parsed = parsed };
    }

    pub fn deinit(self: *Args) void {
        self.parsed.deinit();
    }

    // 参数对象每次现取：Args 会按值返回/传递，缓存指向副本内部的指针会悬空。
    // ObjectMap 按值拷贝是安全的，它的条目仍指向 parse 的 arena。

    pub fn string(self: Args, name: []const u8) ?[]const u8 {
        const object = switch (self.parsed.value) {
            .object => |map| map,
            else => return null,
        };
        const value = object.get(name) orelse return null;
        return switch (value) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn boolean(self: Args, name: []const u8) ?bool {
        const object = switch (self.parsed.value) {
            .object => |map| map,
            else => return null,
        };
        const value = object.get(name) orelse return null;
        return switch (value) {
            .bool => |b| b,
            else => null,
        };
    }

    pub fn integer(self: Args, name: []const u8) ?i64 {
        const object = switch (self.parsed.value) {
            .object => |map| map,
            else => return null,
        };
        const value = object.get(name) orelse return null;
        return switch (value) {
            .integer => |n| n,
            else => null,
        };
    }
};

// ---- 结果构造 ----

pub fn result(allocator: std.mem.Allocator, call: Tool.Call, output: []const u8, failed: bool) Tool.Error!Tool.Result {
    return .{
        .call_id = try allocator.dupe(u8, call.id),
        .output = try allocator.dupe(u8, output),
        .failed = failed,
    };
}

// ---- 路径边界 ----

pub const ResolveError = error{ OutOfMemory, OutsideCwd };

/// 词法规范化后必须落在会话 cwd 内。`..` 逃逸、绝对路径指向别处都拒绝。
/// 相对 cwd（CLI 默认 "."）先锚到进程当前目录，否则前缀比较没有意义。
/// 只做路径规范化，不解析符号链接——cwd 内的软链指向外部时仍会生效，
/// 这是有意的简化，等需要更强隔离时再补。
pub fn resolveInCwd(allocator: std.mem.Allocator, env: Tool.Env, path: []const u8) ResolveError![]u8 {
    const base = blk: {
        if (std.fs.path.isAbsolute(env.cwd)) {
            break :blk std.fs.path.resolveAlloc(allocator, &.{env.cwd}) catch return error.OutOfMemory;
        }
        const process_cwd = std.process.currentPathAlloc(env.io, allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.OutsideCwd,
        };
        defer allocator.free(process_cwd);
        break :blk std.fs.path.resolveAlloc(allocator, &.{ process_cwd, env.cwd }) catch return error.OutOfMemory;
    };
    defer allocator.free(base);

    const resolved = std.fs.path.resolveAlloc(allocator, &.{ base, path }) catch return error.OutOfMemory;
    errdefer allocator.free(resolved);

    if (std.mem.eql(u8, resolved, base)) return resolved;

    // cwd 是根目录（"/"）时任何绝对路径都在范围内。
    const is_root = base.len == 1 and base[0] == std.fs.path.sep;
    if (!is_root) {
        if (!std.mem.startsWith(u8, resolved, base)) return error.OutsideCwd;
        if (resolved.len <= base.len or resolved[base.len] != std.fs.path.sep) return error.OutsideCwd;
    }
    return resolved;
}

// ---- 测试夹具 ----

/// 临时目录 + 绝对 cwd，工具测试用。
pub const Sandbox = struct {
    tmp: std.testing.TmpDir,
    cwd: []u8,

    pub fn init(allocator: std.mem.Allocator) !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        // TmpDir 建在 <process cwd>/.zig-cache/tmp/<随机名> 下，拼成绝对路径。
        const process_cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
        defer allocator.free(process_cwd);
        const cwd = try std.fs.path.resolveAlloc(allocator, &.{ process_cwd, std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
        return .{ .tmp = tmp, .cwd = cwd };
    }

    pub fn deinit(self: *Sandbox, allocator: std.mem.Allocator) void {
        allocator.free(self.cwd);
        self.tmp.cleanup();
    }

    pub fn env(self: Sandbox) Tool.Env {
        return .{ .io = std.testing.io, .cwd = self.cwd };
    }
};

pub fn expectResult(allocator: std.mem.Allocator, res: Tool.Result, output: []const u8, failed: bool) !void {
    defer allocator.free(res.call_id);
    defer allocator.free(res.output);
    try std.testing.expectEqual(failed, res.failed);
    try std.testing.expectEqualStrings(output, res.output);
}

test "resolveInCwd：前缀相同但不同目录不算越界内" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // /tmp/proj 与 /tmp/project 是不同目录
    try std.testing.expectError(error.OutsideCwd, resolveInCwd(a, .{ .io = std.testing.io, .cwd = "/tmp/proj" }, "../project/x"));
    try std.testing.expectEqualStrings("/tmp/proj/x", try resolveInCwd(a, .{ .io = std.testing.io, .cwd = "/tmp/proj" }, "x"));
    try std.testing.expectEqualStrings("/tmp/proj", try resolveInCwd(a, .{ .io = std.testing.io, .cwd = "/tmp/proj" }, "."));
}

test "resolveInCwd：cwd 为根目录时任意绝对路径都在范围内" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env: Tool.Env = .{ .io = std.testing.io, .cwd = "/" };
    try std.testing.expectEqualStrings("/tmp/x", try resolveInCwd(a, env, "/tmp/x"));
    try std.testing.expectEqualStrings("/", try resolveInCwd(a, env, "/"));
}
