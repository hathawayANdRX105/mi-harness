//! Adapts ripgrep's regex, line-search and ignore libraries to borrowed C records.
//! The Harness owns path permissions and output limits; this library owns no query index.

use std::{
    ffi::c_void,
    fs::{self, File},
    panic::{AssertUnwindSafe, catch_unwind},
    path::{Path, PathBuf},
    slice,
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

use globset::{GlobBuilder, GlobMatcher};
use grep_matcher::{ByteSet, LineMatchKind, LineTerminator, Match, Matcher};
use grep_regex::{RegexMatcher, RegexMatcherBuilder};
use grep_searcher::{
    BinaryDetection, Searcher, SearcherBuilder, Sink, SinkContext, SinkError, SinkFinish, SinkMatch,
};
use ignore::{DirEntry, Walk, WalkBuilder};
use rayon::prelude::*;

const MATCH: u8 = 1;
const CONTEXT: u8 = 2;
const CONTEXT_BREAK: u8 = 3;
const FILE_LIMIT: u8 = 4;
const TIME_LIMIT: u8 = 5;
const MAX_RECORDS_PER_FILE: usize = 200;
const MAX_OUTPUT_BYTES_PER_FILE: usize = 64 * 1024;
const MAX_LINE_BYTES: usize = 2_001;
const MAX_PATTERN_BYTES: usize = 1_024;
const MAX_GLOB_BYTES: usize = 1_024;
const MAX_SEARCH_TIME_LIMIT_MS: u64 = 180_000;
const MAX_TRAVERSED_FILES: usize = 10_000;
const MAX_SEARCH_INPUT_BYTES: u64 = 64 * 1024 * 1024;
const MAX_WALK_ENTRIES: usize = 100_000;
// ignore 规则在目录遍历前即被解析加载；文件数量或总字节超出预算时立刻失败，
// 避免无界解析把资源耗尽转嫁成一次看起来完整的搜索。
const MAX_IGNORE_FILES: usize = 1_024;
const MAX_IGNORE_FILE_BYTES: u64 = 16 * 1024 * 1024;
const EXCLUDED_EXTENSIONS: &[&str] = &[
    "png", "jpg", "jpeg", "gif", "bmp", "ico", "webp", "tiff", "pdf", "zip", "gz", "tgz", "bz2",
    "xz", "zst", "7z", "rar", "jar", "so", "o", "a", "dylib", "dll", "exe", "wasm", "class", "pyc",
    "mp3", "mp4", "mkv", "avi", "mov", "webm", "woff", "woff2", "ttf", "otf", "eot", "sqlite",
    "db",
];

/// Borrowed UTF-8 paths and query with the tool's bounded scan policy.
#[repr(C)]
pub struct MiGrepRequest {
    /// Absolute file or directory to search.
    pub root: *const u8,
    /// Byte length of `root`.
    pub root_len: usize,
    /// Absolute session cwd used to render result paths.
    pub base: *const u8,
    /// Byte length of `base`.
    pub base_len: usize,
    /// UTF-8 regular expression.
    pub pattern: *const u8,
    /// Byte length of `pattern`.
    pub pattern_len: usize,
    /// Required UTF-8 path glob.
    pub glob: *const u8,
    /// Byte length of `glob`.
    pub glob_len: usize,
    /// Treat the pattern as literal text.
    pub fixed_strings: u8,
    /// Ignore letter case.
    pub case_insensitive: u8,
    /// Include both hidden paths and files excluded by ignore rules.
    pub include_hidden_and_ignored: u8,
    /// Maximum number of scanning workers.
    pub worker_count: u8,
    /// Cooperative wall-clock search budget in milliseconds.
    pub time_limit_ms: u64,
    /// Lines of surrounding context.
    pub context: usize,
    /// Maximum match records per file.
    pub max_matches_per_file: usize,
    /// Maximum file size in bytes.
    pub max_file_bytes: usize,
    /// Number of file paths collected before each ordered batch is scanned.
    pub batch_size: usize,
}

/// A result row borrowed until its callback returns.
#[repr(C)]
pub struct MiGrepRecord {
    /// Session-cwd-relative display path.
    pub path: *const u8,
    /// Byte length of `path`.
    pub path_len: usize,
    /// Matching or context line bytes, without a line terminator.
    pub line: *const u8,
    /// Byte length of `line`.
    pub line_len: usize,
    /// One-based source line, or zero for file/count/control records.
    pub line_number: usize,
    /// RecordKind discriminant declared in the C header.
    pub kind: u8,
}

/// C callback for synchronously copying one borrowed result record.
pub type Emit = unsafe extern "C" fn(*mut c_void, *const MiGrepRecord) -> i32;

/// Caller-owned state and synchronous result callback.
#[repr(C)]
pub struct MiGrepSink {
    /// Opaque pointer returned unchanged to `emit`.
    pub context: *mut c_void,
    /// Receives each temporary record on the invoking thread.
    pub emit: Option<Emit>,
}

#[derive(Clone, Copy)]
struct ScanConfig {
    context: usize,
    max_matches_per_file: usize,
    max_file_bytes: usize,
    deadline: Instant,
}

#[derive(Debug)]
struct SearchFailure(String);

impl std::fmt::Display for SearchFailure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl SinkError for SearchFailure {
    fn error_message<T: std::fmt::Display>(message: T) -> Self {
        Self(message.to_string())
    }
}

#[derive(Debug)]
struct SearchDeadline;

impl std::fmt::Display for SearchDeadline {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("search time budget reached")
    }
}

