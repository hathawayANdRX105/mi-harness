const std = @import("std");
const harness = @import("mi_harness");
const Host = harness.runtime.Runtime;

fn databasePath(tmp: *std.testing.TmpDir) ![]u8 {
    return std.fs.path.resolve(std.testing.allocator, &.{ std.testing.TmpDir.parent_dir_path, tmp.sub_path[0..], "sessions.db" });
}

fn openHost(path: []const u8) !*Host {
    return Host.init(std.testing.allocator, std.testing.io, .{ .database_path = path, .cwd = "/tmp" });
}

test "嵌入式 Host 持久化配置与选择但目录不泄露密钥" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const host = try openHost(path);
    defer host.deinit();
    try host.saveProfile(a, .{ .profile_key = "harness:private", .name = "private", .channel_type = "openai", .base_url = "https://example.test/v1", .keys = &.{"secret-value"} });
    try host.saveModel(a, .{ .profile_key = "harness:private", .model = "model-a", .alias = "Model A", .context_window = 200_000, .output_max = 8_192, .efforts = &.{ "low", "high" } });
    try host.selectModel(.{ .profile_key = "harness:private", .model = "model-a", .thinking = "high" });
    const catalog = try host.listModels(a);
    try std.testing.expectEqualStrings("high", catalog.selected.thinking);
    const json = try std.json.Stringify.valueAlloc(a, catalog, .{});
    try std.testing.expect(std.mem.indexOf(u8, json, "secret-value") == null);

    const reopened = try openHost(path);
    defer reopened.deinit();
    const restored = try reopened.listModels(a);
    try std.testing.expectEqualStrings("model-a", restored.selected.model);
    const cfg = try reopened.profiles.resolveRequest(a, restored.selected.profile_key, restored.selected.model, restored.selected.thinking);
    try std.testing.expectEqualStrings("secret-value", cfg.api_key.?);
    try std.testing.expectEqual(@as(u32, 8_192), cfg.output_max);
    try std.testing.expectEqualStrings("high", @tagName(cfg.thinking));
}

test "schema v3 升级后保留会话并提供 profile 存储" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    const before = try openHost(path);
    const session_id = try before.createSession("/tmp", "persisted");
    try before.storage.conn.exec("DROP TABLE harness_selection; DROP TABLE harness_models; DROP TABLE harness_profiles;");
    try before.storage.conn.setUserVersion(3);
    before.deinit();

    const host = try openHost(path);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try host.saveProfile(a, .{ .profile_key = "harness:upgraded", .name = "upgraded", .channel_type = "openai", .base_url = "https://example.test/v1", .keys = &.{"key"} });
    const sessions = try host.listSessions(a, .{});
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expectEqual(session_id, sessions[0].id);
    try std.testing.expectEqualStrings("persisted", sessions[0].title.?);
    try std.testing.expectEqual(@as(i64, 5), try host.storage.conn.userVersion());
}

test "未配置模型和不存在的选择不会进入 Busy 状态" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    const host = try openHost(path);
    defer host.deinit();
    const id = try host.createSession(null, null);
    try std.testing.expectError(error.ProfileRequired, host.prompt(id, null, "hello", "", "", "", .{}));
    try std.testing.expect(!host.status().active);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try host.saveProfile(a, .{ .profile_key = "harness:empty", .name = "empty", .channel_type = "openai", .base_url = "https://example.test/v1" });
    try std.testing.expectError(error.InvalidModel, host.selectModel(.{ .profile_key = "harness:empty", .model = "unknown" }));
    try std.testing.expectEqual(@as(?u64, id), host.status().session_id);
    try std.testing.expectError(error.ProfileRequired, host.prompt(id, null, "hello", "", "", "", .{}));
    try std.testing.expect(!host.status().active);
    try std.testing.expectError(error.InvalidPath, host.createSession("relative/workdir", null));
    try host.saveModel(a, .{ .profile_key = "harness:empty", .model = "model-a", .efforts = &.{"low"} });
    try std.testing.expectError(error.MissingProfileKey, host.profiles.resolveRequest(a, "harness:empty", "model-a", "off"));
    try std.testing.expect(!host.status().active);
}
test "configured profiles do not choose a model implicitly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    const host = try openHost(path);
    defer host.deinit();
    const id = try host.createSession(null, null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try host.saveProfile(allocator, .{ .profile_key = "harness:one", .name = "one", .channel_type = "openai", .base_url = "https://one.example.test/v1", .keys = &.{"one-key"} });
    try host.saveModel(allocator, .{ .profile_key = "harness:one", .model = "first-model", .efforts = &.{"low"} });
    try std.testing.expectEqualStrings("", (try host.listModels(allocator)).selected.profile_key);
    try std.testing.expectError(error.ProfileRequired, host.prompt(id, null, "hello", "", "", "", .{}));
    try std.testing.expect(!host.status().active);
}

test "legacy 导入保留模型映射、允许后续编辑且不覆盖" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    const host = try openHost(path);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const imported = harness.profiles.ProfileImport{
        .profile = .{
            .profile_key = "harness:legacy",
            .name = "legacy provider",
            .channel_type = "openai",
            .base_url = "https://fixture.example.test/v1",
            .keys = &.{"private-key"},
            .headers = try std.json.parseFromSliceLeaky(std.json.Value, allocator, "{\"X-Fixture\":\"value\"}", .{}),
        },
        .models = &.{.{
            .profile_key = "harness:legacy",
            .model = "upstream-model",
            .alias = "display-alias",
            .efforts = &.{},
            .configured = false,
        }},
        .selection = .{ .profile_key = "harness:legacy", .model = "upstream-model", .thinking = "high" },
    };

    try std.testing.expect(try host.importProfile(allocator, imported));
    const initial = try host.listModels(allocator);
    try std.testing.expectEqualStrings("display-alias", initial.profiles[0].models[0].alias);
    try std.testing.expect(!initial.profiles[0].models[0].configured);
    try std.testing.expectEqualStrings("high", initial.selected.thinking);

    try host.saveModel(allocator, .{ .profile_key = "harness:legacy", .model = "upstream-model", .context_window = 262_144, .efforts = &.{"low"} });
    try host.saveProfile(allocator, .{ .profile_key = "harness:legacy", .name = "edited provider" });
    try std.testing.expect(!try host.importProfile(allocator, imported));
    const edited = try host.listModels(allocator);
    try std.testing.expectEqualStrings("edited provider", edited.profiles[0].name);
    try std.testing.expectEqualStrings("display-alias", edited.profiles[0].models[0].alias);
    try std.testing.expect(edited.profiles[0].models[0].configured);
    const catalog_json = try std.json.Stringify.valueAlloc(allocator, edited, .{});
    try std.testing.expect(std.mem.indexOf(u8, catalog_json, "private-key") == null);

    const invalid = harness.profiles.ProfileImport{
        .profile = .{
            .profile_key = "harness:invalid",
            .name = "invalid provider",
            .channel_type = "openai",
            .base_url = "https://fixture.example.test/v1",
        },
        .models = &.{.{ .profile_key = "harness:wrong", .model = "model", .efforts = &.{"low"} }},
    };
    try std.testing.expectError(error.InvalidProfile, host.importProfile(allocator, invalid));
    const after_rollback = try host.listModels(allocator);
    try std.testing.expectEqual(@as(usize, 1), after_rollback.profiles.len);
}
