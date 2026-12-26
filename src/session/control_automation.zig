//! Shared automation vocabulary and strict parameter validation. No OS or live state.
//! A registry entry does not advertise a live method: the platform/CLI/MCP must be wired together first.
const std = @import("std");
const cp = @import("control_plane.zig");

pub const max_safe_id = 9_007_199_254_740_991;
pub const max_text_bytes = 1024 * 1024;
pub const Kind = enum { id, integer, number, boolean, text, bytes, json, address, keys, ids };
pub const Field = struct {
    name: []const u8,
    kind: Kind,
    required: bool = false,
    min: f64 = 0,
    max: f64 = max_safe_id,
    max_bytes: usize = max_text_bytes,
    choices: []const []const u8 = &.{},
};
pub const Transport = enum { control, agent };
pub const Spec = struct {
    transport: Transport = .control,
    wire: []const u8,
    group: []const u8,
    verb: []const u8,
    tool: []const u8,
    description: []const u8,
    fields: []const Field = &.{},
    /// An explicit target surface or window, never an implicit current focus.
    target: ?[]const u8 = null,
    /// Mutates only the explicit target pane. Structural/global operations
    /// remain exclusive even when their syntax includes a surface selector.
    pane_mutation: bool = false,
};
const id: Field = .{ .name = "id", .kind = .id, .required = true };
const window: Field = .{ .name = "window", .kind = .id, .required = true };
const optional_window: Field = .{ .name = "window", .kind = .id };
const hub: Field = .{ .name = "hub", .kind = .text, .max_bytes = 36 };
const targets: Field = .{ .name = "targets", .kind = .ids };
const priority: Field = .{ .name = "priority", .kind = .integer, .min = -100, .max = 100 };
const text: Field = .{ .name = "text", .kind = .bytes, .required = true };
const name: Field = .{ .name = "name", .kind = .text, .required = true, .max_bytes = 4096 };