struct DeadlineMatcher<'a> {
    inner: &'a RegexMatcher,
    deadline: Instant,
    timeout_signal: &'a AtomicBool,
}

impl Matcher for DeadlineMatcher<'_> {
    type Captures = <RegexMatcher as Matcher>::Captures;
    type Error = SearchDeadline;

    fn find_at(&self, haystack: &[u8], at: usize) -> Result<Option<Match>, Self::Error> {
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        let matched = self
            .inner
            .find_at(haystack, at)
            .map_err(|_| SearchDeadline)?;
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        Ok(matched)
    }

    fn new_captures(&self) -> Result<Self::Captures, Self::Error> {
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        let captures = self.inner.new_captures().map_err(|_| SearchDeadline)?;
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        Ok(captures)
    }

    fn line_terminator(&self) -> Option<LineTerminator> {
        self.inner.line_terminator()
    }
    fn find_candidate_line(&self, haystack: &[u8]) -> Result<Option<LineMatchKind>, Self::Error> {
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        let candidate = self
            .inner
            .find_candidate_line(haystack)
            .map_err(|_| SearchDeadline)?;
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        Ok(candidate)
    }

    fn is_match_at(&self, haystack: &[u8], at: usize) -> Result<bool, Self::Error> {
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        let matched = self
            .inner
            .is_match_at(haystack, at)
            .map_err(|_| SearchDeadline)?;
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        Ok(matched)
    }

    fn shortest_match_at(&self, haystack: &[u8], at: usize) -> Result<Option<usize>, Self::Error> {
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        let matched = self
            .inner
            .shortest_match_at(haystack, at)
            .map_err(|_| SearchDeadline)?;
        if Instant::now() >= self.deadline {
            self.timeout_signal.store(true, Ordering::Relaxed);
            return Err(SearchDeadline);
        }
        Ok(matched)
    }

    fn non_matching_bytes(&self) -> Option<&ByteSet> {
        self.inner.non_matching_bytes()
    }
}

struct LineRecord {
    range: std::ops::Range<usize>,
    line_number: usize,
    kind: u8,
}

#[derive(Default)]
struct FileResult {
    lines: Vec<u8>,
    records: Vec<LineRecord>,
}

struct FileSink {
    config: ScanConfig,
    lines: Vec<u8>,
    records: Vec<LineRecord>,
    matches: usize,
    limited: bool,
    // 任一路径读取失败即标记整体结果不完整，避免把失败静默当作“无匹配”。
    skipped: bool,
    timed_out: bool,
    deadline: Instant,
    binary_byte_offset: Option<u64>,
}

