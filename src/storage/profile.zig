//! Provider profiles and model capabilities stored by the Harness session store.

const std = @import("std");
const model = @import("../model.zig");
const sqlite = @import("sqlite.zig");
const Storage = @import("storage.zig").Storage;

pub const Error = Storage.Error || std.mem.Allocator.Error || error{
    ProfileRequired,
    ModelRequired,
    InvalidEndpoint,
    InvalidProfile,
    InvalidModel,
    InvalidEfforts,
    InvalidThinking,
    InvalidCapability,
    MissingProfileKey,
};

pub const ModelView = struct {
    model: []const u8,
    alias: []const u8,
    context_window: i64,
    output_max: i64,
    efforts: []const []const u8,
    supports_text: bool,
    supports_vision: bool,
    configured: bool = true,
};

pub const ProfileView = struct {
    key: []const u8,
    name: []const u8,
    icon: []const u8,
    channel_type: []const u8,
    base_url: []const u8,
    models: []const ModelView,
    key_count: usize,
    headers: std.json.Value,
};

pub const Selection = struct {
    profile_key: []const u8 = "",
    model: []const u8 = "",
    thinking: []const u8 = "off",
};

pub const Catalog = struct {
    profiles: []const ProfileView,
    selected: Selection,
};

/// Null `keys`, `headers`, and `icon` preserve the current profile fields.
pub const ProfileSave = struct {
    profile_key: []const u8,
    name: ?[]const u8 = null,
    channel_type: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    keys: ?[]const []const u8 = null,
    headers: ?std.json.Value = null,
    icon: ?[]const u8 = null,
};

pub const ModelSave = struct {
    profile_key: []const u8,
    model: []const u8,
    alias: ?[]const u8 = null,
    context_window: i64 = 128_000,
    output_max: i64 = 0,
    efforts: []const []const u8,
    supports_text: bool = true,
    supports_vision: bool = false,
    configured: bool = true,
};

pub const ModelSelect = struct {
    profile_key: []const u8,
    model: []const u8,
    thinking: []const u8 = "off",
};

pub const ProfileImport = struct {
    profile: ProfileSave,
    models: []const ModelSave,
    selection: ?ModelSelect = null,
};

pub const Credentials = struct {
    base_url: []const u8,
    api_key: []const u8,
    channel_type: []const u8,
    headers: []const std.http.Header,
};

