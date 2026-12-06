//! Stable facade; implementation lives in the agent_hub namespace.
pub const presentation = @import("agent_hub/presentation.zig");
const implementation = @import("agent_hub/model.zig");
pub const Provider = implementation.Provider;
pub const Role = implementation.Role;
pub const Phase = implementation.Phase;
pub const Status = implementation.Status;
pub const StopReason = implementation.StopReason;
pub const max_workers = implementation.max_workers;
pub const default_concurrency = implementation.default_concurrency;
pub const max_targets = implementation.max_targets;
pub const Scope = implementation.Scope;
pub const EnqueueOptions = implementation.EnqueueOptions;
pub const max_tasks = implementation.max_tasks;
pub const max_text_bytes = implementation.max_text_bytes;
pub const max_id = implementation.max_id;
pub const Binding = implementation.Binding;
pub const Start = implementation.Start;
pub const ModelId = implementation.ModelId;
pub const Slot = implementation.Slot;
pub const Lease = implementation.Lease;
pub const Task = implementation.Task;
pub const Hub = implementation.Hub;

comptime {
    _ = presentation;
    _ = implementation;
}
