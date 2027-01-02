//! 열린 창들에 시킬 일.

pub const Windows = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        redraw: *const fn (ctx: *anyopaque) void,
    };

    /// 모든 창을 다음 프레임에 다시 그린다 — 앱에 하나인 것이 바뀌면 어느 창이 그것을 보이고 있는지 기능은 모른다.
    pub fn redraw(self: Windows) void {
        self.vtable.redraw(self.ctx);
    }
};