impl FileSink {
    fn push(&mut self, line: &[u8], line_number: usize, kind: u8) -> bool {
        if self.records.len() >= MAX_RECORDS_PER_FILE {
            self.limited = true;
            return false;
        }
        let stored = if kind == MATCH || kind == CONTEXT {
            &line[..line.len().min(MAX_LINE_BYTES)]
        } else {
            &[]
        };
        if self.lines.len() + stored.len() > MAX_OUTPUT_BYTES_PER_FILE {
            self.limited = true;
            return false;
        }
        let start = self.lines.len();
        self.lines.extend_from_slice(stored);
        self.records.push(LineRecord {
            range: start..self.lines.len(),
            line_number,
            kind,
        });
        true
    }

    fn line_without_terminator(line: &[u8]) -> &[u8] {
        line.strip_suffix(b"\r\n")
            .or_else(|| line.strip_suffix(b"\n"))
            .unwrap_or(line)
    }

    fn line_number(number: Option<u64>) -> Result<usize, SearchFailure> {
        number
            .and_then(|value| usize::try_from(value).ok())
            .ok_or_else(|| SearchFailure("searcher did not provide a line number".into()))
    }
}

impl Sink for FileSink {
    type Error = SearchFailure;

    fn matched(&mut self, _searcher: &Searcher, mat: &SinkMatch<'_>) -> Result<bool, Self::Error> {
        if Instant::now() >= self.deadline {
            self.timed_out = true;
            return Ok(false);
        }
        if self.limited {
            return Ok(true);
        }
        let line_number = Self::line_number(mat.line_number())?;
        if self.matches >= self.config.max_matches_per_file {
            self.limited = true;
            return Ok(false);
        }
        self.matches += 1;
        if !self.push(
            Self::line_without_terminator(mat.bytes()),
            line_number,
            MATCH,
        ) {
            return Ok(false);
        }
        Ok(true)
    }

    fn context(
        &mut self,
        _searcher: &Searcher,
        context: &SinkContext<'_>,
    ) -> Result<bool, Self::Error> {
        if Instant::now() >= self.deadline {
            self.timed_out = true;
            return Ok(false);
        }
        if self.limited {
            return Ok(true);
        }
        let line_number = Self::line_number(context.line_number())?;
        if !self.push(
            Self::line_without_terminator(context.bytes()),
            line_number,
            CONTEXT,
        ) {
            return Ok(false);
        }
        Ok(true)
    }

    fn context_break(&mut self, _searcher: &Searcher) -> Result<bool, Self::Error> {
        if Instant::now() >= self.deadline {
            self.timed_out = true;
            return Ok(false);
        }
        if !self.limited && !self.push(&[], 0, CONTEXT_BREAK) {
            return Ok(false);
        }
        Ok(true)
    }

    fn finish(&mut self, _searcher: &Searcher, finish: &SinkFinish) -> Result<(), Self::Error> {
        self.binary_byte_offset = finish.binary_byte_offset();
        Ok(())
    }
}

struct Scanner {
    searcher: Searcher,
}

impl Scanner {
    fn new(config: ScanConfig) -> Self {
        let searcher = SearcherBuilder::new()
            .line_number(true)
            .multi_line(false)
            .before_context(config.context)
            .after_context(config.context)
            .binary_detection(BinaryDetection::quit(0))
            .heap_limit(Some(config.max_file_bytes))
            .bom_sniffing(false)
            .build();
        Self { searcher }
    }

