use std::{
    ffi::c_void,
    fs, io,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
};

use mi_harness_grep_ffi::{Emit, MiGrepRecord, MiGrepRequest, MiGrepSink, mi_harness_grep};

static NEXT_FIXTURE: AtomicU64 = AtomicU64::new(0);

struct Fixture {
    root: PathBuf,
}

impl Fixture {
    fn new() -> io::Result<Self> {
        let sequence = NEXT_FIXTURE.fetch_add(1, Ordering::Relaxed);
        let root =
            std::env::temp_dir().join(format!("mi-harness-grep-{}-{sequence}", std::process::id()));
        fs::create_dir(&root)?;
        Ok(Self { root })
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[derive(Debug, PartialEq, Eq)]
struct Record {
    path: String,
    line: String,
    line_number: usize,
    kind: u8,
}

#[derive(Default)]
struct Capture {
    records: Vec<Record>,
    stop_after: Option<usize>,
}

struct SearchOptions<'a> {
    pattern: &'a str,
    glob: &'a str,
    include_hidden_and_ignored: bool,
    case_insensitive: bool,
    max_matches_per_file: usize,
    context: usize,
    time_limit_ms: u64,
}

/// Copies borrowed records and optionally stops after the requested count.
///
/// # Safety
/// The adapter provides aligned live pointers for this callback only; it checks
/// null and UTF-8 validity before copying their slices into owned strings.
unsafe extern "C" fn capture(context: *mut c_void, record: *const MiGrepRecord) -> i32 {
    if context.is_null() || record.is_null() {
        return -1;
    }
    // SAFETY: The test owns this Capture for the complete synchronous call.
    let capture = unsafe { &mut *context.cast::<Capture>() };
    // SAFETY: The adapter keeps the record alive until this callback returns.
    let record = unsafe { &*record };
    if (record.path_len != 0 && record.path.is_null())
        || (record.line_len != 0 && record.line.is_null())
    {
        return -1;
    }
    let path = if record.path_len == 0 {
        &[]
    } else {
        // SAFETY: The adapter guarantees path_len readable bytes for this callback.
        unsafe { std::slice::from_raw_parts(record.path, record.path_len) }
    };
    let line = if record.line_len == 0 {
        &[]
    } else {
        // SAFETY: The adapter guarantees line_len readable bytes for this callback.
        unsafe { std::slice::from_raw_parts(record.line, record.line_len) }
    };
    let Ok(path) = std::str::from_utf8(path) else {
        return -1;
    };
    let Ok(line) = std::str::from_utf8(line) else {
        return -1;
    };
    capture.records.push(Record {
        path: path.to_owned(),
        line: line.to_owned(),
        line_number: record.line_number,
        kind: record.kind,
    });
    if capture
        .stop_after
        .is_some_and(|limit| capture.records.len() == limit)
    {
        1
    } else {
        0
    }
}

fn run(root: &Path, options: SearchOptions<'_>, captured: &mut Capture) -> (i32, String) {
    let root = root.to_string_lossy().into_owned();
    let pattern = options.pattern.as_bytes();
    let glob = options.glob.as_bytes();
    let request = MiGrepRequest {
        root: root.as_ptr(),
        root_len: root.len(),
        base: root.as_ptr(),
        base_len: root.len(),
        pattern: pattern.as_ptr(),
        pattern_len: pattern.len(),
        glob: glob.as_ptr(),
        glob_len: glob.len(),
        fixed_strings: 0,
        case_insensitive: u8::from(options.case_insensitive),
        include_hidden_and_ignored: u8::from(options.include_hidden_and_ignored),
        worker_count: 4,
        time_limit_ms: options.time_limit_ms,
        context: options.context,
        max_matches_per_file: options.max_matches_per_file,
        max_file_bytes: 1024 * 1024,
        batch_size: 2,
    };
    let sink = MiGrepSink {
        context: (captured as *mut Capture).cast(),
        emit: Some(capture as Emit),
    };
    let mut error_buffer = [0u8; 1024];
    let mut error_len = 0;
    // SAFETY: Request fields point to local strings alive until this call returns;
    // capture and the writable diagnostic buffer have the same lifetime.
    let status = unsafe {
        mi_harness_grep(
            &request,
            &sink,
            error_buffer.as_mut_ptr(),
            error_buffer.len(),
            &mut error_len,
        )
    };
    (
        status,
        String::from_utf8_lossy(&error_buffer[..error_len]).into_owned(),
    )
}

/// Ensures scoped glob search honors ignore/hidden defaults, drops NUL files, and emits paths in sorted order.
#[test]
fn scoped_search_filters_defaults_and_sorts_paths() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join(".gitignore"), "ignored/\n")?;
    fs::write(fixture.root.join("a.zig"), "Needle first\n")?;
    fs::write(fixture.root.join("z.zig"), "needle last\n")?;
    fs::create_dir(fixture.root.join("ignored"))?;
    fs::write(fixture.root.join("ignored/hidden.zig"), "needle ignored\n")?;
    fs::create_dir(fixture.root.join(".secret"))?;
    fs::write(fixture.root.join(".secret/hidden.zig"), "needle hidden\n")?;
    fs::write(
        fixture.root.join("binary.zig"),
        b"needle before nul\0ordinary\n",
    )?;

    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "**/*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, 0, "{diagnostic}");
    assert_eq!(
        capture.records,
        [
            Record {
                path: "a.zig".into(),
                line: "Needle first".into(),
                line_number: 1,
                kind: 1
            },
            Record {
                path: "z.zig".into(),
                line: "needle last".into(),
                line_number: 1,
                kind: 1
            },
        ]
    );
    Ok(())
}

