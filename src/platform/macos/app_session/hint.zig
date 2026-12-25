//! 포인터가 올라간 단추의 짧은 설명. 글자 없는 아이콘(✓ ✕ 도크의 네 칸, 위쪽 넷)과 뜻이 넓은 단추에만 있다.
//!
//! 띄우는 것은 웹 탭의 툴팁과 같은 길(`web.osrTooltip` → macOS 툴팁)이라 지연·모양·사라지는 때가 운영체제의 것이다.

const std = @import("std");
const maru = @import("maru");
const app_session_mod = @import("../app_session.zig");
const command_catalog = @import("../command_catalog.zig");
const dock_ops = @import("dock.zig");
const file_panel_ops = @import("file_panel.zig");
const task_list = @import("task_list.zig");

const AppSession = app_session_mod.AppSession;
const Rect = maru.session.SplitRect;
const i18n = maru.i18n;

pub const Hint = struct { key: i18n.Key, action: ?maru.config.Action = null, rect: Rect };

/// 지금 포인터 아래의 단추. 웹 탭과 겹치지 않는다 — 사이드바와 도크와 제목 띠에만 있다.
pub fn at(self: *const AppSession) ?Hint {
    if (self.anyOverlayOpen()) return null;
    if (task_list.hoveredControl(self)) |found| {
        const key: i18n.Key = switch (found.intent) {
            .settle => .hint_task_settle,
            .close => .hint_task_close,
            .restart => .hint_task_restart,
            .changes => .hint_task_changes,
            .finish => .hint_task_finish,
            .tidy => .hint_task_tidy,
            else => return null, // 제 글자가 이미 말한다
        };
        return .{ .key = key, .rect = found.rect };
    }
    if (self.hovered_header_region) |region| {
        const band: Rect = .{ .x = 0, .y = 0, .w = self.sidebar_width_px, .h = self.titlebar_strip_px };
        return switch (region) {
            .notifications => .{ .key = .hint_notifications, .rect = band },
            .toggle_sidebar => .{ .key = .hint_sidebar, .rect = band },
            .view_options => .{ .key = .hint_view_options, .rect = band },
            .new_workspace => .{ .key = .hint_new_workspace, .action = .new_tab, .rect = band },
            .search, .none => null,
        };
    }
    if (self.dock_view_hovered_slot) |slot| {
        const key: i18n.Key = switch (dock_ops.dockViewForSlot(slot) orelse return null) {
            .explorer => .hint_dock_files,
            .source_control => .hint_dock_changes,
            .outline => .hint_dock_outline,
            .project_search => .hint_dock_search,
            else => return null,
        };
        return .{ .key = key, .rect = dock_ops.dockGeometry(self).view_bar };
    }
    if (self.dock_toggle_hovered) if (file_panel_ops.filePanelDockControlRect(self)) |rect|
        return .{ .key = .hint_dock, .rect = rect };
    return null;
}

/// 툴팁 글 — 단축키가 있으면 뒤에 붙인다.
pub fn text(self: *const AppSession, hint: Hint, buf: []u8) []const u8 {
    const said = i18n.t(hint.key);
    const chord = command_catalog.chordForAction(self.loaded_config.keyBindingResolver(), hint.action orelse return said) orelse return said;
    var key_buf: [command_catalog.max_chord_display_len]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}  {s}", .{ said, command_catalog.formatChord(chord, &key_buf) }) catch said;
}
