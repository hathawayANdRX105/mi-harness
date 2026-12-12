"""生成固定语料，比较内嵌 grep 与 ripgrep，并验证共有输出契约。"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import statistics
import subprocess
import time
from pathlib import Path


def invoke(command: list[str], cwd: Path) -> tuple[str, float]:
    start = time.perf_counter_ns()
    result = subprocess.run(command, cwd=cwd, capture_output=True, text=True, timeout=120)
    elapsed_ms = (time.perf_counter_ns() - start) / 1_000_000
    if result.returncode not in (0, 1):
        raise RuntimeError(f"{command[0]} failed: {result.stderr}")
    return result.stdout, elapsed_ms


def normalized(text: str, native: bool) -> list[str]:
    if text.strip() == "no matches":
        return []
    lines = text.splitlines()
    if native:
        lines = [re.sub(r"^(.*?(?::\d+:|-\d+-)) ", r"\1", line) for line in lines]
    return sorted(lines)


def build_fixture(root: Path, count: int) -> dict:
    root.mkdir(parents=True)
    (root / ".git").mkdir()
    (root / ".gitignore").write_text("ignored/\n")
    for directory in ("src", "ignored", ".hidden"):
        (root / directory).mkdir()
    padding = "const padding = 123456789;\n" * 160
    for number in range(count):
        marker = f"rare_token_{number:04d}" if number % 200 == 0 else "ordinary_token"
        (root / "src" / f"file_{number:04d}.zig").write_text(f"const marker = \"{marker}\";\n" + padding)
    (root / "sample.txt").write_text("alpha\nneedle 12\nbeta\nNeedle 34\na.b\naxb\n")
    (root / ".hidden" / "secret.txt").write_text("visibility_marker\n")
    (root / "ignored" / "generated.txt").write_text("visibility_marker\n")
    (root / "src" / "visible.zig").write_text("visibility_marker\n")
    (root / "binary.bin").write_bytes(b"\x00binary_needle\n")
    files = [path for path in root.rglob("*") if path.is_file()]
    return {"files": len(files), "bytes": sum(path.stat().st_size for path in files), "generated_source_files": count}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native", type=Path, default=Path("zig-out/bin/mi-harness-grep-benchmark"))
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--files", type=int, default=2000)
    parser.add_argument("--iterations", type=int, default=9)
    parser.add_argument("--flashgrep-example", type=Path)
    args = parser.parse_args()
    if args.files < 200 or args.files > 10000 or args.iterations < 1 or args.iterations > 100:
        parser.error("files must be 200..10000 and iterations 1..100")
    native = str(args.native.resolve(strict=True))
    rg = shutil.which("rg")
    if not rg:
        parser.error("rg is required for comparison only, never by the production grep tool")
    out = args.out.resolve()
    if out.exists():
        parser.error("choose a new output directory")
    out.mkdir(parents=True)
    corpus = out / "corpus"
    metadata = build_fixture(corpus, args.files)
    cases = [
        ("literal", {"pattern": "rare_token", "path": "src", "glob": "*.zig", "fixed_strings": True}, ["-F", "rare_token", "--glob", "*.zig", "src"]),
        ("regex", {"pattern": "rare_token_[0-9]+", "path": "src", "glob": "*.zig"}, ["rare_token_[0-9]+", "--glob", "*.zig", "src"]),
        ("no_match", {"pattern": "needle_that_is_not_present_7291", "path": "src", "glob": "*.zig"}, ["needle_that_is_not_present_7291", "--glob", "*.zig", "src"]),
        ("case_insensitive", {"pattern": "NEEDLE", "path": "sample.txt", "glob": "sample.txt"}, ["-i", "NEEDLE", "sample.txt"]),
        ("literal_metacharacter", {"pattern": "a.b", "path": "sample.txt", "glob": "sample.txt", "fixed_strings": True}, ["-F", "a.b", "sample.txt"]),
        ("context", {"pattern": "needle", "path": "sample.txt", "glob": "sample.txt", "context": 1}, ["-i", "-C", "1", "needle", "sample.txt"]),
        ("ignore_hidden", {"pattern": "visibility_marker", "path": ".", "glob": "**/*"}, ["visibility_marker", "."]),
        ("include_hidden_ignored", {"pattern": "visibility_marker", "path": ".", "glob": "**/*", "include_hidden_and_ignored": True}, ["--hidden", "--no-ignore", "visibility_marker", "."]),
        ("glob_exclusion", {"pattern": "visibility_marker", "path": ".", "glob": "!src/*"}, ["visibility_marker", "--glob", "!src/*", "."]),
        ("binary", {"pattern": "binary_needle", "path": ".", "glob": "**/*"}, ["binary_needle", "."]),
    ]
    results = []
    for name, options, rg_arguments in cases:
        payload = json.dumps(options)
        search, _ = invoke([native, "search", str(corpus), payload], corpus)
        observed = json.loads(search)
        rg_command = [rg, "--no-config", "--no-ignore-global", "--color", "never", "--with-filename", "--line-number", "--no-heading", *rg_arguments]
        expected, _ = invoke(rg_command, corpus)
        # rg 在显式根为 '.' 时显示 './'，工具则一直返回相对会话 cwd 的路径。
        expected = "\n".join(line.removeprefix("./") for line in expected.splitlines())
        native_rows = normalized(observed["output"], True)
        rg_rows = normalized(expected, False)
        equal = not observed["failed"] and native_rows == rg_rows
        timing, _ = invoke([native, "bench", str(corpus), payload, str(args.iterations)], corpus)
        internal = json.loads(timing)
        native_times, rg_times = [], []
        for _ in range(args.iterations):
            _, native_ms = invoke([native, "search", str(corpus), payload], corpus)
            _, rg_ms = invoke(rg_command, corpus)
            native_times.append(native_ms)
            rg_times.append(rg_ms)
        row = {
            "case": name,
            "options": options,
            "matched_rows": len(rg_rows),
            "equal_to_rg": equal,
            "native_only_rows": sorted(set(native_rows) - set(rg_rows))[:10],
            "rg_only_rows": sorted(set(rg_rows) - set(native_rows))[:10],
            "native_first_invoke_ms": internal["first_ns"] / 1_000_000,
            "native_invoke_median_ms": internal["median_ns"] / 1_000_000,
            "native_process_median_ms": statistics.median(native_times),
            "rg_process_median_ms": statistics.median(rg_times),
            "deterministic": internal["deterministic"],
        }
        results.append(row)
        print(json.dumps(row), flush=True)
    report = {"corpus": metadata, "iterations": args.iterations, "native_sha256": hashlib.sha256(Path(native).read_bytes()).hexdigest(), "cases": results}
    if args.flashgrep_example:
        flash = str(args.flashgrep_example.resolve(strict=True))
        pattern = "rare_token_[0-9]+"
        # 索引写入专用语料副本，不污染生产搜索路径，也不计入上面的扫描测试。
        flash_corpus = out / "flash-corpus"
        shutil.copytree(corpus, flash_corpus)
        flash_text, process_open_ms = invoke([flash, str(flash_corpus), pattern, str(args.iterations)], out)
        flash = json.loads(flash_text)
        expected_lines, _ = invoke([rg, "--no-config", "-n", "--with-filename", "--no-heading", pattern, "src"], flash_corpus)
        expected_locations = sorted(":".join(line.split(":", 2)[:2]) for line in expected_lines.splitlines())
        flash_locations = sorted(flash["locations"])
        report["flashgrep"] = {
            "process_open_and_queries_ms": process_open_ms,
            "index_open_ms": flash["index_open_ns"] / 1_000_000,
            "persistent_handle_search_min_ms": flash["search_min_ns"] / 1_000_000,
            "persistent_handle_search_median_ms": flash["search_median_ns"] / 1_000_000,
            "persistent_handle_search_max_ms": flash["search_max_ns"] / 1_000_000,
            "matching_locations": len(flash_locations),
            "equal_locations_to_rg": flash_locations == expected_locations,
            "missing_locations": sorted(set(expected_locations) - set(flash_locations))[:10],
            "extra_locations": sorted(set(flash_locations) - set(expected_locations))[:10],
            "index_bytes": sum(path.stat().st_size for path in (flash_corpus / ".flashgrep-index-engine").rglob("*") if path.is_file()),
            "note": "Persistent handle median excludes process start and index build; Repository::open is reported separately; results contain path and line number, not line text.",
        }
    (out / "results.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    if any(not row["equal_to_rg"] or not row["deterministic"] for row in results):
        raise SystemExit("Native output mismatch; details are preserved in results.json")
    if report.get("flashgrep", {}).get("equal_locations_to_rg") is False:
        raise SystemExit("FlashGrep locations mismatch; details are preserved in results.json")


if __name__ == "__main__":
    main()
