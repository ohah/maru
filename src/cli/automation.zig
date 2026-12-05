//! Pure CLI half of the shared automation commands. Live registration follows platform wiring.
//! All returned storage is arena-owned; no subprocess, socket or environment access here.
const std = @import("std");
const registry = @import("../session/control_automation.zig");
const cp = @import("../session/control_plane.zig");

pub const Request = struct {
    spec: *const registry.Spec,
    params: std.json.Value,

    pub fn wire(self: Request, allocator: std.mem.Allocator, id: cp.Id) ![]u8 {
        return cp.serializeMessage(allocator, .{ .request = .{ .id = id, .method = self.spec.wire, .params = self.params } });
    }
};
pub const Command = union(enum) { help, request: Request };
pub const ParseError = registry.ValidationError || error{ UnknownCommand, MissingValue, DuplicateArgument, UnexpectedArgument, InvalidJson, OutOfMemory };

pub fn fromParams(spec: *const registry.Spec, params: std.json.Value) registry.ValidationError!Request {
    try registry.validate(spec, params);
    return .{ .spec = spec, .params = params };
}

pub fn parse(arena: std.mem.Allocator, args: []const []const u8) ParseError!Command {
    if (args.len == 0) return error.UnknownCommand;
    // A flag-looking text value is data after `--` or inside `--text=...`.
    if (args.len < 2) return if (isHelp(args[0])) .help else error.UnknownCommand;
    if (isHelp(args[1])) return .help;
    const spec = findCommand(args[0], args[1]) orelse return error.UnknownCommand;
    var params: std.json.ObjectMap = .empty;
    var positional_only = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!positional_only and std.mem.eql(u8, arg, "--")) {
            positional_only = true;
            continue;
        }
        if (!positional_only and isHelp(arg)) return .help;
        if (!positional_only and std.mem.startsWith(u8, arg, "--")) {
            const pair = arg[2..];
            const equal = std.mem.indexOfScalar(u8, pair, '=');
            const flag = if (equal) |at| pair[0..at] else pair;
            var field = findField(spec, flag);
            var negated = false;
            if (field == null and std.mem.startsWith(u8, flag, "no-")) {
                field = findField(spec, flag[3..]);
                negated = true;
            }
            const f = field orelse return error.UnknownArgument;
            if (params.contains(f.name)) return error.DuplicateArgument;
            if (f.kind == .boolean) {
                if (negated and equal != null) return error.UnexpectedArgument;
                const yes = if (equal) |at| try parseBool(pair[at + 1 ..]) else !negated;
                try params.put(arena, f.name, .{ .bool = yes });
            } else {
                if (negated) return error.UnknownArgument;
                const raw = if (equal) |at| pair[at + 1 ..] else blk: {
                    i += 1;
                    if (i >= args.len) return error.MissingValue;
                    break :blk args[i];
                };
                try params.put(arena, f.name, try parseValue(arena, f.*, raw));
            }
        } else {
            const field = nextPositional(spec, params) orelse return error.UnexpectedArgument;
            if (field.kind == .keys) {
                var values: std.array_list.Managed(std.json.Value) = .init(arena);
                // Remaining positional key names are literal data. No shell evaluation.
                for (args[i..]) |key| try values.append(.{ .string = key });
                try params.put(arena, field.name, .{ .array = values });
                i = args.len;
                break;
            }
            try params.put(arena, field.name, try parseValue(arena, field.*, arg));
        }
    }
    return .{ .request = try fromParams(spec, .{ .object = params }) };
}

pub fn findCommand(group: []const u8, verb: []const u8) ?*const registry.Spec {
    for (&registry.specs) |*spec| if (std.mem.eql(u8, spec.group, group) and std.mem.eql(u8, spec.verb, verb)) return spec;
    return null;
}

fn findField(spec: *const registry.Spec, flag: []const u8) ?*const registry.Field {
    for (spec.fields) |*field| {
        if (field.name.len != flag.len) continue;
        var matches = true;
        for (field.name, flag) |a, b| if (a != b and !(a == '_' and b == '-')) {
            matches = false;
            break;
        };
        if (matches) return field;
    }
    return null;
}

fn nextPositional(spec: *const registry.Spec, params: std.json.ObjectMap) ?*const registry.Field {
    for (spec.fields) |*field| if (field.required and !params.contains(field.name)) return field;
    for (spec.fields) |*field| if (!params.contains(field.name) and field.kind != .boolean) return field;
    return null;
}

fn isHelp(s: []const u8) bool {
    return std.mem.eql(u8, s, "--help") or std.mem.eql(u8, s, "-h");
}

fn parseBool(s: []const u8) ParseError!bool {
    if (std.mem.eql(u8, s, "true")) return true;
    if (std.mem.eql(u8, s, "false")) return false;
    return error.WrongType;
}

