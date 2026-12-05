//! Stable facade; implementation lives in the agent_hub namespace.
const implementation = @import("agent_hub/persist.zig");
pub const max_task_bytes = implementation.max_task_bytes;
pub const max_bytes = implementation.max_bytes;
pub const Runtime = implementation.Runtime;
pub const Restored = implementation.Restored;
pub const Extras = implementation.Extras;
pub const encode = implementation.encode;
pub const decode = implementation.decode;

comptime {
    _ = implementation;
}
