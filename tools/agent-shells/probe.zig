//! Oracle adapter: serialize the exact product Plan, without reimplementing shell syntax.
const std = @import("std");
const shell = @import("agent_shell");
pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    const executable = args.next() orelse return error.MissingShell;
    const input = args.next() orelse return error.MissingInput;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, input, init.gpa, .limited(256 * 1024));
    defer init.gpa.free(bytes);
    const Data = struct { argv: []const []const u8, keep_shell: bool = false, gate: ?shell.Gate = null };
    const parsed = try std.json.parseFromSlice(Data, init.gpa, bytes, .{});
    defer parsed.deinit();
    var plan = try shell.Plan.init(init.gpa, .{ .shell = executable, .argv = parsed.value.argv, .keep_shell = parsed.value.keep_shell, .gate = parsed.value.gate });
    defer plan.deinit();
    var buffer: [4096]u8 = undefined;
    var output: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    try std.json.Stringify.value(.{ .args = plan.args, .env = plan.env, .script = plan.script, .family = plan.family }, .{}, &output.interface);
    try output.interface.flush();
}
