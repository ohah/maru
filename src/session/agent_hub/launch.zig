//! Invocation-local provider configuration. Produces argv, never shell source or global files.
//! The platform supplies a verified Maru executable and wraps argv with its existing login shell.
const std = @import("std");
const hub = @import("model.zig");

pub const Options = struct {
    provider: hub.Provider,
    role: hub.Role,
    maru_executable: []const u8,
    prompt: []const u8,
    model: []const u8 = "",
    mcp_env: []const Environment = &.{},
    dangerous_mode: bool = true,
};
pub const Environment = struct { key: []const u8, value: []const u8 };

pub const Launch = struct {
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8,

    pub fn deinit(self: *Launch) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn init(gpa: std.mem.Allocator, options: Options) !Launch {
        _ = try hub.ModelId.init(options.model);
        if (!std.fs.path.isAbsolute(options.maru_executable) or
            options.maru_executable.len > 4096 or
            std.mem.indexOfScalar(u8, options.maru_executable, 0) != null or
            !std.unicode.utf8ValidateSlice(options.maru_executable)) return error.InvalidExecutable;
        if (options.prompt.len == 0 or options.prompt.len > hub.max_text_bytes + 8192 or
            std.mem.indexOfScalar(u8, options.prompt, 0) != null or
            !std.unicode.utf8ValidateSlice(options.prompt)) return error.InvalidPrompt;
        for (options.mcp_env, 0..) |entry, index| {
            if (entry.key.len == 0 or (!std.ascii.isAlphabetic(entry.key[0]) and entry.key[0] != '_') or
                entry.value.len > 8192 or std.mem.indexOfScalar(u8, entry.value, 0) != null or !std.unicode.utf8ValidateSlice(entry.value)) return error.InvalidMcpEnvironment;
            for (entry.key) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return error.InvalidMcpEnvironment;
            for (options.mcp_env[0..index]) |previous| if (std.mem.eql(u8, previous.key, entry.key)) return error.InvalidMcpEnvironment;
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var args: std.ArrayList([]const u8) = .empty;
        switch (options.provider) {
            .codex => {
                try args.append(a, "codex");
                if (options.role == .supervisor) try args.append(a, "exec");
                const command = try std.json.Stringify.valueAlloc(a, options.maru_executable, .{});
                try args.appendSlice(a, &.{
                    "-c", try std.fmt.allocPrint(a, "mcp_servers.maru_hub.command={s}", .{command}),
                    "-c", "mcp_servers.maru_hub.args=[\"mcp\"]",
                    // Keep automatic hub-tool approval independent of provider permission mode.
                    // Maru still verifies caller identity and the task lease.
                    "-c", "mcp_servers.maru_hub.default_tools_approval_mode=\"approve\"",
                });
                // Codex stdio uses an environment allowlist. Forward the source selector and
                // set the task/discovery context explicitly; ambient inheritance is insufficient.
                // Contract: https://developers.openai.com/codex/mcp/ (env and env_vars).
                try args.appendSlice(a, &.{ "-c", "mcp_servers.maru_hub.env_vars=[\"MARU_PANE_ID\",\"MARU_HOOK_INSTANCE\",\"MARU_HOOK_PANE\"]" });
                for (options.mcp_env) |entry| {
                    const value = try std.json.Stringify.valueAlloc(a, entry.value, .{});
                    try args.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "mcp_servers.maru_hub.env.{s}={s}", .{ entry.key, value }) });
                }
            },
            .claude => {
                try args.append(a, "claude");
                if (options.role == .supervisor) try args.append(a, "--print");
                var environment: std.json.ObjectMap = .empty;
                // Claude expands these in the provider's environment, after PTY
                // creation. The GUI's own hook identity belongs to a different pane.
                // Contract: https://code.claude.com/docs/en/mcp#environment-variable-expansion-in-mcp-json
                try environment.put(a, "MARU_HOOK_INSTANCE", .{ .string = "${MARU_HOOK_INSTANCE:-}" });
                try environment.put(a, "MARU_HOOK_PANE", .{ .string = "${MARU_HOOK_PANE:-}" });
                for (options.mcp_env) |entry| try environment.put(a, entry.key, .{ .string = entry.value });
                const config = try std.json.Stringify.valueAlloc(a, .{ .mcpServers = .{
                    .maru_hub = .{ .command = options.maru_executable, .args = [_][]const u8{"mcp"}, .env = std.json.Value{ .object = environment } },
                } }, .{});
                try args.appendSlice(a, &.{ "--mcp-config", config });
                // A globally installed server with the same name must not replace the
                // invocation-local buddy CLI. This per-server allowlist is independent of
                // the user-selected provider-wide permission mode.
                try args.appendSlice(a, &.{ "--strict-mcp-config", "--allowedTools", "mcp__maru_hub__*" });
            },
        }
        // This is an invocation-local user preference, separate from Maru task
        // delegation. It never rewrites the provider's global configuration.
        if (options.dangerous_mode) try args.append(a, if (options.provider == .codex) "--dangerously-bypass-approvals-and-sandbox" else "--dangerously-skip-permissions");
        if (options.model.len != 0) try args.appendSlice(a, &.{ "--model", try a.dupe(u8, options.model) });
        // End option parsing: a user request beginning with '-' remains prompt data.
        try args.appendSlice(a, &.{ "--", try a.dupe(u8, options.prompt) });
        return .{ .arena = arena, .argv = try args.toOwnedSlice(a) };
    }
};