    fn scan(
        &mut self,
        matcher: &RegexMatcher,
        config: ScanConfig,
        path: &Path,
        skipped: &AtomicBool,
    ) -> FileResult {
        if Instant::now() >= config.deadline {
            return control_result(TIME_LIMIT);
        }
        // 打开或读取元数据失败说明该候选未被真正检查过；复用 TIME_LIMIT 控制记录
        // 标记整体结果不完整，而不是把失败静默折叠成一次干净的“无匹配”。
        let file = match File::open(path) {
            Ok(file) => file,
            Err(_) => {
                skipped.store(true, Ordering::Relaxed);
                return control_result(TIME_LIMIT);
            }
        };
        let metadata = match file.metadata() {
            Ok(metadata) => metadata,
            Err(_) => {
                skipped.store(true, Ordering::Relaxed);
                return control_result(TIME_LIMIT);
            }
        };
        if !metadata.is_file() || metadata.len() > config.max_file_bytes as u64 {
            return FileResult::default();
        }
        let timeout_signal = AtomicBool::new(false);
        let mut sink = FileSink {
            config,
            lines: Vec::new(),
            records: Vec::new(),
            matches: 0,
            limited: false,
            timed_out: false,
            skipped: false,
            deadline: config.deadline,
            binary_byte_offset: None,
        };
        let bounded_matcher = DeadlineMatcher {
            inner: matcher,
            deadline: config.deadline,
            timeout_signal: &timeout_signal,
        };
        if let Err(_error) = self
            .searcher
            .search_file(&bounded_matcher, &file, &mut sink)
        {
            // deadline 与 matcher 内部信号任一成立都按超时处理；其余错误属于读取失败。
            if timeout_signal.load(Ordering::Relaxed) || Instant::now() >= config.deadline {
                sink.timed_out = true;
            } else {
                sink.skipped = true;
            }
        }
        if sink.binary_byte_offset.is_some() {
            return FileResult::default();
        }
        if sink.limited {
            sink.records.push(LineRecord {
                range: 0..0,
                line_number: 0,
                kind: FILE_LIMIT,
            });
        }
        if sink.skipped {
            skipped.store(true, Ordering::Relaxed);
        }
        if sink.timed_out || sink.skipped || Instant::now() >= config.deadline {
            sink.records.push(LineRecord {
                range: 0..0,
                line_number: 0,
                kind: TIME_LIMIT,
            });
        }
        FileResult {
            lines: sink.lines,
            records: sink.records,
        }
    }
}

fn control_result(kind: u8) -> FileResult {
    FileResult {
        lines: Vec::new(),
        records: vec![LineRecord {
            range: 0..0,
            line_number: 0,
            kind,
        }],
    }
}

fn borrowed_bytes<'a>(ptr: *const u8, len: usize, name: &str) -> Result<&'a [u8], SearchFailure> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() || len > isize::MAX as usize {
        return Err(SearchFailure(format!("invalid {name} slice")));
    }
    // SAFETY: The FFI caller keeps len readable bytes alive for the entire query.
    Ok(unsafe { slice::from_raw_parts(ptr, len) })
}

fn borrowed_text<'a>(ptr: *const u8, len: usize, name: &str) -> Result<&'a str, SearchFailure> {
    std::str::from_utf8(borrowed_bytes(ptr, len, name)?)
        .map_err(|error| SearchFailure(error.to_string()))
}

fn eligible_entry(entry: &DirEntry) -> bool {
    entry.depth() == 0
        || !entry.file_type().is_some_and(|kind| kind.is_dir())
        || !matches!(
            entry.file_name().to_str(),
            Some(".git" | "node_modules" | "zig-cache" | ".zig-cache")
        )
}

fn binary_extension(path: &Path) -> bool {
    path.extension()
        .and_then(|extension| extension.to_str())
        .is_some_and(|extension| {
            EXCLUDED_EXTENSIONS
                .iter()
                .any(|candidate| extension.eq_ignore_ascii_case(candidate))
        })
}

fn compile_glob(pattern: &str) -> Result<(GlobMatcher, bool), SearchFailure> {
    let (exclude, pattern) = pattern
        .strip_prefix('!')
        .map_or((false, pattern), |pattern| (true, pattern));
    if pattern.is_empty() {
        return Err(SearchFailure("glob must not be empty".into()));
    }
    let matcher = GlobBuilder::new(pattern)
        .literal_separator(false)
        .build()
        .map_err(|error| SearchFailure(error.to_string()))?
        .compile_matcher();
    Ok((matcher, exclude))
}

fn glob_matches(root: &Path, path: &Path, glob: &GlobMatcher, exclude: bool) -> bool {
    let relative = path.strip_prefix(root).unwrap_or(path).to_string_lossy();
    glob.is_match(relative.as_ref()) != exclude
}

fn create_walker(root: &Path, request: &MiGrepRequest) -> Walk {
    let mut builder = WalkBuilder::new(root);
    builder
        .hidden(request.include_hidden_and_ignored == 0)
        .git_ignore(request.include_hidden_and_ignored == 0)
        .git_global(false)
        .git_exclude(false)
        .ignore(request.include_hidden_and_ignored == 0)
        .parents(request.include_hidden_and_ignored == 0)
        .require_git(false)
        .follow_links(false)
        .max_filesize(Some(request.max_file_bytes as u64))
        .filter_entry(eligible_entry);
    builder.build()
}

