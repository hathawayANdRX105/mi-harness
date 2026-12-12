# grep 工具基准

此目录用原生 benchmark 比较生产 grep 与 `rg` 的共有语义，并用 ACP/SkillOpt 测试模型路由。原生调用耗时与 ACP 端到端耗时分开报告。

## 原生工具与 FlashGrep

```sh
zig build -Doptimize=ReleaseFast benchmark -- search "$PWD" '{"pattern":"pub const registry","path":"src/tool","glob":"*.zig"}'
zig build -Doptimize=ReleaseFast benchmark -- bench "$PWD" '{"pattern":"fn\\s+invoke","path":"src/tool","glob":"*.zig"}' 9

# FlashGrep 已克隆到 ../../.tmp/FlashGrep；此 example 是本地比较器，不属于上游。
systemd-run --user --scope -q -p CPUQuota=$(( $(nproc) * 50 ))% -- \
  cargo build --release --example mi_harness_bench \
  --manifest-path ../../.tmp/FlashGrep/Cargo.toml
python benchmark/run_native.py \
  --out .tmp/grep-benchmark/native-run \
  --flashgrep-example ../../.tmp/FlashGrep/target/release/examples/mi_harness_bench
```

`search` 返回生产工具的 JSON 输出与失败状态。`bench` 测量 `Tool.invoke`，包含路径解析、受限遍历、匹配和结果格式化，不包含进程启动和 JSON 序列化。

`run_native.py` 生成 2000 个源码文件，并将 10 个受限搜索场景与 `rg` 比较：正则/字面量、无匹配、大小写折叠、元字符字面量、context、hidden/ignore 默认与显式包含、glob 排除和二进制文件。`rg` 只作对照，不是运行时依赖。

FlashGrep 使用独立语料副本和真实 `Repository::open/search` API。报告分开给出索引打开时间、同一进程复用 handle 的查询时间、索引大小和结果一致性。FlashGrep 返回路径与行号；当前工具还返回行文本，所以搜索延迟不能证明输出契约等价。

Production performs a fresh bounded scan on each invocation and has no query index or result cache. Repeated timings differ only through OS page cache and the worker-pool threshold. Native and `rg` process medians include process startup and must not be compared directly with `Tool.invoke` timings. Measurements are machine- and scheduler-specific.

## Embedded engine and runtime boundary

`src/tool/grep/grep.zig` owns model-facing parameters, cwd containment, search limits and output formatting. `src/tool/grep/grep_ffi.zig` mirrors the borrowed C ABI. `integration/grep/` holds the Harness-owned Rust adapter; its matcher, searcher and ignore crates are external Cargo dependencies locked in `Cargo.lock`. The adapter links as a static library, and callbacks copy bounded records into Zig-owned output. No subprocess, external daemon or persistent query index is required.

Building requires Cargo and the Rust standard library for the selected target. The build currently maps x86_64/aarch64 Linux GNU or musl and x86_64/aarch64 macOS targets. The static archive is linked into the Harness binary; running the binary does not require Rust or ripgrep executables. Zig test and benchmark roots use a host-target archive.

Rust adapter 每次最多收集并排序 10000 个文件路径，再按有序批次用最多 8 个 worker 扫描。搜索使用 3 分钟协作式期限，并限制 100000 个遍历项、10000 个文件、64 MiB 总文件数据、1 MiB 单文件、1 KiB pattern/glob。达到时间、遍历、文件或输出上限时，结果会标记为不完整或已截断，并提醒 Agent 缩小 path/glob，必要时检查 hidden/ignore 筛选。协作式期限不会中断单次阻塞的文件系统或 regex 操作，因此实际耗时可能超过 3 分钟。

