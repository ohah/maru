//! 에이전트 입력창에 사용자가 쓰던 글이 있나 — maru 가 그 입력창에 글을 넣어도 되는지의 근거다(순수).
//!
//! 화면을 읽어 맞히지 않고 **사용자가 보낸 키를 센다.** 틀리는 쪽은 늘 「있다」다: 글자와 지우기만 세고, 나머지 키(화살표로 부른 옛 글,
//! Esc, 명령 창을 여는 키 …)가 하나라도 오면 무엇이 떠 있는지 모르므로 다음 일이 시작될 때까지 비었다고 말하지 않는다. 틀려서 「비었다」고
//! 하면 남의 글에 섞이거나, 떠 있는 고르기 창에서 Enter 가 무엇을 고른다.
const std = @import("std");
const testing = std.testing;

pub const Draft = struct {
    chars: u32 = 0,
    /// 글자 수로 셀 수 없는 일이 있었다.
    odd: bool = false,

    pub fn empty(self: Draft) bool {
        return self.chars == 0 and !self.odd;
    }
    /// 터미널로 간 사용자의 바이트(글자 확정·붙여넣기·키).
    pub fn typed(self: *Draft, bytes: []const u8) void {
        for (bytes) |c| switch (c) {
            0x7f, 0x08 => self.chars -|= 1,
            // ⌃C 는 쓰던 글을 비운다. 빈 칸에서는 「한 번 더 누르면 끝낸다」다 — 곧 셸이 될 자리다.
            0x03 => if (self.chars > 0) {
                self.chars = 0;
            } else {
                self.odd = true;
            },
            // 보냈다. 일이 시작되면 `Meta.onTransition` 이 푼다 — `/model` 처럼 일이 시작되지 않고 고르기 창이 뜨는 말도 있다.
            '\r' => self.odd = self.odd or self.chars > 0,
            0x20...0x7e, 0x80...0xff => if (c & 0xC0 != 0x80) {
                self.chars +|= 1;
            },
            else => self.odd = true, // Esc 로 시작하는 키 열도 여기다
        };
    }
};

test "agent draft: 쓰다 지우면 비고, 보내거나 모르는 키가 오면 비었다고 하지 않는다" {
    var d: Draft = .{};
    try testing.expect(d.empty());
    d.typed("가나");
    try testing.expect(!d.empty());
    d.typed("\x7f\x7f");
    try testing.expect(d.empty());
    d.typed("\r"); // 빈 칸의 Enter 는 아무 일도 아니다
    try testing.expect(d.empty());
    d.typed("abc\x03");
    try testing.expect(d.empty());
    for ([_][]const u8{ "/model\r", "\x1b", "\x1b[A", "\x12", "\x03", "두 줄\n글" }) |keys| {
        d = .{};
        d.typed(keys);
        d.typed("\x7f\x7f\x7f\x7f\x7f\x7f\x7f\x7f");
        try testing.expect(!d.empty());
    }
}
