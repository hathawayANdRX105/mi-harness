//! 工具契约：所有工具（内置、MCP、子代理）适配的唯一接口。
//! 循环只看到 name / risk / invoke。

const std = @import("std");

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// 风险级别；dispatch 目前只透传，未来写工具需要审批时在此拦截。
    risk: Risk,
    context: ?*anyopaque = null,
    invoke_fn: ?*const fn (context: *anyopaque, allocator: std.mem.Allocator, call: Call) Error!Result = null,

    pub const Risk = enum { read, write };

    pub const Call = struct { id: []const u8, name: []const u8, arguments: []const u8 };
    /// 所有权：`call_id` 与 `output` 必须由传给 invoke 的 allocator 分配，
    /// 调用方（Agent.dispatch）负责 free；不得返回字面量或借用的切片。
    pub const Result = struct { call_id: []const u8, output: []const u8, failed: bool };

    pub const Error = std.mem.Allocator.Error || error{ Denied, Failed };

    pub fn invoke(self: Tool, allocator: std.mem.Allocator, call: Call) Error!Result {
        const context = self.context orelse return error.Failed;
        const invoke_fn = self.invoke_fn orelse return error.Failed;
        return invoke_fn(context, allocator, call);
    }
};