pub const specs = [_]Spec{
    .{ .wire = "hub.show", .group = "hub", .verb = "show", .tool = "hub_show", .description = "Show a dedicated agent role view without starting or stopping a provider.", .fields = &.{ .{ .name = "role", .kind = .text, .required = true, .choices = &.{ "controller", "supervisor" } }, hub, optional_window } },
    .{ .wire = "hub.hide", .group = "hub", .verb = "hide", .tool = "hub_hide", .description = "Hide this hub's dedicated agent view and return to the previous workspace, preserving providers and tasks.", .fields = &.{ hub, optional_window } },
    .{ .wire = "hub.controls", .group = "hub", .verb = "controls", .tool = "hub_controls", .description = "Read visible published hub controls and their content-point coordinates. Disabled controls are marked; resnapshot after every UI change.", .fields = &.{ hub, optional_window } },
    .{ .wire = "hub.list", .group = "hub", .verb = "list", .tool = "hub_list", .description = "List independent hubs in a window, preserving their settings, task IDs and histories.", .fields = &.{optional_window} },
    .{ .wire = "hub.create", .group = "hub", .verb = "create", .tool = "hub_create", .description = "Create and select a fresh independent hub in a window without altering existing queues.", .fields = &.{optional_window} },
    .{ .wire = "hub.select", .group = "hub", .verb = "select", .tool = "hub_select", .description = "Select an owned hub for the window UI. Managed agents retain their own source identity.", .fields = &.{ .{ .name = "hub", .kind = .text, .required = true, .max_bytes = 36 }, optional_window } },
    .{ .wire = "hub.configure", .group = "hub", .verb = "configure", .tool = "hub_configure", .description = "Set the worker limit. Active workers keep their leases when the limit is lowered.", .fields = &.{ .{ .name = "concurrency", .kind = .integer, .required = true, .min = 1, .max = @import("agent_hub/model.zig").max_workers }, hub, optional_window } },
    .{ .wire = "hub.priority", .group = "hub", .verb = "priority", .tool = "hub_priority", .description = "Set a queued task priority. Higher values run first; equal values retain queue order.", .fields = &.{ id, .{ .name = "priority", .kind = .integer, .required = true, .min = -100, .max = 100 }, hub, optional_window } },
    .{ .wire = "hub.reorder", .group = "hub", .verb = "reorder", .tool = "hub_reorder", .description = "Move a queued task before another queued task, adopting that priority. Omit before to move to the queue tail.", .fields = &.{ id, .{ .name = "before", .kind = .id }, hub, optional_window } },
    .{ .wire = "hub.targets", .group = "hub", .verb = "targets", .tool = "hub_targets", .description = "Explicitly rebind a queued task to live target panes. An empty target array requires exclusive execution.", .fields = &.{ id, .{ .name = "targets", .kind = .ids, .required = true }, hub, optional_window } },
    .{ .wire = "hub.status", .group = "hub", .verb = "status", .tool = "hub_status", .description = "Read the controller, supervisor and bounded task queue.", .fields = &.{ hub, optional_window } },
    .{ .wire = "hub.start", .group = "hub", .verb = "start", .tool = "hub_start", .description = "Start the interactive controller or arm the task-driven pane supervisor. Omitted provider uses the role selection, initially Claude.", .fields = &.{ .{ .name = "role", .kind = .text, .required = true, .choices = &.{ "controller", "supervisor" } }, .{ .name = "provider", .kind = .text, .choices = &.{ "claude", "codex" } }, hub, optional_window } },
    .{ .wire = "hub.stop", .group = "hub", .verb = "stop", .tool = "hub_stop", .description = "Stop a hub role without a GUI running-job prompt. Native process exit still settles task leases.", .fields = &.{ .{ .name = "role", .kind = .text, .required = true, .choices = &.{ "controller", "supervisor" } }, hub, optional_window } },
    .{ .wire = "hub.submit", .group = "hub", .verb = "submit", .tool = "hub_submit", .description = "Controller-only: enqueue a pane task with an idempotency key; disjoint target panes may execute concurrently; omitted targets require app-wide exclusivity.", .fields = &.{ .{ .name = "key", .kind = .text, .required = true, .max_bytes = 128 }, .{ .name = "title", .kind = .text, .required = true, .max_bytes = 256 }, .{ .name = "prompt", .kind = .text, .required = true, .max_bytes = 64 * 1024 }, targets, priority, hub, optional_window } },
    .{ .wire = "hub.task", .group = "hub", .verb = "task", .tool = "hub_task", .description = "Read an exact task's status and result. Reported completion retains the execution slot until native exit.", .fields = &.{ id, hub, optional_window } },
    .{ .wire = "hub.complete", .group = "hub", .verb = "complete", .tool = "hub_complete", .description = "Supervisor-only: report the current task result. The inherited task context and live caller are verified.", .fields = &.{ id, .{ .name = "result", .kind = .text, .required = true, .max_bytes = 64 * 1024 }, .{ .name = "succeeded", .kind = .boolean, .required = true }, hub, optional_window } },
    .{ .wire = "hub.cancel", .group = "hub", .verb = "cancel", .tool = "hub_cancel", .description = "Cancel a queued or running task. Cancellation revokes new pane mutations and waits for native exit.", .fields = &.{ id, hub, optional_window } },
    .{ .wire = "hub.forget", .group = "hub", .verb = "forget", .tool = "hub_forget", .description = "Retire a finished task after native execution has stopped, preserving its history while freeing queue capacity.", .fields = &.{ id, hub, optional_window } },
    .{ .wire = "hub.history", .group = "hub", .verb = "history", .tool = "hub_history", .description = "Read retired task metadata newest first. before is an exclusive task ID cursor; use hub_task for full details.", .fields = &.{ .{ .name = "before", .kind = .id }, .{ .name = "limit", .kind = .integer, .min = 1, .max = 64 }, hub, optional_window } },
    .{ .wire = "hub.retry", .group = "hub", .verb = "retry", .tool = "hub_retry", .description = "Explicitly retry a settled failed or cancelled task with a fresh task ID. A pending retry is reused. Supply a stable key when retrying a lost RPC response.", .fields = &.{ id, .{ .name = "key", .kind = .text, .required = true, .max_bytes = 128 }, hub, optional_window } },
    .{ .wire = "hub.save", .group = "hub", .verb = "save", .tool = "hub_save", .description = "Retry a failed hub state write after fixing the filesystem. Does not execute or retry an AI task.", .fields = &.{ hub, optional_window } },
    .{ .wire = "hub.provider", .group = "hub", .verb = "provider", .tool = "hub_provider", .description = "Select a stopped role's next provider without starting it, preserving its per-provider model choices.", .fields = &.{ .{ .name = "role", .kind = .text, .required = true, .choices = &.{ "controller", "supervisor" } }, .{ .name = "provider", .kind = .text, .required = true, .choices = &.{ "claude", "codex" } }, hub, optional_window } },
    .{ .wire = "hub.model", .group = "hub", .verb = "model", .tool = "hub_model", .description = "Select the role's next provider model. Empty model restores the provider default; live or armed roles must stop first.", .fields = &.{ .{ .name = "role", .kind = .text, .required = true, .choices = &.{ "controller", "supervisor" } }, .{ .name = "model", .kind = .text, .required = true, .max_bytes = 128 }, hub, optional_window } },
    .{ .wire = "tasks.list", .group = "tasks", .verb = "list", .tool = "tasks_list", .description = "Lead conversation only: list the AI tasks of this project, with title, state, how long, the question asked, the start of the last answer and changed files." },
    .{ .wire = "tasks.read", .group = "tasks", .verb = "read", .tool = "tasks_read", .description = "Lead conversation only: read the end of one task's terminal (default 80 lines).", .target = "id", .fields = &.{ id, .{ .name = "lines", .kind = .integer, .min = 1, .max = 400 } } },
    .{ .wire = "tasks.send", .group = "tasks", .verb = "send", .tool = "tasks_send", .description = "Lead conversation only: pass a message to one task's agent. It is typed into that terminal, marked as coming from the lead, once the agent is idle and the user has nothing half-typed there; until then the status is queued. A task waiting for approval cannot be answered this way.", .target = "id", .fields = &.{ id, .{ .name = "text", .kind = .bytes, .required = true, .max_bytes = @import("task_chief.zig").max_message_bytes } } },
    .{ .wire = "tasks.new", .group = "tasks", .verb = "new", .tool = "tasks_new", .description = "Lead conversation only: start a new task the user asked for, in its own terminal. The agent sees only this prompt, so make it complete. place own_folder (default) gives it a separate copy of the repository on a new branch; project_folder works on the user's current files. The user's view does not move.", .fields = &.{ .{ .name = "title", .kind = .text, .required = true, .max_bytes = 120 }, .{ .name = "prompt", .kind = .bytes, .required = true, .max_bytes = @import("task_chief.zig").max_message_bytes }, .{ .name = "place", .kind = .text, .choices = &.{ "own_folder", "project_folder" } }, .{ .name = "agent", .kind = .text, .choices = &.{ "claude", "codex" } } } },
    .{ .wire = "tasks.answer", .group = "tasks", .verb = "answer", .tool = "tasks_answer", .description = "Lead conversation only, when the user has chosen: pick in the question window a task is showing (state waits_for_choice; tasks_list gives the numbered options). Give one number, or for a multiple-choice window every number that should stay ticked. A window can hold several questions and end with a page that submits them: call tasks_list again after a moment and go on until the state changes. Permission prompts are refused.", .target = "id", .fields = &.{ id, .{ .name = "options", .kind = .ids, .required = true } } },
    .{ .wire = "tasks.finish", .group = "tasks", .verb = "finish", .tool = "tasks_finish", .description = "Lead conversation only, when the user asked for it: commit and merge a task that has its own folder into the project's branch, or open its pull request. when=now needs a task that has stopped; when=when_done does it as soon as the task stops without a question. close=true also closes the task after a successful merge. The outcome arrives later as task news.", .target = "id", .fields = &.{ id, .{ .name = "how", .kind = .text, .required = true, .choices = &.{ "merge", "pull_request" } }, .{ .name = "when", .kind = .text, .choices = &.{ "now", "when_done" } }, .{ .name = "close", .kind = .boolean } } },
    .{ .wire = "tasks.notes", .group = "tasks", .verb = "notes", .tool = "tasks_notes", .description = "Lead conversation only: read this project's instructions (standing rules every new task receives) and memory (facts and decisions kept across tasks)." },
    .{ .wire = "tasks.writeNotes", .group = "tasks", .verb = "write-notes", .tool = "tasks_write_notes", .description = "Lead conversation only, when the user asked for it: replace the project's instructions or memory with this complete text. Read tasks_notes first and keep what is already there. Tasks started from now on receive it.", .fields = &.{ .{ .name = "which", .kind = .text, .required = true, .choices = &.{ "instructions", "memory" } }, .{ .name = "text", .kind = .text, .required = true, .max_bytes = @import("task_chief.zig").max_notes_bytes } } },
    .{ .wire = "tasks.close", .group = "tasks", .verb = "close", .tool = "tasks_close", .description = "Lead conversation only, when the user asked for it: close a task's terminal. Its own folder is removed only when nothing would be lost; otherwise it stays under Leftover folders. A working task needs even_if_working=true.", .target = "id", .fields = &.{ id, .{ .name = "even_if_working", .kind = .boolean } } },
    .{ .wire = "tasks.stop", .group = "tasks", .verb = "stop", .tool = "tasks_stop", .description = "Lead conversation only, when the user asked for it: interrupt what a task is doing now. Its conversation stays; use tasks_send to go on.", .target = "id", .fields = &.{id} },
    .{ .wire = "tasks.setAside", .group = "tasks", .verb = "set-aside", .tool = "tasks_set_aside", .description = "Lead conversation only, when the user asked for it: move a finished task to Set aside at the bottom of the list, or bring it back with aside=false.", .target = "id", .fields = &.{ id, .{ .name = "aside", .kind = .boolean } } },
    .{ .wire = "events.subscribe", .group = "events", .verb = "subscribe", .tool = "events_subscribe", .description = "Subscribe to live surface lifecycle, metadata and selection notifications; collect a bounded batch. Starts now; no replay or durable audit guarantee.", .fields = &.{ .{ .name = "duration_ms", .kind = .integer, .min = 1, .max = 30000 }, .{ .name = "max_events", .kind = .integer, .min = 1, .max = 256 } } },
    .{ .wire = "session.capture", .group = "session", .verb = "capture", .tool = "session_capture", .description = "Read a terminal screen, optionally including bounded scrollback.", .target = "id", .fields = &.{ id, .{ .name = "scrollback", .kind = .boolean }, .{ .name = "lines", .kind = .integer, .min = 1, .max = 100000 } } },
    .{ .wire = "session.readOutput", .group = "session", .verb = "read-output", .tool = "session_read_output", .description = "Read retained raw terminal bytes by offset as base64, with gap and reader epoch. Start at offset 0 without epoch; resume using the returned epoch. History is bounded to 256 KiB and resets on host exec.", .target = "id", .fields = &.{ id, .{ .name = "offset", .kind = .integer, .required = true }, .{ .name = "epoch", .kind = .text, .max_bytes = 32 }, .{ .name = "max_bytes", .kind = .integer, .min = 1, .max = 64 * 1024 } } },
    .{ .wire = "session.subscribeOutput", .group = "session", .verb = "subscribe-output", .tool = "session_subscribe_output", .description = "Collect a bounded live raw-output batch, preserving arbitrary bytes as base64. No historical replay.", .target = "id", .fields = &.{ id, .{ .name = "duration_ms", .kind = .integer, .min = 1, .max = 30000 }, .{ .name = "max_bytes", .kind = .integer, .min = 1, .max = 8 * 1024 * 1024 } } },
    .{ .wire = "session.sendText", .group = "session", .verb = "send-text", .tool = "session_send_text", .description = "Send exact text bytes to the chosen terminal without bracketed paste or newline conversion.", .target = "id", .pane_mutation = true, .fields = &.{ id, text } },
    .{ .wire = "session.sendKeys", .group = "session", .verb = "send-keys", .tool = "session_send_keys", .description = "Send named keys using the target terminal's negotiated input modes.", .target = "id", .pane_mutation = true, .fields = &.{ id, .{ .name = "keys", .kind = .keys, .required = true } } },
    .{ .wire = "session.focus", .group = "session", .verb = "focus", .tool = "session_focus", .description = "Select the exact surface and bring its owning window forward.", .target = "id", .pane_mutation = true, .fields = &.{id} },
    .{ .wire = "session.close", .group = "session", .verb = "close", .tool = "session_close", .description = "Close the chosen surface and its empty pane/workspace/window containers without a GUI running-job prompt. Unsaved documents or browser confirmation return an error; poll sessions to observe completion.", .target = "id", .pane_mutation = true, .fields = &.{id} },
    .{ .wire = "session.spawn", .group = "session", .verb = "spawn", .tool = "session_spawn", .description = "Create a terminal, browser or untitled editor in the target pane.", .target = "id", .pane_mutation = true, .fields = &.{ id, .{ .name = "kind", .kind = .text, .choices = &.{ "terminal", "browser", "editor" } } } },
    .{ .wire = "session.resize", .group = "session", .verb = "resize", .tool = "session_resize", .description = "Resize the chosen terminal's pane using its real layout.", .target = "id", .fields = &.{ id, .{ .name = "cols", .kind = .integer, .required = true, .min = 2, .max = 10000 }, .{ .name = "rows", .kind = .integer, .required = true, .min = 1, .max = 10000 } } },
    .{ .wire = "panes.list", .group = "panes", .verb = "list", .tool = "panes_list", .description = "Inspect pane trees and the surfaces they own.", .fields = &.{optional_window} },
    .{ .wire = "pane.split", .group = "pane", .verb = "split", .tool = "pane_split", .description = "Split the chosen surface's pane horizontally or vertically.", .target = "id", .fields = &.{ id, .{ .name = "direction", .kind = .text, .required = true, .choices = &.{ "horizontal", "vertical" } } } },
    .{ .wire = "pane.focus", .group = "pane", .verb = "focus", .tool = "pane_focus", .description = "Focus the pane containing an exact surface.", .target = "id", .fields = &.{id} },
    .{ .wire = "pane.close", .group = "pane", .verb = "close", .tool = "pane_close", .description = "Close the pane without a GUI running-job prompt. Unsaved documents or browser confirmation return an error; poll panes to observe completion.", .target = "id", .fields = &.{id} },
    .{ .wire = "pane.resize", .group = "pane", .verb = "resize", .tool = "pane_resize", .description = "Set the chosen pane's parent split ratio.", .target = "id", .fields = &.{ id, .{ .name = "ratio", .kind = .number, .required = true, .min = 0.05, .max = 0.95 } } },
    .{ .wire = "pane.move", .group = "pane", .verb = "move", .tool = "pane_move", .description = "Move a pane to another workspace in its current window through the product ownership transaction.", .target = "id", .fields = &.{ id, .{ .name = "workspace", .kind = .integer, .required = true, .max = 100000 } } },
    .{ .wire = "workspaces.list", .group = "workspaces", .verb = "list", .tool = "workspaces_list", .description = "List workspaces in live windows.", .fields = &.{optional_window} },
    .{ .wire = "workspace.new", .group = "workspace", .verb = "new", .tool = "workspace_new", .description = "Create a workspace in an exact window.", .target = "window", .fields = &.{window} },
    .{ .wire = "workspace.move", .group = "workspace", .verb = "move", .tool = "workspace_move", .description = "Move a workspace and all its live panes to another window without restarting terminal processes.", .target = "window", .fields = &.{ window, .{ .name = "index", .kind = .integer, .required = true, .max = 100000 }, .{ .name = "destination", .kind = .id, .required = true } } },
    .{ .wire = "workspace.focus", .group = "workspace", .verb = "focus", .tool = "workspace_focus", .description = "Select a workspace by its current window and index.", .target = "window", .fields = &.{ window, .{ .name = "index", .kind = .integer, .required = true, .max = 100000 } } },
    .{ .wire = "workspace.rename", .group = "workspace", .verb = "rename", .tool = "workspace_rename", .description = "Rename a workspace.", .target = "window", .fields = &.{ window, .{ .name = "index", .kind = .integer, .required = true, .max = 100000 }, name } },
    .{ .wire = "workspace.close", .group = "workspace", .verb = "close", .tool = "workspace_close", .description = "Close a workspace through normal product guards.", .target = "window", .fields = &.{ window, .{ .name = "index", .kind = .integer, .required = true, .max = 100000 } } },
    .{ .wire = "windows.list", .group = "windows", .verb = "list", .tool = "windows_list", .description = "List Maru windows and their geometry." },
    .{ .wire = "window.new", .group = "window", .verb = "new", .tool = "window_new", .description = "Create a Maru window." },
    .{ .wire = "window.focus", .group = "window", .verb = "focus", .tool = "window_focus", .description = "Bring an exact Maru window forward.", .target = "window", .fields = &.{window} },
    .{ .wire = "window.close", .group = "window", .verb = "close", .tool = "window_close", .description = "Close a Maru window through normal product guards.", .target = "window", .fields = &.{window} },
    .{ .wire = "window.resize", .group = "window", .verb = "resize", .tool = "window_resize", .description = "Set window content size in logical points.", .target = "window", .fields = &.{ window, .{ .name = "width", .kind = .integer, .required = true, .min = 200, .max = 16384 }, .{ .name = "height", .kind = .integer, .required = true, .min = 100, .max = 16384 } } },
    .{ .wire = "window.move", .group = "window", .verb = "move", .tool = "window_move", .description = "Move a window using screen coordinates in logical points.", .target = "window", .fields = &.{ window, .{ .name = "x", .kind = .number, .required = true, .min = -100000, .max = 100000 }, .{ .name = "y", .kind = .number, .required = true, .min = -100000, .max = 100000 } } },
    .{ .wire = "window.minimize", .group = "window", .verb = "minimize", .tool = "window_minimize", .description = "Minimize or restore a window.", .target = "window", .fields = &.{ window, .{ .name = "enabled", .kind = .boolean, .required = true } } },
    .{ .wire = "window.fullscreen", .group = "window", .verb = "fullscreen", .tool = "window_fullscreen", .description = "Enter or leave native full screen.", .target = "window", .fields = &.{ window, .{ .name = "enabled", .kind = .boolean, .required = true } } },
    .{ .wire = "app.actions", .group = "app", .verb = "actions", .tool = "app_actions", .description = "Discover current app command identifiers and descriptions." },
    .{ .wire = "app.state", .group = "app", .verb = "state", .tool = "app_state", .description = "Read current window, focus and modal state.", .fields = &.{optional_window} },
    .{ .wire = "app.action", .group = "app", .verb = "action", .tool = "app_action", .description = "Run a discovered product menu or command-palette action in an exact window.", .target = "window", .fields = &.{ window, .{ .name = "action", .kind = .text, .required = true, .max_bytes = 4096 } } },
    .{ .wire = "app.openFile", .group = "app", .verb = "open-file", .tool = "app_open_file", .description = "Open an absolute file path in a chosen Maru window.", .target = "window", .fields = &.{ window, .{ .name = "path", .kind = .text, .required = true, .max_bytes = 16384 } } },
    .{ .wire = "app.sendKeys", .group = "app", .verb = "send-keys", .tool = "app_send_keys", .description = "Send keys through the app UI routing, including active overlays.", .target = "window", .fields = &.{ window, .{ .name = "keys", .kind = .keys, .required = true } } },
    .{ .wire = "app.type", .group = "app", .verb = "type", .tool = "app_type", .description = "Commit text through the focused app UI text-input path.", .target = "window", .fields = &.{ window, text } },
    .{ .wire = "app.click", .group = "app", .verb = "click", .tool = "app_click", .description = "Click a content coordinate through the app pointer route.", .target = "window", .fields = &.{ window, .{ .name = "x", .kind = .number, .required = true, .max = 100000 }, .{ .name = "y", .kind = .number, .required = true, .max = 100000 }, .{ .name = "button", .kind = .text, .choices = &.{ "left", "right", "middle" } } } },
    .{ .wire = "app.scroll", .group = "app", .verb = "scroll", .tool = "app_scroll", .description = "Scroll through the app pointer route at a content coordinate.", .target = "window", .fields = &.{ window, .{ .name = "x", .kind = .number, .required = true, .max = 100000 }, .{ .name = "y", .kind = .number, .required = true, .max = 100000 }, .{ .name = "dx", .kind = .number, .required = true, .min = -100000, .max = 100000 }, .{ .name = "dy", .kind = .number, .required = true, .min = -100000, .max = 100000 } } },
    .{ .wire = "settings.schema", .group = "settings", .verb = "schema", .tool = "settings_schema", .description = "Describe configurable fields and accepted values." },
    .{ .wire = "settings.get", .group = "settings", .verb = "get", .tool = "settings_get", .description = "Read an exact setting or current configuration.", .fields = &.{.{ .name = "key", .kind = .text, .max_bytes = 4096 }} },
    .{ .wire = "settings.set", .group = "settings", .verb = "set", .tool = "settings_set", .description = "Validate and save a setting using the product config path.", .fields = &.{ .{ .name = "key", .kind = .text, .required = true, .max_bytes = 4096 }, .{ .name = "value", .kind = .json, .required = true } } },
    .{ .wire = "settings.reset", .group = "settings", .verb = "reset", .tool = "settings_reset", .description = "Restore an exact setting to its product default.", .fields = &.{.{ .name = "key", .kind = .text, .required = true, .max_bytes = 4096 }} },
    .{ .transport = .agent, .wire = "agent.self", .group = "agent", .verb = "self", .tool = "agent_self", .description = "Read this actual foreground Claude/Codex address and the host awake-clock seconds. An environment selector is not proof of identity." },
    .{ .transport = .agent, .wire = "agent.list", .group = "agent", .verb = "list", .tool = "agents_list", .description = "List live Claude/Codex addresses on this runtime owner (app or persistent host). Use the exact runtime_id and incarnation when sending." },
    .{ .transport = .agent, .wire = "agent.send", .group = "agent", .verb = "send", .tool = "agent_send", .description = "Send a bounded request to an exact live agent. expires_at uses agent_self.now seconds, at most 3600 seconds ahead. Retrying the same request_id requires identical content. Messages transfer no pane permissions.", .fields = &.{ .{ .name = "recipient", .kind = .address, .required = true, .max_bytes = 256 }, .{ .name = "request_id", .kind = .id, .required = true }, .{ .name = "body", .kind = .bytes, .required = true, .max_bytes = 16 * 1024 }, .{ .name = "expires_at", .kind = .integer, .required = true, .min = 1 } } },
    .{ .transport = .agent, .wire = "agent.receive", .group = "agent", .verb = "receive", .tool = "agent_receive", .description = "Read this verified agent's oldest pending request without consuming it. Reply to acknowledge it." },
    .{ .transport = .agent, .wire = "agent.reply", .group = "agent", .verb = "reply", .tool = "agent_reply", .description = "Reply to an exact sender and request_id. Only the addressed live incarnation can reply. A retry must preserve the reply bytes.", .fields = &.{ .{ .name = "sender", .kind = .address, .required = true, .max_bytes = 256 }, .{ .name = "request_id", .kind = .id, .required = true }, .{ .name = "body", .kind = .bytes, .required = true, .max_bytes = 16 * 1024 } } },
    .{ .transport = .agent, .wire = "agent.status", .group = "agent", .verb = "status", .tool = "agent_status", .description = "Read this sender's request receipt: pending, answered, recipient_exited or expired.", .fields = &.{.{ .name = "request_id", .kind = .id, .required = true }} },
    .{ .transport = .agent, .wire = "agent.wait", .group = "agent", .verb = "wait", .tool = "agent_wait", .description = "Wait for this sender's request receipt with a bounded timeout (default 30 seconds, maximum 300). Timing out never resends a request.", .fields = &.{ .{ .name = "request_id", .kind = .id, .required = true }, .{ .name = "timeout_seconds", .kind = .integer, .min = 1, .max = 300 } } },
};

