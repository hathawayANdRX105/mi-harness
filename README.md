# mi-harness

ACP agent harness：JSON-RPC over stdio 服务加 CLI 入口。本地仓无远端无 CI，本地提交即交接。

## 构建与运行

```bash
zig build                  # 生成 zig-out/bin/mi-harness
zig build run              # CLI 单次 turn
./zig-out/bin/mi-harness --acp # ACP 服务端，stdin/stdout 收发 JSON-RPC
zig build test             # 单元测试 + live 测试（live 默认 skip）
```

依赖系统 `sqlite3` 与 `zstd`。配置层优先级：默认值 → 用户 ZON → 项目 ZON → `KYMIDO_*` 环境变量 → 命令行。

## 结构

```text
src/
├── main.zig        # 进程入口与装配
├── acp.zig         # ACP 协议编解码、会话生命周期、workspace 方法
├── root.zig        # 库导出面
├── model.zig       # OpenAI 兼容模型客户端
├── runtime/        # Scheduler + Agent；全局最多一个 turn 在飞
├── storage/        # SQLite 会话存储、树/epoch、JSONL+zstd 冷归档
├── context/        # 五阶段上下文压缩
├── config/         # 分层配置
└── tool/           # read/write/grep/bash 内建工具
tests/
└── live.zig        # 真实端点集成测试，KYMIDO_LIVE=1 才运行
```

## Agent 状态机

核心设计见 [docs/agent_fsm.md](docs/agent_fsm.md)：Agent 是会话聚合根与单并发执行单元，状态平铺在 Agent 上；Turn 只保留 turn_id/cancel/started_at 等载体字段；Scheduler 只做全局并发准入门，不实现 FSM。

## 会话与归档

- `session/list` 返回 `sessionId`、`cwd`、`title`、`archived`、`status`、`lastStop`、`lastActiveAt`、`workspaceId`；状态优先级为 `archived > running > last_stop > idle`。
- 会话生命周期扩展方法：`session/rename`、`session/archive`、`session/unarchive`、`session/delete`、`session/history`、`session/read`。
- 工作区由规范化 cwd 自动归属；`workspace/list`、`workspace/create`、`workspace/dirs` 提供目录选择。
- 归档把 entries 序列化为 JSONL，zstd level 3 压缩到 `<db_dir>/archives/<id>.jsonl.zst`，`session_archives` 保存 sha256 元数据；恢复时校验并写回。
