"""用 SkillOpt 的真实 ReflACTTrainer 优化 grep 描述，并通过 ACP 执行所有 rollout。"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path
from typing import Any

from acp_eval import model_proxy, run_task, save_json
from skillopt.envs.base import EnvAdapter
from skillopt.utils.scoring import compute_score


ROOT_FILES = ("build.zig", "build.zig.zon", "config.zon.example", ".gitignore")


def validate_corpus_sources(repo: Path) -> None:
    """复制前校验语料源:任何解析到仓库之外的符号链接都会把宿主文件带进模型可见语料。"""
    candidates = [repo]
    for directory in ("src", "tests"):
        for current, dirs, files in os.walk(repo / directory):
            base = Path(current)
            candidates.extend(base / name for name in (*dirs, *files))
    candidates.extend(repo / name for name in ROOT_FILES)
    resolved_repo = repo.resolve()
    for path in candidates:
        resolved = Path(os.path.realpath(path))
        if resolved != resolved_repo and resolved_repo not in resolved.parents:
            raise RuntimeError(f"Corpus source {path} resolves outside the repository: {resolved}")


class GrepAdapter(EnvAdapter):
    """固定且互不相交的数据分组，每题运行隔离的真实 Harness 会话。"""

    def __init__(self, args: argparse.Namespace, corpus: Path) -> None:
        self.args = args
        self.corpus = corpus
        self.splits = {
            name: json.loads((args.tasks / f"{name}.json").read_text(encoding="utf-8"))
            for name in ("train", "valid_seen", "valid_unseen")
        }
        identifiers = [item["id"] for rows in self.splits.values() for item in rows]
        if len(identifiers) != len(set(identifiers)):
            raise ValueError("Task IDs must be unique across splits")
        self.analyst_workers = 1
        self.failure_only = False
        self.minibatch_size = 1
        self.edit_budget = 2

    def build_train_env(self, batch_size: int, seed: int, **kwargs: Any) -> list[dict]:
        return self.splits["train"][:batch_size]

    def build_eval_env(self, env_num: int, split: str, seed: int, **kwargs: Any) -> list[dict]:
        rows = self.splits[split]
        return rows[:env_num] if env_num else rows

    def rollout(self, env_manager: list[dict], skill_content: str, out_dir: str, **kwargs: Any) -> list[dict]:
        results = [
            run_task(
                self.args.harness,
                self.corpus,
                task,
                skill_content,
                Path(out_dir) / "predictions" / task["id"],
                self.args.base_url,
                os.environ[self.args.api_key_env],
                self.args.model,
                self.args.thinking,
            )
            for task in env_manager
        ]
        save_json(Path(out_dir) / "rollouts.json", results)
        return results

    def get_task_types(self) -> list[str]:
        return ["grep_code_search"]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--harness", type=Path, default=Path("zig-out/bin/mi-harness"))
    parser.add_argument("--native", type=Path, default=Path("zig-out/bin/mi-harness-grep-benchmark"))
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--base-url", default="http://127.0.0.1:3100/v1")
    parser.add_argument("--api-key-env", default="WILDTOKEN_API_KEY")
    parser.add_argument("--model", default="qwen4-35b-a3b")
    parser.add_argument("--thinking", choices=("max", "xhigh"), default="max")
    parser.add_argument("--tasks", type=Path, default=Path(__file__).parent / "tasks-natural")
    parser.add_argument("--evaluate-only", action="store_true")
    args = parser.parse_args()
    args.harness = args.harness.resolve(strict=True)
    args.native = args.native.resolve(strict=True)
    args.out = args.out.resolve()
    if not os.environ.get(args.api_key_env):
        raise ValueError(f"Environment variable {args.api_key_env} must be set")
    if args.out.exists():
        raise ValueError("Use a new output directory to preserve independent trials")
    os.makedirs(args.out, mode=0o700)
    repo = Path(__file__).resolve().parent.parent
    validate_corpus_sources(repo)
    corpus = args.out / "corpus"
    corpus.mkdir(mode=0o700)
    for directory in ("src", "tests"):
        shutil.copytree(repo / directory, corpus / directory, symlinks=False)
    for name in ROOT_FILES:
        shutil.copy2(repo / name, corpus / name)
    source_hashes = {
        str(path.relative_to(corpus)): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in sorted(corpus.rglob("*")) if path.is_file()
    }
    schema = json.loads(subprocess.check_output([str(args.native), "schema"], text=True))
    description = schema["description"]
    initial = args.out / "initial.md"
    initial.write_text(description, encoding="utf-8")
    os.chmod(initial, 0o600)
    save_json(args.out / "manifest.json", {
        "model": args.model,
        "reasoning_effort": args.thinking,
        "harness_sha256": hashlib.sha256(args.harness.read_bytes()).hexdigest(),
        "schema": schema,
        "corpus_sha256": source_hashes,
    })
    adapter = GrepAdapter(args, corpus)
    if args.evaluate_only:
        results = adapter.rollout(adapter.splits["valid_unseen"], description, str(args.out / "baseline"))
        save_json(args.out / "summary.json", {"hard": compute_score(results)[0], "soft": compute_score(results)[1]})
    else:
        cfg = {
            "out_root": str(args.out / "training"),
            "skill_init": str(initial),
            "env": "grep_code_search",
            "model_backend": "openai_compatible",
            "optimizer_backend": "openai_compatible",
            "target_backend": "openai_compatible",
            "optimizer_model": args.model,
            "target_model": args.model,
            "reasoning_effort": args.thinking,
            "batch_size": 1,
            "train_size": 1,
            "num_epochs": 1,
            "accumulation": 1,
            "seed": 42,
            "merge_batch_size": 2,
            "analyst_workers": 1,
            "edit_budget": 2,
            "sel_env_num": 1,
            "test_env_num": 1,
            "eval_test": True,
            "use_gate": True,
            "use_slow_update": False,
            "use_meta_skill": False,
            "openai_compatible_timeout_seconds": 600,
            "openai_compatible_max_tokens": 8192,
        }
        # generic backend 不转发 reasoning_effort，实验代理补上指定等级。
        with model_proxy(args.base_url, os.environ[args.api_key_env], thinking=args.thinking) as (endpoint, requests, token):
            cfg["openai_compatible_base_url"] = endpoint
            cfg["openai_compatible_api_key"] = token
            from skillopt.engine.trainer import ReflACTTrainer

            try:
                summary = ReflACTTrainer(cfg, adapter).train()
            finally:
                save_json(args.out / "optimizer_requests.json", requests)
        save_json(args.out / "summary.json", summary)
    after = {
        str(path.relative_to(corpus)): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in sorted(corpus.rglob("*")) if path.is_file()
    }
    if after != source_hashes:
        raise RuntimeError("The benchmark modified its source corpus")


if __name__ == "__main__":
    main()
