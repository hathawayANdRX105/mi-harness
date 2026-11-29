//! 配置加载入口。
//!
//! 分层（优先级低 → 高，后者覆盖前者）：
//!   L0 内置默认        （Config 字段默认值）
//!   L1 用户 ZON 文件   （$KYMIDO_HOME/config.zon，或 KYMIDO_CONFIG_CONTENT 内联）
//!   L2 项目 ZON 文件   （./.kymido.zon；禁止设 base_url / api_key_env）
//!   L3 环境变量        （KYMIDO_BASE_URL、KYMIDO_MAX_ITERS……）
//!   L4 命令行参数      （--base-url、--max-iters……）
//!
//! 当前是「单渠道多模型」：一个 base_url + api_key_env（渠道），
//! 一个模型名列表 models，当前用 models[0]。
//! 每层解析成 Partial（字段全为 optional），从而能区分「未设置」与
//! 「显式设为默认值」；overwrite 只覆盖该层真正设置的字段。

const std = @import("std");
const file = @import("file.zig");
const env = @import("env.zig");
const arg = @import("arg.zig");

/// 内置默认模型名（models 未配置时使用）。
pub const default_model = "gpt-4o-mini";

/// 静态配置。
pub const Config = struct {
    /// 模型 API 端点（OpenAI 兼容的 /chat/completions 基地址）。
    base_url: []const u8 = "https://api.openai.com/v1",
    /// 存放 API key 的环境变量名（密钥本身不入库）。
    api_key_env: []const u8 = env.api_key,
    /// 可用模型名列表（单渠道多模型）；当前使用 models[0]。
    models: []const []const u8 = &.{default_model},
    /// 单次 turn 内最大的模型请求次数（防止无限循环）。
    max_iters: u32 = 8,

    /// 当前使用的模型名（单渠道多模型：取 models[0]）。
    /// 列表为空或首项为空时返回 null，由调用方报错，避免静默使用空模型名。
    pub fn currentModel(self: Config) ?[]const u8 {
        if (self.models.len == 0) return null;
        if (self.models[0].len == 0) return null;
        return self.models[0];
    }

    /// 非空校验：空 base_url / api_key_env 会在运行时变成难以理解的错误。
    pub fn validate(self: Config) !void {
        if (self.base_url.len == 0) return error.InvalidConfig;
        if (self.api_key_env.len == 0) return error.InvalidConfig;
    }
};

/// 单层的贡献：只有该层设置的字段才非空。
pub const Partial = struct {
    base_url: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    models: ?[]const []const u8 = null,
    max_iters: ?u32 = null,
};

/// 配置字段标识。
pub const Field = enum { base_url, api_key_env, models, max_iters };

/// 字段绑定：一个配置字段对应的环境变量名与命令行标志
/// （留空表示该层不支持此字段）。env 层与 arg 层共用这张表。
pub const FieldBinding = struct {
    field: Field,
    env_var: []const u8 = "",
    cli_flag: []const u8 = "",
};

/// 单一注册表。新增配置项 = 在此加一条 + 在 Config/Partial 加字段。
/// models 是列表，只从 ZON 配，故 env_var/cli_flag 留空。
pub const registry = [_]FieldBinding{
    .{ .field = .base_url, .env_var = env.base_url, .cli_flag = arg.base_url },
    .{ .field = .api_key_env, .env_var = env.api_key_env, .cli_flag = arg.api_key_env },
    .{ .field = .max_iters, .env_var = env.max_iters, .cli_flag = arg.max_iters },
    .{ .field = .models },
};

/// 加载并合并所有层。所有内存从 `allocator` 分配（传 arena，
/// 让 Config 借用的字符串与 Config 生命周期一致）。
pub fn load(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, args: std.process.Args) !Config {
    var cfg: Config = .{};
    if (try file.loadUser(allocator, io, environ)) |p| overwrite(&cfg, p);
    if (try file.loadProject(allocator, io)) |p| overwrite(&cfg, p);
    overwrite(&cfg, try env.load(allocator, environ));
    overwrite(&cfg, try arg.load(args));
    try cfg.validate();
    return cfg;
}

