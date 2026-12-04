//! 归档快照的编解码：entries ↔ 行分隔 JSON ↔ zstd (level 3)。
//!
//! 这里只做纯数据变换，不接触 SQLite 或磁盘；事务与冷文件读写由 storage 层负责。
//! 快照格式：每个 entry 一行 JSON，字段名即本结构体字段名。

const std = @import("std");

pub const codec = "zstd";
pub const zstd_level: c_int = 3;
/// 冷快照的压缩文件读取上限；与解压上限分开，避免先无界读入磁盘文件。
pub const max_compressed_bytes: u64 = 256 * 1024 * 1024;
/// 单次解压允许的最大明文体积；防止压缩炸弹。
const max_snapshot_decompressed_bytes: u64 = 256 * 1024 * 1024;

const zstd_contentsize_unknown: c_ulonglong = std.math.maxInt(c_ulonglong);
const zstd_contentsize_error: c_ulonglong = std.math.maxInt(c_ulonglong) - 1;

extern fn ZSTD_compress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize, compressionLevel: c_int) usize;
extern fn ZSTD_decompress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, compressedSize: usize) usize;
extern fn ZSTD_getFrameContentSize(src: [*]const u8, srcSize: usize) c_ulonglong;
extern fn ZSTD_compressBound(srcSize: usize) usize;
extern fn ZSTD_isError(code: usize) c_uint;

pub const Error = error{ OutOfMemory, InvalidSnapshot };

/// 一条 entries 行的可序列化投影。
/// 恢复时按 seq 升序写回，`parent_seq` 必然小于 `seq`。
pub const Entry = struct {
    seq: u64,
    parent_seq: ?u64 = null,
    branch_id: []const u8,
    epoch: u64,
    turn_id: u64,
    kind: []const u8,
    payload: []const u8,
    tool_call_id: ?[]const u8 = null,
    created_at: i64,
};

/// 行分隔 JSON。`allocator` 同时拥有每行临时缓冲与最终切片。
pub fn encode(allocator: std.mem.Allocator, entries: []const Entry) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (entries) |entry| {
        const line = std.json.Stringify.valueAlloc(allocator, entry, .{}) catch return error.OutOfMemory;
        defer allocator.free(line);
        out.appendSlice(allocator, line) catch return error.OutOfMemory;
        out.append(allocator, '\n') catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

/// 解析行分隔 JSON；切片借用 `arena`，随 arena 一起释放。
pub fn decode(arena: std.mem.Allocator, raw: []const u8) Error![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(arena);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const entry = std.json.parseFromSliceLeaky(Entry, arena, line, .{}) catch return error.InvalidSnapshot;
        entries.append(arena, entry) catch return error.OutOfMemory;
    }
    return entries.toOwnedSlice(arena) catch return error.OutOfMemory;
}

/// 计算明文 JSONL 的 SHA-256 小写十六进制摘要（64 字节）。
pub fn sha256Hex(raw: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// zstd (level 3) 压缩；返回调用方拥有的切片。
pub fn compress(allocator: std.mem.Allocator, raw: []const u8) Error![]u8 {
    const bound = ZSTD_compressBound(raw.len);
    if (ZSTD_isError(bound) != 0) return error.InvalidSnapshot;

    const buf = allocator.alloc(u8, bound) catch return error.OutOfMemory;
    defer allocator.free(buf);

    const written = ZSTD_compress(buf.ptr, buf.len, raw.ptr, raw.len, zstd_level);
    if (ZSTD_isError(written) != 0) return error.InvalidSnapshot;

    return allocator.dupe(u8, buf[0..written]) catch return error.OutOfMemory;
}

/// zstd 解压；返回调用方拥有的切片。
pub fn decompress(allocator: std.mem.Allocator, blob: []const u8) Error![]u8 {
    const frame_size = ZSTD_getFrameContentSize(blob.ptr, blob.len);
    if (frame_size == zstd_contentsize_error or frame_size == zstd_contentsize_unknown) {
        return error.InvalidSnapshot;
    }
    if (frame_size > max_snapshot_decompressed_bytes) return error.InvalidSnapshot;

    const expected: usize = @intCast(frame_size);
    const out = allocator.alloc(u8, expected) catch return error.OutOfMemory;
    errdefer allocator.free(out);

    const actual = ZSTD_decompress(out.ptr, out.len, blob.ptr, blob.len);
    if (ZSTD_isError(actual) != 0 or actual != expected) return error.InvalidSnapshot;
    return out;
}
