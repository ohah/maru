// Keep the module root at src/: the shared provider contract also owns localized labels.
comptime {
    _ = @import("agent_shell.zig");
    _ = @import("session/agent_hub.zig");
    _ = @import("session/agent_hub_launch.zig");
    _ = @import("session/agent_model_catalog.zig");
    _ = @import("session/agent_hub_persist.zig");
    _ = @import("chrome/components/task_list.zig");
    _ = @import("chrome/components/project_overview.zig");
    _ = @import("session/task_board.zig");
    _ = @import("session/task_merge.zig");
    _ = @import("session/task_chief.zig");
    _ = @import("session/agent_usage.zig");
    _ = @import("session/task_project.zig");
    _ = @import("session/task_schedule.zig");
    _ = @import("app/feature/task/json_store.zig");
    _ = @import("app/feature/task/schedule.zig");
    _ = @import("session/service_view.zig");
    _ = @import("session/agent_hook_event.zig");
}

test "agent hub task context round trips without changing ordinary request shape" {
    const std = @import("std");
    const cp = @import("session/control_plane.zig");
    const a = std.testing.allocator;
    const request: cp.Request = .{ .id = .{ .number = 1 }, .method = "session.capture", .maru_hub = .{ .task = 0, .incarnation = 9 } };
    const bytes = try cp.serializeMessage(a, .{ .request = request });
    defer a.free(bytes);
    const parsed = try cp.parseMessage(a, bytes);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 0), parsed.message.request.maru_hub.?.task);
    try std.testing.expectEqual(@as(u64, 9), parsed.message.request.maru_hub.?.incarnation);
    const normal = try cp.serializeMessage(a, .{ .request = .{ .id = .{ .number = 1 }, .method = "session.capture" } });
    defer a.free(normal);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session.capture\"}", normal);
}

test "agent hub task context rejects malformed partial negative and oversized identities" {
    const std = @import("std");
    const cp = @import("session/control_plane.zig");
    for ([_][]const u8{ "null", "{}", "{\"task\":1}", "{\"task\":1,\"incarnation\":0}", "{\"task\":-1,\"incarnation\":1}", "{\"task\":1.5,\"incarnation\":1}", "{\"task\":9007199254740992,\"incarnation\":1}", "{\"task\":1,\"incarnation\":1,\"role\":\"supervisor\"}" }) |value| {
        const bytes = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"app.click\",\"maru_hub\":{s}}}", .{value});
        defer std.testing.allocator.free(bytes);
        try std.testing.expectError(error.InvalidRequest, cp.parseMessage(std.testing.allocator, bytes));
    }
}
