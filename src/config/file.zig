//! ZON 文件层：用户文件（L1）与项目文件（L2）。
//!
//! L1 用户：优先用 $KYMIDO_CONFIG_CONTENT（内联，供测试用），否则读
//!          $KYMIDO_HOME/config.zon，默认 ~/.config/kymido/config.zon。
//! L2 项目：./.kymido.zon。为安全禁止设 base_url / api_key_env
//!          （仓库不得劫持端点或凭证）。

const std = @import("std");
const builtin = @import("builtin");
const Config = @import("root.zig");
const env = @import("env.zig");

/// 用户级配置文件名（放在配置根目录下）。
pub const user_file = "config.zon";
/// 项目级配置文件名（放在当前工作目录）。
pub const project_file = ".kymido.zon";
/// 默认配置根目录（相对 $HOME）。
const default_root = ".config/kymido";

pub fn loadUser(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !?Config.Partial {
    if (try env.read(allocator, environ, env.config_content)) |content| {
        return parse(allocator, content, env.config_content);
    }

    const path = userPath(allocator, environ) catch |err| switch (err) {
        error.HomeNotFound => return null,
        else => return err,
    };
    defer allocator.free(path);
    return loadUserFrom(allocator, io, std.Io.Dir.cwd(), path);
}

/// 从 `dir` 下的 `path` 读取用户配置（测试可指向临时目录）。
pub fn loadUserFrom(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !?Config.Partial {
    const text = readConfigFile(dir, io, allocator, path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return parse(allocator, text, path);
}

pub fn loadProject(allocator: std.mem.Allocator, io: std.Io) !?Config.Partial {
    return loadProjectFrom(allocator, io, std.Io.Dir.cwd());
}

/// 从 `dir` 下的 .kymido.zon 读取项目配置（测试可指向临时目录）。
pub fn loadProjectFrom(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !?Config.Partial {
    const text = readConfigFile(dir, io, allocator, project_file) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    var partial = (try parse(allocator, text, project_file)) orelse return null;

    // 拒绝清单：项目文件不得改端点或凭证。
    if (partial.base_url != null or partial.api_key_env != null) {
        if (!builtin.is_test) std.log.warn("项目级 .kymido.zon 的 base_url/api_key_env 已被忽略（禁止仓库劫持端点或凭证）", .{});
    }
    partial.base_url = null;
    partial.api_key_env = null;
    return partial;
}

/// 配置根目录：$KYMIDO_HOME，否则 $HOME/.config/kymido。
/// 用户配置与历史记录都放在这个根下。
pub fn rootDir(allocator: std.mem.Allocator, environ: std.process.Environ) ![]u8 {
    if (try env.read(allocator, environ, env.home)) |home| return home;

    const home = (try env.read(allocator, environ, env.user_home)) orelse return error.HomeNotFound;
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, default_root });
}

fn userPath(allocator: std.mem.Allocator, environ: std.process.Environ) ![]u8 {
    const root = try rootDir(allocator, environ);
    defer allocator.free(root);
    return std.fs.path.join(allocator, &.{ root, user_file });
}

fn readConfigFile(dir: std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return dir.readFileAlloc(io, path, allocator, .unlimited);
}

fn parse(allocator: std.mem.Allocator, text: []const u8, path: []const u8) !?Config.Partial {
    if (isBlankOrComments(text)) return null;

    const source = try allocator.allocSentinel(u8, text.len, 0);
    @memcpy(source[0..text.len], text);

    var diagnostics: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    const partial = std.zon.parse.fromSlice(Config.Partial, .{
        .gpa = allocator,
        .arena = allocator,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (!builtin.is_test) std.debug.print("配置解析失败: {f}\n", .{diagnostics.fmt(path)});
            return error.InvalidConfig;
        },
    };

    return partial;
}

/// 空文件或只有 `//` 注释的模板文件都视为「没有配置」。
fn isBlankOrComments(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "//")) continue;
        return false;
    }
    return true;
}