/// Live event wire names are shared by the main-thread producer and CLI/MCP collector.
pub fn lifecycleEventMethod(kind: []const u8) ?[]const u8 {
    const names = .{
        .{ "created", "session.created" },            .{ "closed", "session.closed" },
        .{ "selection", "session.selectionChanged" }, .{ "changed", "session.stateChanged" },
        .{ "cwdChanged", "session.cwdChanged" },      .{ "navigated", "panel.navigated" },
    };
    inline for (names) |pair| if (std.mem.eql(u8, kind, pair[0])) return pair[1];
    return null;
}

pub fn find(wire: []const u8) ?*const Spec {
    for (&specs) |*spec| if (std.mem.eql(u8, spec.wire, wire)) return spec;
    return null;
}

pub const Prepared = union(enum) {
    other,
    response: []u8,
    request: struct { id: cp.Id, spec: *const Spec, params: std.json.Value },
};

/// `verified_pane` is supplied only by the platform's OS origin resolver. Never pass a client
/// selector here. Authorize before argument/target validation so unproven callers get one denial.
pub fn prepare(arena: std.mem.Allocator, response_allocator: std.mem.Allocator, line: []const u8, verified_pane: ?u64) !Prepared {
    const parsed = cp.parseMessage(arena, line) catch return .other;
    if (parsed.message != .request) return .other;
    const req = parsed.message.request;
    const spec = find(req.method) orelse return .other;
    if (verified_pane == null or verified_pane.? == 0) return .{ .response = try cp.serializeError(response_allocator, req.id, .unauthorized, "Unauthorized", null) };
    const params = req.params orelse std.json.Value{ .object = .empty };
    validate(spec, params) catch return .{ .response = try cp.serializeError(response_allocator, req.id, .invalid_params, "Invalid automation arguments", null) };
    return .{ .request = .{ .id = req.id, .spec = spec, .params = params } };
}

