//! Shared pure shell invocation planning; runtime and filesystem work remain in native adapters.
const implementation = @import("agent_shell/plan.zig");
pub const Family = implementation.Family;
pub const Plan = implementation.Plan;
pub const Options = implementation.Options;
pub const Gate = implementation.Gate;
pub const family = @import("agent_shell/syntax.zig").family;
pub const integration = @import("agent_shell/integration.zig");
comptime {
    _ = implementation;
}
