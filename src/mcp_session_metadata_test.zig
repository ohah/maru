//! Five adversarial rounds cover metadata discovery, input boundaries, authorization-shaped
//! arguments, protocol outcomes and recovery. OS socket integration is a separate process gate.
const std = @import("std");
const mcp = @import("cli/mcp.zig");
const sessions = @import("cli/sessions.zig");
const t = std.testing;
fn value(a: std.mem.Allocator, s: []const u8) !std.json.Value {
    return (try std.json.parseFromSlice(std.json.Value, a, s, .{ .allocate = .alloc_always })).value;
}
fn request(a: std.mem.Allocator, name: []const u8, args: []const u8) !sessions.Request {
    const tool = mcp.findTool(name) orelse return error.MissingTool;
    return mcp.sessionRequest(tool, try mcp.argv(a, tool, try value(a, args)));
}

test "MCP metadata round 1: discovery and positive CLI controls" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect((try request(a, "sessions_list", "{}")).list.window == null);
    try t.expectEqual(@as(u64, 0), (try request(a, "sessions_list", "{\"window\":0}")).list.window.?);
    const get = (try request(a, "session_get", "{\"id\":7.0}")).get;
    try t.expectEqual(@as(u64, 7), get.surface_id);
    try t.expect(!get.inspect and !get.anonymize);
    const wire = try sessions.buildRequestBytes(a, .{ .get = get }, .{ .number = 1 });
    try t.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session.get\",\"params\":{\"id\":7}}", wire);
}

test "MCP metadata round 2: numeric and argument boundaries" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.MissingArgument, request(a, "session_get", "{}"));
    for ([_][]const u8{ "{\"id\":\"--help\"}", "{\"id\":1.5}", "{\"id\":-1}", "{\"id\":9007199254740992}", "{\"id\":true}" }) |bad|
        try t.expectError(error.WrongType, request(a, "session_get", bad));
    try t.expectEqual(@as(u64, 9_007_199_254_740_991), (try request(a, "session_get", "{\"id\":9007199254740991}")).get.surface_id);
    try t.expectError(error.WrongType, request(a, "sessions_list", "[]"));
}

test "MCP metadata round 3: metadata cannot select inspection or broader authorization" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{\"id\":1,\"inspect\":true}", "{\"id\":1,\"anonymize\":true}", "{\"id\":1,\"scope\":\"all\"}", "{\"id\":1,\"cap_nonce\":\"x\"}" }) |bad|
        try t.expectError(error.UnknownArgument, request(a, "session_get", bad));
    try t.expectError(error.InspectionNotExposed, mcp.sessionRequest(mcp.findTool("session_get").?, &.{ "inspect", "1" }));
    try t.expectError(error.NotSessionTool, mcp.sessionRequest(mcp.findTool("browser_list").?, &.{"list"}));
    // Automation is now explicit, but cannot be routed through the metadata-only adapter.
    try t.expectError(error.NotSessionTool, mcp.sessionRequest(mcp.findTool("session_capture").?, &.{ "session", "capture", "1" }));
    try t.expect(mcp.findTool("session_end") == null);
}

test "MCP metadata round 4: strict schemas and server failure propagation" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listing = (try mcp.handleLine(a, a, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/list\"}")).reply;
    const parsed = try value(a, listing);
    var seen: usize = 0;
    for (parsed.object.get("result").?.object.get("tools").?.array.items) |tool| {
        const name = tool.object.get("name").?.string;
        if (!std.mem.eql(u8, name, "sessions_list") and !std.mem.eql(u8, name, "session_get")) continue;
        const schema = tool.object.get("inputSchema").?.object;
        try t.expect(!schema.get("additionalProperties").?.bool);
        seen += 1;
    }
    try t.expectEqual(@as(usize, 2), seen);
    var out: std.Io.Writer.Allocating = .init(a);
    try t.expect(!try sessions.renderResponse(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32002,\"message\":\"Unauthorized\"}}", .get, &out.writer));
    try t.expectEqualStrings("error: Unauthorized (-32002)\n", out.written());
    const wrapped = try value(a, try mcp.toolResult(a, .{ .string = "agent-9" }, out.written(), true));
    try t.expectEqualStrings("agent-9", wrapped.object.get("id").?.string);
    try t.expect(wrapped.object.get("result").?.object.get("isError").?.bool);
}

test "MCP metadata round 5: rejected calls do not become work and the next request survives" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{\"id\":1,\"window\":2}", "{\"id\":\"1; touch /tmp/unwanted\"}", "{\"id\":null}", "{}" }) |args| {
        const line = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"session_get\",\"arguments\":{s}}}}}", .{args});
        const reply = (try mcp.handleLine(a, a, line)).reply;
        try t.expect((try value(a, reply)).object.get("result").?.object.get("isError").?.bool);
        const ping = (try mcp.handleLine(a, a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}")).reply;
        try t.expectEqual(@as(i64, 4), (try value(a, ping)).object.get("id").?.integer);
    }
}

// Builds a tiny stdio process that invokes the product MCP runner, for the OS socket gate.
pub fn main(init: std.process.Init) !void {
    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out = std.Io.File.Writer.initStreaming(.stdout(), init.io, &out_buffer);
    var err = std.Io.File.Writer.initStreaming(.stderr(), init.io, &err_buffer);
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    try @import("cli/mcp/run.zig").run(init.io, init.gpa, &args, &out.interface, &err.interface);
}

test {
    std.testing.refAllDecls(@import("cli/mcp/run.zig"));
}
