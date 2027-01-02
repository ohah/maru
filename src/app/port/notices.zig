//! 사용자에게 한 줄로 알린다.
const i18n = @import("../../i18n.zig");

pub const Notices = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        show: *const fn (ctx: *anyopaque, key: i18n.Key, args: []const i18n.Arg) void,
    };

    /// `args` 는 부르는 동안만 쓴다. 값이 끼지 않는 문장이면 비운다.
    pub fn show(self: Notices, key: i18n.Key, args: []const i18n.Arg) void {
        self.vtable.show(self.ctx, key, args);
    }
};
