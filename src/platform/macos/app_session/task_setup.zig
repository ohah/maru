//! 새 작업 폴더를 어떻게 준비할지 저장소에서 읽는다. 무엇이 맞는지는 `maru.session.task_setup`(순수)이, 실제 복사와 명령은 그 터미널 안의
//! 스크립트가 한다. 여기서는 두 파일을 읽고, **명령을 돌려도 되는 저장소인지** 정한다.
//!
//! 명령은 저장소 안의 파일이 정하므로 받아 온 저장소에서는 남이 정한 것이다. 언어 서버·소스 컨트롤과 같은 신뢰 표를 쓴다 — 허용한
//! 저장소에서만 돌리고, 아니면 돌리지 않았다고 알린다. 복사는 신뢰와 상관없다: 저장소 안의 것을 바로 옆 폴더로 옮길 뿐이다.
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const trust_store = @import("editor/trust_store.zig");
const lsp_client = @import("editor/lsp.zig");
const task_launch = @import("task_launch.zig");
const rules = maru.session.task_setup;
const launch_rules = maru.session.task_launch;
const i18n = maru.i18n;
const AppSession = root.AppSession;

/// `repo` 는 주 저장소의 실제 경로다. 조각은 `a`(arena)가 소유한다.
pub fn read(self: *AppSession, a: std.mem.Allocator, repo: []const u8, prompt: []const u8) !launch_rules.Setup {
    var plan = try rules.plan(a, try small(self, a, repo, rules.include_path), try small(self, a, repo, rules.config_path));
    var note: std.ArrayList(u8) = .empty;
    if (plan.commands.len > 0 and !lsp_client.repoTrusted(self, repo)) {
        plan.commands = "";
        try say(a, &note, i18n.t(.task_setup_untrusted), "");
    }
    if (plan.refused.len > 0) try say(a, &note, i18n.t(.task_setup_outside), plan.refused);
    if (plan.unknown.len > 0) try say(a, &note, i18n.t(.task_setup_unknown), plan.unknown);
    const title_buf = try a.create([launch_rules.max_title_bytes]u8);
    return .{
        .title = launch_rules.title(prompt, title_buf),
        .plan = plan,
        .note = note.items,
        .copying = i18n.t(.task_setup_copying),
        .outside = i18n.t(.task_setup_outside),
        .failed = i18n.t(.task_setup_failed),
    };
}

fn say(a: std.mem.Allocator, note: *std.ArrayList(u8), text: []const u8, what: []const u8) !void {
    if (note.items.len > 0) try note.append(a, '\n');
    try note.appendSlice(a, text);
    if (what.len > 0) try note.print(a, " {s}", .{what});
}

/// 보통 파일일 때만 읽는다 — 이름만 같은 FIFO 를 열면 화면이 멈춘다. 환경 변수로 넘길 수 없는 글(NUL)이나 너무 큰 파일은 없는 것으로 본다.
fn small(self: *AppSession, a: std.mem.Allocator, repo: []const u8, name: []const u8) !?[]const u8 {
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ repo, name });
    if (task_launch.kindOf(self, path) != .file) return null;
    const text = task_launch.readFile(self, a, path, rules.max_file_bytes) orelse return null;
    return if (std.mem.indexOfScalar(u8, text, 0) == null and std.unicode.utf8ValidateSlice(text)) text else null;
}

/// 앱 시험이 신뢰 표를 격리된 폴더에 두고 저장소 하나를 허용한다. `app_session.zig` 는 표를 직접 만지지 않는다 — 신뢰를 주는 자리를 세는
/// 판정자(LSPB23)가 그 파일의 글자를 센다.
pub const testing_api = if (@import("builtin").is_test) struct {
    pub fn setDir(dir: ?[]const u8) void {
        trust_store.setDirForTest(dir);
    }
    pub fn allow(io: std.Io, repo: []const u8) !void {
        var key_buf: [std.fs.max_path_bytes]u8 = undefined;
        _ = trust_store.decide(io, .{ .source = .sheet }, trust_store.keyFor(repo, &key_buf) orelse return error.TrustKeyMissing, .allow);
    }
} else struct {};
