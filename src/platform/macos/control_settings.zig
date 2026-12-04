//! Config automation uses the existing schema and comment-preserving writer. Staging is read-only;
//! AppKit compares the original bytes immediately before atomic save, then uses normal reload.
const std = @import("std");
const maru = @import("maru");
const AppSession = @import("app_session.zig").AppSession;
const settings_ops = @import("app_session/settings.zig");
const config = maru.config;
const schema = config.schema;

fn object(a: std.mem.Allocator, value: anytype) !std.json.Value {
    return (try std.json.parseFromSlice(std.json.Value, a, try std.json.Stringify.valueAlloc(a, value, .{}), .{})).value;
}

pub fn fields(a: std.mem.Allocator, current: config.Config) !std.json.Value {
    var result: std.array_list.Managed(std.json.Value) = .init(a);
    var bools: std.ArrayList(schema.BoolField) = .empty;
    try schema.appendBoolFields(a, current, &bools);
    for (bools.items) |field| try result.append(try object(a, .{ .key = field.key, .type = "boolean", .value = field.value, .description = field.doc }));
    var numbers: std.ArrayList(schema.NumberField) = .empty;
    try schema.appendNumberFields(a, current, &numbers);
    for (numbers.items) |field| try result.append(try object(a, .{ .key = field.key, .type = if (field.is_int) "integer" else "number", .value = field.value, .min = field.min, .max = field.max, .description = field.doc }));
    var enums: std.ArrayList(schema.EnumField) = .empty;
    try schema.appendEnumFields(a, current, &enums);
    for (enums.items) |field| try result.append(try object(a, .{ .key = field.key, .type = "string", .value = field.current, .choices = (try schema.enumVariants(a, current, field.key)) orelse &.{}, .description = field.doc }));
    var texts: std.ArrayList(schema.TextField) = .empty;
    try schema.appendTextFields(a, current, &texts);
    for (texts.items) |field| try result.append(try object(a, .{ .key = field.key, .type = "string", .value = field.value, .description = field.doc }));
    var colors: std.ArrayList(schema.ColorField) = .empty;
    try schema.appendColorFields(a, current, &colors);
    for (colors.items) |field| try result.append(try object(a, .{ .key = field.key, .type = "color", .value = field.value, .description = field.doc }));
    return .{ .array = result };
}

pub fn read(a: std.mem.Allocator, session: *AppSession, key: ?[]const u8) !std.json.Value {
    const all = try fields(a, session.loaded_config.config);
    if (key) |name| {
        for (all.array.items) |field| if (std.mem.eql(u8, field.object.get("key").?.string, name)) return field;
        return error.UnknownSetting;
    }
    return all;
}

fn base64(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const result = try a.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(result, bytes);
}

pub fn stage(a: std.mem.Allocator, session: *AppSession, method: []const u8, params: std.json.Value) !std.json.Value {
    if (session.anyOverlayOpen() or settings_ops.takeConfigDirty(session)) return error.OverlayBusy;
    const path = settings_ops.configWritePath(session);
    if (path.len == 0) return error.ConfigPathUnavailable;
    const key = params.object.get("key").?.string;
    const descriptor = try read(a, session, key);
    const p = descriptor.object;
    var candidate = session.loaded_config.config;
    var rhs: []const u8 = undefined;
    if (std.mem.eql(u8, method, "settings.reset")) {
        var defaults: std.ArrayList(schema.KeyValue) = .empty;
        try schema.appendSerialized(a, .{}, &defaults);
        rhs = config.configValueForKey(defaults.items, key) orelse return error.UnknownSetting;
    } else {
        const value = params.object.get("value").?;
        const kind = p.get("type").?.string;
        if (std.mem.eql(u8, kind, "boolean")) {
            if (value != .bool) return error.InvalidSettingValue;
        } else if (std.mem.eql(u8, kind, "integer") or std.mem.eql(u8, kind, "number")) {
            const n: f64 = switch (value) {
                .integer => @floatFromInt(value.integer),
                .float => value.float,
                else => return error.InvalidSettingValue,
            };
            const minimum = numeric(p.get("min").?);
            const maximum = numeric(p.get("max").?);
            if (!std.math.isFinite(n) or n < minimum or n > maximum or (std.mem.eql(u8, kind, "integer") and @trunc(n) != n)) return error.InvalidSettingValue;
        } else if (value != .string) return error.InvalidSettingValue;
        rhs = if (value == .string) value.string else try std.json.Stringify.valueAlloc(a, value, .{});
    }
    // Config is a line-oriented format. A string value cannot introduce a second assignment.
    for (rhs) |byte| if (byte == 0 or byte == '\n' or byte == '\r') return error.InvalidSettingValue;
    var diagnostics: std.ArrayList(schema.Diag) = .empty;
    if (!try schema.tryParse(a, &candidate, key, rhs, &diagnostics, 1) or diagnostics.items.len != 0) return error.InvalidSettingValue;
    _ = try config.resolveAppearance(candidate);
    const original = std.Io.Dir.cwd().readFileAlloc(session.io, path, a, .limited(1024 * 1024 + 1)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const body = try config.updateConfigForKeys(a, original orelse "", candidate, &.{key});
    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    const target = settings_ops.resolveExistingFile(session.io, path, &resolved);
    return object(a, .{
        .path = target,
        .original = try base64(a, original orelse ""),
        .existed = original != null,
        .body = try base64(a, body),
    });
}

fn numeric(value: std.json.Value) f64 {
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => unreachable,
    };
}
