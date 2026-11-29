//! `src/` 的入口：测试根。
//!
//! Zig 只会运行「从测试根文件可达」的代码里的 test 块，所以这里把每个模块
//! 都 `@import` 一次，`zig build test` 才能收集到全部测试。
//!
//! 为什么不是 `main.zig`：`main.zig` 是可执行文件入口，测试根一旦放进去，
//! 跑测试就等于编译整个 exe；两者职责不同，分开更清楚。
//! 为什么不是 `lib.zig`：本项目目前只产出 exe，没有库 API 需要导出，
//! 等真的需要对外暴露类型时，这里再补 `pub const` 重导出。

test {
    _ = @import("agent.zig");
    _ = @import("model.zig");
    _ = @import("tool.zig");
    _ = @import("acp.zig");
    _ = @import("runtime/scheduler.zig");
    _ = @import("storage/storage.zig");
    _ = @import("config/root.zig");
}
