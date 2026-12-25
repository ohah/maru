//! Pure startup plan shared by hub execution and native-session resume.
//! Argument bytes travel through environment entries, never interpolated shell code.
const std = @import("std");
const syntax = @import("syntax.zig");
const integration = @import("integration.zig");
pub const Family = syntax.Family;
pub const Gate = struct { path: []const u8, parent_pid: u32 };
pub const Options = struct { shell: []const u8, argv: []const []const u8, keep_shell: bool = false, gate: ?Gate = null };
pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    args: []const []const u8,
    env: []const []const u8,
    script: []const u8,
    family: Family,

    pub fn deinit(self: *Plan) void {
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn init(gpa: std.mem.Allocator, options: Options) !Plan {
        const kind = syntax.family(options.shell) orelse return error.UnsupportedResumeShell;
        return switch (kind) {
            inline else => |tag| initFamily(gpa, options, tag),
        };
    }
    fn initFamily(gpa: std.mem.Allocator, options: Options, comptime kind: Family) !Plan {
        if (!valid(options.shell) or options.shell.len == 0 or options.argv.len == 0 or options.argv.len > 128 or options.argv[0].len == 0) return error.InvalidLaunch;
        for (options.argv) |arg| if (!valid(arg)) return error.InvalidLaunch;
        if (options.gate) |gate| if (!valid(gate.path) or gate.path.len == 0 or gate.parent_pid <= 1) return error.InvalidLaunch;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var env: std.ArrayList([]const u8) = .empty;
        var keys: std.ArrayList([]const u8) = .empty;
        for (options.argv, 0..) |arg, i| {
            const key = try std.fmt.allocPrint(a, "MARU_LAUNCH_ARG_{d}", .{i});
            try keys.append(a, key);
            try env.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ key, arg }));
        }
        if (options.keep_shell) {
            try keys.append(a, "MARU_LAUNCH_RETURN_SHELL");
            try env.append(a, try std.fmt.allocPrint(a, "MARU_LAUNCH_RETURN_SHELL={s}", .{options.shell}));
        }
        if (options.gate) |gate| {
            try keys.append(a, "MARU_LAUNCH_GATE");
            try env.append(a, try std.fmt.allocPrint(a, "MARU_LAUNCH_GATE={s}", .{gate.path}));
        }
        var script: std.ArrayList(u8) = .empty;
        if (options.gate) |gate| {
            if (kind == .csh) {
                try script.appendSlice(a, "set _maru_launch_gate = \"$MARU_LAUNCH_GATE:q\"\n");
            } else try appendGate(a, &script, kind, gate.parent_pid);
        }
        if (options.keep_shell) try script.appendSlice(a, switch (kind) {
            .posix => "_maru_return_shell=\"$MARU_LAUNCH_RETURN_SHELL\"\n",
            .fish => "set -l maru_return_shell \"$MARU_LAUNCH_RETURN_SHELL\"\n",
            .csh => "set maru_return_shell = \"$MARU_LAUNCH_RETURN_SHELL:q\"\n",
            .nushell => "let maru_return_shell = $env.MARU_LAUNCH_RETURN_SHELL\n",
            .powershell => "$maru_return_shell = $env:MARU_LAUNCH_RETURN_SHELL\n",
        });
        if (kind == .csh) {
            // csh's array expansion drops empty elements even with :q. Capture
            // each token separately so empty argv entries remain meaningful.
            for (0..options.argv.len) |i| try script.appendSlice(a, try std.fmt.allocPrint(a, "set _maru_launch_arg_{d} = \"$MARU_LAUNCH_ARG_{d}:q\"\n", .{ i, i }));
        } else {
            try script.appendSlice(a, switch (kind) {
                .posix => "set --",
                .fish => "set -l maru_launch_argv",
                .csh => "set maru_launch_argv = (",
                .nushell => "let maru_launch_argv = [",
                .powershell => "$maru_launch_argv = @(",
            });
            for (0..options.argv.len) |i| {
                try script.appendSlice(a, if (kind == .powershell and i != 0) ", " else " ");
                try script.appendSlice(a, try std.fmt.allocPrint(a, switch (kind) {
                    .posix, .fish => "\"$MARU_LAUNCH_ARG_{d}\"",
                    .csh => "$MARU_LAUNCH_ARG_{d}:q",
                    .nushell => "$env.MARU_LAUNCH_ARG_{d}",
                    .powershell => "$env:MARU_LAUNCH_ARG_{d}",
                }, .{i}));
            }
            try script.appendSlice(a, switch (kind) {
                .csh, .powershell => ")\n",
                .nushell => "]\n",
                else => "\n",
            });
        }
        // Remove transport-only variables before invoking the provider or its MCP children.
        for (keys.items) |key| try script.appendSlice(a, try std.fmt.allocPrint(a, switch (kind) {
            .posix => "unset {s}\n",
            .fish => "set -e {s}\n",
            .csh => "unsetenv {s}\n",
            .nushell => "hide-env {s}\n",
            .powershell => "Remove-Item Env:{s}\n",
        }, .{key}));
        if (kind == .csh) {
            // tcsh -c does not rewind its command string for while/end, and
            // exit in a non-final command does not stop subsequent commands.
            // A fixed POSIX helper owns the wait; && fences provider execution.
            if (options.gate) |gate| {
                try appendGate(a, &script, kind, gate.parent_pid);
                if (options.keep_shell) try script.appendSlice(a, "( ");
            }
            if (!options.keep_shell) try script.appendSlice(a, "exec ");
            for (0..options.argv.len) |i| {
                if (i != 0) try script.append(a, ' ');
                try script.appendSlice(a, try std.fmt.allocPrint(a, "\"$_maru_launch_arg_{d}:q\"", .{i}));
            }
            if (options.keep_shell and options.gate != null) {
                try script.appendSlice(a, "; exec \"$maru_return_shell:q\" -l )\n");
            } else {
                try script.append(a, '\n');
                if (options.keep_shell) try script.appendSlice(a, "exec \"$maru_return_shell:q\" -l\n");
            }
        } else {
            try script.appendSlice(a, if (options.keep_shell) switch (kind) {
                .posix => "\"$@\"\n" ++ integration.renew ++ "exec \"$_maru_return_shell\" -l -i\n",
                .fish => "command $maru_launch_argv\nexec \"$maru_return_shell\" --login --interactive\n",
                .csh => "$maru_launch_argv:q\nexec $maru_return_shell:q -l\n",
                .nushell => "run-external $maru_launch_argv.0 ...($maru_launch_argv | skip 1)\nexec $maru_return_shell --login --interactive\n",
                .powershell => "$maru_tail = @($maru_launch_argv | Select-Object -Skip 1)\n& $maru_launch_argv[0] @maru_tail\nMicrosoft.PowerShell.Core\\Switch-Process -WithCommand @($maru_return_shell, '-Login')\n",
            } else switch (kind) {
                .posix => "exec \"$@\"\n",
                .fish => "exec $maru_launch_argv\n",
                .csh => "exec $maru_launch_argv:q\n",
                .nushell => "exec ...$maru_launch_argv\n",
                // Unix PowerShell's process replacement is a cmdlet (7.3+), not POSIX exec.
                // https://learn.microsoft.com/powershell/module/microsoft.powershell.core/switch-process
                .powershell => "Microsoft.PowerShell.Core\\Switch-Process -WithCommand $maru_launch_argv\n",
            });
        }
        const text = try script.toOwnedSlice(a);
        // MacosLogin marks argv[0] as a login shell. csh forbids combining -l with -c.
        const args = switch (kind) {
            .csh => try a.dupe([]const u8, &.{ "-i", "-c", text }),
            .powershell => try a.dupe([]const u8, &.{ "-Login", "-Command", text }),
            else => try a.dupe([]const u8, &.{ "-l", "-i", "-c", text }),
        };
        return .{ .arena = arena, .args = args, .env = try env.toOwnedSlice(a), .script = text, .family = kind };
    }
};
fn valid(value: []const u8) bool {
    return value.len <= 128 * 1024 and std.mem.indexOfScalar(u8, value, 0) == null and std.unicode.utf8ValidateSlice(value);
}
fn appendGate(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime kind: Family, pid: u32) !void {
    try out.appendSlice(a, try std.fmt.allocPrint(a, switch (kind) {
        .posix => "while [ ! -f \"$MARU_LAUNCH_GATE\" ]; do /bin/kill -0 {d} 2>/dev/null || exit 75; /bin/sleep 0.05; done\n",
        .fish => "while not test -f \"$MARU_LAUNCH_GATE\"\nif not /bin/kill -0 {d} 2>/dev/null\nexit 75\nend\n/bin/sleep 0.05\nend\n",
        .csh => "/bin/sh -c 'while [ ! -f \"$1\" ]; do /bin/kill -0 \"$2\" 2>/dev/null || exit 75; /bin/sleep 0.05; done' maru-gate \"$_maru_launch_gate:q\" {d} && ",
        .nushell => "while not ($env.MARU_LAUNCH_GATE | path exists) {{\nlet maru_parent = (^/bin/kill -0 {d} | complete)\nif $maru_parent.exit_code != 0 {{ exit 75 }}\n^/bin/sleep 0.05\n}}\n",
        .powershell => "while (-not (Test-Path -LiteralPath $env:MARU_LAUNCH_GATE -PathType Leaf)) {{\nif (-not (Get-Process -Id {d} -ErrorAction SilentlyContinue)) {{ exit 75 }}\nStart-Sleep -Milliseconds 50\n}}\n",
    }, .{pid}));
}