pub const ValidationError = error{ InvalidParams, MissingArgument, UnknownArgument, WrongType, OutOfRange };

pub fn validate(spec: *const Spec, value: std.json.Value) ValidationError!void {
    if (value != .object) return error.InvalidParams;
    var it = value.object.iterator();
    while (it.next()) |kv| {
        var known = false;
        for (spec.fields) |field| if (std.mem.eql(u8, field.name, kv.key_ptr.*)) {
            known = true;
            try validateField(field, kv.value_ptr.*);
            break;
        };
        if (!known) return error.UnknownArgument;
    }
    for (spec.fields) |field| if (field.required and !value.object.contains(field.name)) return error.MissingArgument;
}

pub fn validateField(field: Field, value: std.json.Value) ValidationError!void {
    switch (field.kind) {
        .id, .integer, .number => {
            const n: f64 = switch (value) {
                .integer => |v| @floatFromInt(v),
                .float => |v| v,
                else => return error.WrongType,
            };
            if (!std.math.isFinite(n) or n < field.min or n > field.max) return error.OutOfRange;
            if (field.kind != .number and @trunc(n) != n) return error.WrongType;
        },
        .boolean => if (value != .bool) return error.WrongType,
        .text, .bytes => {
            if (value != .string) return error.WrongType;
            if (value.string.len > field.max_bytes or !std.unicode.utf8ValidateSlice(value.string)) return error.OutOfRange;
            if (field.kind == .text and std.mem.indexOfScalar(u8, value.string, 0) != null) return error.OutOfRange;
            if (field.choices.len > 0) {
                for (field.choices) |choice| if (std.mem.eql(u8, choice, value.string)) return;
                return error.OutOfRange;
            }
        },
        .ids => {
            if (value != .array) return error.WrongType;
            if (value.array.items.len > @import("agent_hub/scope.zig").max_targets) return error.OutOfRange;
            for (value.array.items, 0..) |item, index| {
                try validateField(.{ .name = field.name, .kind = .id, .min = 1 }, item);
                const id_value: f64 = if (item == .integer) @floatFromInt(item.integer) else item.float;
                for (value.array.items[0..index]) |previous| {
                    const other: f64 = if (previous == .integer) @floatFromInt(previous.integer) else previous.float;
                    if (id_value == other) return error.OutOfRange;
                }
            }
        },
        .keys => {
            if (value != .array) return error.WrongType;
            if (value.array.items.len == 0 or value.array.items.len > 256) return error.OutOfRange;
            for (value.array.items) |item| {
                try validateField(.{ .name = field.name, .kind = .text, .max_bytes = 128 }, item);
                if (item.string.len == 0) return error.OutOfRange;
            }
        },
        .address => if (@import("control_agent_request.zig").parseAddress(value) == null) return error.WrongType,
        .json => {}, // A setting's own schema validates its value before persistence.
    }
}

