//! 上游模型目录发现：用 profile 凭据请求提供商的模型列表端点，返回可用的模型名。
//!
//! 不同渠道的端点与认证方式不同：Gemini 用 `/v1beta` 与 `x-goog-api-key`，
//! Anthropic 用 `x-api-key` 并带版本头，其余用 `/v1` 与 Bearer。
//! profile 自带同名请求头时以 profile 为准，不重复添加认证头。

const std = @import("std");
const profiles = @import("storage/root.zig").profiles;

/// 请求模型列表并返回模型名；Gemini 的 `models/` 前缀会被去掉。
pub fn fetch(allocator: std.mem.Allocator, io: std.Io, credentials: profiles.Credentials) ![]const []const u8 {
    const base = std.mem.trimEnd(u8, credentials.base_url, "/");
    const kind = ChannelKind.from(credentials.channel_type);

    // 先决定端点与请求头，再做网络请求。
    const url = try endpointUrl(allocator, base, kind);
    const headers = try requestHeaders(allocator, credentials, kind);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();

    const result = try client.fetch(.{ .location = .{ .url = url }, .extra_headers = headers, .response_writer = &body.writer });
    if (result.status != .ok) return error.DiscoveryFailed;
    return parseModelNames(allocator, body.written(), kind);
}

// ── 渠道差异 ─────────────────────────────────────────────

/// 决定端点前缀与认证头的渠道家族。
const ChannelKind = enum {
    gemini,
    anthropic,
    openai,

    fn from(channel_type: []const u8) ChannelKind {
        if (std.mem.eql(u8, channel_type, "gemini") or std.mem.eql(u8, channel_type, "google")) return .gemini;
        if (std.mem.eql(u8, channel_type, "anthropic") or std.mem.eql(u8, channel_type, "claude")) return .anthropic;
        return .openai;
    }

    /// 认证头名；OpenAI 兼容端点用标准的 Authorization。
    fn authHeader(self: ChannelKind) []const u8 {
        return switch (self) {
            .gemini => "x-goog-api-key",
            .anthropic => "x-api-key",
            .openai => "authorization",
        };
    }
};

fn endpointUrl(allocator: std.mem.Allocator, base: []const u8, kind: ChannelKind) ![]const u8 {
    // 已带版本前缀的地址直接使用，避免拼出 /v1/v1/models。
    if (std.mem.endsWith(u8, base, "/v1") or std.mem.endsWith(u8, base, "/v1beta")) {
        return std.fmt.allocPrint(allocator, "{s}/models", .{base});
    }
    const prefix = if (kind == .gemini) "v1beta" else "v1";
    return std.fmt.allocPrint(allocator, "{s}/{s}/models", .{ base, prefix });
}

fn requestHeaders(allocator: std.mem.Allocator, credentials: profiles.Credentials, kind: ChannelKind) ![]const std.http.Header {
    var headers: std.ArrayList(std.http.Header) = .empty;
    const auth_name = kind.authHeader();
    const overridden = for (credentials.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, auth_name)) break true;
    } else false;

    // 认证头只在 profile 没有同名头时补；profile 头可以覆盖代理或自定义认证。
    if (!overridden and credentials.api_key.len > 0) {
        const value = switch (kind) {
            .openai => try std.fmt.allocPrint(allocator, "Bearer {s}", .{credentials.api_key}),
            else => credentials.api_key,
        };
        try headers.append(allocator, .{ .name = auth_name, .value = value });
    }
    // Anthropic 要求版本头，其它渠道不接受多余头。
    if (kind == .anthropic) try headers.append(allocator, .{ .name = "anthropic-version", .value = "2023-06-01" });
    try headers.appendSlice(allocator, credentials.headers);
    return headers.items;
}

// ── 响应解析 ─────────────────────────────────────────────

/// Gemini 返回 `{models:[{name}]}`，兼容端点返回 `{data:[{id}]}` 或 `{models:[string]}`。
fn parseModelNames(allocator: std.mem.Allocator, body: []const u8, kind: ChannelKind) ![]const []const u8 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{});
    if (value != .object) return error.DiscoveryFailed;
    const items = value.object.get(if (kind == .gemini) "models" else "data") orelse value.object.get("models") orelse return error.DiscoveryFailed;
    if (items != .array) return error.DiscoveryFailed;

    var names: std.ArrayList([]const u8) = .empty;
    for (items.array.items) |item| {
        // 条目可以是裸字符串，也可以是带 id 或 name 的对象。
        const name = switch (item) {
            .string => |text| text,
            .object => |object| blk: {
                const entry = object.get("id") orelse object.get("name") orelse continue;
                if (entry != .string) continue;
                break :blk entry.string;
            },
            else => continue,
        };
        // Gemini 的模型名带 models/ 前缀，目录里只保留裸名。
        const clean = if (kind == .gemini and std.mem.startsWith(u8, name, "models/")) name["models/".len..] else name;
        if (clean.len > 0) try names.append(allocator, clean);
    }
    return names.items;
}