/// Ensures one opt-in flag includes hidden and ignore-excluded files together.
#[test]
fn include_hidden_and_ignored_widens_both_filters() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join(".gitignore"), "ignored/\n")?;
    fs::write(fixture.root.join("visible.zig"), "needle visible\n")?;
    fs::create_dir(fixture.root.join("ignored"))?;
    fs::write(fixture.root.join("ignored/ignored.zig"), "needle ignored\n")?;
    fs::create_dir(fixture.root.join(".hidden"))?;
    fs::write(fixture.root.join(".hidden/hidden.zig"), "needle hidden\n")?;

    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: true,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, 0, "{diagnostic}");
    let mut paths = capture
        .records
        .iter()
        .map(|record| record.path.as_str())
        .collect::<Vec<_>>();
    paths.sort_unstable();
    assert_eq!(
        paths,
        [".hidden/hidden.zig", "ignored/ignored.zig", "visible.zig"]
    );
    Ok(())
}

/// Ensures a glob filter cannot re-include paths removed by ignore rules.
#[test]
fn glob_does_not_override_ignore_rules() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join(".gitignore"), "ignored.zig\n")?;
    fs::write(fixture.root.join("ignored.zig"), "needle ignored\n")?;
    fs::write(fixture.root.join("visible.zig"), "needle visible\n")?;
    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, 0, "{diagnostic}");
    assert_eq!(
        capture
            .records
            .iter()
            .map(|record| record.path.as_str())
            .collect::<Vec<_>>(),
        ["visible.zig"]
    );
    Ok(())
}

/// Ensures case-insensitive matching is the default policy and case-sensitive matching remains available.
#[test]
fn case_sensitivity_default_and_override() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join("a.zig"), "Needle\n")?;
    let mut insensitive = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut insensitive,
    );
    assert_eq!(status, 0, "{diagnostic}");
    assert_eq!(insensitive.records[0].line, "Needle");
    let mut sensitive = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: false,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut sensitive,
    );
    assert_eq!(status, 0, "{diagnostic}");
    assert!(sensitive.records.is_empty());
    Ok(())
}

/// Ensures a per-file limit is reported without dropping later paths.
#[test]
fn per_file_limit_keeps_later_file_results() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join("a.zig"), "needle 1\nneedle 2\nneedle 3\n")?;
    fs::write(fixture.root.join("b.zig"), "needle later\n")?;
    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 2,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, 0, "{diagnostic}");
    assert_eq!(
        capture
            .records
            .iter()
            .map(|record| record.kind)
            .collect::<Vec<_>>(),
        [1, 1, 4, 1]
    );
    assert_eq!(capture.records[3].path, "b.zig");
    assert_eq!(capture.records[3].line, "needle later");
    Ok(())
}

/// Ensures an expired time budget emits an incomplete-result record before scanning.
#[test]
fn expired_time_budget_stops_without_claiming_no_matches() -> Result<(), Box<dyn std::error::Error>>
{
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join("a.zig"), "needle\n")?;
    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 0,
        },
        &mut capture,
    );
    assert_eq!(status, 1, "{diagnostic}");
    assert_eq!(
        capture
            .records
            .iter()
            .map(|record| record.kind)
            .collect::<Vec<_>>(),
        [5]
    );
    Ok(())
}

