//! 环境变量层（L3）：KYMIDO_* 变量覆盖单个字段。
//! 全仓环境变量名只在这里声明；file.zig 与 main.zig 都通过本模块读取。

const std = @import("std");
const builtin = @import("builtin");
const Config = @import("root.zig");

// ---- 配置字段对应的环境变量名（改 env 名只改这里）----

pub const base_url = "KYMIDO_BASE_URL";
pub const api_key_env = "KYMIDO_API_KEY_ENV";
pub const models = "KYMIDO_MODELS";
pub const max_iters = "KYMIDO_MAX_ITERS";
pub const context_window_tokens = "KYMIDO_CONTEXT_WINDOW";
pub const context_ratio_reduce = "KYMIDO_CONTEXT_RATIO_REDUCE";
pub const context_ratio_snip = "KYMIDO_CONTEXT_RATIO_SNIP";
pub const context_ratio_microcompact = "KYMIDO_CONTEXT_RATIO_MICROCOMPACT";
pub const context_ratio_collapse = "KYMIDO_CONTEXT_RATIO_COLLAPSE";
pub const context_ratio_auto_compact = "KYMIDO_CONTEXT_RATIO_AUTO_COMPACT";

// ---- 非配置项的环境变量名 ----

/// 配置与数据根目录（默认 ~/.config/kymido）。
pub const home = "KYMIDO_HOME";
/// 内联整段 ZON（测试用，优先于用户配置文件）。
pub const config_content = "KYMIDO_CONFIG_CONTENT";
/// Config.api_key_env 的默认值：真正密钥所在的环境变量名。
pub const api_key = "KYMIDO_API_KEY";
/// 单轮输入提示（临时入口，接入 ACP 后由客户端提供）。
pub const prompt = "KYMIDO_PROMPT";
/// 系统用户目录（用于推导默认配置根）。
pub const user_home = "HOME";

// ---- live 集成测试（tests/live.zig）----
/// 开关：设为 1 才跑连真实端点的集成测试。
pub const live = "KYMIDO_LIVE";
/// live 测试用的模型名（未设置时默认 beam）。
pub const live_model = "KYMIDO_LIVE_MODEL";
/// live 测试读取密钥的环境变量名（密钥本身不入库）。
pub const live_api_key = "WILDTOKEN_API_KEY";

pub fn load(allocator: std.mem.Allocator, environ: std.process.Environ) !Config.Partial {
    var p: Config.Partial = .{};
    for (Config.registry) |binding| {
        if (binding.env_var.len == 0) continue;
        const value = (try read(allocator, environ, binding.env_var)) orelse continue;
        switch (binding.field) {
            .base_url => p.base_url = value,
            .api_key_env => p.api_key_env = value,
            .max_iters => p.max_iters = std.fmt.parseInt(u32, value, 10) catch {
                if (!builtin.is_test) std.debug.print("环境变量 {s}={s} 不是合法整数\n", .{ binding.env_var, value });
                return error.InvalidConfig;
            },
            .context_window_tokens => p.context_window_tokens = std.fmt.parseInt(usize, value, 10) catch {
                if (!builtin.is_test) std.debug.print("环境变量 {s}={s} 不是合法整数\n", .{ binding.env_var, value });
                return error.InvalidConfig;
            },
            .context_ratio_reduce, .context_ratio_snip, .context_ratio_microcompact, .context_ratio_collapse, .context_ratio_auto_compact => {
                const ratio = std.fmt.parseFloat(f32, value) catch {
                    if (!builtin.is_test) std.debug.print("环境变量 {s}={s} 不是合法比例\n", .{ binding.env_var, value });
                    return error.InvalidConfig;
                };
                switch (binding.field) {
                    .context_ratio_reduce => p.context_ratio_reduce = ratio,
                    .context_ratio_snip => p.context_ratio_snip = ratio,
                    .context_ratio_microcompact => p.context_ratio_microcompact = ratio,
                    .context_ratio_collapse => p.context_ratio_collapse = ratio,
                    .context_ratio_auto_compact => p.context_ratio_auto_compact = ratio,
                    else => unreachable,
                }
            },
            .models => {
                var list: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, value, ',');
                while (it.next()) |item| {
                    const trimmed = std.mem.trim(u8, item, " \t\r\n");
                    if (trimmed.len > 0) try list.append(allocator, trimmed);
                }
                if (list.items.len > 0) p.models = try list.toOwnedSlice(allocator);
            },
        }
    }
    return p;
}

/// 读取单个环境变量；未设置、为空或读取失败返回 null。
/// 空字符串按「未设置」处理（与 kymido 的约定一致），避免导出空变量把配置清空。
/// 返回值的生命周期由 `allocator` 管理；OOM 会向上传播，不再伪装成「未设置」。
pub fn read(allocator: std.mem.Allocator, environ: std.process.Environ, key: []const u8) !?[]u8 {
    var map = try std.process.Environ.createMap(environ, allocator);
    defer map.deinit();
    const value = map.get(key) orelse return null;
    if (value.len == 0) return null;
    return try allocator.dupe(u8, value);
}
