//! Workspace directory browsing shared by embedded and ACP hosts.
const std = @import("std");

pub const Entry = struct { name: []const u8, path: []const u8, hasChildren: bool };
pub const Listing = struct { home: []const u8, path: []const u8, dirs: []const Entry };

pub fn list(allocator: std.mem.Allocator, io: std.Io, home: []const u8, requested: ?[]const u8) !Listing {
    const target = if (requested) |path| if (path.len == 0) home else path else home;
    if (!std.fs.path.isAbsolute(target)) return error.InvalidPath;
    const root = try std.fs.path.resolve(allocator, &.{home});
    const path = try std.fs.path.resolve(allocator, &.{target});
    if (!within(path, root)) return error.InvalidPath;
    var dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer dir.close(io);
    var entries: std.ArrayList(Entry) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory or std.mem.startsWith(u8, entry.name, ".")) continue;
        const name = try allocator.dupe(u8, entry.name);
        const full = try std.fs.path.join(allocator, &.{ path, name });
        try entries.append(allocator, .{ .name = name, .path = full, .hasChildren = hasChildren(io, full) });
    }
    std.mem.sort(Entry, entries.items, {}, lessThan);
    return .{ .home = root, .path = path, .dirs = entries.items };
}

fn lessThan(_: void, lhs: Entry, rhs: Entry) bool {
    return std.ascii.lessThanIgnoreCase(lhs.name, rhs.name);
}
fn within(path: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, path, root)) return true;
    if (std.mem.eql(u8, root, "/")) return std.mem.startsWith(u8, path, "/");
    return std.mem.startsWith(u8, path, root) and path.len > root.len and path[root.len] == '/';
}
fn hasChildren(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var iterator = dir.iterate();
    while (iterator.next(io) catch return false) |entry| {
        if (entry.kind == .directory and !std.mem.startsWith(u8, entry.name, ".")) return true;
    }
    return false;
}