/// Ensures invalid regex syntax crosses the ABI as a diagnostic.
#[test]
fn invalid_regex_returns_failure_diagnostic() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "(?=needle)",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, -1);
    assert!(diagnostic.starts_with("invalid pattern:"), "{diagnostic}");
    assert!(capture.records.is_empty());
    Ok(())
}

/// Ensures a callback stop is returned synchronously after exactly one record.
#[test]
fn callback_stop_ends_the_query() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join("a.zig"), "needle first\nneedle second\n")?;
    let mut capture = Capture {
        records: Vec::new(),
        stop_after: Some(1),
    };
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, 1, "{diagnostic}");
    assert_eq!(capture.records.len(), 1);
    assert_eq!(capture.records[0].line, "needle first");
    Ok(())
}

/// Ensures context rows preserve order and source line numbers.
#[test]
fn context_rows_preserve_order_and_line_numbers() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join("a.zig"), "before\nneedle\nafter\n")?;
    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 1,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, 0, "{diagnostic}");
    assert_eq!(
        capture
            .records
            .iter()
            .map(|record| (record.kind, record.line_number, record.line.as_str()))
            .collect::<Vec<_>>(),
        [(2, 1, "before"), (1, 2, "needle"), (2, 3, "after")]
    );
    Ok(())
}

/// Rejects query strings above their fixed input-size budgets.
#[test]
fn query_strings_have_hard_size_limits() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    let oversized_pattern = "a".repeat(1_025);
    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: &oversized_pattern,
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, -1);
    assert!(diagnostic.contains("pattern exceeds 1024 bytes"));
    let oversized_glob = "*".repeat(1_025);
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: &oversized_glob,
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, -1);
    assert!(diagnostic.contains("glob exceeds 1024 bytes"));
    Ok(())
}

// 以非 root 用户运行才有意义：root 可绕过文件权限，chmod 000 不会触发打开失败。
#[test]
fn unreadable_file_reports_incomplete_instead_of_no_matches() {
    // root 可绕过文件权限，chmod 000 对 root 不产生打开失败，此时跳过。
    if std::fs::read_to_string("/proc/self/status")
        .ok()
        .is_some_and(|status| status.lines().any(|line| line.starts_with("Uid:\t0\t")))
    {
        eprintln!("skipping unreadable-file test under root");
        return;
    }
    let fixture = Fixture::new().expect("fixture");
    let locked = fixture.root.join("locked.zig");
    fs::write(&locked, "needle visible\n").expect("write");
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).expect("chmod");
    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    // 测试结束后恢复权限，保证 Fixture 清理可以删除目录。
    let _ = fs::set_permissions(&locked, fs::Permissions::from_mode(0o644));
    // 不完整控制记录与“回调停止”共用返回值 1；Zig 侧据 kind=5 渲染 [incomplete: ...]。
    assert_eq!(status, 1, "{diagnostic}");
    assert_eq!(
        capture
            .records
            .iter()
            .map(|record| record.kind)
            .collect::<Vec<_>>(),
        [5],
        "unreadable file must emit the incomplete control record"
    );
}

// 大量 ignore 文件会让遍历前的规则解析失去边界，必须在扫描开始前快速失败。
// ignore  crate 只读取名字恰为 .ignore/.gitignore 的文件，因此逐个放入嵌套目录。
#[test]
fn oversized_ignore_configuration_fails_fast() -> Result<(), Box<dyn std::error::Error>> {
    let fixture = Fixture::new()?;
    fs::write(fixture.root.join("a.zig"), "needle\n")?;
    for index in 0..1_025 {
        let dir = fixture.root.join(format!("d{index}"));
        fs::create_dir(&dir)?;
        fs::write(dir.join(".ignore"), "x\n")?;
    }
    let mut capture = Capture::default();
    let (status, diagnostic) = run(
        &fixture.root,
        SearchOptions {
            pattern: "needle",
            glob: "*.zig",
            include_hidden_and_ignored: false,
            case_insensitive: true,
            max_matches_per_file: 20,
            context: 0,
            time_limit_ms: 5_000,
        },
        &mut capture,
    );
    assert_eq!(status, -1, "{diagnostic}");
    assert!(
        diagnostic.contains("ignore configuration exceeds the search budget"),
        "{diagnostic}"
    );
    assert!(capture.records.is_empty());
    Ok(())
}