fn write_limit(callback: Emit, context: *mut c_void, kind: u8) -> Result<bool, SearchFailure> {
    let empty: &[u8] = &[];
    let record = MiGrepRecord {
        path: empty.as_ptr(),
        path_len: 0,
        line: empty.as_ptr(),
        line_len: 0,
        line_number: 0,
        kind,
    };
    match unsafe { callback(context, &record) } {
        0 | 1 => Ok(true),
        other => Err(SearchFailure(format!("result callback failed: {other}"))),
    }
}

fn write_records(
    result: FileResult,
    path: &Path,
    base: &Path,
    callback: Emit,
    context: *mut c_void,
    deadline: Instant,
) -> Result<bool, SearchFailure> {
    if result.records.is_empty() {
        if Instant::now() >= deadline {
            return write_limit(callback, context, TIME_LIMIT);
        }
        return Ok(false);
    }
    let relative = path
        .strip_prefix(base)
        .map_err(|error| SearchFailure(error.to_string()))?;
    #[cfg(windows)]
    let display_path = relative.to_string_lossy().replace('\\', "/");
    #[cfg(not(windows))]
    let display_path = relative.to_string_lossy();
    for record in result.records {
        if record.kind == TIME_LIMIT {
            return write_limit(callback, context, TIME_LIMIT);
        }
        let line = &result.lines[record.range];
        let ffi = MiGrepRecord {
            path: display_path.as_bytes().as_ptr(),
            path_len: display_path.len(),
            line: line.as_ptr(),
            line_len: line.len(),
            line_number: record.line_number,
            kind: record.kind,
        };
        match unsafe { callback(context, &ffi) } {
            0 => {}
            1 => return Ok(true),
            other => return Err(SearchFailure(format!("result callback failed: {other}"))),
        }
    }
    Ok(false)
}

fn write_batch(
    config: ScanConfig,
    matcher: &RegexMatcher,
    pool: Option<&rayon::ThreadPool>,
    batch: &[PathBuf],
    base: &Path,
    sink: &MiGrepSink,
    skipped: &AtomicBool,
) -> Result<bool, SearchFailure> {
    let results = if let Some(pool) = pool {
        pool.install(|| {
            batch
                .par_iter()
                .map_init(
                    || Scanner::new(config),
                    |scanner, path| Ok(scanner.scan(matcher, config, path, skipped)),
                )
                .collect::<Result<Vec<_>, SearchFailure>>()
        })?
    } else {
        let mut scanner = Scanner::new(config);
        batch
            .iter()
            .map(|path| Ok(scanner.scan(matcher, config, path, skipped)))
            .collect::<Result<Vec<_>, SearchFailure>>()?
    };
    let callback = sink
        .emit
        .ok_or_else(|| SearchFailure("missing result callback".into()))?;
    for (path, result) in batch.iter().zip(results) {
        if write_records(result, path, base, callback, sink.context, config.deadline)? {
            return Ok(true);
        }
    }
    Ok(false)
}

