//! Shared presentation/domain vocabulary; no session, chrome or platform dependencies.
pub const Role = enum(u8) { controller, supervisor };

pub const Provider = enum {
    claude,
    codex,

    pub fn label(self: Provider) []const u8 {
        return switch (self) {
            .claude => "Claude",
            .codex => "Codex",
        };
    }
};

// Shared provider argv token used by both session state and chrome model choices.
const std = @import("std");
pub const ModelId = struct {
    bytes: [128]u8 = @splat(0),
    len: u8 = 0,
    pub fn init(value: []const u8) !ModelId {
        if (value.len > 128 or (value.len > 0 and !std.ascii.isAlphanumeric(value[0]))) return error.InvalidModel;
        for (value) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, ".-_:/", ch) == null) return error.InvalidModel;
        var result: ModelId = .{};
        @memcpy(result.bytes[0..value.len], value);
        result.len = @intCast(value.len);
        return result;
    }
    pub fn slice(self: *const ModelId) []const u8 {
        return self.bytes[0..self.len];
    }
};
