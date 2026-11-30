//! 命令行参数层（L4，最高优先级）：遍历注册表匹配 flag，取下一个参数作为值。

const std = @import("std");
const builtin = @import("builtin");
const Config = @import("root.zig");

// ---- 命令行标志（改 flag 名只改这里）----

pub const base_url = "--base-url";
pub const api_key_env = "--api-key-env";
pub const max_iters = "--max-iters";
pub const context_window_tokens = "--context-window";
pub const context_ratio_reduce = "--context-ratio-reduce";
pub const context_ratio_snip = "--context-ratio-snip";
pub const context_ratio_microcompact = "--context-ratio-microcompact";
pub const context_ratio_collapse = "--context-ratio-collapse";
pub const context_ratio_auto_compact = "--context-ratio-auto-compact";

pub fn load(args: std.process.Args) !Config.Partial {
    var p: Config.Partial = .{};
    var it = args.iterate();
    _ = it.next(); // 跳过 argv[0]（程序名）
    while (it.next()) |arg| {
        for (Config.registry) |binding| {
            if (binding.cli_flag.len == 0 or !std.mem.eql(u8, arg, binding.cli_flag)) continue;
            const value = it.next() orelse {
                if (!builtin.is_test) std.debug.print("命令行参数 {s} 缺少值\n", .{binding.cli_flag});
                return error.InvalidConfig;
            };
            switch (binding.field) {
                .base_url => {
                    if (value.len == 0) {
                        if (!builtin.is_test) std.debug.print("命令行参数 {s} 不能为空\n", .{binding.cli_flag});
                        return error.InvalidConfig;
                    }
                    p.base_url = value;
                },
                .api_key_env => {
                    if (value.len == 0) {
                        if (!builtin.is_test) std.debug.print("命令行参数 {s} 不能为空\n", .{binding.cli_flag});
                        return error.InvalidConfig;
                    }
                    p.api_key_env = value;
                },
                .max_iters => p.max_iters = std.fmt.parseInt(u32, value, 10) catch {
                    if (!builtin.is_test) std.debug.print("命令行参数 {s}={s} 不是合法整数\n", .{ binding.cli_flag, value });
                    return error.InvalidConfig;
                },
                .context_window_tokens => p.context_window_tokens = std.fmt.parseInt(usize, value, 10) catch {
                    if (!builtin.is_test) std.debug.print("命令行参数 {s}={s} 不是合法整数\n", .{ binding.cli_flag, value });
                    return error.InvalidConfig;
                },
                .context_ratio_reduce, .context_ratio_snip, .context_ratio_microcompact, .context_ratio_collapse, .context_ratio_auto_compact => {
                    const ratio = std.fmt.parseFloat(f32, value) catch {
                        if (!builtin.is_test) std.debug.print("命令行参数 {s}={s} 不是合法比例\n", .{ binding.cli_flag, value });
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
                .models => {}, // 列表只从 ZON 配
            }
            break;
        }
    }
    return p;
}
