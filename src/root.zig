//! `src/` 的入口：测试根 + 对外模块根。
//!
//! Zig 只会运行「从测试根文件可达」的代码里的 test 块，所以这里把每个模块
//! 都 `@import` 一次，`zig build test` 才能收集到全部单元测试。
//!
//! 为什么不是 `main.zig`：`main.zig` 是可执行文件入口，测试根一旦放进去，
//! 跑测试就等于编译整个 exe；两者职责不同，分开更清楚。
//!
//! 同时这里也是 `tests/live.zig`（集成测试）通过命名模块 `mi_harness` 引用的
//! 模块根：集成测试在 tests/ 目录下，通过 `@import("mi_harness")` 拿到 src/
//! 的类型，不必把测试文件塞进 src/。需要对外暴露什么类型就在下面补一行。

pub const Model = @import("model.zig").Model;
pub const OpenAiModel = @import("model.zig").OpenAiModel;
pub const Agent = @import("runtime/agent.zig").Agent;
pub const AgentState = @import("runtime/agent.zig").AgentState;
pub const AgentEvent = @import("runtime/agent.zig").AgentEvent;
pub const Record = @import("runtime/agent.zig").Record;
pub const Part = @import("runtime/agent.zig").Part;
pub const runtime = @import("runtime/root.zig");
pub const host = @import("host.zig");
pub const Scheduler = @import("runtime/scheduler.zig").Scheduler;
pub const Storage = @import("storage/root.zig").Storage;
pub const Tool = @import("tool/root.zig").Tool;
pub const tool = @import("tool/root.zig");
pub const config = @import("config/root.zig");
pub const env = @import("config/env.zig");
pub const context = @import("context/root.zig");
pub const profiles = @import("storage/root.zig").profiles;

test {
    _ = Model;
    _ = Agent;
    _ = tool;
    _ = @import("acp.zig");
    _ = Scheduler;
    _ = Storage;
    _ = env;
    _ = context;
    _ = config;
    _ = host;
    _ = profiles;
}
