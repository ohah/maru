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
