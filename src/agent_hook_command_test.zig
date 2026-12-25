//! Keep the pure hook contracts in the src module root for neutral leaves.
test {
    _ = @import("session/agent_hook_command.zig");
    _ = @import("session/agent_hook_fold.zig");
}