test "agent hub launch scopes MCP to each provider and keeps shell metacharacters as data" {
    const a = std.testing.allocator;
    const executable = "/tmp/a path/$(touch nope)/maru\"quoted";
    for ([_]hub.Provider{ .codex, .claude }) |provider| {
        for ([_]hub.Role{ .controller, .supervisor }) |role| {
            var launch = try Launch.init(a, .{ .provider = provider, .role = role, .maru_executable = executable, .model = "test/model:v1", .prompt = "--dangerously-skip-permissions $(touch nope)" });
            defer launch.deinit();
            try std.testing.expectEqualStrings("--", launch.argv[launch.argv.len - 2]);
            try std.testing.expectEqualStrings("--dangerously-skip-permissions $(touch nope)", launch.argv[launch.argv.len - 1]);
            try std.testing.expectEqualStrings("--model", launch.argv[launch.argv.len - 4]);
            try std.testing.expectEqualStrings("test/model:v1", launch.argv[launch.argv.len - 3]);
            try std.testing.expectEqualStrings(if (provider == .codex) "codex" else "claude", launch.argv[0]);
            if (role == .supervisor) try std.testing.expectEqualStrings(if (provider == .codex) "exec" else "--print", launch.argv[1]);
            if (provider == .claude) {
                const offset: usize = if (role == .supervisor) 3 else 2;
                const config = try std.json.parseFromSlice(std.json.Value, a, launch.argv[offset], .{});
                defer config.deinit();
                const server = config.value.object.get("mcpServers").?.object.get("maru_hub").?;
                try std.testing.expectEqualStrings(executable, server.object.get("command").?.string);
                try std.testing.expectEqualStrings("mcp", server.object.get("args").?.array.items[0].string);
            }
        }
    }
}

fn allocationCase(a: std.mem.Allocator) !void {
    for ([_]hub.Provider{ .codex, .claude }) |provider| {
        var launch = try Launch.init(a, .{ .provider = provider, .role = .supervisor, .maru_executable = "/Applications/Maru.app/Contents/MacOS/maru", .prompt = "Inspect panes", .mcp_env = &.{ .{ .key = "MARU_HUB_TASK", .value = "9" }, .{ .key = "XDG_CACHE_HOME", .value = "/tmp/a path/\"quoted\"" } } });
        defer launch.deinit();
    }
}

test "agent hub launch rolls back every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

