# Agent 状态机

本文记录 `mi-harness` 的会话状态机边界。核心结论：**Agent 是会话聚合根与单并发执行单元，Scheduler 只做全局并发调度，Turn 只是执行载体。**

## 1. 职责边界

```text
Scheduler:
  持有 Map<agent_id, *Agent>
  全局并发上限与准入门
  线程/存储编排

Agent:
  会话状态机
  历史记录、cwd、meta、last_outcome
  当前 turn 载体 active_turn

Turn / ActiveTurn:
  turn_id
  cancel
  started_at
  输入、observer 等执行上下文（由 runtime 适配器传入）

ACP Server:
  sessionId -> Agent 查找
  协议编解码、observer 写帧

Storage:
  持久化快照与归档
```

Scheduler 不实现 FSM，不维护 `cwds`、`Server.running` 或独立 `SessionLifecycle`。会话能否接 prompt、能否归档，只看 `Agent.state`。

## 2. 平铺状态

状态全部在 Agent 上，Turn 不拥有状态：

```zig
pub const AgentState = enum {
    idle,
    preparing,   // 收到 prompt，压缩/写 input
    modeling,    // 模型请求与流式接收
    tooling,     // 执行工具调用
    cancelling,  // 已接受取消，等待安全点收尾
    persisting,  // 写 turn_end / last_stop
    archived,
};
```

- `completed / cancelled / failed` 是当前可产生的 `last_outcome`；`max_iters` 只为读取旧库保留，不再产生。
- `archived` 是 Agent 状态；`deleted` 是从 Scheduler 移除，不是状态。
- `blocked` 不在当前状态机中；接入 ask/审批时再新增，避免死状态。

`ActiveTurn` 只持有：

```zig
pub const ActiveTurn = struct {
    id: u64,
    cancel: std.atomic.Value(bool),
    started_at: i64,
};
```

## 3. 转移规则

采用 `(previous_state, event) -> next_state + effects`。状态本身被动；事件由 runtime/ACP 适配器送入。

`Agent.run` 是一个 `while (true) switch (self.state)` 事件循环：每个状态分支只产生一个事件并调用 `Agent.step(event)`，由转移表决定下一状态；模型请求、工具执行这类阻塞调用是该状态的 entry action，**不再有第二套 Turn 状态**。

| 当前状态 | 事件 | 下一状态 | 主要副作用 |
|---|---|---|---|
| idle | prompt_received | preparing | 建 turn、压缩检查、写 input |
| idle | archive_requested | archived | 归档压缩/写冷文件 |
| preparing | prepared | modeling | 发模型请求 |
| preparing | cancel_requested | cancelling | 置 cancel 标志 |
| preparing | turn_stopped | persisting | 收尾 turn_end |
| modeling | model_delta | modeling | 发 observer 增量，不改变宏观状态 |
| modeling | model_response(no tools) | persisting | 写 assistant/turn_end(completed) |
| modeling | model_response(tools) | tooling | 写 tool_calls |
| modeling | cancel_requested | cancelling | 置 cancel 标志 |
| tooling | tool_result | modeling | 写 tool_result，准备下一轮 |
| tooling | cancel_requested | cancelling | 置 cancel 标志 |
| cancelling | turn_stopped | persisting | 写 turn_end(cancelled) |
| persisting | persist_done | idle | 写 last_outcome，清 active_turn |
| persisting | persist_failed | idle | 回滚内存，last_outcome=failed |
| archived | unarchive_requested | idle | 解压恢复 entries |

非法事件返回 `null`，不改变状态；例如 archived 接 prompt、running 接 archive 都必须拒绝。

## 4. 持久化边界

`Agent.run` 只负责产生记录和 `turn_end`；`Scheduler.runTurn` 在一个事务里把新增记录写入 Storage。只有写入成功后才调用 `Agent.finishTurn(reason)` 回到 idle；写入失败调用 `Agent.failPersist(...)`，回滚内存并保留错误终态。

这样内存状态和磁盘状态不会出现“turn 已显示 completed，但磁盘没写”的不一致。

## 5. 并发

- 单 Agent 单并发：`Agent.beginTurn()` 只允许从 idle 进入 preparing；`active_turn` 非空时再次 prompt 返回 Busy。
- Scheduler 全局准入：`tryBeginTurn()` / `endTurn()` 控制全局并发上限，默认 1；以后可以提高到 N，不需要改 Agent 状态机。
- ACP 的 `workers` 只保存线程句柄与 join 资源，不再作为会话状态来源；`session/list`、`read`、`archive`、`delete` 都读 `Agent.snapshot()`。

## 6. 迁移顺序

1. 定义 `AgentState`/`AgentEvent`/`transition` 与穷举测试。
2. 把 cwd、meta、last_outcome、active_turn 收回 Agent，删除 `Scheduler.cwds`。
3. `Agent.run` 通过 `Agent.step(event)` 推进状态，保留 `run()` 适配器。
4. ACP 删除 `Server.running` 状态语义，改为 `sessionId -> *Agent`。
5. kymido 只保留连接事实；前端只留乐观 pending，刷新以 Agent 快照为准。

## 7. 可嵌入 Host

`build.zig` 暴露 `mi_harness` module，入口 `src/root.zig`。宿主使用
`host.Runtime.init(allocator, io, host.Config)`；不启动 ACP、不创建 UDS。
ACP/CLI 仍是独立入口，继续使用同一 Agent/Scheduler 执行与持久化逻辑。

- `HostConfig.database_path` 指定独立 SQLite 文件；配置、模型能力、选择和会话历史由
  Harness 管理，不依赖 kymido 的 `channel` 或 server schema。
- profiles schema 随会话库的 `PRAGMA user_version` 阶梯升级（当前 v5），包含 profile 的 endpoint、keys、headers、icon
  与模型 context/output/efforts；目录视图只给 key 数量，不暴露 key 字节。
- Host 可在未配置模型时打开；prompt 返回 `ProfileRequired`，不选择任意目录模型。
  `prepareTurn` 先验证显式选择与能力，再进入 Busy；`runPrepared`/`abortPrepared` 接管资源。
- 同一 Host 最多一个活动 turn。取消唤醒阻塞网络读取；关闭等待 turn 完成后，才释放
  Scheduler、模型连接和 Storage。宿主仍须停止自己的请求入口并 join 传输 worker。
- `importProfile` 按 profile key 做一次性拷贝；已存在的 profile 不被重新导入覆盖。
  relay 旧表解析属于应用的显式迁移命令，不属于 Harness 常态查询。
- `zig build test` 包含 Host 的配置恢复、旧版本升级与导入回滚回归；真实上游测试只有在
  `KYMIDO_LIVE=1` 及相应凭据配置时才执行。

