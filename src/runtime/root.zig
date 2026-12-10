//! Runtime 模块根：agent 循环 + scheduler。
//!
//! 对外只暴露执行层类型；`Model` 是外部协议适配器，`Acp` 是传输层，
//! 两者不放进 runtime。`src/root.zig` 继续作为整个工程的测试/导出根。

pub const Agent = @import("agent.zig").Agent;
pub const AgentState = @import("agent.zig").AgentState;
pub const AgentEvent = @import("agent.zig").AgentEvent;
pub const Snapshot = @import("agent.zig").Snapshot;
pub const Record = @import("agent.zig").Record;
pub const Part = @import("agent.zig").Part;
pub const Summary = @import("agent.zig").Summary;
pub const StopReason = @import("agent.zig").StopReason;
pub const Observer = @import("agent.zig").Observer;
pub const ToolEvent = @import("agent.zig").ToolEvent;
pub const ToolObserver = @import("agent.zig").ToolObserver;
pub const Control = @import("agent.zig").Control;

pub const Scheduler = @import("scheduler.zig").Scheduler;
pub const Runtime = @import("host.zig").Runtime;
pub const HostConfig = @import("host.zig").Config;
pub const PreparedTurn = @import("host.zig").PreparedTurn;
