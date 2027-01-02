//! maru 설정.

pub const Settings = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        folder: *const fn (ctx: *anyopaque) ?[]const u8,
    };

    /// 설정 파일이 놓인 폴더. 모르면 null. 빌린 값이다 — 그 자리에서만 쓴다.
    /// 필요할 때만 묻는다: 경로를 처음 푸는 일은 창에 흔적을 남긴다.
    pub fn folder(self: Settings) ?[]const u8 {
        return self.vtable.folder(self.ctx);
    }
};