test "agent hub launch explicitly supplies filtered MCP context and rejects invalid environment keys" {
    const a = std.testing.allocator;
    for ([_]hub.Provider{ .codex, .claude }) |provider| {
        var launch = try Launch.init(a, .{ .provider = provider, .role = .supervisor, .maru_executable = "/tmp/maru", .prompt = "Inspect", .mcp_env = &.{ .{ .key = "MARU_HUB_TASK", .value = "9" }, .{ .key = "XDG_CACHE_HOME", .value = "/tmp/a path/\"quoted\"" } } });
        defer launch.deinit();
        if (provider == .codex) {
            var task = false;
            var selector = false;
            var scoped_approval = false;
            for (launch.argv) |arg| {
                task = task or std.mem.eql(u8, arg, "mcp_servers.maru_hub.env.MARU_HUB_TASK=\"9\"");
                selector = selector or std.mem.eql(u8, arg, "mcp_servers.maru_hub.env_vars=[\"MARU_PANE_ID\",\"MARU_HOOK_INSTANCE\",\"MARU_HOOK_PANE\"]");
                scoped_approval = scoped_approval or std.mem.eql(u8, arg, "mcp_servers.maru_hub.default_tools_approval_mode=\"approve\"");
                // The provider-wide mode is selected independently from this MCP context.
            }
            try std.testing.expect(task and selector and scoped_approval);
        } else {
            const config = try std.json.parseFromSlice(std.json.Value, a, launch.argv[3], .{});
            defer config.deinit();
            const env = config.value.object.get("mcpServers").?.object.get("maru_hub").?.object.get("env").?.object;
            try std.testing.expectEqualStrings("9", env.get("MARU_HUB_TASK").?.string);
            try std.testing.expectEqualStrings("${MARU_HOOK_INSTANCE:-}", env.get("MARU_HOOK_INSTANCE").?.string);
            try std.testing.expectEqualStrings("${MARU_HOOK_PANE:-}", env.get("MARU_HOOK_PANE").?.string);
            try std.testing.expectEqualStrings("/tmp/a path/\"quoted\"", env.get("XDG_CACHE_HOME").?.string);
        }
    }
    for ([_][]const u8{ "", "1BAD", "BAD.KEY", "A=VALUE" }) |key| {
        try std.testing.expectError(error.InvalidMcpEnvironment, Launch.init(std.testing.failing_allocator, .{ .provider = .codex, .role = .controller, .maru_executable = "/tmp/maru", .prompt = "Inspect", .mcp_env = &.{.{ .key = key, .value = "9" }} }));
    }
}

test "agent hub launch rejects invalid executable and prompt before allocation" {
    const a = std.testing.failing_allocator;
    try std.testing.expectError(error.InvalidExecutable, Launch.init(a, .{ .provider = .codex, .role = .controller, .maru_executable = "maru", .prompt = "hello" }));
    try std.testing.expectError(error.InvalidPrompt, Launch.init(a, .{ .provider = .claude, .role = .supervisor, .maru_executable = "/tmp/maru", .prompt = "a\x00b" }));
}

test "agent hub launch dangerous mode is configurable for both providers and roles" {
    const a = std.testing.allocator;
    for ([_]hub.Provider{ .claude, .codex }) |provider| {
        for ([_]hub.Role{ .controller, .supervisor }) |role| {
            for ([_]bool{ true, false }) |enabled| {
                var launch = try Launch.init(a, .{ .provider = provider, .role = role, .dangerous_mode = enabled, .maru_executable = "/tmp/maru", .prompt = "Delegate the task" });
                defer launch.deinit();
                var flags: usize = 0;
                for (launch.argv) |arg| if (std.mem.eql(u8, arg, "--dangerously-bypass-approvals-and-sandbox") or std.mem.eql(u8, arg, "--dangerously-skip-permissions")) {
                    flags += 1;
                };
                for (launch.argv) |arg| if (std.mem.startsWith(u8, arg, "--dangerously-")) {
                    try std.testing.expectEqualStrings(if (provider == .claude) "--dangerously-skip-permissions" else "--dangerously-bypass-approvals-and-sandbox", arg);
                };
                try std.testing.expectEqual(@as(usize, @intFromBool(enabled)), flags);
                try std.testing.expectEqualStrings("--", launch.argv[launch.argv.len - 2]);
                try std.testing.expectEqualStrings("Delegate the task", launch.argv[launch.argv.len - 1]);
            }
        }
    }
}
