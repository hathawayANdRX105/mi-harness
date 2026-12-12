//! 与 integration/grep/mi_harness_grep.h 对应的借用数据 ABI。
//! Rust 在本次调用期间持有搜索缓冲区，回调在调用线程同步执行。

pub const Request = extern struct {
    root: [*]const u8,
    root_len: usize,
    base: [*]const u8,
    base_len: usize,
    pattern: [*]const u8,
    pattern_len: usize,
    glob: [*]const u8,
    glob_len: usize,
    fixed_strings: u8,
    case_insensitive: u8,
    include_hidden_and_ignored: u8,
    worker_count: u8,
    time_limit_ms: u64,
    context: usize,
    max_matches_per_file: usize,
    max_file_bytes: usize,
    batch_size: usize,
};

pub const RecordKind = enum(u8) {
    match = 1,
    context = 2,
    context_break = 3,
    file_limit = 4,
    time_limit = 5,
};

pub const Record = extern struct {
    path: [*]const u8,
    path_len: usize,
    line: [*]const u8,
    line_len: usize,
    line_number: usize,
    kind: RecordKind,
};

pub const Sink = extern struct {
    context: *anyopaque,
    emit: *const fn (*anyopaque, *const Record) callconv(.c) i32,
};

/// 成功完成返回 0，回调停止返回 1，失败返回 -1。
/// 输入切片与回调记录只在本次调用期间有效。
/// 成功或失败都会写入 error_len。
pub extern fn mi_harness_grep(
    request: *const Request,
    sink: *const Sink,
    error_buffer: [*]u8,
    error_capacity: usize,
    error_len: *usize,
) i32;