/// The store serializes access with the same mutex that protects session history.
pub const Store = struct {
    storage: *Storage,

    pub fn list(self: *Store, allocator: std.mem.Allocator) Error!Catalog {
        const storage = self.storage;
        storage.mutex.lockUncancelable(storage.io);
        defer storage.mutex.unlock(storage.io);

        var profiles: std.ArrayList(ProfileView) = .empty;
        var profile_stmt = try storage.conn.prepare(
            "SELECT profile_key, name, channel_type, base_url, keys_json, headers_json, icon " ++
                "FROM harness_profiles ORDER BY name, profile_key",
        );
        defer profile_stmt.deinit();

        while (try profile_stmt.step()) {
            const key = try profile_stmt.columnText(allocator, 0);
            const name = try profile_stmt.columnText(allocator, 1);
            const channel_type = try profile_stmt.columnText(allocator, 2);
            const base_url = try profile_stmt.columnText(allocator, 3);
            const keys_json = try profile_stmt.columnText(allocator, 4);
            const headers_json = try profile_stmt.columnText(allocator, 5);
            const icon = try profile_stmt.columnText(allocator, 6);
            const keys = std.json.parseFromSliceLeaky([]const []const u8, allocator, keys_json, .{}) catch return error.InvalidProfile;
            const headers = std.json.parseFromSliceLeaky(std.json.Value, allocator, headers_json, .{}) catch return error.InvalidProfile;

            var models: std.ArrayList(ModelView) = .empty;
            var model_stmt = try storage.conn.prepare(
                "SELECT model, alias, context_window, output_max, efforts_json, supports_text, supports_vision, configured " ++
                    "FROM harness_models WHERE profile_key = ?1 ORDER BY alias, model",
            );
            defer model_stmt.deinit();
            try model_stmt.bindText(1, key);
            while (try model_stmt.step()) {
                const model_name = try model_stmt.columnText(allocator, 0);
                const alias = try model_stmt.columnText(allocator, 1);
                const efforts_json = try model_stmt.columnText(allocator, 4);
                const efforts = std.json.parseFromSliceLeaky([]const []const u8, allocator, efforts_json, .{}) catch return error.InvalidProfile;
                try models.append(allocator, .{
                    .model = model_name,
                    .alias = if (alias.len == 0) model_name else alias,
                    .context_window = model_stmt.columnInt(2),
                    .output_max = model_stmt.columnInt(3),
                    .efforts = efforts,
                    .supports_text = model_stmt.columnInt(5) != 0,
                    .supports_vision = model_stmt.columnInt(6) != 0,
                    .configured = model_stmt.columnInt(7) != 0,
                });
            }

            try profiles.append(allocator, .{
                .key = key,
                .name = name,
                .icon = icon,
                .channel_type = channel_type,
                .base_url = base_url,
                .models = models.items,
                .key_count = keys.len,
                .headers = headers,
            });
        }

        return .{ .profiles = profiles.items, .selected = try readSelectionLocked(allocator, storage) };
    }

    pub fn saveProfile(self: *Store, allocator: std.mem.Allocator, input: ProfileSave) Error!void {
        const storage = self.storage;
        storage.mutex.lockUncancelable(storage.io);
        defer storage.mutex.unlock(storage.io);
        return self.saveProfileLocked(allocator, input);
    }

    fn saveProfileLocked(self: *Store, allocator: std.mem.Allocator, input: ProfileSave) Error!void {
        const storage = self.storage;
        if (input.profile_key.len == 0) return error.ProfileRequired;
        if (input.headers) |headers| {
            if (headers != .null) _ = try parseHeaders(allocator, headers);
        }
        if (input.keys) |keys| for (keys) |key| {
            if (key.len == 0) return error.MissingProfileKey;
        };

        const name = input.name orelse try existingText(allocator, &storage.conn, input.profile_key, "name", "");
        const channel_type = input.channel_type orelse try existingText(allocator, &storage.conn, input.profile_key, "channel_type", "openai");
        const base_url = input.base_url orelse try existingText(allocator, &storage.conn, input.profile_key, "base_url", "");
        if (name.len == 0) return error.ProfileRequired;
        if (base_url.len == 0) return error.InvalidEndpoint;

        const keys_json = if (input.keys) |keys|
            try std.json.Stringify.valueAlloc(allocator, keys, .{})
        else
            try existingText(allocator, &storage.conn, input.profile_key, "keys_json", "[]");
        const headers_json = if (input.headers) |headers|
            try std.json.Stringify.valueAlloc(allocator, if (headers == .null) std.json.Value{ .object = .{} } else headers, .{})
        else
            try existingText(allocator, &storage.conn, input.profile_key, "headers_json", "{}");
        const icon = if (input.icon) |value|
            value
        else
            try existingText(allocator, &storage.conn, input.profile_key, "icon", "");

        var stmt = try storage.conn.prepare(
            "INSERT INTO harness_profiles " ++
                "(profile_key, name, channel_type, base_url, keys_json, headers_json, icon, created_at, updated_at) " ++
                "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, unixepoch('subsec') * 1000, unixepoch('subsec') * 1000) " ++
                "ON CONFLICT(profile_key) DO UPDATE SET name=excluded.name, channel_type=excluded.channel_type, " ++
                "base_url=excluded.base_url, keys_json=excluded.keys_json, headers_json=excluded.headers_json, " ++
                "icon=excluded.icon, updated_at=excluded.updated_at",
        );
        defer stmt.deinit();
        try stmt.bindText(1, input.profile_key);
        try stmt.bindText(2, name);
        try stmt.bindText(3, channel_type);
        try stmt.bindText(4, base_url);
        try stmt.bindText(5, keys_json);
        try stmt.bindText(6, headers_json);
        try stmt.bindText(7, icon);
        _ = try stmt.step();
    }

    pub fn saveModel(self: *Store, allocator: std.mem.Allocator, input: ModelSave) Error!void {
        const storage = self.storage;
        storage.mutex.lockUncancelable(storage.io);
        defer storage.mutex.unlock(storage.io);
        return self.saveModelLocked(allocator, input);
    }

    fn saveModelLocked(self: *Store, allocator: std.mem.Allocator, input: ModelSave) Error!void {
        const storage = self.storage;
        if (input.profile_key.len == 0) return error.ProfileRequired;
        if (input.model.len == 0) return error.ModelRequired;
        if (input.context_window <= 0 or input.context_window > std.math.maxInt(u32) or input.output_max < 0 or input.output_max > std.math.maxInt(u32)) return error.InvalidModel;
        if (!input.supports_text and !input.supports_vision) return error.InvalidCapability;
        if (input.configured and input.efforts.len == 0) return error.InvalidEfforts;
        for (input.efforts) |effort| if (model.Thinking.parse(effort) == null) return error.InvalidEfforts;

        var exists = try storage.conn.prepare("SELECT 1 FROM harness_profiles WHERE profile_key = ?1");
        defer exists.deinit();
        try exists.bindText(1, input.profile_key);
        if (!try exists.step()) return error.ProfileRequired;

        const efforts_json = try std.json.Stringify.valueAlloc(allocator, input.efforts, .{});
        var stmt = try storage.conn.prepare(
            "INSERT INTO harness_models " ++
                "(profile_key, model, alias, context_window, output_max, efforts_json, supports_text, supports_vision, configured, created_at, updated_at) " ++
                "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?10, unixepoch('subsec') * 1000, unixepoch('subsec') * 1000) " ++
                "ON CONFLICT(profile_key, model) DO UPDATE SET alias=CASE WHEN ?9 THEN excluded.alias ELSE harness_models.alias END, context_window=excluded.context_window, " ++
                "output_max=excluded.output_max, efforts_json=excluded.efforts_json, supports_text=excluded.supports_text, " ++
                "supports_vision=excluded.supports_vision, configured=excluded.configured, updated_at=excluded.updated_at",
        );
        defer stmt.deinit();
        try stmt.bindText(1, input.profile_key);
        try stmt.bindText(2, input.model);
        try stmt.bindText(3, input.alias orelse input.model);
        try stmt.bindInt(4, input.context_window);
        try stmt.bindInt(5, input.output_max);
        try stmt.bindText(6, efforts_json);
        try stmt.bindInt(7, @intFromBool(input.supports_text));
        try stmt.bindInt(8, @intFromBool(input.supports_vision));
        try stmt.bindInt(9, @intFromBool(input.alias != null));
        try stmt.bindInt(10, @intFromBool(input.configured));
        _ = try stmt.step();
    }

    pub fn selectModel(self: *Store, input: ModelSelect) Error!void {
        const storage = self.storage;
        storage.mutex.lockUncancelable(storage.io);
        defer storage.mutex.unlock(storage.io);
        return self.selectModelLocked(input);
    }

    fn selectModelLocked(self: *Store, input: ModelSelect) Error!void {
        const storage = self.storage;
        if (input.profile_key.len == 0 or input.model.len == 0) return error.ModelRequired;
        if (model.Thinking.parse(input.thinking) == null) return error.InvalidThinking;

        var exists = try storage.conn.prepare(
            "SELECT 1 FROM harness_models WHERE profile_key = ?1 AND model = ?2",
        );
        defer exists.deinit();
        try exists.bindText(1, input.profile_key);
        try exists.bindText(2, input.model);
        if (!try exists.step()) return error.InvalidModel;

        var stmt = try storage.conn.prepare(
            "INSERT INTO harness_selection (id, profile_key, model, thinking, updated_at) " ++
                "VALUES (1, ?1, ?2, ?3, unixepoch('subsec') * 1000) " ++
                "ON CONFLICT(id) DO UPDATE SET profile_key=excluded.profile_key, model=excluded.model, " ++
                "thinking=excluded.thinking, updated_at=excluded.updated_at",
        );
        defer stmt.deinit();
        try stmt.bindText(1, input.profile_key);
        try stmt.bindText(2, input.model);
        try stmt.bindText(3, input.thinking);
        _ = try stmt.step();
    }

    /// Imports one profile atomically and preserves all edits after the first successful import.
    pub fn importProfile(self: *Store, allocator: std.mem.Allocator, input: ProfileImport) Error!bool {
        const storage = self.storage;
        storage.mutex.lockUncancelable(storage.io);
        defer storage.mutex.unlock(storage.io);
        var exists = try storage.conn.prepare("SELECT 1 FROM harness_profiles WHERE profile_key = ?1");
        defer exists.deinit();
        try exists.bindText(1, input.profile.profile_key);
        if (try exists.step()) return false;
        if (input.selection) |selection| {
            if (!std.mem.eql(u8, selection.profile_key, input.profile.profile_key)) return error.InvalidProfile;
        }

        try storage.conn.exec("BEGIN IMMEDIATE");
        errdefer storage.conn.exec("ROLLBACK") catch {};
        try self.saveProfileLocked(allocator, input.profile);
        for (input.models) |item| {
            if (!std.mem.eql(u8, item.profile_key, input.profile.profile_key)) return error.InvalidProfile;
            try self.saveModelLocked(allocator, item);
        }
        const current = try readSelectionLocked(allocator, storage);
        if (current.profile_key.len == 0) {
            if (input.selection) |selection| try self.selectModelLocked(selection);
        }
        try storage.conn.exec("COMMIT");
        return true;
    }

    /// 凭据只交给宿主请求和发现路径，目录 API 不包含此类型。
    pub fn credentials(self: *Store, allocator: std.mem.Allocator, profile_key: []const u8) Error!Credentials {
        const storage = self.storage;
        storage.mutex.lockUncancelable(storage.io);
        defer storage.mutex.unlock(storage.io);
        return self.credentialsLocked(allocator, profile_key);
    }

    fn credentialsLocked(self: *Store, allocator: std.mem.Allocator, profile_key: []const u8) Error!Credentials {
        var stmt = try self.storage.conn.prepare("SELECT base_url, keys_json, headers_json, channel_type FROM harness_profiles WHERE profile_key = ?1");
        defer stmt.deinit();
        try stmt.bindText(1, profile_key);
        if (!try stmt.step()) return error.ProfileRequired;
        const base_url = try stmt.columnText(allocator, 0);
        const keys_json = try stmt.columnText(allocator, 1);
        const keys = std.json.parseFromSliceLeaky([]const []const u8, allocator, keys_json, .{}) catch return error.InvalidProfile;
        const headers_json = try stmt.columnText(allocator, 2);
        const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, headers_json, .{}) catch return error.InvalidProfile;
        const api_key = for (keys) |key| {
            if (key.len > 0) break key;
        } else "";
        return .{ .base_url = base_url, .api_key = api_key, .headers = try parseHeaders(allocator, value), .channel_type = try stmt.columnText(allocator, 3) };
    }

    /// Resolves a configured profile without exposing its key in catalog views.
    pub fn resolveRequest(self: *Store, allocator: std.mem.Allocator, profile_key: []const u8, model_name: []const u8, thinking: []const u8) Error!model.RequestConfig {
        if (profile_key.len == 0) return error.ProfileRequired;
        if (model_name.len == 0) return error.ModelRequired;
        const effort = model.Thinking.parse(thinking) orelse return error.InvalidThinking;

        const storage = self.storage;
        storage.mutex.lockUncancelable(storage.io);
        defer storage.mutex.unlock(storage.io);

        const credentials_value = try self.credentialsLocked(allocator, profile_key);
        if (credentials_value.api_key.len == 0) return error.MissingProfileKey;

        var model_stmt = try storage.conn.prepare(
            "SELECT context_window, output_max, supports_vision FROM harness_models " ++
                "WHERE profile_key = ?1 AND model = ?2",
        );
        defer model_stmt.deinit();
        try model_stmt.bindText(1, profile_key);
        try model_stmt.bindText(2, model_name);
        if (!try model_stmt.step()) return error.InvalidModel;
        const context_value = model_stmt.columnInt(0);
        const output_value = model_stmt.columnInt(1);
        if (context_value <= 0 or context_value > std.math.maxInt(u32) or output_value < 0 or output_value > std.math.maxInt(u32)) {
            return error.InvalidModel;
        }

        return .{
            .base_url = credentials_value.base_url,
            .api_key = credentials_value.api_key,
            .model = try allocator.dupe(u8, model_name),
            .context_window = @intCast(context_value),
            .output_max = @intCast(output_value),
            .supports_vision = model_stmt.columnInt(2) != 0,
            .thinking = effort,
            .headers = credentials_value.headers,
        };
    }
};