fn check(wire: []const u8, input: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, input, .{});
    defer parsed.deinit();
    try validate(find(wire) orelse return error.UnknownMethod, parsed.value);
}

test "automation registry has unique wire CLI and MCP names and explicit target fields" {
    for (specs, 0..) |spec, i| {
        for (specs[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, spec.wire, other.wire));
            try std.testing.expect(!std.mem.eql(u8, spec.tool, other.tool));
            try std.testing.expect(!std.mem.eql(u8, spec.group, other.group) or !std.mem.eql(u8, spec.verb, other.verb));
        }
        if (spec.target) |target| {
            var found = false;
            for (spec.fields) |field| if (std.mem.eql(u8, field.name, target)) {
                try std.testing.expect(field.required and field.kind == .id);
                found = true;
            };
            try std.testing.expect(found);
        }
    }
}

test "automation params reject missing wrong typed injected and unsafe surface selectors" {
    const t = std.testing;
    try t.expectError(error.MissingArgument, check("session.focus", "{}"));
    for ([_][]const u8{ "null", "[]", "1", "true" }) |bad| try t.expectError(error.InvalidParams, check("session.focus", bad));
    for ([_][]const u8{ "{\"id\":true}", "{\"id\":\"1\"}", "{\"id\":1.5}", "{\"id\":null}" }) |bad| try t.expectError(error.WrongType, check("session.focus", bad));
    for ([_][]const u8{ "{\"id\":-1}", "{\"id\":9007199254740992}" }) |bad| try t.expectError(error.OutOfRange, check("session.focus", bad));
    for ([_][]const u8{ "{\"id\":1,\"cap_nonce\":\"x\"}", "{\"id\":1,\"window\":2}", "{\"id\":1,\"all\":true}" }) |bad| try t.expectError(error.UnknownArgument, check("session.focus", bad));
    try check("session.focus", "{\"id\":0}");
    try check("session.focus", "{\"id\":7.0}");
    try check("session.focus", "{\"id\":9007199254740991}");
}