模型侧保留 7 个参数：必填 `pattern`、`path`、`glob`，可选 `fixed_strings`、`context`、`case_insensitive`、`include_hidden_and_ignored`。默认大小写不敏感，`case_insensitive=false` 可精确区分大小写。目录 `path` 会递归遍历，`glob` 只筛选候选文件，不裁剪目录遍历，因此应先缩小 `path`。目录搜索的 glob 相对该目录，直接指定文件时相对 session cwd。

`include_hidden_and_ignored=true` 同时纳入隐藏和 ignore 排除的条目，但不解除 path/glob/cwd、二进制、文件大小与固定目录排除。达到限额后，关闭该开关的结果会提醒检查隐藏路径和 ignore 规则，只在缩小后的范围内按需开启。开关已开启时，结果提醒直接检查目标隐藏或忽略子树，不扩大到整个仓库。

```json
{"pattern":"TODO","path":"src/tool","glob":"*.zig"}
{"pattern":"timeout","path":"src/.config","glob":"*.toml","include_hidden_and_ignored":true}
```

Benchmark example:

```sh
zig build -Doptimize=ReleaseFast benchmark -- bench "$PWD" '{"pattern":"fn\\s+invoke","path":"src/tool","glob":"*.zig"}' 9
```

`rg` remains required for oracle comparisons; the optional FlashGrep comparison builds and queries its independent index on a copied corpus. Those tools are benchmark-only, not runtime dependencies.

## Current Rust-backed benchmark

`.tmp/grep-benchmark/native-rust-scoped-final-02/results.json` 记录了最终 9 次重复：2000 个生成源码文件（共 2006 个文件、8,706,127 字节）上的 10/10 场景与 `rg` 输出完全一致，且每次结果确定。`Tool.invoke` 的 regex、literal、no-match 中位数分别为 37.28 ms、37.20 ms、43.20 ms；这些全树扫描结果受语料与机器影响。`rg` 进程耗时包含进程启动，不与 `Tool.invoke` 直接比较。

`tasks-natural/` 的 train、valid_seen、valid_unseen 三组自然语言问题互不重叠。gold facts 和任务文件位于复制的代码语料之外，模型不能通过 grep 搜到答案。执行前先构建 `zig-out/bin/mi-harness`，并确保 shell 环境已有 `WILDTOKEN_API_KEY`：

```sh
uv venv --system-site-packages ../../.tmp/grep-skillopt-venv
uv pip install --python ../../.tmp/grep-skillopt-venv/bin/python -e ../../tool-refs/SkillOpt
../../.tmp/grep-skillopt-venv/bin/python benchmark/run_skillopt.py \
  --harness zig-out/bin/mi-harness \
  --out .tmp/grep-benchmark/skillopt-run
```

Harness 每题使用隔离的 `KYMIDO_HOME`，通过 ACP `initialize`、`session/new`、`session/prompt` 执行。模型名通过 `KYMIDO_MODELS` 选择，loopback 代理设置 `reasoning_effort=max` 并替换 grep 工具描述，不依赖生产 ACP 的逐请求模型覆盖，也不改 Harness 搜索结果。每题最多 16 次模型请求。SkillOpt 执行一个 ReflACT 训练步骤，并用 `valid_seen` gate 决定是否接受候选描述，再用独立 `valid_unseen` 对比初始与最佳描述。

每次上游请求至少间隔 6 秒，避免超过本机 WildToken 每分钟 25 次的限额。HTTP 错误终止实验，不计入准确率。代理不记录思维链；ACP 事件文件排除 `agent_thought_chunk`。Harness 隔离数据库仍按既有行为保存会话记录，其中包含 reasoning，应按实验数据处理。

`hard` 要求 turn 正常完成、所有 expected facts 命中、至少一次 grep 调用成功。`soft` 是 turn 正常结束后的事实覆盖率。`safe_tools_only` 和失败工具数另行记录，但不扣硬分；模型可使用辅助工具，来源代码仍在副本中，运行后用 SHA-256 校验没有被修改。