fn run_search(request: &MiGrepRequest, sink: &MiGrepSink) -> Result<bool, SearchFailure> {
    let started = Instant::now();
    if request.max_matches_per_file == 0
        || request.max_file_bytes == 0
        || request.max_file_bytes >= isize::MAX as usize
        || request.batch_size == 0
    {
        return Err(SearchFailure("invalid search limits".into()));
    }
    let root = borrowed_text(request.root, request.root_len, "root")?;
    let base = borrowed_text(request.base, request.base_len, "base")?;
    let pattern = borrowed_text(request.pattern, request.pattern_len, "pattern")?;
    let glob = borrowed_text(request.glob, request.glob_len, "glob")?;
    if pattern.len() > MAX_PATTERN_BYTES {
        return Err(SearchFailure(format!(
            "pattern exceeds {MAX_PATTERN_BYTES} bytes"
        )));
    }
    if glob.len() > MAX_GLOB_BYTES {
        return Err(SearchFailure(format!(
            "glob exceeds {MAX_GLOB_BYTES} bytes"
        )));
    }
    let deadline =
        started + Duration::from_millis(request.time_limit_ms.min(MAX_SEARCH_TIME_LIMIT_MS));
    let target = Path::new(root);
    let base = Path::new(base);
    let (glob_matcher, exclude_glob) = compile_glob(glob)?;
    let mut matcher_builder = RegexMatcherBuilder::new();
    matcher_builder.case_insensitive(request.case_insensitive != 0);
    matcher_builder.fixed_strings(request.fixed_strings != 0);
    matcher_builder.multi_line(false);
    matcher_builder.line_terminator(Some(b'\n'));
    matcher_builder.size_limit(8 * 1024 * 1024);
    matcher_builder.dfa_size_limit(8 * 1024 * 1024);
    matcher_builder.nest_limit(100);
    let matcher = matcher_builder
        .build(pattern)
        .map_err(|error| SearchFailure(format!("invalid pattern: {error}")))?;
    let config = ScanConfig {
        context: request.context,
        max_matches_per_file: request.max_matches_per_file,
        max_file_bytes: request.max_file_bytes,
        deadline,
    };
    let callback = sink
        .emit
        .ok_or_else(|| SearchFailure("missing result callback".into()))?;
    if Instant::now() >= deadline {
        return write_limit(callback, sink.context, TIME_LIMIT);
    }
    let metadata = fs::metadata(target).map_err(|error| SearchFailure(error.to_string()))?;
    if metadata.is_file() {
        if !glob_matches(base, target, &glob_matcher, exclude_glob) {
            return Ok(false);
        }
        let skipped = AtomicBool::new(false);
        let result = Scanner::new(config).scan(&matcher, config, target, &skipped);
        if write_records(result, target, base, callback, sink.context, deadline)? {
            return Ok(true);
        }
        // 单文件模式下没有批次汇总，读取失败必须在此处补发不完整控制记录。
        if skipped.load(Ordering::Relaxed) || Instant::now() >= deadline {
            return write_limit(callback, sink.context, TIME_LIMIT);
        }
        return Ok(false);
    }
    if request.include_hidden_and_ignored == 0 {
        check_ignore_budget(target, deadline)?;
    }
    let walker = create_walker(target, request);
    let workers = usize::from(request.worker_count).clamp(1, 8);
    let batch_size = request.batch_size.clamp(1, 128);
    let mut paths = Vec::with_capacity(batch_size);
    let mut traversed_files = 0usize;
    let mut traversed_bytes = 0u64;
    let mut incomplete = false;
    for (walked_entries, entry) in walker.enumerate() {
        if Instant::now() >= deadline || walked_entries >= MAX_WALK_ENTRIES {
            incomplete = true;
            break;
        }
        // 目录遍历出错意味着子树未检查完整；与单文件失败一致标记为不完整。
        let Ok(entry) = entry else {
            incomplete = true;
            continue;
        };
        if !entry.file_type().is_some_and(|kind| kind.is_file())
            || binary_extension(entry.path())
            || !glob_matches(target, entry.path(), &glob_matcher, exclude_glob)
        {
            continue;
        }
        let Ok(metadata) = entry.metadata() else {
            incomplete = true;
            continue;
        };
        if metadata.len() > request.max_file_bytes as u64 {
            continue;
        }
        if traversed_files == MAX_TRAVERSED_FILES
            || traversed_bytes.saturating_add(metadata.len()) > MAX_SEARCH_INPUT_BYTES
        {
            incomplete = true;
            break;
        }
        traversed_files += 1;
        traversed_bytes += metadata.len();
        paths.push(entry.into_path());
    }
    paths.sort_unstable();
    let pool = if workers > 1 && paths.len() > batch_size {
        Some(
            rayon::ThreadPoolBuilder::new()
                .num_threads(workers)
                .build()
                .map_err(|error| SearchFailure(error.to_string()))?,
        )
    } else {
        None
    };
    // 任一候选读取失败即视为整体不完整；控制记录负责向调用方传播该状态。
    let skipped = AtomicBool::new(false);
    for batch in paths.chunks(batch_size) {
        if write_batch(config, &matcher, pool.as_ref(), batch, base, sink, &skipped)? {
            return Ok(true);
        }
    }
    if incomplete || skipped.load(Ordering::Relaxed) || Instant::now() >= deadline {
        return write_limit(callback, sink.context, TIME_LIMIT);
    }
    Ok(false)
}