fn parseHeaders(allocator: std.mem.Allocator, value: std.json.Value) Error![]const std.http.Header {
    if (value != .object) return error.InvalidProfile;
    var headers: std.ArrayList(std.http.Header) = .empty;
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .string) return error.InvalidProfile;
        const name = entry.key_ptr.*;
        const text = entry.value_ptr.string;
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "\r\n:") != null or std.mem.indexOfAny(u8, text, "\r\n") != null) return error.InvalidProfile;
        try headers.append(allocator, .{ .name = name, .value = text });
    }
    return headers.items;
}

fn existingText(allocator: std.mem.Allocator, conn: *sqlite.Conn, profile_key: []const u8, column: []const u8, fallback: []const u8) Error![]const u8 {
    // Column names are selected only by internal call sites; values stay bound.
    const sql = if (std.mem.eql(u8, column, "keys_json"))
        "SELECT keys_json FROM harness_profiles WHERE profile_key = ?1"
    else if (std.mem.eql(u8, column, "headers_json"))
        "SELECT headers_json FROM harness_profiles WHERE profile_key = ?1"
    else if (std.mem.eql(u8, column, "name"))
        "SELECT name FROM harness_profiles WHERE profile_key = ?1"
    else if (std.mem.eql(u8, column, "channel_type"))
        "SELECT channel_type FROM harness_profiles WHERE profile_key = ?1"
    else if (std.mem.eql(u8, column, "base_url"))
        "SELECT base_url FROM harness_profiles WHERE profile_key = ?1"
    else
        "SELECT icon FROM harness_profiles WHERE profile_key = ?1";
    var stmt = try conn.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, profile_key);
    if (try stmt.step()) return try stmt.columnText(allocator, 0);
    return fallback;
}

fn readSelectionLocked(allocator: std.mem.Allocator, storage: *Storage) Error!Selection {
    var stmt = try storage.conn.prepare("SELECT profile_key, model, thinking FROM harness_selection WHERE id = 1");
    defer stmt.deinit();
    if (!try stmt.step()) return .{};
    return .{
        .profile_key = try stmt.columnText(allocator, 0),
        .model = try stmt.columnText(allocator, 1),
        .thinking = try stmt.columnText(allocator, 2),
    };
}