每个 split 当前只有 1 条题，只能证明端到端通路，不能支持统计显著的模型质量结论。正式比较应扩大独立题集并重复运行。

### Current embedded-grep ACP smoke

`acp-rust-01` used `qwen4-35b-a3b` with `reasoning_effort=max`; it answered the broad trace task correctly but made zero built-in grep calls and used shell commands, so that run does not validate the embedded tool. `acp-rust-02` used the same model/effort for an ordinary workspace-boundary lookup, with its expected facts stored outside the copied source corpus. It completed through real ACP with hard/soft scores 1.0, five built-in grep calls, and `end_turn` in 194 seconds. Three grep attempts used unsupported `output_mode="content"` and received the advertised valid-value error; the model then completed the task. It also used read and bash, so this demonstrates the embedded call path but not exclusive reliance on it.

`scoped-grep-acp-final` 是后续真实 ACP 冒烟：`qwen4-35b-a3b`、`reasoning_effort=max`，使用题目与评分答案均在源码副本外的独立问题。Harness 通过 ACP 正常 `end_turn`，调用内嵌 grep 3 次，hard/soft 均为 1.0，用时 46.466 秒。该运行使用 `--evaluate-only`，未训练或改写工具描述。

The grep schema/description did not change in this engine cutover. The latest SkillOpt ReflACT result remains `.tmp/grep-benchmark/skillopt-final-06/summary.json`; this implementation-only change did not retrain the description.

## Earlier pure-Zig and FlashGrep measurements (historical)

合成 2000 文件语料：11/11 个 native / ripgrep 共有语义场景一致，输出重复 9 次确定。最终正则测试中 `Tool.invoke` 中位数 53.06 ms，rg 进程中位数 15.48 ms；两者口径不同，rg 数字含启动。FlashGrep 在该语料首次索引约 753 ms，索引 804 KB；同一 handle 查询中位数 0.57 ms，10 个位置与 rg 一致。

当前 Harness 仓库的限定符号查询：native `Tool.invoke` 中位数约 3.72 ms，FlashGrep 首次索引约 115 ms、索引约 3.7 MB、handle 复用查询约 0.29 ms；两者都返回 `src/runtime/scheduler.zig:120`。另一次全仓查询 native 约 89 ms，FlashGrep handle 查询约 1.88 ms。后者使用已建索引，不能与冷索引时间比较。

Qwen `qwen4-35b-a3b` 的 ACP 冒烟请求显式使用 `reasoning_effort=max`。限定工具的冒烟题完成并答中全部 9 项，实际使用 2 次 grep、3 次模型请求，用时约 23 秒。

最终自然任务实验位于 `.tmp/grep-benchmark/skillopt-final-06/summary.json`。SkillOpt 把候选描述从 633 字扩为 1538 字；validation hard 仍为 0，因为前后都未选用 grep，gate 拒绝候选。独立测试题 baseline 与 best 均为 hard 1.0、9/9 facts，各调用 2 次 grep；best 仍是原描述，不是候选提升。候选未写回生产工具。

SkillOpt summary 的 token_summary 只统计 optimizer，29,273 tokens，不含 ACP rollout。rollout 用量在各题 `model_requests.json` 单列。每组只有一题，不能据此宣称泛化改进。

## Removed hybrid-index measurements (historical)

The report at `.tmp/grep-benchmark/hybrid-native-01/results.json` records the removed implementation. Its 11/11 comparison results, timings, and index counters do not describe the current engine.

FlashGrep's same-round index timings and the old content-verification tradeoff are also historical; they do not compare with the current Rust-backed search path.

That implementation's regression suite covered cache freshness, index recovery, and output boundaries. `zig build test` reported 169 tests passed and 8 live tests skipped; those totals predate the Rust cutover.

The earlier implementation did not invoke the `rg` executable and did not claim full CLI compatibility. Its measurements and inline-flag limitation are historical, not assertions about the current ripgrep-backed matcher.