fn is_ignore_file(entry: &DirEntry) -> bool {
    entry.depth() > 0
        && entry
            .file_name()
            .to_str()
            .is_some_and(|name| name == ".gitignore" || name == ".ignore")
}

/// ignore 规则文件会在遍历开始前被逐个解析；先统计其数量与总字节，
/// 超出预算时立即返回明确诊断，而不是让无界解析拖垮整个搜索。
fn check_ignore_budget(root: &Path, deadline: Instant) -> Result<(), SearchFailure> {
    let mut walker = WalkBuilder::new(root);
    walker
        .hidden(false)
        .git_ignore(false)
        .git_global(false)
        .git_exclude(false)
        .ignore(false)
        .parents(false)
        .require_git(false)
        .follow_links(false)
        .max_filesize(None)
        .filter_entry(|entry| {
            // 与主遍历一致地跳过固定排除目录；只放行目录与 ignore 文件本身，
            // 普通文件在 filter_entry 阶段即被裁剪，预算遍历不会 stat 它们。
            if entry.depth() == 0 {
                return true;
            }
            if is_ignore_file(entry) {
                return true;
            }
            entry.file_type().is_some_and(|kind| kind.is_dir())
                && !matches!(
                    entry.file_name().to_str(),
                    Some(".git" | "node_modules" | "zig-cache" | ".zig-cache")
                )
        });
    let walker = walker.build();
    let mut files = 0usize;
    let mut bytes = 0u64;
    for (walked_entries, entry) in walker.enumerate() {
        if Instant::now() >= deadline || walked_entries >= MAX_WALK_ENTRIES {
            // 预算遍历自身超限时沿用不完整语义，不阻断正常搜索。
            return Ok(());
        }
        let Ok(entry) = entry else { continue };
        if !is_ignore_file(&entry) {
            continue;
        }
        files += 1;
        if files > MAX_IGNORE_FILES {
            return Err(SearchFailure(format!(
                "repository ignore configuration exceeds the search budget: more than {MAX_IGNORE_FILES} ignore files"
            )));
        }
        let Ok(metadata) = entry.metadata() else {
            continue;
        };
        bytes = bytes.saturating_add(metadata.len());
        if bytes > MAX_IGNORE_FILE_BYTES {
            return Err(SearchFailure(format!(
                "repository ignore configuration exceeds the search budget: more than {MAX_IGNORE_FILE_BYTES} bytes of ignore files"
            )));
        }
    }
    Ok(())
}

/// Searches without a subprocess and emits caller-thread borrowed records.
/// Returns zero on completion, one on callback stop and minus one on failure.
///
/// # Safety
/// All pointers must be aligned and live. Input slices must remain readable until
/// return, error_buffer must be writable for its capacity, and the callback must
/// neither unwind nor retain any record pointer beyond its return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mi_harness_grep(
    request: *const MiGrepRequest,
    sink: *const MiGrepSink,
    error_buffer: *mut u8,
    error_capacity: usize,
    error_len: *mut usize,
) -> i32 {
    if error_len.is_null() {
        return -1;
    }
    // SAFETY: The caller guarantees error_len is writable, including on success.
    unsafe { *error_len = 0 };
    if request.is_null() || sink.is_null() {
        return -1;
    }
    // SAFETY: Request and sink pointers remain valid for this call by the FFI contract.
    let result = catch_unwind(AssertUnwindSafe(|| {
        run_search(unsafe { &*request }, unsafe { &*sink })
    }));
    let message = match result {
        Ok(Ok(false)) => return 0,
        Ok(Ok(true)) => return 1,
        Ok(Err(error)) => error.0,
        Err(payload) => payload
            .downcast_ref::<&str>()
            .map(|text| (*text).to_owned())
            .or_else(|| payload.downcast_ref::<String>().cloned())
            .unwrap_or_else(|| "embedded search panicked".into()),
    };
    if !error_buffer.is_null() && error_capacity > 0 {
        let length = message.len().min(error_capacity);
        // SAFETY: The caller supplied a writable diagnostic buffer of this capacity.
        unsafe {
            std::ptr::copy_nonoverlapping(message.as_ptr(), error_buffer, length);
            *error_len = length;
        }
    }
    -1
}
