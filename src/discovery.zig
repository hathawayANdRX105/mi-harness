//! Provider model discovery for Harness-owned profiles.
const std = @import("std");
const profiles = @import("storage/root.zig").profiles;

pub fn fetch(allocator: std.mem.Allocator, io: std.Io, credentials: profiles.Credentials) ![]const []const u8 {
    const base = std.mem.trimEnd(u8, credentials.base_url, "/");
    const gemini = std.mem.eql(u8, credentials.channel_type, "gemini") or std.mem.eql(u8, credentials.channel_type, "google");
    const anthropic = std.mem.eql(u8, credentials.channel_type, "anthropic") or std.mem.eql(u8, credentials.channel_type, "claude");
    const url = if (std.mem.endsWith(u8, base, "/v1") or std.mem.endsWith(u8, base, "/v1beta"))
        try std.fmt.allocPrint(allocator, "{s}/models", .{base})
    else
        try std.fmt.allocPrint(allocator, "{s}/{s}/models", .{ base, if (gemini) "v1beta" else "v1" });
    const auth_name: []const u8 = if (gemini) "x-goog-api-key" else if (anthropic) "x-api-key" else "authorization";
    var headers: std.ArrayList(std.http.Header) = .empty;
    const overridden = for (credentials.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, auth_name)) break true;
    } else false;
    if (!overridden and credentials.api_key.len > 0) {
        const auth = if (gemini or anthropic) credentials.api_key else try std.fmt.allocPrint(allocator, "Bearer {s}", .{credentials.api_key});
        try headers.append(allocator, .{ .name = auth_name, .value = auth });
    }
    if (anthropic) try headers.append(allocator, .{ .name = "anthropic-version", .value = "2023-06-01" });
    try headers.appendSlice(allocator, credentials.headers);
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    const result = try client.fetch(.{ .location = .{ .url = url }, .extra_headers = headers.items, .response_writer = &body.writer });
    if (result.status != .ok) return error.DiscoveryFailed;
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body.written(), .{});
    if (value != .object) return error.DiscoveryFailed;
    const items = value.object.get(if (gemini) "models" else "data") orelse value.object.get("models") orelse return error.DiscoveryFailed;
    if (items != .array) return error.DiscoveryFailed;
    var names: std.ArrayList([]const u8) = .empty;
    for (items.array.items) |item| {
        const name = switch (item) {
            .string => |text| text,
            .object => |object| blk: {
                const entry = object.get("id") orelse object.get("name") orelse continue;
                if (entry != .string) continue;
                break :blk entry.string;
            },
            else => continue,
        };
        const clean = if (gemini and std.mem.startsWith(u8, name, "models/")) name[7..] else name;
        if (clean.len > 0) try names.append(allocator, clean);
    }
    return names.items;
}
