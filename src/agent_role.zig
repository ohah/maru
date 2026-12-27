//! Shared presentation/domain vocabulary; no session, chrome or platform dependencies.
pub const Role = enum(u8) { controller, supervisor };

pub const Provider = enum {
    claude,
    codex,

    /// PTY and GUI use the same resolved process-name classification.
    pub fn fromProcessName(name: ?[]const u8) ?Provider {
        const value = name orelse return null;
        inline for ([_]struct { []const u8, Provider }{ .{ "claude", .claude }, .{ "codex", .codex } }) |entry| {
            if (value.len >= entry[0].len and std.ascii.eqlIgnoreCase(value[0..entry[0].len], entry[0])) return entry[1];
        }
        return null;
    }

    pub fn label(self: Provider) []const u8 {
        return switch (self) {
            .claude => "Claude",
            .codex => "Codex",
        };
    }

    /// 권한을 묻지 않고 켜는 인자. 이어 여는 대화에 기록된 권한 모드와 **함께 주지 않는다** — Codex 는 `--ask-for-approval` 과 겹치면 켜지지도 않는다.
    pub fn unattendedFlag(self: Provider) []const u8 {
        return switch (self) {
            .claude => "--dangerously-skip-permissions",
            .codex => "--dangerously-bypass-approvals-and-sandbox",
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