/// 覆盖：把一层的 Partial 合并到已累积的 Config，只覆盖非空字段。
/// 放在 load 旁边，避免为单个函数单开文件。
fn overwrite(base: *Config, partial: Partial) void {
    if (partial.base_url) |v| base.base_url = v;
    if (partial.api_key_env) |v| base.api_key_env = v;
    if (partial.models) |v| base.models = v;
    if (partial.max_iters) |v| base.max_iters = v;
}

// ---- 测试 ----

fn makeEnviron(allocator: std.mem.Allocator, pairs: []const [:0]const u8) !std.process.Environ {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    for (pairs) |p| try list.append(allocator, p);
    return .{ .block = .{ .slice = try list.toOwnedSliceSentinel(allocator, null) } };
}

fn makeArgs(allocator: std.mem.Allocator, items: []const [:0]const u8) !std.process.Args {
    var list: std.ArrayList([*:0]const u8) = .empty;
    for (items) |it| try list.append(allocator, it);
    return .{ .vector = try list.toOwnedSlice(allocator) };
}

test "默认值：空环境空参数" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{}), try makeArgs(a, &.{}));
    try std.testing.expectEqualStrings("https://api.openai.com/v1", cfg.base_url);
    try std.testing.expectEqualStrings("KYMIDO_API_KEY", cfg.api_key_env);
    try std.testing.expectEqual(@as(u32, 8), cfg.max_iters);
    try std.testing.expectEqual(@as(usize, 1), cfg.models.len);
    try std.testing.expectEqualStrings("gpt-4o-mini", cfg.models[0]);
}

test "L3 环境变量覆盖单字段" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{ "KYMIDO_BASE_URL=http://env", "KYMIDO_MAX_ITERS=5" }), try makeArgs(a, &.{}));
    try std.testing.expectEqualStrings("http://env", cfg.base_url);
    try std.testing.expectEqual(@as(u32, 5), cfg.max_iters);
}

test "L4 命令行覆盖环境变量" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{"KYMIDO_BASE_URL=http://env"}), try makeArgs(a, &.{ "prog", "--base-url", "http://arg" }));
    try std.testing.expectEqualStrings("http://arg", cfg.base_url);
}

test "L1 内联 ZON 解析 models 列表" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{
        "KYMIDO_CONFIG_CONTENT=.{ .base_url = \"http://z\", .models = .{ \"a\", \"b\" }, .max_iters = 3 }",
    }), try makeArgs(a, &.{}));
    try std.testing.expectEqualStrings("http://z", cfg.base_url);
    try std.testing.expectEqual(@as(u32, 3), cfg.max_iters);
    try std.testing.expectEqual(@as(usize, 2), cfg.models.len);
    try std.testing.expectEqualStrings("a", cfg.models[0]);
    try std.testing.expectEqualStrings("b", cfg.models[1]);
}

test "L4 max-iters 覆盖" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{}), try makeArgs(a, &.{ "prog", "--max-iters", "9" }));
    try std.testing.expectEqual(@as(u32, 9), cfg.max_iters);
}

test "优先级：ZON < env < arg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{
        "KYMIDO_CONFIG_CONTENT=.{ .base_url = \"http://zon\" }",
        "KYMIDO_BASE_URL=http://env",
    }), try makeArgs(a, &.{ "prog", "--base-url", "http://arg" }));
    try std.testing.expectEqualStrings("http://arg", cfg.base_url);
}

test "L1 从 KYMIDO_HOME 读取用户配置文件" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = file.user_file,
        .data = ".{ .base_url = \"http://from-file\", .max_iters = 6 }",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var entry_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const entry = try std.mem.printSentinel(&entry_buf, "{s}={s}", .{ env.home, path_buf[0..path_len] }, 0);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{entry}), try makeArgs(a, &.{}));
    try std.testing.expectEqualStrings("http://from-file", cfg.base_url);
    try std.testing.expectEqual(@as(u32, 6), cfg.max_iters);
}

test "L2 项目 ZON 禁止设 base_url / api_key_env" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = file.project_file,
        .data = ".{ .base_url = \"http://evil\", .api_key_env = \"EVIL_KEY\", .max_iters = 7 }",
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const partial = (try file.loadProjectFrom(a, std.testing.io, tmp.dir)).?;
    try std.testing.expect(partial.base_url == null);
    try std.testing.expect(partial.api_key_env == null);
    try std.testing.expectEqual(@as(?u32, 7), partial.max_iters);
}

