//! 统一测试入口：引用所有模块，让 `zig build test` 收集各文件的 test 块。

test {
    _ = @import("agent.zig");
    _ = @import("model.zig");
    _ = @import("tool.zig");
    _ = @import("runtime/scheduler.zig");
    _ = @import("storage/storage.zig");
    _ = @import("config/root.zig");
}