test "automation numeric geometry keeps negatives for screen origin and rejects nonfinite values" {
    const t = std.testing;
    try check("window.move", "{\"window\":1,\"x\":-50.5,\"y\":-2}");
    try check("pane.resize", "{\"id\":1,\"ratio\":0.05}");
    try check("pane.resize", "{\"id\":1,\"ratio\":0.95}");
    try t.expectError(error.OutOfRange, check("pane.resize", "{\"id\":1,\"ratio\":0}"));
    try t.expectError(error.OutOfRange, check("pane.resize", "{\"id\":1,\"ratio\":1}"));
    try t.expectError(error.OutOfRange, check("session.resize", "{\"id\":1,\"cols\":1,\"rows\":24}"));
    try t.expectError(error.OutOfRange, check("session.resize", "{\"id\":1,\"cols\":80,\"rows\":0}"));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |n|
        try t.expectError(error.OutOfRange, validateField(.{ .name = "x", .kind = .number }, .{ .float = n }));
}

test "automation raw text remains exact while enum keys and bounded key lists are strict" {
    const t = std.testing;
    try check("session.sendText", "{\"id\":1,\"text\":\"한글\\n\\r\\u0000\\u001b[200~\"}");
    try check("session.sendText", "{\"id\":1,\"text\":\"\"}");
    try check("session.sendKeys", "{\"id\":1,\"keys\":[\"C-c\",\"Enter\"]}");
    try t.expectError(error.OutOfRange, check("session.sendKeys", "{\"id\":1,\"keys\":[]}"));
    try t.expectError(error.OutOfRange, check("session.sendKeys", "{\"id\":1,\"keys\":[\"\"]}"));
    try t.expectError(error.WrongType, check("session.sendKeys", "{\"id\":1,\"keys\":[true]}"));
    try t.expectError(error.WrongType, check("session.sendKeys", "{\"id\":1,\"keys\":\"Enter\"}"));
    try t.expectError(error.OutOfRange, check("session.spawn", "{\"id\":1,\"kind\":\"shell; touch /tmp/x\"}"));
    try t.expectError(error.OutOfRange, check("pane.split", "{\"id\":1,\"direction\":\"diagonal\"}"));
    try t.expectError(error.OutOfRange, check("workspace.rename", "{\"window\":1,\"index\":0,\"name\":\"x\\u0000y\"}"));
    const overlong = try t.allocator.alloc(u8, max_text_bytes + 1);
    defer t.allocator.free(overlong);
    @memset(overlong, 'a');
    try t.expectError(error.OutOfRange, validateField(text, .{ .string = overlong }));
    try t.expectError(error.OutOfRange, validateField(text, .{ .string = "\xff" }));
}