test "agent hub shell argv stays data for every supported family" {
    const a = std.testing.allocator;
    const argv = [_][]const u8{ "/tmp/tool's path", "", "one\ntwo", "!$()`; quote'\" 한글\\" };
    for ([_][]const u8{ "zsh", "bash", "sh", "dash", "ksh", "fish", "csh", "tcsh", "nu", "pwsh" }) |name| {
        var plan = try Plan.init(a, .{ .shell = name, .argv = &argv, .gate = .{ .path = "/tmp/gate\n!$'", .parent_pid = 2 } });
        defer plan.deinit();
        try std.testing.expectEqual(@as(usize, 5), plan.env.len);
        for (argv, 0..) |arg, i| {
            const expected = try std.fmt.allocPrint(a, "MARU_LAUNCH_ARG_{d}={s}", .{ i, arg });
            defer a.free(expected);
            try std.testing.expectEqualStrings(expected, plan.env[i]);
        }
        try std.testing.expect(std.mem.indexOf(u8, plan.script, argv[0]) == null);
        try std.testing.expect(std.mem.indexOf(u8, plan.script, argv[3]) == null);
        if (plan.family == .csh) try std.testing.expectEqualStrings("-i", plan.args[0]);
    }
}
fn oomPlan(a: std.mem.Allocator) !void {
    var plan = try Plan.init(a, .{ .shell = "tcsh", .argv = &.{ "tool", "\n!quoted" }, .keep_shell = true });
    defer plan.deinit();
    try std.testing.expect(plan.env.len == 3);
}
test "agent hub shell plan is atomic at every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, oomPlan, .{});
}
test "agent hub shell rejects invalid invocation before generating code" {
    try std.testing.expectError(error.UnsupportedResumeShell, Plan.init(std.testing.allocator, .{ .shell = "unknown", .argv = &.{"tool"} }));
    try std.testing.expectError(error.InvalidLaunch, Plan.init(std.testing.allocator, .{ .shell = "bash", .argv = &.{ "tool", "bad\x00arg" } }));
}
