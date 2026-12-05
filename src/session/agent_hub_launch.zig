//! Stable facade; implementation lives in the agent_hub namespace.
const implementation = @import("agent_hub/launch.zig");
pub const Options = implementation.Options;
pub const Environment = implementation.Environment;
pub const Launch = implementation.Launch;

comptime {
    _ = implementation;
}