test "automation authority precedes arguments and target existence, and client selectors confer nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":\"agent\",\"method\":\"session.sendText\",\"params\":{\"id\":1,\"text\":\"x\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"agent\",\"method\":\"session.sendText\",\"params\":{\"id\":999999,\"text\":\"x\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"agent\",\"method\":\"session.sendText\",\"params\":{\"id\":-1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"agent\",\"method\":\"session.sendText\",\"params\":{\"selector\":1,\"verified_pane\":1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"agent\",\"method\":\"window.new\",\"params\":[]}",
    };
    const denied = (try prepare(a, a, inputs[0], null)).response;
    for (inputs) |line| {
        try std.testing.expectEqualStrings(denied, (try prepare(a, a, line, null)).response);
        try std.testing.expectEqualStrings(denied, (try prepare(a, a, line, 0)).response);
    }
    try std.testing.expect((try prepare(a, a, inputs[0], 7)) == .request);
    const bad = try prepare(a, a, inputs[3], 7);
    try std.testing.expect(bad == .response);
    const parsed = try cp.parseMessage(a, bad.response);
    try std.testing.expectEqual(@as(i64, -32602), parsed.message.response.err.?.code);
    try std.testing.expect((try prepare(a, a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"unknown.future\"}", 7)) == .other);
}