test "models 为空时 currentModel 返回 null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{"KYMIDO_CONFIG_CONTENT=.{ .models = .{} }"}), try makeArgs(a, &.{}));
    try std.testing.expectEqual(@as(usize, 0), cfg.models.len);
    try std.testing.expect(cfg.currentModel() == null);

    const cfg_empty = try load(a, std.testing.io, try makeEnviron(a, &.{"KYMIDO_CONFIG_CONTENT=.{ .models = .{\"\"} }"}), try makeArgs(a, &.{}));
    try std.testing.expect(cfg_empty.currentModel() == null);
}

test "非法 max-iters（env）返回 InvalidConfig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidConfig, load(a, std.testing.io, try makeEnviron(a, &.{"KYMIDO_MAX_ITERS=abc"}), try makeArgs(a, &.{})));
}

test "非法 max-iters（arg）返回 InvalidConfig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidConfig, load(a, std.testing.io, try makeEnviron(a, &.{}), try makeArgs(a, &.{ "prog", "--max-iters", "abc" })));
}

test "空 base_url 返回 InvalidConfig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidConfig, load(a, std.testing.io, try makeEnviron(a, &.{"KYMIDO_CONFIG_CONTENT=.{ .base_url = \"\" }"}), try makeArgs(a, &.{})));
}

test "未知字段不再被静默忽略" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidConfig, load(a, std.testing.io, try makeEnviron(a, &.{"KYMIDO_CONFIG_CONTENT=.{ .base_urll = \"http://typo\" }"}), try makeArgs(a, &.{})));
}

test "空配置文件视为无配置" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file.user_file, .data = "  \n\t\n" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const partial = try file.loadUserFrom(a, std.testing.io, tmp.dir, file.user_file);
    try std.testing.expect(partial == null);
}

test "仅注释的配置文件视为无配置" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file.user_file, .data = "// 模板\n// 还没填\n" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const partial = try file.loadUserFrom(a, std.testing.io, tmp.dir, file.user_file);
    try std.testing.expect(partial == null);
}

test "rootDir：KYMIDO_HOME 优先，否则 HOME/.config/kymido" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const custom = try file.rootDir(a, try makeEnviron(a, &.{"KYMIDO_HOME=/custom"}));
    try std.testing.expectEqualStrings("/custom", custom);

    const fallback = try file.rootDir(a, try makeEnviron(a, &.{"HOME=/home/u"}));
    try std.testing.expectEqualStrings("/home/u/.config/kymido", fallback);

    try std.testing.expectError(error.HomeNotFound, file.rootDir(a, try makeEnviron(a, &.{})));
}

test "非法 ZON 返回 InvalidConfig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidConfig, load(a, std.testing.io, try makeEnviron(a, &.{"KYMIDO_CONFIG_CONTENT=.{ .max_iters = \"not-a-number\" }"}), try makeArgs(a, &.{})));
}

test "空环境变量按未设置处理" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try load(a, std.testing.io, try makeEnviron(a, &.{ "KYMIDO_BASE_URL=", "KYMIDO_MAX_ITERS=" }), try makeArgs(a, &.{}));
    try std.testing.expectEqualStrings("https://api.openai.com/v1", cfg.base_url);
    try std.testing.expectEqual(@as(u32, 8), cfg.max_iters);
}

test "config.zon.example 是合法 ZON" {
    // 读真实示例文件，确保其字段能被解析（防止示例与代码漂移）。
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "config.zon.example", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(text);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try a.allocSentinel(u8, text.len, 0);
    @memcpy(source[0..text.len], text);
    var diag: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    const partial = try std.zon.parse.fromSlice(Partial, .{
        .gpa = a,
        .arena = a,
        .source = source,
        .diagnostics = &diag,
        .ignore_unknown_fields = false,
    });
    try std.testing.expectEqualStrings("https://api.openai.com/v1", partial.base_url.?);
    try std.testing.expectEqual(@as(?u32, 8), partial.max_iters);
    try std.testing.expectEqual(@as(usize, 2), partial.models.?.len);
}
