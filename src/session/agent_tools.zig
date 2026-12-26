//! 이번 실행에만 maru 의 MCP 도구를 붙이는 인자(순수). 사용자의 전역 설정·인증·권한은 건드리지 않는다. 총괄 대화(`task_chief.zig`)와
//! 컨트롤 허브(`agent_hub/launch.zig`)가 함께 쓴다.
const std = @import("std");
const Provider = @import("../agent_role.zig").Provider;

pub const Environment = struct { key: []const u8, value: []const u8 };
pub const Server = struct {
    name: []const u8,
    /// 검증된 maru 실행 파일(절대 경로).
    executable: []const u8,
    args: []const []const u8,
    env: []const Environment = &.{},
    /// Claude: 이 서버 말고는 싣지 않는다. 끄면 사용자가 늘 쓰는 서버들이 함께 산다.
    only: bool = false,
    /// Claude: 도구를 처음부터 싣는다. 끄면 쓸 때마다 「도구 찾기」를 한 번 더 부르고, 그때마다 대화를 다시 읽는다. 도구가 몇 개뿐이고 늘 쓸 때만 켠다.
    upfront: bool = false,
};

pub fn append(a: std.mem.Allocator, out: *std.ArrayList([]const u8), provider: Provider, server: Server) !void {
    switch (provider) {
        .codex => {
            const json = std.json.Stringify.valueAlloc;
            const key = try std.fmt.allocPrint(a, "mcp_servers.{s}", .{server.name});
            try out.appendSlice(a, &.{
                "-c", try std.fmt.allocPrint(a, "{s}.command={s}", .{ key, try json(a, server.executable, .{}) }),
                "-c", try std.fmt.allocPrint(a, "{s}.args={s}", .{ key, try json(a, server.args, .{}) }),
                // Keep automatic tool approval independent of provider permission mode.
                // Maru still verifies caller identity.
                "-c", try std.fmt.allocPrint(a, "{s}.default_tools_approval_mode=\"approve\"", .{key}),
                // Codex stdio uses an environment allowlist. Forward the source selector and
                // set the task/discovery context explicitly; ambient inheritance is insufficient.
                // Contract: https://developers.openai.com/codex/mcp/ (env and env_vars).
                "-c", try std.fmt.allocPrint(a, "{s}.env_vars=[\"MARU_PANE_ID\",\"MARU_HOOK_INSTANCE\",\"MARU_HOOK_PANE\"]", .{key}),
            });
            for (server.env) |entry| {
                const value = try json(a, entry.value, .{});
                try out.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "{s}.env.{s}={s}", .{ key, entry.key, value }) });
            }
        },
        .claude => {
            var environment: std.json.ObjectMap = .empty;
            // Claude expands these in the provider's environment, after PTY
            // creation. The GUI's own hook identity belongs to a different pane.
            // Contract: https://code.claude.com/docs/en/mcp#environment-variable-expansion-in-mcp-json
            try environment.put(a, "MARU_HOOK_INSTANCE", .{ .string = "${MARU_HOOK_INSTANCE:-}" });
            try environment.put(a, "MARU_HOOK_PANE", .{ .string = "${MARU_HOOK_PANE:-}" });
            for (server.env) |entry| try environment.put(a, entry.key, .{ .string = entry.value });
            var arguments: std.json.Array = .init(a);
            for (server.args) |arg| try arguments.append(.{ .string = arg });
            var spec: std.json.ObjectMap = .empty;
            try spec.put(a, "command", .{ .string = server.executable });
            try spec.put(a, "args", .{ .array = arguments });
            try spec.put(a, "env", .{ .object = environment });
            if (server.upfront) try spec.put(a, "alwaysLoad", .{ .bool = true });
            var servers: std.json.ObjectMap = .empty;
            try servers.put(a, server.name, .{ .object = spec });
            const config = try std.json.Stringify.valueAlloc(a, .{ .mcpServers = std.json.Value{ .object = servers } }, .{});
            try out.appendSlice(a, &.{ "--mcp-config", config });
            if (server.only) try out.append(a, "--strict-mcp-config");
            // This per-server allowlist is independent of the user's provider-wide permission mode.
            try out.appendSlice(a, &.{ "--allowedTools", try std.fmt.allocPrint(a, "mcp__{s}__*", .{server.name}) });
        },
    }
}