fn parseValue(arena: std.mem.Allocator, field: registry.Field, raw: []const u8) ParseError!std.json.Value {
    return switch (field.kind) {
        .id, .integer => .{ .integer = std.fmt.parseInt(i64, raw, 10) catch return error.WrongType },
        .number => .{ .float = std.fmt.parseFloat(f64, raw) catch return error.WrongType },
        .boolean => .{ .bool = try parseBool(raw) },
        .text, .bytes => .{ .string = raw },
        .json, .address, .keys, .ids => blk: {
            // The request's arena owns the parser tree, just like all ObjectMap entries above.
            const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch return error.InvalidJson;
            break :blk parsed.value;
        },
    };
}

fn expectRequest(arena: std.mem.Allocator, args: []const []const u8) !Request {
    const result = try parse(arena, args);
    if (result != .request) return error.ExpectedRequest;
    return result.request;
}

test "automation CLI fixes the target and retains literal raw text exactly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try expectRequest(a, &.{ "session", "send-text", "42", "--", "--help\n한글\x00" });
    try std.testing.expectEqual(@as(i64, 42), req.params.object.get("id").?.integer);
    try std.testing.expectEqualStrings("--help\n한글\x00", req.params.object.get("text").?.string);
    const named = try expectRequest(a, &.{ "session", "send-text", "--text=--help", "--id=42" });
    try std.testing.expectEqualStrings("--help", named.params.object.get("text").?.string);
    const wire = try named.wire(a, .{ .string = "agent" });
    const decoded = try std.json.parseFromSlice(std.json.Value, a, wire, .{});
    try std.testing.expectEqualStrings("session.sendText", decoded.value.object.get("method").?.string);
    try std.testing.expectEqualStrings("agent", decoded.value.object.get("id").?.string);
    try std.testing.expect((try parse(a, &.{ "session", "send-text", "--help" })) == .help);
}

test "automation CLI and MCP params share geometry enum boolean and JSON validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const moved = try expectRequest(a, &.{ "window", "move", "2", "-40.5", "60" });
    try std.testing.expectEqual(@as(f64, -40.5), moved.params.object.get("x").?.float);
    const restored = try expectRequest(a, &.{ "window", "minimize", "--window=2", "--enabled=false" });
    try std.testing.expect(!restored.params.object.get("enabled").?.bool);
    const negated = try expectRequest(a, &.{ "window", "minimize", "2", "--no-enabled" });
    try std.testing.expect(!negated.params.object.get("enabled").?.bool);
    const setting = try expectRequest(a, &.{ "settings", "set", "font.size", "16" });
    try std.testing.expectEqual(@as(i64, 16), setting.params.object.get("value").?.integer);
    const read_setting = try expectRequest(a, &.{ "settings", "get", "font.size" });
    try std.testing.expectEqualStrings("font.size", read_setting.params.object.get("key").?.string);
    const spawn = try expectRequest(a, &.{ "session", "spawn", "42", "terminal" });
    try std.testing.expectEqualStrings("terminal", spawn.params.object.get("kind").?.string);
    try std.testing.expectError(error.OutOfRange, parse(a, &.{ "pane", "split", "42", "diagonal" }));
    try std.testing.expectError(error.OutOfRange, parse(a, &.{ "pane", "resize", "42", "nan" }));
}

test "automation CLI rejects duplicate missing unknown and overflow arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.DuplicateArgument, parse(a, &.{ "session", "focus", "0", "--id=1" }));
    try std.testing.expectError(error.DuplicateArgument, parse(a, &.{ "window", "minimize", "2", "--enabled", "--no-enabled" }));
    try std.testing.expectError(error.MissingValue, parse(a, &.{ "session", "send-text", "42", "--text" }));
    try std.testing.expectError(error.MissingArgument, parse(a, &.{ "session", "send-text", "42" }));
    try std.testing.expectError(error.UnknownArgument, parse(a, &.{ "session", "focus", "42", "--cap_nonce=x" }));
    try std.testing.expectError(error.WrongType, parse(a, &.{ "session", "focus", "18446744073709551616" }));
    try std.testing.expectError(error.UnexpectedArgument, parse(a, &.{ "session", "focus", "42", "43" }));
    try std.testing.expectError(error.InvalidJson, parse(a, &.{ "settings", "set", "font.size", "{broken" }));
}

test "automation CLI accepts literal key lists and JSON key arrays with identical params" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const positional = try expectRequest(a, &.{ "session", "send-keys", "42", "C-c", "Enter" });
    const json = try expectRequest(a, &.{ "session", "send-keys", "--id=42", "--keys=[\"C-c\",\"Enter\"]" });
    const left = try positional.wire(a, .{ .number = 1 });
    const right = try json.wire(a, .{ .number = 1 });
    const l = try std.json.parseFromSlice(std.json.Value, a, left, .{});
    const r = try std.json.parseFromSlice(std.json.Value, a, right, .{});
    try std.testing.expectEqualStrings(l.value.object.get("params").?.object.get("keys").?.array.items[0].string, r.value.object.get("params").?.object.get("keys").?.array.items[0].string);
    try std.testing.expectEqual(@as(usize, 2), positional.params.object.get("keys").?.array.items.len);
}
