//! git · SCM — 저장소 탐지와 브랜치·상태 갱신, SCM 뷰 행 구성, diff term 열기.
//!
//! `app_session.zig`에서 목적별로 떼어낸 그룹이다(docs/app-session-decomposition.md §4.1 F15).
//! ABI가 직접 부르는 것이 없어 facade가 0개다 — git 상태는 Zig가 주기적으로 갱신해 사이드바·SCM 뷰에
//! 반영할 뿐 호스트가 물어보지 않는다.
//!
//! `scmDrawWindow`는 여기 없다 — 이름은 SCM이지만 본문이 `dock_ops` 위임 한 줄인 **F5 dock의 facade**다
//! (F8 `scrollToCurrentMatch`·F14 `agentSessionArchive*`와 같은 유형). 실제 그리기 창 계산은 도크가 한다.
//!
//! 실행 자체는 worker(`git_backend`·`git_command`)가 소유하고, 여기서는 그 결과를 메인 스레드 상태로
//! 옮기고 UI에 반영하는 일만 한다.

const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const path_shape = maru.path_shape;

const chrome = maru.chrome;
const app_session_mod = @import("../app_session.zig");
const AppSession = app_session_mod.AppSession;
const term_ops = @import("term.zig");
const agent_ops = @import("agent.zig");
const scroll_ops = @import("scroll.zig");
const diag_gate = app_session_mod.diag_gate;
const git_command = app_session_mod.git_command;
const git_status = maru.session.git_status; // check-ignore 출력 파서(순수 계층)
const layout_math = app_session_mod.layout_math;
const scm_dock_ops = @import("scm_dock.zig");
const trust_store = @import("editor/trust_store.zig"); // 신뢰 세대만 본다(계획 workspace-trust WT6b-1a)
const editor_lsp_client = @import("editor/lsp.zig"); // 원격 저장소의 신뢰 상태(계획 workspace-trust WT7b — 안내 문구)
const turn_ring_persist = @import("turn_ring_persist.zig"); // AT7: 봉인 뒤 쓰기·첫 턴 전 되살리기·tree 확인
const dock_ops = @import("dock.zig");
const ssh_upload = @import("../ssh_upload.zig"); // 원격 감시자 spawn(RW3)
const remote_watch_mod = @import("../remote_watch.zig"); // 감시 채널 상태·줄 파싱(RW3)
const pane_ops = @import("pane.zig");
const editor_diff_ops = @import("editor/diff.zig");
const editor_merge_ops = @import("editor/merge.zig");
const settings_ops = @import("settings.zig");
const tab_ops = @import("tab.zig");
const Term = app_session_mod.Term;
const dock_panel = app_session_mod.dock_panel;
const file_panel_ops = @import("file_panel.zig");
const git_backend_mod = app_session_mod.git_backend_mod;
const repoRootFor = AppSession.repoRootFor;
const scm_row_capacity = app_session_mod.scm_row_capacity;
const scm_view = app_session_mod.scm_view;

/// git 읽기를 건다. 소스 컨트롤 뷰를 보고 있지 않으면 아무것도 하지 않는다 — 안 보는 화면 때문에 프로세스를
/// 띄우지 않는다. 이미 in-flight면 건너뛴다(큐를 쌓아 오래된 결과를 줄줄이 만들지 않는다 — §3.5).
/// 기준이 바뀌었는데 아직 그 기준으로 못 읽었으면 다시 건다(§3.5).
///
/// **도는 읽기를 버리지 않는다.** 버리면 백엔드가 아직 안 걷힌 결과를 들고 있어 새 제출이 거절될 수
/// 있고(그 슬롯은 깊이 1이다), 그러면 이 갱신이 통째로 사라진다. 옛 기준의 답이 한 프레임 늦게 보였다가
/// 바로잡히는 쪽이, 영영 안 바뀌는 쪽보다 낫다.
///
/// **도는 동안에는 아무것도 안 한다**(적대적 검증 2026-08-19). 이 자리는 tick housekeeping이고 그
/// 블록의 규율이 "blocking I/O를 늘리지 않는다"인데, `refreshGitStatus`는 저장소 walk-up과 git 실행
/// 파일 탐색으로 `access(2)`를 친다 — 플래그가 오래 서 있는 상황(git 없음·저장소 아님)에서 매 프레임
/// 그 질문을 다시 하면 답은 늘 같고 비용만 든다. 그래서 **도는 것이 끝난 뒤 한 번만** 시도하고,
/// 결과와 무관하게 플래그를 내린다: 그때도 못 걸었다면 이유가 지속적인 것이고, 도크를 여는 경로가
/// 어차피 새 읽기를 건다(그 읽기는 이미 고른 기준으로 나간다).
pub fn pumpBaseReread(self: *AppSession) void {
    if (!self.scm_base_reread_pending) return;
    if (self.git_inflight != 0 or self.scm_write_inflight != 0) return; // 아직 도는 중 — 끝나면 이 자리로 온다
    self.scm_base_reread_pending = false;
    refreshGitStatus(self);
}

/// 신뢰 표의 세대가 바뀌었으면(이 창·다른 창의 허용·거부·잊기, 컨트롤 플레인 철회) 도크의 git 읽기를 다시 건다(계획
/// workspace-trust WT6b-1a) — 목록·펼친 커밋 파일은 신뢰 전 규칙(지연 가져오기 금지 — 증감·rename 없이 줄여 읽음)으로 읽은
/// 결과라, 신뢰한 뒤에도 남으면 줄인 화면이 남는다(그 반대도 — 철회 뒤에 신뢰 때의 결과가 남는다). 히스토리(`log`)는 내용을
/// 안 읽어 신뢰와 무관하다 — 다시 읽지 않는다.
///
/// **기준 세대는 첫 신뢰 판정이 잡는다**(`AppSession.gitRepoTrustedThunk` — 첫 git 제출이 표를 읽은 그 세대). 그 전엔 다시 읽을
/// 것이 없다. 처음 본 값을 받아들이면 표 적재로 오른 세대가 「바뀜」으로 읽혀 방금 한 읽기를 한 번 더 하거나, 적재와 첫
/// 관측 사이의 결정을 놓친다(적대적 검증 1회차).
pub fn pumpTrustReread(self: *AppSession) void {
    const seen = self.git_trust_generation orelse return;
    const gen = trust_store.generation();
    if (gen == seen) return;
    self.git_trust_generation = gen;
    // 도는 펼침 요청도 끊는다 — 그 답은 신뢰 전 규칙의 것인데, 도착하면 「이 커밋을 읽어 둠」을 다시 세워 다시 읽기가 안
    // 일어난다(적대적 검증 1회차). 늦게 온 답은 요청 번호가 안 맞아 버려진다(`drainCommitFiles`).
    scm_dock_ops.invalidateScmCommitFiles(self);
    self.scm_base_reread_pending = true; // 도는 목록 읽기가 끝난 뒤 한 번 — `pumpBaseReread` 가 건다
}

/// 신뢰 전 partial clone 의 안내(계획 workspace-trust WT6b-1a) — 신뢰를 정할 수 없는 원격(루트·홈을 아직 모름·홈 저장소)이면 「신뢰하면
/// 받아 온다」를 말하지 않는다(적대적 검증 2회차). 신뢰를 물을 수 있는 원격은 로컬과 같은 안내다(WT7b — 도크 줄·팔레트로 묻는다).
pub fn partialCloneNotice(self: *AppSession) [:0]const u8 {
    return maru.i18n.t(if (remoteUntrustable(self)) .scm_partial_clone_remote else .scm_partial_clone_untrusted);
}

/// 신뢰 전 저장소의 필터가 너무 많아 읽지 않은 안내(계획 workspace-trust WT6b-1b) — 신뢰를 정할 수 없는 원격이면 「신뢰하면 읽는다」를
/// 말하지 않는다(`partialCloneNotice` 와 같은 규율).
pub fn repoFiltersNotice(self: *AppSession) [:0]const u8 {
    return maru.i18n.t(if (remoteUntrustable(self)) .scm_repo_filters_remote else .scm_repo_filters_untrusted);
}

/// 도크의 저장소가 원격이고 신뢰를 정할 수 없나 — 루트·홈을 이 cwd 의 목록에서 아직 못 받았거나 묻지 않는 root(원격 홈)다(WT7b).
fn remoteUntrustable(self: *AppSession) bool {
    if (self.git_repo_dest == null) return false;
    const target = remoteTrustTarget(self, self.git_repo orelse return true) orelse return true;
    return editor_lsp_client.remoteRepoTrustState(self, target) == .refused;
}

/// 활성 Term 이 붙어 있는 **기계**(원격이면 그 목적지, 로컬이면 null).
///
/// `remoteScmTarget` 과 갈린 이유: 그쪽은 **control socket 이 있어야** 답한다(우리가 명령을 보내야
/// 하므로). 이쪽은 「지금 타이핑하면 어느 기계에 들어가나」만 묻는다 — 소켓이 없어도 그 pane 은
/// 여전히 그 호스트에 붙어 있고, **타이핑은 그리로 간다.**
///
/// 소켓 유무로 이 판정을 대신하면, 소켓이 사라진 원격 pane 이 **로컬로 보여** 로컬 저장소의 `git push`
/// 가 그 원격 셸에 꽂힌다.
pub fn activeTermRemoteDest(self: *AppSession, buf: []u8) ?[]const u8 {
    if (builtin.os.tag != .macos) return null;
    if (!self.surface_initialized or self.tabs.items.len == 0) return null;
    const term = pane_ops.activePane(self).activeTerm();
    if (term.kind != .terminal) return null;
    term_ops.refreshTermObservation(self, term, false, false);
    if (term.rt.observation.availability == .unavailable) return null;
    if (!term.rt.observation.ssh_remote_dest_present) return null;
    const dest = term.rt.observation.ssh_remote_dest.items;
    if (dest.len == 0 or dest.len > buf.len) return null;
    @memcpy(buf[0..dest.len], dest);
    return buf[0..dest.len];
}

/// 이 Term 이 지금 붙어 있는 **기계**(`maru ssh` 가 OSC 5379 로 알린 목적지, 로컬이면 빈 슬라이스).
///
/// `activeTermRemoteDest` 와 갈린 이유: 그쪽은 «활성 pane 은 어디인가» 를 묻고 호출자 버퍼에 복사한다.
/// 이쪽은 **아무 Term 이나** 값 그대로 묻는다 — 관측 캐시를 가리키므로 다음 `refreshTermObservation`
/// 까지만 유효하다(들고 다니지 말 것).
pub fn termRemoteDest(term: *const Term) []const u8 {
    if (term.rt.observation.availability == .unavailable) return "";
    if (!term.rt.observation.ssh_remote_dest_present) return "";
    return term.rt.observation.ssh_remote_dest.items;
}

/// 이 Term 의 경로가 **어느 기계의 것인가** — 훅 cwd 를 담고(`CwdLabel.set`) 되읽을 때(`remoteCwd`) 쓰는 키다.
///
/// **목적지만으로는 부족하다**(적대적 검증 2026-09-05 12 회차). `maru ssh` 가 아닌 맨 `ssh` 는 OSC 5379 를
/// 안 보내므로 목적지가 빈다 — 그런데 **로컬**도 빈다. 그 둘을 같은 키로 두면 로컬 에이전트가 남긴 cwd 가
/// 그 pane 이 맨 `ssh` 로 들어간 뒤에도 매치되어, 폴더줄이 **원격 접두 + 로컬 경로**라는 없는 자리를 그린다
/// (§9.4 가 「경로는 두 기계 사이에서 키가 아니다」로 막아 둔 그 함정이다).
///
/// 그래서 목적지가 없으면 **OSC 7 authority**(`cwd_host`)로 떨어진다 — 그것이 곧 「이 경로를 보고한 기계」다.
/// 둘 다 비면 로컬이고, 그때만 키가 빈다.
pub fn termMachineKey(term: *const Term) []const u8 {
    const dest = termRemoteDest(term);
    if (dest.len > 0) return dest;
    if (term.rt.observation.availability == .unavailable) return "";
    return term.rt.observation.cwd_host.items;
}

/// 원격 pane 의 **작업 디렉터리**를 고르는 단일 규칙. 표시(사이드바·폴더줄·창 제목)와 원격 SCM 이
/// 여기를 함께 지난다 — 두 뷰가 다른 답을 내면 「목록은 원격인데 클릭은 로컬」과 같은 종류의 함정이
/// 된다(docs/editor-surface-dock.md §3.5).
///
/// 1. **훅 cwd** — 신선하고(§`CwdLabel.stale_after_ms`), 그 값을 적을 때의 **기계가 지금과 같을 때만**.
///    OSC 7 은 `precmd` 라 전면 TUI(claude·codex)가 붙어 있는 동안 발화하지 못해 접속 직전 값에서
///    멈춘다(ssh-integration.md §9.5). 훅 payload 의 cwd 는 그 구간에도 **매 턴** 온다.
/// 2. **관측 cwd**(OSC 7).
///
/// **호출 전에 관측이 새로여야 한다**(`refreshTermObservation`) — 이 함수는 관측을 갱신하지 않는다.
/// 반환 슬라이스는 Term 소유라 다음 갱신까지만 유효하다.
pub fn remoteCwd(self: *AppSession, term: *Term) []const u8 {
    return remoteCwdDecision(self, term).path;
}

pub fn remoteCwdDecision(self: *AppSession, term: *Term) maru.session.inspector.CwdDecision {
    const slot = agent_ops.primaryHookSlot(self, term);
    return maru.session.inspector.chooseRemoteCwd(slot.cwd.text(), slot.cwd.fresh(self.awakeMs()), slot.cwd.hostMatches(termMachineKey(term)), term.rt.observation.cwd.items);
}

/// 활성 Term 이 원격이면 그 **SCM 대상**(목적지 · control socket · 원격 cwd). 로컬이면 null.
///
/// RS2 — [계획](../../../../docs/plans/remote-scm.md). 여기가 「원격을 본다」를 정하는 **유일한 자리**다:
/// 목록 읽기도, 뒤따를 diff·쓰기도 이 판정 하나를 공유해야 「목록은 원격인데 클릭은 로컬」이 원리적으로
/// 불가능해진다.
///
/// **control socket 이 실제로 있어야 한다.** 없으면 `ssh` 가 새 연결을 시도하며 비밀번호를 물을 수 있고,
/// 그러면 그 읽기는 영영 안 끝난다(계약 §2.2 ⑸). 그때는 원격 SCM 이 **꺼진 채로** 남는 편이 맞다.
///
/// 슬라이스는 전부 호출자가 준 버퍼를 가리킨다 — 관측 캐시를 그대로 들고 나가면 다음
/// `refreshTermObservation` 이 그 밑을 바꾼다.
pub fn remoteScmTarget(
    self: *AppSession,
    dest_buf: []u8,
    ctl_buf: []u8,
    cwd_buf: []u8,
) ?RemoteTarget {
    if (builtin.os.tag != .macos) return null;
    if (!self.surface_initialized or self.tabs.items.len == 0) return null;
    return remoteScmTargetFor(self, pane_ops.activePane(self).activeTerm(), dest_buf, ctl_buf, cwd_buf);
}

pub const RemoteTarget = struct { dest: []const u8, ctl: []const u8, cwd: []const u8 };

/// `remoteScmTarget` 의 **Term 지정판**(AT3c). 턴 스냅샷은 활성 pane 이 아니라 **턴이 끝난 Term** 의 저장소를
/// 찍어야 한다 — 뒤 pane 에서 턴이 끝날 때 활성 pane 의 목적지를 쓰면 남의 저장소가 그 턴의 스냅샷이 된다.
pub const RemoteScmDecision = struct {
    target: ?RemoteTarget = null,
    reason: enum { ready, unsupported_platform, not_terminal, observation_unavailable, ssh_destination_missing, ssh_destination_invalid, cwd_unavailable, cwd_not_absolute, local_home_unavailable, control_path_unavailable, control_socket_missing },
};

pub fn remoteScmTargetFor(self: *AppSession, term: *Term, dest_buf: []u8, ctl_buf: []u8, cwd_buf: []u8) ?RemoteTarget {
    return remoteScmDecisionFor(self, term, dest_buf, ctl_buf, cwd_buf).target;
}

pub fn remoteScmDecisionFor(
    self: *AppSession,
    term: *Term,
    dest_buf: []u8,
    ctl_buf: []u8,
    cwd_buf: []u8,
) RemoteScmDecision {
    if (builtin.os.tag != .macos) return .{ .reason = .unsupported_platform };
    if (term.kind != .terminal) return .{ .reason = .not_terminal };
    term_ops.refreshTermObservation(self, term, false, false);
    if (term.rt.observation.availability == .unavailable) return .{ .reason = .observation_unavailable };
    if (!term.rt.observation.ssh_remote_dest_present) return .{ .reason = .ssh_destination_missing };

    const dest = term.rt.observation.ssh_remote_dest.items;
    if (dest.len == 0 or dest.len > dest_buf.len) return .{ .reason = .ssh_destination_invalid };
    // **원격 경로는 저쪽이 보고한 것만 쓴다.** 커널 조회는 로컬 ssh 클라이언트의 cwd 라 여기서 쓰면 안 된다
    // (§9.4 가 링크 감지에서 막은 그 함정).
    //
    // **표시 축과 같은 규칙을 쓴다**(`remoteCwd`). 관측만 보면 원격에서 `claude` 를 띄운 pane 이 —
    // 그 구간에는 `precmd` 가 안 돌아 OSC 7 이 접속 직전 값(대개 홈)에 멈추므로 — 「원격인데 저장소가
    // 아니다」로 떨어진다. 폴더줄은 훅 cwd 로 진짜 경로를 그리고 있는데 도크만 빈 안내를 내던 자리가
    // 이것이고, 그 어긋남 자체가 §3.5 가 한 축으로 모아 둔 것을 다시 가르는 일이다.
    const cwd = remoteCwd(self, term);
    if (cwd.len == 0 or cwd.len > cwd_buf.len) return .{ .reason = .cwd_unavailable };
    if (!std.fs.path.isAbsolute(cwd)) return .{ .reason = .cwd_not_absolute };

    const home_z = std.c.getenv("HOME") orelse return .{ .reason = .local_home_unavailable };
    const home = std.mem.span(home_z);
    if (home.len == 0) return .{ .reason = .local_home_unavailable };
    const ctl = maru.cli.ssh.controlSocketPath(self.allocator, home, dest) catch return .{ .reason = .control_path_unavailable };
    defer self.allocator.free(ctl);
    if (ctl.len > ctl_buf.len) return .{ .reason = .control_path_unavailable };
    // 소켓이 **지금 있는가**. `maru ssh` 가 세션마다 만들고 끊기면 사라진다.
    _ = std.Io.Dir.cwd().statFile(self.io, ctl, .{ .follow_symlinks = false }) catch return .{ .reason = .control_socket_missing };

    @memcpy(dest_buf[0..dest.len], dest);
    @memcpy(ctl_buf[0..ctl.len], ctl);
    @memcpy(cwd_buf[0..cwd.len], cwd);
    return .{ .reason = .ready, .target = .{ .dest = dest_buf[0..dest.len], .ctl = ctl_buf[0..ctl.len], .cwd = cwd_buf[0..cwd.len] } };
}

pub fn refreshGitStatus(self: *AppSession) void {
    if (self.dock.view != .source_control) return;
    // **접힌 도크는 뷰 값을 그대로 들고 있다.** 뷰만 보면 마지막에 소스 컨트롤을 본 사람은 도크를 접어 두고도 파일이
    // 바뀔 때마다 git 여덟이 돈다. 접힌 동안에는 걸지 않고, 펴진 첫 tick 이 한 번 읽는다(`drainGitStatus`).
    if (!dock_ops.dockVisible(self)) return;
    // 목록을 다시 읽는 시점은 **비활성 저장소들의 머리 줄도** 다시 읽을 시점이다(P3d-③) — 그쪽은
    // 감시 대상이 아니라 이 시점 말고는 갱신될 길이 없다. 지우지 않고 낡음 표시만 한다: 지우면 다시
    // 읽는 동안 머리 줄이 "읽는 중…"으로 되돌아가 화면이 깜빡인다.
    scm_dock_ops.markRepoStatusStale(self);
    if (self.git_inflight != 0) return;
    if (self.scm_write_inflight != 0) return; // 위와 같은 이유(§6-1)
    self.git_reread_on_show = false; // 저장소가 아니어도 내린다 — 남기면 매 tick 저장소를 다시 찾는다
    var dest_buf: [max_remote_dest_bytes]u8 = undefined;
    var ctl_buf: [std.fs.max_path_bytes]u8 = undefined;
    var remote_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (remoteScmTarget(self, &dest_buf, &ctl_buf, &remote_cwd_buf)) |r| {
        // **원격 cwd 를 그대로 대상으로 쓴다.** `git -C <cwd>` 가 상위 저장소를 스스로 찾으므로 목록에는
        // 루트가 필요 없다. 루트가 필요한 것은 파일 절대경로를 만드는 자리(diff·열기)이고 그것은 RS3 다.
        submitGitRead(self, r.cwd, .{ .dest = r.dest, .control_path = r.ctl });
        return;
    }
    var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = gitRepoRoot(self, &repo_buf) orelse return;
    submitGitRead(self, repo, null);
}

/// **이미 해석한 저장소로** 읽기를 건다. `gitRepoRoot`를 다시 부르지 않는 진입점이라, 저장소를 방금 판정한
/// 호출자(`followActiveTerminalRepo`)가 같은 walk-up과 같은 기록을 두 번 하지 않는다.
fn submitGitRead(self: *AppSession, repo: []const u8, remote: ?git_command.Remote) void {
    if (self.dock.view != .source_control) return;
    if (self.git_inflight != 0) return;
    // **쓰기가 도는 동안 읽기를 걸지 않는다**(쓰기 문서 §6-1). 겹치면 `index.lock`에서 뒤엣것이 즉시
    // 실패하고, 무엇보다 그 읽기는 쓰기 **이전** 상태를 담아 와 화면을 되돌린다. 쓰기가 끝나면
    // `drainScmWrite`가 한 번 건다.
    if (self.scm_write_inflight != 0) return;
    // **기억·감시를 실행 파일 탐색보다 먼저** 한다. git이 없어 아래에서 돌아가더라도 "지금 보는 저장소"는
    // 확정된 사실이고, 여기서 안 남기면 호출자가 매 tick 다시 "저장소가 바뀌었다"로 읽어 무효화가 반복된다.
    rememberGitRepo(self, repo);
    rememberGitRepoDest(self, if (remote) |r| r.dest else null);
    // **원격은 감시하지 않는다.** `.git` 을 지켜보는 것은 로컬 파일시스템 감시자이고, 원격 경로를 주면
    // 로컬에 우연히 있는 같은 경로를 감시하게 된다 — 남의 저장소가 바뀔 때마다 원격 목록을 다시 읽는다.
    // 원격 목록의 갱신은 포커스 전환과 사용자의 새로고침이 맡는다(RS2 의 알려진 한계).
    if (remote == null) ensureGitWatch(self, repo);
    if (self.git_backend == null) {
        self.git_backend = git_backend_mod.Backend.initWithTrust(self.io, self.gitTrustCheck()) catch return;
    }
    // 실행 파일을 먼저 확정한다. 못 찾으면 **실행을 시도하지 않고** 미설치로 표시한다(docs/editor-surface-tooling.md §6).
    // 후보 열거에만 PATH를 쓰고 exec는 확정된 절대경로로 한다(셸·execvp 경유 없음 = PATH hijack 차단 유지).
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    // ⚠️ **원격 읽기는 로컬 git 을 안 쓴다**(적대적 검증 5회차). `buildRemote` 가 `argv[0]` 을 버리고
    // `remote_git_exe` 로 바꾸므로(RS4a), 로컬 경로는 어차피 안 실린다. 그런데 여기서 `locate` 를 요구하면
    // **로컬에 git 이 없는 사용자는 원격 SCM 을 통째로 못 쓰고**, 화면은 「git 이 설치되어 있지 않습니다」로
    // **엉뚱한 기계**를 가리킨다. 쓰기(`scm_dock.submitWrite`)는 RS4a 에서 이렇게 고쳤는데 읽기를 빠뜨렸다.
    const git_exe = if (remote != null) git_command.remote_git_exe else git_backend_mod.locate(&exe_buf) orelse {
        self.git_missing = true;
        self.metal_dirty = true;
        return;
    };
    // 원격 목록을 보는 동안 「로컬에 git 이 없다」는 **이 화면의 이야기가 아니다** — 남겨 두면
    // `scmEmptyNotice` 가 그것을 먼저 낸다(그 판정이 첫 줄이다).
    self.git_missing = false;
    self.git_request_seq += 1;
    // **비교 기준을 함께 넘긴다**(§3.5). 고른 것이 없으면 빈 값이고 그러면 `origin/HEAD`다 —
    // 이 하나가 ahead/behind·merge-base·브랜치 범위 셋의 왼쪽이라 여기서 갈리면 화면의 숫자와
    // 그 아래 목록이 서로 다른 질문의 답이 된다.
    const base = scm_dock_ops.scmBaseRefFor(self, repo);
    if (self.git_backend.?.submit(git_exe, repo, base, self.git_request_seq, remote)) {
        self.git_inflight = self.git_request_seq;
        self.git_reread_on_show = false; // 저장소가 갈려 `refreshGitStatus` 없이 온 읽기도 펼친 뒤의 그 한 번이다
        // **여기서만 내린다**(§3.5). 고른 기준이 실제로 argv에 실린 자리가 여기이고, 위의 어느 이른
        // 반환이든 그 선택은 아직 화면에 닿지 않았다 — 그때 플래그를 내리면 조용히 잊는 것이다.
        self.scm_base_reread_pending = false;
    }
}

/// 원격 목적지(`user@host`)의 상한. `ssh` 가 받는 값이고 관측에서 오므로 넉넉히 잡되 유계로 둔다.
pub const max_remote_dest_bytes: usize = 256;

// **같은 상한이 두 곳에 적혀 있다 — 갈리면 조용히 깨진다**(적대적 검증 2026-09-05 1 회차).
//
// 훅 cwd 는 `(host, path)` 쌍이고(`CwdLabel`), 그 host 는 **여기 오는 그 목적지**다. 두 상한이 갈리면
// 이쪽이 받아들인 긴 목적지가 저쪽에서 거절돼 `hostMatches` 가 영영 거짓이 되고, 그러면 `remoteCwd` 가
// 훅 값을 **말없이 버린다** — 증상은 「원격에서 도크가 다시 홈을 본다」이고 원인은 상한 하나다.
// 순수 층은 platform 을 import 할 수 없으므로(계층 방향) 그쪽 값을 SSOT 로 두고 여기서 못 박는다.
//
// 메시지는 **영어로 적는다** — 이것은 화면이 아니라 컴파일 진단이라 번역 대상이 아니고, 한국어로 적으면
// `i18n_literals` 원장을 올려야 하는데 그 파일은 리베이스 충돌이 잦은 자리다(`docs/project-rules.md`).
comptime {
    if (max_remote_dest_bytes != maru.session.agent_hook_mode.CwdLabel.max_host)
        @compileError("max_remote_dest_bytes drifted from CwdLabel.max_host - the hook cwd host axis breaks silently");
}

/// 지금 보는 저장소를 **통째로 놓는다**(경로 + 호스트). 원격↔로컬 전환에서 한쪽만 놓으면 짝이 어긋난
/// 상태가 남는다.
fn forgetGitRepo(self: *AppSession) void {
    if (self.git_repo) |path| self.allocator.free(path);
    self.git_repo = null;
    rememberGitRepoDest(self, null); // 안내 정리는 그 함수가 진다(같은 판정을 두 곳에 두지 않는다)
    rememberRemoteRepoRoot(self, null, ""); // 루트도 함께 놓는다 — 셋이 한 쌍이다(경로·호스트·루트)
}

/// 그 목록이 어느 호스트의 것인지 기억한다(null = 로컬). `rememberGitRepo` 와 **같은 자리에서** 부른다 —
/// 둘이 갈리면 경로만 맞고 호스트가 낡은 상태가 생기고, 그것이 곧 원격 목록에 로컬 동작을 거는 길이다.
/// 호스트가 갈리면 **실패와 그 사유도 함께 버린다**(적대적 검증 3회차). 안내 줄만 치우면, 원격에서 낸
/// 「원격에 git 이 없습니다」가 **로컬 목록 위에** 그대로 남는다 — 경로가 같으면 `rememberGitRepo` 가
/// 그 전환을 못 보기 때문이다(RS2 2회차와 같은 뿌리: 경로만 보면 두 기계가 같은 값이다).
fn forgetReadFailure(self: *AppSession) void {
    self.git_failed = false;
    self.git_failure = .generic;
}

/// **원격 감시 채널을 돌린다**(RW3). 틱마다 한 번 — 띄울 때가 됐으면 띄우고, 온 것이 있으면 읽고,
/// 「바뀌었다」가 왔으면 **지금 있는 읽기 경로를 다시 건다.**
///
/// 읽기 파이프라인은 안 건드린다(계약 §2 「트리거만 바꾼다」). 여기서 하는 일은 `refreshGitStatus` 를
/// 부르는 것뿐이고, 그 함수가 이미 「목록 + 비활성 머리 줄」을 함께 낡음 표시한다.
/// 감시 채널을 **지금 누가 쓰는가**([계획](../../../docs/plans/remote-file-tree.md) ③ 확정 — RF5a).
///
/// 채널은 창 당 하나다. 그것으로 충분한 이유는 **도크가 한 번에 한 뷰**이기 때문이다 — 소스 컨트롤과
/// 탐색기가 동시에 보이는 상태가 없으므로 동시 수요가 구조적으로 없다. 새 채널을 안 만드는 것이
/// `MaxSessions` 예산을 지키는 길이고, `change` 트리거 계약도 그대로 둔다(누가 받느냐만 뷰가 정한다).
pub const WatchOwner = enum { source_control, explorer };

/// 감시 대상 한 벌. 슬라이스는 **세션이 들고 있는 것을 빌린다** — tick 안에서만 쓴다.
pub const WatchTarget = struct { dest: []const u8, root: []const u8, owner: WatchOwner };

/// 이번 tick 의 감시 대상. `null` 이면 이 화면에는 감시할 원격이 없다.
///
fn remoteWatchTarget(self: *AppSession) ?WatchTarget {
    return switch (self.dock.view) {
        .source_control => {
            const dest = self.git_repo_dest orelse return null;
            // ⚠️ 저장소 **루트**를 본다 — `git_repo` 가 아니다(아래 주석). 아직 없으면 이번 tick 은 없다.
            const root = self.git_repo_remote_root orelse return null;
            return .{ .dest = dest, .root = root, .owner = .source_control };
        },
        .explorer => {
            const re = &self.remote_explorer;
            // ctl 이 비면 대상이 없다(적대적 검증 1 회차 — 빈 ctl 은 ssh 직결 폴백이다).
            if (!re.active or re.ctl.items.len == 0) return null;
            if (re.dest.items.len == 0 or re.root.items.len == 0) return null;
            return .{ .dest = re.dest.items, .root = re.root.items, .owner = .explorer };
        },
        else => null,
    };
}

/// 감시가 안 서는 원격을 **화면이 말한다**(RW6·§2.5). 문구가 뷰마다 다른 이유는 사용자가 다음에 할
/// 일이 다르기 때문이다 — 소스 컨트롤은 「직접 새로고침」, 탐색기는 「폴더를 접었다 펴라」다.
fn watchGaveUpNoticeKey(owner: WatchOwner, why: c_int) maru.i18n.Key {
    // **루트의 문제면 루트를 말한다.** 옛 문구(「이 **원격**은 …」)는 사실이 아니었고, 안내
    // (「폴더를 접었다 펴세요」)는 **통하지도 않았다** — `switchRoot` 는 루트 **문자열**이 바뀔 때만
    // 판단을 놓으므로, 같은 폴더를 접었다 펴도 `.gave_up` 이 그대로 남는다(2026-09-22 실측).
    // 그래서 새 문구는 실제로 풀리는 길만 안내한다: **다른(저장소) 폴더를 열거나 손으로 새로고침**.
    if (remote_watch_mod.isRootScoped(why)) return switch (owner) {
        .source_control => .scm_remote_watch_no_repo,
        .explorer => .fp_remote_watch_no_repo,
    };
    return switch (owner) {
        .source_control => .scm_remote_watch_gave_up,
        .explorer => .fp_remote_watch_gave_up,
    };
}

/// 판정자 창구 — `remoteWatchTarget` 은 tick 전용이라 밖에서 못 부른다. 계약을 재려면 같은 함수를
/// 태워야 한다(따로 만들면 두 벌이 되어 드리프트가 조용히 생긴다).
pub fn remoteWatchTargetForTest(self: *AppSession) ?WatchTarget {
    return remoteWatchTarget(self);
}

pub fn pumpRemoteWatch(self: *AppSession) void {
    if (builtin.os.tag != .macos) return;
    // **도크가 안 보이면 안 돈다.** 감시는 화면을 위한 것이고, 안 보이는 동안 원격에 프로세스를
    // 띄워 둘 이유가 없다(`pumpRepoStatus` 와 같은 게이트).
    if (!dock_ops.dockVisible(self)) {
        // **잠시 멈춤이지 놓아줌이 아니다**(적대적 검증 2026-09-04 1 회차). `stop()` 을 쓰면 `.gave_up`
        // 이 `.idle` 로 풀려 도크를 껐다 켤 때마다 못 하는 원격에 다시 띄운다 — RW5 가 없앤 바로 그
        // 폭주이고, RW6 의 배너까지 되풀이된다. 그 판단은 **호스트**의 성질이라 화면과 무관하다.
        self.remote_watch.pause();
        return;
    }
    // ⚠️ **저장소 «루트» 를 본다 — `git_repo` 가 아니다**(적대적 검증 2026-09-03 1 회차).
    //
    // 원격 목록의 대상(`git_repo`)은 **cwd** 다(`git -C <cwd>` 가 상위 저장소를 스스로 찾으므로 루트가
    // 필요 없다 — 위 `submitGitRead(self, r.cwd, …)`). 그런데 화면이 보여 주는 것은 **저장소 전체**다.
    // 그 cwd 를 감시 루트로 쓰면 하위 디렉터리에 서 있을 때 **바깥 변경을 통째로 놓친다** — 실측:
    // 하위 변경은 읽기 10 개를 부르는데 저장소 루트의 변경은 **0** 이었다. `.git/index` 도 그 바깥이라,
    // 다른 터미널에서 스테이지한 것이 영영 안 보인다.
    //
    // 루트는 읽기 결과의 `repo_root`(`rev-parse --show-toplevel`)가 이미 들고 있다. **아직 없으면
    // 안 띄운다** — 첫 읽기가 끝나면 다음 tick 이 띄운다(추측한 루트를 감시하느니 한 tick 늦는 편이 낫다).
    // 탐색기(RF5a)의 루트는 `remote_explorer.root` 이고, 같은 규율으로 비면 안 띄운다.
    //
    // ⚠️ **그냥 나가지 않는다**(적대적 검증 2026-09-04 3 회차). 이 이른 반환은 위와 달리 자식을
    // 든 채로 나갈 수 있는 자리다 — 루트만 비우고 호스트는 그대로인 전이가 생기면(로컬 결과가 도착한
    // 뒤 `rememberGitRepoDest` 가 아직 안 돈 tick 이 그렇다) 감시자가 «옛 저장소» 를 계속 보고, 아무도
    // 드레인하지 않아 파이프가 차면 저쪽에서 write 에 걸려 선다. 지속 재현은 못 만들었지만 그 창을
    // 열어 둘 이유가 없다 — 놓는 값이 0 이다(안 띄운 상태면 `pause` 는 아무 일도 안 한다).
    //
    // ⚠️ **없음의 뜻이 둘이다.** 「이 뷰는 원격을 안 본다」(로컬 목록·탐색기 비활성)는 `stop` 이고,
    // 「원격인데 루트를 아직 모른다」는 `pause` 다. 지금은 둘을 가르지 않고 **`pause` 로 접는다** —
    // `stop` 이 지우는 것은 설치 답과 `.gave_up` 인데, 그 둘은 **호스트의 성질**이라 화면이 바뀌었다고
    // 버릴 값이 아니다(호스트가 바뀌는 전이는 `rememberGitRepoDest` 가 이미 `stop` 으로 잡는다).
    const target = remoteWatchTarget(self) orelse {
        self.remote_watch.pause();
        return;
    };
    const dest = target.dest;
    const repo = target.root;
    const now = std.Io.Clock.awake.now(self.io).nanoseconds;

    // ⚠️ **같은 호스트에서 저장소만 바뀌는 전환**(적대적 검증 2026-09-04 6 회차). `git_repo_dest` 가
    // 그대로라 `rememberGitRepoDest` 는 조기 반환한다 — 그 자리가 못 보는 축이 여기 하나 있다.
    // 그냥 두면 채널이 **옛 저장소**를 계속 보고, 새 저장소의 변경은 영영 안 오며 옛 저장소의 변경이
    // 엉뚱한 새로고침을 건다.
    //
    // **판단째로 놓는다.** `.gave_up` 은 호스트만의 성질이 아니다 — `exit_watch_limit`(디렉터리가
    // 너무 많다)은 **저장소마다** 다르다. 큰 저장소에서 포기했다고 옆의 작은 저장소까지 포기할
    // 이유가 없다. `.backoff` 도 같은 이유로 새 저장소에 물려줄 값이 아니다.
    //
    // **switch 보다 «먼저» 본다.** 뒤에 두면 `.gave_up` 이 곧장 return 해 전환을 영영 못 본다.
    //
    // ⚠️ **`started` 가 아니라 「기억이 있는가」로 묻는다**(8 회차). `.gave_up`·`.backoff` 채널은 둘 다
    // `started == false` 라, `started` 로 물으면 **포기한 뒤의 전환을 영영 못 본다** — A 에서 포기하고
    // B 로 옮기면 B 가 영원히 감시되지 않는다. 「못 띄우는 루트는 아예 안 띄운다」(아래 `canTrack`)가
    // `started ⇒ 기억 있음` 을 보장하므로, 이 조건이 그것을 포함하면서 더 넓다.
    if (self.remote_watch.root_len != 0 and !std.mem.eql(u8, self.remote_watch.watchedRoot(), repo)) {
        // ⚠️ **`stop` 이 아니라 `switchRoot` 다**(13 회차). 호스트는 그대로이므로 **설치 답은 지킨다** —
        // `stop` 을 쓰면 저장소를 옮길 때마다 `uname` + `check` 두 왕복을 남의 서버에 다시 문다.
        self.remote_watch.switchRoot();
    }

    switch (self.remote_watch.phase) {
        // **다시 안 띄운다**(RW5). 감시자가 「이 원격에서는 못 한다」고 말했다 — 대상이 바뀌면
        // `rememberGitRepoDest` 가 채널을 통째로 놓으므로 이 상태도 그때 풀린다.
        .gave_up => return,
        .backoff => {
            if (now < self.remote_watch.retry_at_ns) return;
            self.remote_watch.phase = .idle; // 때가 됐다 — 아래에서 다시 띄운다
        },
        .idle, .watching => {},
    }

    if (!self.remote_watch.started) {
        // ⚠️ **띄우기 전에 «심겨 있는지» 본다**(RW2c). 예전에는 곧장 `exec` 했고, 그래서 감시자는
        // **사람이 손으로 넣은 원격에서만** 돌았다 — 번들에 네 변종을 싣고(RW2b) 설치 계약을 만들어
        // 두고도(RW2a) 아무도 실행하지 않았다. 없는 파일을 `exec` 하면 `127` 이 오고 RW5 가 그것을
        // 「일시적」으로 읽어 5 초마다 다시 시도하므로, 증상은 「그냥 안 된다」였다.
        self.drainWatchInstall();
        switch (self.remote_watch.install) {
            .ready => {}, // 있다 — 아래에서 띄운다
            .running => return, // 스레드가 확인·심기 중이다. **또 시작하지 않는다.**
            .unknown => {
                var ctl_buf0: [std.fs.max_path_bytes]u8 = undefined;
                const ctl0 = remoteControlSocketFor(self, dest, &ctl_buf0) orelse {
                    self.remote_watch.phase = .backoff;
                    self.remote_watch.retry_at_ns = now + remote_watch_mod.retry_ns;
                    return;
                };
                self.beginWatchInstall(ctl0, dest);
                return; // 이번 tick 은 여기까지 — 답은 다음 tick 이 가져간다
            },
            .failed => {
                // 못 심었다. **곧장 다시 시도하지 않는다** — 백오프가 그 간격을 진다.
                // 일시적 실패는 계속 재시도한다(RW5 가 감시자에서 세운 것과 같은 규율).
                self.remote_watch.phase = .backoff;
                self.remote_watch.retry_at_ns = now + remote_watch_mod.retry_ns;
                self.remote_watch.install = .unknown; // 다음 차례에 다시 물어본다
                return;
            },
            // ⚠️ **영영 못 심는 원격은 포기한다**(적대적 검증 2026-09-05 6 회차). 모르는 `uname` 이나
            // 번들에 없는 변종은 다시 물어도 답이 같은데, 그때마다 `uname` 왕복 + 번들 읽기 + 스레드가
            // 든다 — RW5 가 감시자에서 없앤 폭주를 설치 쪽에서 되풀이하는 것이다.
            .unsupported => {
                self.remote_watch.phase = .gave_up;
                std.log.scoped(.scm).warn(
                    "cannot install the remote watcher for this host — auto refresh off dest={s}",
                    .{dest},
                );
                self.showNoticeKey(watchGaveUpNoticeKey(target.owner, remote_watch_mod.exit_unsupported)); // RW6 — 조용히 내리지 않는다
                return;
            },
        }
        // ⚠️ **추적할 수 없는 루트는 아예 안 띄운다**(적대적 검증 2026-09-04 7 회차). 띄워 놓고 무엇을
        // 보는지 모르면 위 전환 판정이 영영 안 걸려 옛 감시자가 조용히 남는다. 여기서 걸러야 `started`
        // 가 곧 「기억이 있다」가 된다 — 그래서 그 판정이 `started` 하나만 봐도 된다.
        if (!remote_watch_mod.canTrack(repo)) {
            self.remote_watch.pause();
            return;
        }
        // control socket 이 없으면 띄울 수 없다 — 있는 판정을 다시 만들지 않고 그 함수를 쓴다.
        var ctl_buf: [std.fs.max_path_bytes]u8 = undefined;
        const ctl = remoteControlSocketFor(self, dest, &ctl_buf) orelse {
            self.remote_watch.phase = .backoff;
            self.remote_watch.retry_at_ns = now + remote_watch_mod.retry_ns;
            return;
        };
        const stream = ssh_upload.spawnRemoteWatch(self.allocator, ctl, dest, repo) catch {
            self.remote_watch.phase = .backoff;
            self.remote_watch.retry_at_ns = now + remote_watch_mod.retry_ns;
            return;
        };
        self.remote_watch.stream = stream;
        self.remote_watch.started = true;
        self.remote_watch.phase = .watching;
        self.remote_watch.rememberRoot(repo); // 무엇을 보고 있는지 적어 둔다 — 위 전환 판정의 단일 출처
        return; // 이번 tick 은 여기까지 — 방금 띄운 것에서 읽을 것은 없다
    }

    // 드레인. **논블로킹이라 UI 를 안 멈춘다**(에이전트 채널과 같은 규율).
    var buf: [512]u8 = undefined;
    var eof = false;
    while (true) {
        const n = std.c.read(self.remote_watch.stream.out_fd, &buf, buf.len);
        if (n > 0) {
            self.remote_watch.pending.appendSlice(self.allocator, buf[0..@intCast(n)]) catch break;
            continue;
        }
        if (n == 0) eof = true;
        break;
    }

    const changes = remote_watch_mod.takeChanges(&self.remote_watch.pending, self.allocator);
    if (changes > 0) {
        self.remote_watch.changes +|= changes;
        // **여기가 이 트랙의 전부다** — 트리거만 걸고 나머지는 기존 경로가 한다. 누가 받느냐만
        // 뷰가 정한다(RF5a — 트리거 계약 자체는 그대로다).
        switch (target.owner) {
            .source_control => refreshGitStatus(self),
            // 경로가 안 실리므로 **거친 무효화**다 — 펼쳐 둔 디렉터리 전부를 다시 읽는다. 재예약은
            // 자기 제한적이다(큐가 중복 제거 · 원격 슬롯 2 · 접힌 것은 안 넣는다).
            .explorer => file_panel_ops.invalidateRemoteExplorerExpanded(self),
        }
    }

    // **EOF 는 채널이 죽었다는 뜻이다.** 감시자는 스스로 안 끝난다(무한 루프) — 끝났다면 원격에서
    // 죽었거나 소켓이 끊긴 것이다.
    //
    // ⚠️ **왜 죽었는지 보고 정한다**(RW5). 「한도를 넘었다」·「못 돈다」는 다시 띄워도 결과가 같다 —
    // 그런데도 재시도하면 사용자가 도크를 열어 둔 내내 **5 초마다 ssh 자식**이 뜬다(실측: 30 초에 7 번).
    // 그때는 포기하고 RW3 이전 동작(포커스·새로고침)으로 돌아간다.
    if (eof) {
        const why = self.remote_watch.stopReporting();
        if (remote_watch_mod.isPermanent(why)) {
            self.remote_watch.phase = .gave_up;
            // 문구는 **영어다** — 이 파일의 i18n 원장은 0 이고(번역 대상 레이어), 이것은 UI 가 아니라
            // 진단 로그다. 원장을 올려 예외를 만드느니 로그를 영어로 두는 편이 그 게이트를 안 흐린다.
            //
            // ⚠️ **호스트를 탓하기 전에 루트인지 본다**(2026-09-22 실측). 저장소가 아닌 폴더를 탐색기로
            // 열면 git 이 `128` 로 끊기는데, 옛 판은 그것을 `unsupported` 로 내보내 이 줄이
            // 「이 **호스트**가 감시를 못 한다」고 말했다. 원격은 macOS 25.5.0 · git 2.50.1 로 멀쩡했고
            // 같은 호스트의 저장소 폴더에서는 `exit=0` 이었다 — 사용자가 엉뚱한 곳을 고치러 간다.
            //
            // **경로도 싣는다.** 옛 줄은 `dest` 만 남겨, 어느 폴더가 문제인지 로그로는 알 수 없었다
            // (그 부재 때문에 이 결함을 로그로 못 짚고 원격에서 손으로 재현해야 했다).
            if (remote_watch_mod.isRootScoped(why)) {
                std.log.scoped(.scm).warn(
                    "remote watch off for this folder — not a git repository or git refused it (exit={d}) dest={s} root={s}",
                    .{ why, dest, target.root },
                );
            } else std.log.scoped(.scm).warn(
                "remote watcher cannot run on this host (exit={d}) — auto refresh off, falling back to manual refresh dest={s} root={s}",
                .{ why, dest, target.root },
            );
            // **조용히 내리지 않는다**(RW6). 로그는 사용자가 안 본다 — 화면에는 「어느 순간부터 도크가
            // 안 바뀐다」로만 보이고, 그러면 감시가 꺼진 것이 아니라 저장소가 안 바뀐 것으로 읽는다.
            // 에이전트 채널이 같은 자리에서 이미 그렇게 한다(`agent_remote_channel_gave_up`).
            //
            // ⚠️ **여기 한 번뿐이다.** `.gave_up` 은 위 switch 가 곧장 return 하는 흡수 상태라 이 줄에
            // 두 번 닿을 수 없고, 대상이 바뀌어 `rememberGitRepoDest` 가 채널을 놓아야 풀린다.
            self.showNoticeKey(watchGaveUpNoticeKey(target.owner, why));
        } else {
            self.remote_watch.phase = .backoff;
            self.remote_watch.retry_at_ns = now + remote_watch_mod.retry_ns;
        }
    }
}

pub fn rememberGitRepoDest(self: *AppSession, dest: ?[]const u8) void {
    const want = dest orelse {
        const had = self.git_repo_dest;
        if (had) |old| self.allocator.free(old);
        self.git_repo_dest = null;
        // **양방향이다**(적대적 검증 4회차 — 판정자가 잡았다). 로컬 → 원격만 치우고 반대를 빼먹으면,
        // 원격에서 낸 「원격 세션이라 아직 목록만 읽습니다」가 **로컬 목록 위에** 그대로 남는다.
        if (had != null) {
            rememberRemoteRepoRoot(self, null, ""); // 루트·홈도 저쪽 기계의 것이다(WT7b — 아래 갈래와 같은 이유)
            scm_dock_ops.clearScmWriteError(self);
            forgetReadFailure(self);
            // **머리 줄 요약도 버린다**(적대적 검증 2026-09-02 3 회차). 그 값들은 **옛 기계**의 것이고,
            // 낡음 표시로는 부족하다 — `repoStatusTextFor` 가 `stale` 을 안 봐서 **파일 줄이 살아 있고**,
            // 그 줄을 누르면 저쪽에서 읽은 경로가 지금 기계로 날아간다(RS5 부터 실제로 원격까지 간다).
            scm_dock_ops.forgetRepoStatus(self);
            // **감시 채널도 끊는다**(RW3). 그 채널은 «저 기계의 그 저장소» 를 보고 있었다 — 남겨 두면
            // 로컬로 돌아온 화면에 저쪽 변화가 트리거로 들어온다.
            self.remote_watch.stop();
        }
        return;
    };
    if (self.git_repo_dest) |current| {
        if (std.mem.eql(u8, current, want)) return;
        self.allocator.free(current);
    }
    // **호스트가 바뀌면 직전 동작 결과 줄을 버린다**(적대적 검증 2회차). `rememberGitRepo` 가 같은 일을
    // 하지만 그쪽은 **경로**로만 판정해서, 로컬 `/srv/app` → 원격 `/srv/app` 처럼 경로가 같고 호스트만
    // 바뀌는 전환을 못 본다 — 그때 「원격 세션이라 아직 목록만 읽습니다」가 로컬 목록 위에 그대로 남는다.
    scm_dock_ops.clearScmWriteError(self);
    forgetReadFailure(self);
    scm_dock_ops.forgetRepoStatus(self); // 같은 이유 — 위 분기의 주석을 본다
    self.remote_watch.stop(); // 감시 채널도(RW3) — 새 호스트의 루트가 오면 다음 tick 이 다시 띄운다
    // **루트·홈도 놓는다**(계획 workspace-trust WT7b) — 옛 호스트의 것이다. 남기면 새 호스트의 목록이 오기 전까지 신뢰 판정이 옛
    // 호스트의 루트를 새 목적지의 키로 쓰고, 감시자는 새 호스트에서 옛 호스트의 경로를 본다.
    rememberRemoteRepoRoot(self, null, "");
    self.git_repo_dest = self.allocator.dupe(u8, want) catch null;
}

/// 이 비교가 **어느 호스트의 것인지** 열 때 박는다(RS3). `diff_repo` 와 같은 규율이다 — 나중에 세션
/// 상태를 다시 읽으면, diff 를 열어 둔 채 다른 pane 으로 옮겼을 때 그 비교가 **다른 호스트의 것**으로
/// 해석된다. 경로만 보면 원격 `/srv/app` 과 로컬 `/srv/app` 이 같은 값이라 그 오해는 조용히 일어난다.
///
/// **루트가 없으면 목적지도 안 박는다.** 둘은 한 쌍이고, 목적지만 있으면 작업트리 쪽을 못 읽는 채로
/// 「원격 diff」라고 주장하게 된다 — 그 상태는 화면에서 실패와 구별되지 않는다.
fn stampDiffRemote(self: *AppSession, entry: *dock_panel.Entry, repo: []const u8) void {
    const dest = self.git_repo_dest orelse return;
    const root = self.git_repo_remote_root orelse return;
    // ⚠️ **그 비교가 선 저장소가 활성 원격 저장소일 때만 박는다**(적대적 검증 8회차).
    //
    // 목록은 저장소를 여럿 싣고(§3.5.1c), **비활성 저장소 행**도 파일 줄을 낸다 — 그 행을 열면
    // `repo_override` 로 다른 경로가 온다. 활성 목적지를 무조건 박으면 **로컬 저장소 행에 원격 표식**이
    // 붙고, 그 비교는 원격에서 `<원격 루트>/<rel>` 을 읽으려 든다: 없으면 실패하고, 원격에 우연히 같은
    // 경로가 있으면 **남의 파일**을 그 자리에 보여 준다.
    const current = self.git_repo orelse return;
    if (!std.mem.eql(u8, current, repo)) return;
    const owned_dest = self.allocator.dupe(u8, dest) catch return;
    const owned_root = self.allocator.dupe(u8, root) catch {
        self.allocator.free(owned_dest);
        return;
    };
    entry.diff_remote_dest = owned_dest;
    entry.diff_remote_root = owned_root;
}

/// **이 저장소에 쓰기를 걸 때 어디로 보내는가**(RS4a). 셋으로 답한다:
///
/// - `.local` — 로컬 git 으로 그대로 간다.
/// - `.remote` — 그 목적지·소켓으로 보낸다.
/// - `.unavailable` — **보내지 않는다.** 원격 저장소인데 control socket 이 없다. 로컬로 떨어뜨리면
///   원격 경로를 로컬 git 에 넘기는데, 로컬에 우연히 같은 경로가 있으면 **남의 파일을 바꾼다.**
///   읽기(RS3 6회차)에서는 남의 파일을 *보여* 줬고, 쓰기는 *바꾼다* — 더 나쁘다.
///
/// ⚠️ **활성 목적지를 무조건 쓰지 않는다**(RS3 8회차와 같은 함정). 목록은 저장소를 여럿 싣고
/// **비활성 저장소 행**도 동작 버튼을 낸다 — 그 행은 `repo_override` 로 다른 경로를 준다. 활성 목적지를
/// 무조건 붙이면 **로컬 저장소 행의 스테이지가 원격으로** 날아간다. 그래서 `repo` 가 **활성 저장소와
/// 같을 때만** 원격이다.
pub const WriteTarget = union(enum) {
    local,
    remote: struct { dest: []const u8, control_path: []const u8 },
    unavailable,
};

/// 두 행이 **같은 저장소 가족**(저장소 + 그 워크트리들)인가. 판정은 `git worktree list` 가 준 **주
/// 워크트리 경로**(`Entry.origin`)다 — 우리가 선 자리로 판정하면 워크트리에 선 터미널에서 신원이
/// 뒤집힌다(`scm_repos.Entry.origin` 이 그 이유로 존재한다).
///
/// 목록에 없는 경로는 **가족이 아니다**(false) — 모르는 것을 「같다」로 답하면 그쪽이 위험한 쪽이다.
///
/// ⚠️ **`repoEntries` 를 부르지 않는다 — 소유 목록(`scm_repo_list`)을 직접 읽는다**(적대적 검증
/// 2026-09-02 2 회차). 이 함수의 호출자는 대부분 **이미 그 목록을 빌린 상태**다: `pumpRepoStatus` 는
/// `repoEntries` 가 준 슬라이스를 **순회하는 중**이고, `submitWrite` 는 `repoPathAt` 이 빌려 준 경로를
/// 들고 있다. 여기서 다시 부르면 `repoEntries` 가 **공유 스크래치(`scm_repo_entry_view`)를 덮어쓰고**,
/// 그 안의 `refreshRepoList` 가 재보행하는 순간 바깥이 들고 있던 `path` 가 **해제된 메모리**가 된다.
///
/// 지금 안 터지는 것은 500 ms 폴 간격 덕에 안쪽 보행이 조기 반환하기 때문이다 — **타이머에 기대는
/// 안전**이라 폴 간격이 바뀌거나 반복문 안에서 목록이 무효화되는 날 깨진다. 소유 목록을 직접 읽으면
/// 그 의존이 통째로 사라진다(값도 같다: 뷰는 이 목록의 사본이다).
///
/// **대신 목록이 아직 안 걷혔으면 답이 없다**(false → 호출자는 `.local`). 그 상태에서는 누를 행 자체가
/// 없으므로 이 경로에 닿지 않는다 — 호출자가 언제나 `repoEntries` 를 먼저 지난다.
pub fn sameRepoFamily(self: *AppSession, a: []const u8, b: []const u8) bool {
    var origin_a: ?[]const u8 = null;
    var origin_b: ?[]const u8 = null;
    for (self.scm_repo_list.items) |entry| {
        if (std.mem.eql(u8, entry.path, a)) origin_a = entry.origin;
        if (std.mem.eql(u8, entry.path, b)) origin_b = entry.origin;
    }
    const oa = origin_a orelse return false;
    const ob = origin_b orelse return false;
    return std.mem.eql(u8, oa, ob);
}

pub fn writeTargetFor(self: *AppSession, repo: []const u8, ctl_buf: []u8) WriteTarget {
    const dest = self.git_repo_dest orelse return .local;
    const current = self.git_repo orelse return .local;
    // ⚠️ **원격 저장소의 «다른 워크트리» 행을 로컬로 떨어뜨리지 않는다**(적대적 검증 2026-09-02 —
    // 제품에서 재현했다).
    //
    // 예전에는 「활성이 아니면 로컬 행」이라 보고 곧장 `.local` 을 냈다. **그 전제는 워크트리에서
    // 거짓이다**: 활성 pane 이 원격이면 목록에는 그 원격 저장소의 워크트리들이 함께 실리고(원격
    // `git worktree list` 가 준 **저쪽 기계의 경로**다), 그 행은 활성 저장소와 경로가 다르다.
    //
    // 실측: 원격 저장소에 워크트리를 만들고 그 행에서 전체 스테이지를 걸었더니 파일이 `?? → A` 로
    // 바뀌었는데, 원격 PATH 에 세운 목격자 래퍼에는 **한 줄도 안 남았다** — 로컬 git 이 썼다.
    //
    // 판정은 **주 워크트리 경로(`origin`)** 가 진다. 워크트리는 그 값을 저장소와 공유하므로, 경로가
    // 달라도 「같은 저장소 가족」임이 그 한 값으로 드러난다. 진짜 로컬 저장소 행은 `origin` 이 다르니
    // 그대로 `.local` 이다 — RS4a 4 회차가 못 박은 그 동작을 안 건드린다.
    //
    // **같은 가족이면 그 기계로 보낸다**(RS5). 워크트리는 저장소와 같은 호스트·같은 control socket 을
    // 쓴다 — 목적지가 하나이므로 활성 저장소의 것을 그대로 태운다. 그 전 단계에서는 여기서 끊었는데
    // (「보내지 않고 이유를 말한다」), 읽기·쓰기 워커가 원격 인자를 받게 되면서 끊을 이유가 없어졌다.
    if (!std.mem.eql(u8, current, repo) and !sameRepoFamily(self, repo, current)) return .local;
    const ctl = remoteControlSocketFor(self, dest, ctl_buf) orelse return .unavailable;
    return .{ .remote = .{ .dest = dest, .control_path = ctl } };
}

/// 그 목적지의 **control socket 경로**(있을 때만). `remoteScmTarget` 이 활성 Term 에서 대상을 고르는
/// 자리라면, 이쪽은 **이미 정해진 목적지**의 소켓을 되찾는 자리다 — diff 는 열 때 박아 둔 호스트를 쓰므로
/// 활성 Term 을 다시 묻지 않는다(그 사이 pane 이 바뀌었을 수 있다).
///
/// 소켓이 없으면 null — 없는 채로 ssh 를 부르면 새 연결을 열며 비밀번호를 물어 그 읽기가 안 끝난다.
pub fn remoteControlSocketFor(self: *AppSession, dest: []const u8, buf: []u8) ?[]const u8 {
    if (builtin.os.tag != .macos) return null;
    if (dest.len == 0) return null;
    const home_z = std.c.getenv("HOME") orelse return null;
    const home = std.mem.span(home_z);
    if (home.len == 0) return null;
    const ctl = maru.cli.ssh.controlSocketPath(self.allocator, home, dest) catch return null;
    defer self.allocator.free(ctl);
    if (ctl.len > buf.len) return null;
    _ = std.Io.Dir.cwd().statFile(self.io, ctl, .{ .follow_symlinks = false }) catch return null;
    @memcpy(buf[0..ctl.len], ctl);
    return buf[0..ctl.len];
}

/// 원격 저장소 루트를 기억한다(null = 없음/로컬). `git_repo_dest` 와 **같은 규율**이다 — 짝이 어긋나면
/// 원격 목록을 보면서 옛 루트로 파일을 열게 된다.
///
/// 같은 왕복의 **홈**(빈 값 = 모름)과, 그 루트가 **어느 cwd 의 답인지**(`git_repo` 의 사본)도 함께 든다(계획 workspace-trust WT7b —
/// 신뢰 판정은 `remoteTrustTarget` 이 이 셋을 지금 cwd 와 대 본다). 루트가 없으면 셋 다 놓는다.
pub fn rememberRemoteRepoRoot(self: *AppSession, root: ?[]const u8, home: []const u8) void {
    replaceOwned(self, &self.git_repo_remote_home, if (root != null and home.len > 0) home else null);
    replaceOwned(self, &self.git_repo_remote_root_cwd, if (root != null) self.git_repo else null);
    replaceOwned(self, &self.git_repo_remote_root, root);
}

/// 소유 문자열 칸을 바꾼다 — 같은 값이면 그대로, 사본을 못 만들면 비운다(모름 — 닫힌 쪽).
fn replaceOwned(self: *AppSession, slot: *?[]u8, want: ?[]const u8) void {
    if (slot.*) |current| {
        if (want != null and std.mem.eql(u8, current, want.?)) return;
        self.allocator.free(current);
        slot.* = null;
    }
    slot.* = if (want) |w| self.allocator.dupe(u8, w) catch null else null;
}

/// 원격 저장소의 신뢰 대상(계획 workspace-trust WT7b) — 목적지·원격 실제 루트·원격 홈. 셋 다 **지금 cwd(`repo`)의 목록 읽기가 준 값일
/// 때만** 답한다: cwd 를 옮긴 뒤 새 목록이 오기 전·루트나 홈을 못 읽은 동안은 null(모름 — 신뢰 전으로 읽고 묻지 않는다). 같은 저장소의
/// 다른 워크트리 행도 null 이다(그 행의 루트는 묻지 않았다).
pub const RemoteTrustTarget = struct { dest: []const u8, root: []const u8, home: []const u8 };

pub fn remoteTrustTarget(self: *const AppSession, repo: []const u8) ?RemoteTrustTarget {
    const dest = self.git_repo_dest orelse return null;
    const root = self.git_repo_remote_root orelse return null;
    const home = self.git_repo_remote_home orelse return null;
    const cwd = self.git_repo_remote_root_cwd orelse return null;
    if (!std.mem.eql(u8, cwd, repo)) return null;
    return .{ .dest = dest, .root = root, .home = home };
}

/// 지금 목록이 **원격의 것인가**. 로컬 경로로 해석하면 안 되는 자리(파일 열기·감시·쓰기·턴 스냅샷)가
/// 전부 이 하나를 묻는다.
pub fn scmTargetIsRemote(self: *const AppSession) bool {
    return self.git_repo_dest != null;
}

/// 목록을 읽은 저장소를 기억한다. 같은 값이면 다시 할당하지 않는다.
pub fn rememberGitRepo(self: *AppSession, repo: []const u8) void {
    if (self.git_repo) |current| {
        if (std.mem.eql(u8, current, repo)) return;
        // **초안을 옮겨 담는 유일한 자리**다 — 여기가 옛 저장소와 새 저장소를 동시에 아는 곳이다.
        scm_dock_ops.switchCommitDraft(self, current, repo);
        // 방금 누른 동작의 결과 줄은 **그 저장소의 것**이다(P6). 남겨 두면 다른 저장소의 목록 위에
        // `원격에서 가져왔습니다`가 그대로 떠서, 하지도 않은 일을 한 것처럼 말한다.
        scm_dock_ops.clearScmWriteError(self);
        self.allocator.free(current);
        self.git_repo = null;
    } else {
        scm_dock_ops.switchCommitDraft(self, null, repo);
    }
    self.git_repo = self.allocator.dupe(u8, repo) catch null;
}

/// 감시할 **실제 git 디렉터리**. 보통은 `<repo>/.git`이지만, 링크된 워크트리에서는 그것이 디렉터리가
/// 아니라 `gitdir: <경로>` 한 줄이 든 **파일**이고 index·HEAD는 그 경로 아래에 산다.
///
/// **그래서 `.git`만 감시하면 워크트리에서는 아무 일도 안 일어난다** — `git add`가 그 파일을 건드리지
/// 않기 때문이다(실측 2026-08-16: stage 전후 mtime 불변, 바뀐 것은
/// `<주 저장소>/.git/worktrees/<이름>/index`였다). 목록이 터미널에서 친 git 명령에 반응하지 않는다.
///
/// 읽기에 실패하거나 형식이 아니면 `<repo>/.git`으로 되돌린다 — 일반 저장소가 그 답이고, 워크트리에서
/// 실패하면 예전과 같은(갱신 없는) 상태일 뿐 **틀린 디렉터리를 감시하지는 않는다**.
/// 그 저장소에서 **실제로 감시할 경로**. 링크된 워크트리는 `<repo>/.git` 이 디렉터리가 아니라
/// 실제 gitdir(`<메인>/.git/worktrees/<이름>`)를 가리키는 **파일**이라, HEAD·index 가 사는 자리는
/// 거기다. 판정자도 이 함수를 단일 출처로 쓴다 — 기대값을 손으로 조립하면 **워크트리에서만**
/// 어긋나서, 그 체크아웃에서 일하는 사람에게 매번 가짜 빨강을 만든다(실측 2026-09-13).
pub fn gitWatchTarget(self: *AppSession, repo: []const u8, buf: []u8) []const u8 {
    var dot_git_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dot_git = std.fmt.bufPrint(&dot_git_buf, "{s}/.git", .{repo}) catch return repo;
    // 디렉터리면 읽기가 실패한다 — 그게 일반 저장소이고, 폴백이 곧 정답이다.
    const data = std.Io.Dir.cwd().readFileAlloc(self.io, dot_git, self.allocator, .limited(4096)) catch
        return copyInto(dot_git, buf);
    defer self.allocator.free(data);
    return maru.session.repo_path.gitDirFromDotGitFile(data, repo, buf) orelse copyInto(dot_git, buf);
}

fn copyInto(source: []const u8, buf: []u8) []const u8 {
    if (source.len > buf.len) return source;
    @memcpy(buf[0..source.len], source);
    return buf[0..source.len];
}

/// 그 저장소의 git 디렉터리를 감시 목록에 올린다. 같은 경로면 아무것도 하지 않는다(중복 요청 금지).
pub fn ensureGitWatch(self: *AppSession, repo: []const u8) void {
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = gitWatchTarget(self, repo, &target_buf);
    if (self.git_watch_path) |current| {
        if (std.mem.eql(u8, current, target)) return;
        self.allocator.free(current);
        self.git_watch_path = null;
    }
    const path = self.allocator.dupe(u8, target) catch return;
    const request = self.allocator.dupe(u8, path) catch {
        self.allocator.free(path);
        return;
    };
    if (self.git_watch_request) |old| self.allocator.free(old);
    self.git_watch_request = request;
    self.git_watch_path = path;
}

/// 그 경로가 저장소 내부(`.git`) 변경인가 — 목록을 다시 읽어야 하는 신호다.
pub fn isGitInternalPath(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, "/.git")) return true;
    return std.mem.indexOf(u8, path, "/.git/") != null;
}

/// **활성 터미널이 다른 저장소로 옮겨 갔으면 목록을 다시 읽는다**(docs/editor-surface-dock.md §3.5).
///
/// 이게 없으면 `refreshGitStatus`를 부르는 트리거가 도크 뷰 전환·`.git` 감시·턴 스냅샷뿐이라, 탭을 옮기거나
/// `cd`로 다른 저장소에 들어가도 목록이 옛 저장소에 멈춰 있고 감시자도 옛 `.git`을 계속 본다.
///
/// 정책은 파일 탐색기의 `followActiveTerminalCwd`(file_panel.zig)와 **같은 넷**을 쓴다 — 축이 하나여야 두 뷰가
/// 같은 저장소를 본다: ⑴ 뷰가 보일 때만 ⑵ 활성 pane·활성 Term만 ⑶ **모르면 직전 값 유지** ⑷ 바뀔 때만.
///
/// ⑶이 특히 중요하다: diff를 열면 활성 Term이 웹 Term이 되어 cwd가 없어지는데, 그걸 "저장소 없음"으로 읽으면
/// 목록이 사라지거나 탐색기 root로 튄다. `gitRepoTarget`이 그 경우 `.unknown`(또는 2순위)을 주므로 no-op이 된다.
///
/// **⑶의 "모르면"은 "저장소가 아니면"과 다르다.** 터미널이 저장소 아닌 폴더에 서 있다고 답한 것은 확정된 사실
/// (`.none`)이고, 그때는 유지가 아니라 **버리는** 것이 §3.5의 규정이다 — 유지하면 탐색기는 새 폴더를, 목록은 옛
/// 저장소를 보여 준다. 둘을 같은 null로 받던 동안 이 함수는 구별할 수 없어 둘 다 유지했다(사용자 보고 2026-08-12).
pub fn followActiveTerminalRepo(self: *AppSession) void {
    if (self.dock.view != .source_control or !dock_ops.dockVisible(self)) return;
    // ① **활성 Term 이 원격이면 그쪽이 대상이다**(RS2). 여기서 로컬 순위로 내려가면 원격 pane 을 보는
    // 동안 화면에 로컬 저장소가 남는다 — 그 상태에서 누른 스테이지가 보고 있지도 않은 파일을 바꾼다.
    var dest_buf: [max_remote_dest_bytes]u8 = undefined;
    var ctl_buf: [std.fs.max_path_bytes]u8 = undefined;
    var remote_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (remoteScmTarget(self, &dest_buf, &ctl_buf, &remote_cwd_buf)) |r| {
        const same_host = if (self.git_repo_dest) |d| std.mem.eql(u8, d, r.dest) else false;
        const same_path = if (self.git_repo) |p| std.mem.eql(u8, p, r.cwd) else false;
        if (same_host and same_path) return; // 바뀔 때만
        clearScmResult(self);
        submitGitRead(self, r.cwd, .{ .dest = r.dest, .control_path = r.ctl });
        return;
    }
    // ② **원격을 보다 로컬로 돌아왔다.** 목록도 기억도 함께 놓는다 — `git_repo` 에 남은 **원격 경로**를
    // 그대로 두면 아래 2 순위가 그것을 로컬 경로로 walk-up 해, 로컬에 우연히 같은 경로가 있으면
    // **남의 저장소를 원격인 척** 보여 준다(§9.4 와 같은 함정).
    if (scmTargetIsRemote(self)) {
        clearScmResult(self);
        forgetGitRepo(self);
    }
    var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = switch (gitRepoTarget(self, &repo_buf)) {
        .repo => |found| found,
        .unknown => return, // 모르면 직전 판단을 유지한다(파일 Term·원격 세션)
        .none => {
            // 터미널이 저장소 아닌 폴더에 서 있다 — 결론은 "저장소 없음"이므로 옛 목록을 버려 뷰가 그 안내를
            // 내게 한다(안내는 `git_result == null`일 때만 그려진다). **읽기를 새로 걸지는 않는다** — 읽을
            // 저장소가 없다.
            //
            // "지금 보는 저장소"(`git_repo`)는 놓지 않는다. 그 값은 열려 있는 diff(`openDiffForScmRow`)와 턴
            // 스냅샷(`captureTurnSnapshot`)이 대상으로 쓰는 것이고, 여기서 지워야 하는 것은 화면의 목록이다.
            // 1순위가 답을 준 동안에는 2순위가 조회되지 않으므로 남겨 둬도 목록 판정에는 영향이 없다.
            if (scmResultCleared(self)) return; // **멱등**: 매 tick 도는 경로라 반복 무효화는 렌더를 계속 깨운다
            clearScmResult(self);
            return;
        },
    };
    if (self.git_repo) |current| if (std.mem.eql(u8, current, repo)) return; // 바뀔 때만

    // 저장소가 갈렸다. 옛 결과를 그대로 두면 새 저장소의 목록이 도착할 때까지 **남의 저장소 상태**가 화면에 남는다.
    clearScmResult(self);
    // 이미 해석한 저장소를 그대로 넘긴다 — `refreshGitStatus`를 부르면 같은 walk-up을 한 번 더 한다.
    // 기억·감시 이동도 저쪽이 (실행 파일 탐색보다 먼저) 하므로 여기서 중복하지 않는다.
    submitGitRead(self, repo, null);
}

/// 화면에 남은 목록·실패·선택·in-flight를 버린다. **저장소가 갈릴 때와 "저장소 없음"으로 판정될 때가 같은 정리를
/// 요구**하므로 한 자리에 둔다 — 복붙해 두면 한쪽만 고쳐져 다른 쪽에 남의 저장소 상태가 남는다.
fn clearScmResult(self: *AppSession) void {
    if (self.git_result) |*result| result.deinit(git_backend_mod.worker_allocator);
    self.git_result = null;
    scm_dock_ops.invalidateRepoList(self); // 저장소가 갈렸다 — 목록도 다시 걷는다
    self.git_failed = false; // 옛 저장소의 실패를 새 저장소에 물려주지 않는다
    self.git_failure = .generic; // 사유도 함께 — 남기면 다른 저장소 위에 옛 이유가 뜬다
    self.scm_scroll = .{}; // 다른 목록이므로 스크롤·선택은 의미가 없다(엉뚱한 행이 선택돼 보인다)
    self.scm_selected_row = null;
    // **옛 저장소로 날아간 요청을 포기한다.** 이게 없으면 두 가지가 동시에 깨진다: ⑴ `refreshGitStatus`가
    // in-flight를 보고 그냥 돌아가 새 저장소를 영영 안 읽고, ⑵ 뒤늦게 도착한 옛 응답이 `request_id ==
    // git_inflight`로 통과해 남의 저장소 목록으로 화면을 채운다. 0으로 두면 기존 "늦게 온 응답은 버린다"
    // 규칙이 그대로 그 응답을 걸러낸다.
    self.git_inflight = 0;
    // 목록이 바뀌면 **옛 화면을 겨냥한 늦은 클릭**을 거부해야 한다(component action 표의 세대 대조).
    bumpScmDockGeneration(self);
    self.metal_dirty = true;
}

/// 소스 컨트롤 도크의 스냅샷 세대를 올린다. 늦게 도착한 포인터가 옛 목록의 행 인덱스로 엉뚱한 파일을
/// 열지 못하게 하는 유일한 장치다. **그리는 쪽에서 올리면 안 된다** — 그 프레임의 클릭이 전부 거부된다.
///
/// **다시 그리기를 함께 세운다.** 세대를 올린 순간부터 그 화면의 클릭은 표가 새 세대로 **다시 발행될
/// 때까지** 거부되는데, 그 발행은 렌더가 도는 프레임에만 일어난다 — `metal_dirty`가 안 서면 표가 영영
/// 안 따라오고 클릭이 죽은 채로 남는다. 지금까지는 호출부 넷이 저마다 세우고 있었을 뿐이라 **하나만
/// 빠져도** 같은 버그가 조용히 돌아왔다. 그 짝을 호출 규약이 아니라 이 함수가 진다.
pub fn bumpScmDockGeneration(self: *AppSession) void {
    self.scm_dock_snapshot_generation +%= 1;
    if (self.scm_dock_snapshot_generation == 0) self.scm_dock_snapshot_generation = 1;
    self.metal_dirty = true;
}

/// 이미 비어 있나. `.none`이 매 tick 반복되므로 무효화가 한 번만 돌게 하는 가드다 — 없으면 `metal_dirty`가
/// 프레임마다 서서, 저장소 아닌 폴더에 서 있는 동안 렌더가 계속 깨어난다.
fn scmResultCleared(self: *const AppSession) bool {
    return self.git_result == null and self.git_inflight == 0 and !self.git_failed and self.scm_selected_row == null;
}

/// 완료된 git 결과를 받아 세션에 싣는다(큐에서 꺼내기만 — 결과 처리 자체엔 I/O가 없다).
///
/// **다만 syscall이 0은 아니다.** 앞의 `followActiveTerminalRepo`가 활성 터미널의 폴더를 확인하는데, OSC 7이 없는
/// 셸에서는 그게 커널 조회로 내려간다(≈0.5초 주기로 캐시 — `proc_cwd_poll_interval_ns`). 그리고 저장소가 바뀌었거나
/// 아직 결과가 없으면 `refreshGitStatus`가 git 프로세스를 띄운다. 둘 다 이 함수가 생기기 전부터 tick이 지던
/// 책임이지만("재요청은 tick이 소유한다"), 주기적 syscall이 새로 들어온 것은 사실이라 여기 적어 둔다.
pub fn drainGitStatus(self: *AppSession) void {
    // 활성 터미널이 다른 저장소로 옮겨 갔는지 먼저 본다 — 아래 "결과가 없으면 한 번 건다"보다 앞이어야
    // 옛 저장소로 요청을 걸어 두고 곧바로 버리는 낭비가 없다.
    followActiveTerminalRepo(self);
    // 복원으로 소스 컨트롤 뷰가 켜진 채 시작하면 `setDockView`를 거치지 않아 첫 읽기가 안 걸린다(실측).
    // 결과도 없고 in-flight도 없을 때만 한 번 건다 — 조건이 결과 도착으로 스스로 닫히므로 폴링이 아니다.
    // 접혀 있던 동안에는 아무것도 안 읽었다 — 무엇이 바뀌었는지 모르므로 펴지면 한 번 새로 읽는다.
    if (self.dock.view == .source_control) {
        const unread = self.git_result == null and !self.git_failed and !self.git_missing;
        if (!dock_ops.dockVisible(self)) {
            self.git_reread_on_show = true;
        } else if (self.git_inflight == 0 and (unread or self.git_reread_on_show)) refreshGitStatus(self);
    }
    // 아직 못 건 diff 요청을 여기서 다시 건다. 백엔드 슬롯이 차 있으면 submit이 false를 주므로(그 경우
    // request_id가 0으로 남는다) 다음 tick에 자연히 재시도된다 — 브리지가 아니라 tick이 이 책임을 진다.
    if (self.git_backend != null) {
        var it = file_panel_ops.fileEntries(self);
        while (it.next()) |entry| {
            if (entry.kind != .diff or entry.diff_ready or entry.diff_failed) continue;
            if (entry.diff_request_id == 0) self.requestDiffContent(entry);
        }
        // **병합 판도 같은 규율로 되살린다**(S3b-1). 슬롯이 차 있으면 `submitDiff` 가 false 를 주고
        // 번호가 0 으로 남는데, 그것을 다시 거는 자리가 없으면 그 Term 은 **영영 빈 채로** 남는다
        // (적대적 4회차에서 드러났다 — 비교 쪽에는 이 자리가 있었고 병합 쪽에만 없었다).
        for (self.tabs.items) |tab| {
            for (tab.panes.items) |pane| {
                for (pane.terms.items) |term| {
                    const state = term.rt.editor_merge orelse continue;
                    if (state.ready or state.failed or state.request_id != 0) continue;
                    // **`begin` 이 아니라 `request` 다.** `begin` 은 먼저 `clear` 로 경로를 놓고 그
                    // **놓은 경로에서** 다시 복사하므로 use-after-free 다 — 여기 상태가 이미 자기
                    // 쌍을 들고 있으니 다시 잡을 이유도 없다(적대적 10회차 E5 가 그 자리였다).
                    editor_merge_ops.request(self, term);
                }
            }
        }
    }
    drainIgnoreResults(self); // 탐색기 무시 표시 — 같은 tick 에서 걷어 rows 를 한 번만 다시 만든다
    pumpIgnoreQueries(self); // 줄에 선 디렉터리에 다음 배치를 보낸다(드레인 **뒤**라야 자리가 비어 있다)
    var backend = &(self.git_backend orelse return);
    // 턴 스냅샷 결과를 링에 넣는다. 같은 tree가 연달아 오면 링이 스스로 무시한다(빈 비교 방지 — §6.1).
    while (backend.takeBranchesResult()) |taken| {
        var res = taken;
        self.branch_menu_pending = false;
        defer res.deinit(git_backend_mod.worker_allocator); // backend가 준 버퍼는 backend allocator로만 해제한다
        if (!res.ok or res.text.len == 0) {
            self.showNoticeKey(.git_branch_list_failed); // 조용히 아무 일도 안 일어나는 것보다 낫다
            continue;
        }
        // **소유권을 인수하지 않고 복사한다.** `branch_menu_text`는 세션 소유 필드이고(테스트도 세션 allocator로
        // 채운다) `clearBranchMenuText`가 세션 allocator로 해제한다. backend 버퍼를 그대로 실으면 한 필드에 두
        // allocator의 메모리가 섞여, 어느 쪽으로 해제해도 한쪽이 heap을 깬다. 복사는 `--count=200`으로 유계다.
        const owned = self.allocator.dupe(u8, res.text) catch {
            self.showNoticeKey(.git_branch_list_failed);
            continue;
        };
        settings_ops.clearBranchMenuText(self);
        self.branch_menu_text = owned;
        self.branch_menu_len = git_command.collectBranches(self.branch_menu_text, &self.branch_menu_names);
        // **어느 클릭의 답인지는 요청이 기억해 뒀다**(§3.5) — 목록 자체는 용도를 모른다.
        switch (self.branch_menu_purpose) {
            .switch_branch => settings_ops.openBranchMenu(self),
            .pick_base => scm_dock_ops.openBaseMenu(self),
        }
    }
    turn_ring_persist.pump(self); // AT7: 되살린 링의 tree 확인(걸기·거두기)
    while (backend.takeSnapshotResult()) |taken| {
        var snapshot = taken;
        // **"언제·누가"는 여기서 붙인다**(P5). 링은 순서만 알지 시간을 모르고, 에이전트 종류는 그 turn을
        // 돌린 Term이 갖고 있다 — 스냅샷이 도착한 이 자리가 둘을 아는 유일한 지점이다.
        const captured_s: i64 = @intCast(@divFloor(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
        // **링은 세션이 소유한다**(AT0 — 계약 §6.1). 키는 그 Term 의 provider 세션 신원이고, 저장소는
        // `ringFor` 가 함께 받아 **그 세션이 옮겼는지**를 판정한다(옮겼으면 그 링만 비운다).
        //
        // 신원이 사라졌으면(그 사이 Term 이 죽었거나 관측 모드로 떨어졌다) 넣을 자리가 없으므로 버린다 —
        // 화면에도 그 세션 줄이 없으니 잃는 것이 없다.
        // **요청할 때 붙들어 둔 신원**을 쓴다 — 여기서 다시 조회하면 `/clear` 로 세션이 갈린 경우 옛
        // 턴이 새 세션에 붙는다(적대적 검증 1회차).
        const identity = self.turn_snapshot_session orelse "";
        if (identity.len > 0) {
            // **요청할 때 붙들어 둔 저장소**를 쓴다 — 여기서 `git_repo` 를 다시 읽으면 그 사이 다른
            // 워크트리로 옮겼을 때 멀쩡한 링을 «저장소가 바뀌었다» 로 비운다(적대적 검증 3회차).
            const repo = self.turn_snapshot_repo orelse "";
            // **첫 턴이면 디스크부터 본다**(AT7) — 재시작 전 기록이 있으면 그 뒤에 이어 붙는다. 이미 메모리에 있으면 무동작.
            _ = turn_ring_persist.maybeRestore(self, identity);
            if (self.turn_rings.ringFor(identity, repo)) |ring| {
                ring.push(.{
                    .tree = snapshot.tree,
                    .surface_id = snapshot.surface_id,
                    .captured_s = captured_s,
                    .agent_kind = @backingInt(agentKindForSurface(self, snapshot.surface_id)),
                    // **요청할 때 붙들어 둔 턴 키**를 쓴다 — 신원·저장소와 같은 이유다. 여기서 Term 의
                    // 진행 상태를 다시 읽으면 그 사이 다음 턴이 시작된 경우 **옛 스냅샷에 새 턴 키**가
                    // 붙는다(계약 §3.1 이 시각 대신 키를 쓰라고 한 이유가 그런 어긋남이다).
                    .turn_key = self.turn_snapshot_key[0..self.turn_snapshot_key_len],
                    .title = self.turn_snapshot_title[0..self.turn_snapshot_title_len],
                    // 같은 이유로 **요청할 때 봉인해 둔 캡처**를 쓴다.
                    .capture_id = self.turn_snapshot_capture,
                });
            }
        }
        // **링이 바뀌는 유일한 tick 지점이 여기다** — 그래서 사본 정리도 여기 한 자리에 둔다.
        sweepTurnCaptures(self);
        if (identity.len > 0) turn_ring_persist.persist(self, identity); // 봉인 = 쓰기(계약 §6.4)
        self.turn_snapshot_key_len = 0;
        self.turn_snapshot_title_len = 0;
        self.turn_snapshot_capture = 0;
        if (self.turn_snapshot_session) |sid| self.allocator.free(sid);
        self.turn_snapshot_session = null;
        if (self.turn_snapshot_repo) |path| self.allocator.free(path);
        self.turn_snapshot_repo = null;
        snapshot.deinit(git_backend_mod.worker_allocator);
        // 새 기준이 생겼으니 목록을 다시 읽는다(그 섹션이 이제 나온다).
        refreshGitStatus(self);
    }
    // diff 본문 결과를 그 entry로 흘린다. request_id로 짝을 맞춰 **늦게 온 옛 결과가 새 내용을 덮지 않게** 한다.
    while (backend.takeDiffResult()) |taken| {
        var diff_result = taken;
        // **병합 판이 먼저다**(S3b-1). 그쪽은 entry 가 아니라 Term 의 상태로 짝을 맞춘다 — 병합
        // Term 의 entry 는 작업트리 파일(`.text`)이라 아래 `.diff` 대조에 절대 안 걸린다.
        if (editor_merge_ops.route(self, &diff_result)) {
            // 정직하게: 이 해제를 지운 변이는 **아무 판정자도 안 깨운다**(적대적 6회차 A2 — 등가).
            // 남는 바이트가 워커 allocator(`smp_allocator`) 것이고 그쪽에는 누수 검출이 없기 때문이다.
            // 병합 **상태**가 든 판은 그 구멍을 `State.stage_allocator` 로 메웠지만(`MRG16`), 여기
            // 넘겨받은 결과 껍데기는 diff 배관과 같은 자리라 같은 한계를 그대로 진다.
            diff_result.deinit(git_backend_mod.worker_allocator);
            self.metal_dirty = true;
            continue;
        }
        outer: for (self.tabs.items) |tab| {
            for (tab.panes.items) |pane| {
                for (pane.terms.items) |term| {
                    const entry = term.file_entry orelse continue;
                    if (entry.kind != .diff or entry.diff_request_id != diff_result.request_id) continue;
                    if (diff_result.ok) {
                        // **우리 행이 그 버퍼를 빌린다.** 내용을 풀기 전에 먼저 놓지 않으면 해제된
                        // 메모리를 가리키는 행이 남는다(네이티브 diff Term일 때만 동작).
                        editor_diff_ops.invalidate(self, term);
                        self.freeDiffContent(entry); // rel_path는 남긴다 — 새로 고칠 때 다시 읽을 대상이다
                        entry.diff_original = diff_result.original;
                        entry.diff_modified = diff_result.modified;
                        entry.diff_ready = true;
                        entry.diff_truncated = diff_result.truncated;
                        diff_result.original = &.{};
                        diff_result.modified = &.{};
                    } else entry.diff_failed = true;
                    break :outer;
                }
            }
        }
        // 짝이 없으면(그 사이 Term이 닫혔다) 결과를 그냥 버린다 — 아래 deinit이 어느 경우든 해제한다.
        diff_result.deinit(git_backend_mod.worker_allocator);
        self.metal_dirty = true;
    }
    while (backend.takeResult()) |taken| {
        var result = taken;
        if (result.request_id != self.git_inflight) {
            result.deinit(git_backend_mod.worker_allocator); // 늦게 온 응답이 최신 화면을 덮지 않는다
            continue;
        }
        self.git_inflight = 0;
        if (!result.ok) {
            // 실패한 읽기는 결과로 삼지 않는다(섹션이 옛 시점과 섞이지 않게). in-flight만 풀고 상태를 남긴다.
            self.git_failure = result.failure; // **사유를 먼저 든다** — deinit 뒤에는 못 읽는다
            result.deinit(git_backend_mod.worker_allocator);
            self.git_failed = true;
            self.metal_dirty = true;
            continue;
        }
        self.git_failed = false;
        self.git_failure = .generic;
        // **원격 저장소 루트를 목록과 같은 결과에서 받는다**(RS3). 이 값이 있어야 diff 가 상대경로를
        // 절대경로로 만들어 작업트리 파일을 읽는다. 로컬 결과에는 비어 있고, 그때는 기억을 비운다 —
        // 남겨 두면 로컬 목록을 보는 동안 옛 원격 루트가 살아 있어 그 쌍으로 파일을 열 수 있다.
        rememberRemoteRepoRoot(self, if (result.repo_root.len > 0) result.repo_root else null, result.remote_home);
        if (self.git_result) |*old| old.deinit(git_backend_mod.worker_allocator);
        self.git_result = result;
        // 새 결과에는 새 워크트리 목록이 실려 있을 수 있다 — 목록 캐시를 그 자리에서 무효화한다
        // (주기를 기다리면 방금 만든 워크트리가 최대 500ms 늦게 뜬다).
        scm_dock_ops.invalidateRepoList(self);
        // 새 목록이다 — 옛 화면을 겨냥한 늦은 클릭을 거부한다(세대 대조).
        bumpScmDockGeneration(self);
        // 목록이 짧아졌으면 offset을 창 안으로 당긴다. 발행·렌더는 `scmEffectiveScrollPx`가 매번
        // 유계화하지만 **raw 값은 그대로 남아**, 목록이 다시 길어질 때 그 자리로 튄다. 탐색기가
        // `updateFileTree`에서 같은 일을 하는 것과 같은 자리다.
        //
        // **여기서 쓰는 상한은 아직 옛 목록의 것이다** — 새 결과로 만든 목록은 다음 투영에서 나온다.
        // 그래서 이 호출은 근사이고, 정확히 당기는 것은 그 투영(`rememberScrollExtent`)이다. 그래도
        // 남겨 두는 이유는 도크가 접혀 투영이 한동안 안 도는 동안에도 raw 값이 자라지 않게 하는 것이다.
        scroll_ops.clampScmScroll(self);
        self.metal_dirty = true;
        // 진단은 **수치만** 남긴다 — 경로·브랜치명·상태 원문은 사용자 저장소 내용이라 로그에 넣지 않는다
        // (docs/editor-surface-tooling.md §8.3의 민감정보 경계와 같은 규율).
        // `head`가 0인데 unborn이 아니면 **증감이 통째로 빈 화면**이라는 뜻이라, 그 갈림이 로그에 보여야 한다
        // (목록은 숫자 자리를 조용히 비우므로 화면만 봐서는 "변경이 없다"와 구별되지 않는다).
        if (diag_gate.maruDebugEnabled()) std.log.scoped(.scm).info(
            "git status bytes={d} head={d} staged={d} unborn={} truncated={} req={d}",
            .{
                result.status.len,
                result.numstat_head.len,
                result.numstat_staged.len,
                maru.session.git_status.parseHead(result.status).unborn,
                result.truncated,
                result.request_id,
            },
        );
    }
}

/// 커널 cwd 폴백을 다시 물어보는 주기. syscall이라 매 프레임 돌릴 수 없고, `cd` 반영이 사람 눈에 즉각적으로
/// 보일 만큼은 자주여야 한다 — 에이전트 감지가 쓰는 주기와 같은 급이다(app_session.zig의 `agent_poll_ticks` 주석).
///
/// **tick 카운터가 아니라 시각으로 잰다.** `activeTerminalCwd`는 한 프레임에 여러 번 불린다(탐색기 reveal +
/// 소스 컨트롤 판정 + `refreshGitStatus` 안의 재판정). 호출마다 카운터를 올리면 실효 주기가 호출 수만큼 짧아져
/// 주석이 주장하는 값과 달라진다 — 시각으로 재면 호출 빈도와 무관하게 이 값이 그대로 지켜진다.
const proc_cwd_poll_interval_ns: i128 = 500 * std.time.ns_per_ms;

/// **활성 터미널이 서 있는 폴더.** 소스 컨트롤 뷰와 파일 탐색기가 공유하는 단일 해석 지점이다.
///
/// 출처가 둘이고 순서가 있다:
/// 1. **OSC 7**(셸이 프롬프트마다 보고). 가장 싸고 정확하다 — syscall이 없다.
/// 2. **커널 조회**(`processCwd` seam). OSC 7이 비었을 때의 폴백이다. 비는 경우가 드물지 않다:
///    maru의 셸 통합은 zsh 전용이라 bash/fish는 아예 안 보내고, claude·codex 같은 전체화면 TUI가 시작하며
///    RIS(ESC c)를 보내면 `TerminalCore.fullReset`이 보고된 cwd를 지워 그 프로그램이 떠 있는 내내 비어 있다.
///
/// **터미널이 아닌 Term(파일·브라우저·diff)은 null이다.** 여기서 억지로 값을 만들면, diff를 여는 순간 활성 Term이
/// 웹 Term으로 바뀌면서 저장소가 엉뚱하게 갈린다(`git_repo` 필드 주석이 적은 그 회귀다). 호출자는 null을
/// "모른다 = 직전 판단을 유지한다"로 읽어야 하고, "저장소 없음"으로 읽으면 안 된다.
///
/// **원격 세션도 null이다.** 두 출처 모두 원격에서는 로컬을 가리키기 때문이다: OSC 7은 host authority를 버리고
/// 경로만 남기므로 원격 경로가 로컬 경로처럼 보이고, 커널 조회는 애초에 로컬 `ssh` 클라이언트 프로세스의 cwd를
/// 답한다. 그대로 쓰면 **로컬에 같은 경로가 있을 때 남의 저장소를 원격인 척 보여 주고**, 거기서 stage/discard 하면
/// 보고 있지도 않은 로컬 파일이 바뀐다. 링크 감지가 정확히 같은 함정을 이미 겪었고 같은 판정으로 막았다
/// (`linkScopesForTerm`·docs/ssh-integration.md §9.4). 저장소 목록은 그보다 더 위험하므로 같은 규율을 따른다.
///
/// **한계(정직하게)**: maru 통합을 거치지 않은 맨 `ssh`이고 원격에 OSC 7 보고자도 없으면 두 신호가 다 비어
/// 원격임을 알 수 없다. 링크 감지와 같은 한계이며, 그 경우 커널 폴백이 로컬 cwd를 답한다.
///
/// **버퍼 크기를 타입으로 고정한다**(`[]u8`이 아니라 `*[max_path_bytes]u8`). 아래에서 OSC 7 보고가 버퍼보다 길면
/// 커널 조회로 내려가는데, 그 선택은 "버퍼가 `PATH_MAX`이므로 그보다 긴 보고는 어떤 syscall도 받지 않는 경로다"에
/// 기대고 있다. 호출자가 더 작은 버퍼를 주면 그 전제가 깨져 **멀쩡한 OSC 7 값이 조용히 버려지고** TUI 실행 중
/// 커널이 답하는 다른 폴더가 대신 쓰인다. 관례로 두지 않고 타입으로 못 박는다 — 호출부는 이미 이 크기를 넘긴다.
pub fn activeTerminalCwd(self: *AppSession, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (self.tabs.items.len == 0) return null;
    return termCwd(self, pane_ops.activePane(self).activeTerm(), buf);
}

/// 위 규칙을 **임의의 Term**에 적용한 것. `activeTerminalCwd`는 이제 "활성 Term을 골라 이걸 부른다"일 뿐이라
/// 두 함수의 판정은 정의상 같다.
///
/// **왜 Term 단위가 필요한가**: 사이드바는 활성 Term 하나가 아니라 **모든 탭의 모든 Term**에 대해 폴더·브랜치
/// 줄을 그린다(docs/sidebar-agent-list.md §2.1). 예전에는 사이드바만 이 2단 규칙 밖에 있어 관측(OSC 7)만 봤고,
/// 그래서 OSC 7이 없는 Term — 셸 통합이 없는 bash/fish, 그리고
/// `zsh -l -i -c "<provider argv…>; exec <shell> -l -i"`로 띄워 provider가 도는 동안 프롬프트를 그리지 않는
/// **재개 Term** — 에서는 소스 컨트롤 뷰가 저장소를 멀쩡히 찾는 동안
/// 사이드바만 "cwd 없음"으로 폴더줄·브랜치줄을 통째로 지웠다. 축이 하나여야 두 뷰가 같은 곳을 본다
/// (`followActiveTerminalRepo`·`followActiveTerminalCwd`가 같은 이유로 이미 이 함수를 공유한다).
pub fn termCwd(self: *AppSession, term: *Term, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (term.kind != .terminal) return null;
    term_ops.refreshTermObservation(self, term, false, false);
    // OSC 7 authority가 로컬이 아니다 → 보고된 경로는 원격 것이다.
    if (app_session_mod.termCwdIsRemote(term)) return null;
    // 보고자가 없어도 maru가 아는 ssh 세션이면 커널 폴백이 ssh 클라이언트를 가리키므로 물어보지 않는다.
    if (term.rt.observation.ssh_remote_dest_present) return null;
    if (term.rt.observation.availability != .unavailable) {
        const cwd = term.rt.observation.cwd.items;
        // `cwd.len > buf.len`이면 커널 조회로 내려간다. 버퍼는 `PATH_MAX`라, 그보다 긴 보고는 **실제로 열 수 없는
        // 경로**다(어떤 syscall도 받지 않는다). 그런 값을 쓰느니 커널이 아는 진짜 cwd를 쓰는 편이 맞다.
        if (cwd.len > 0 and cwd.len <= buf.len) {
            @memcpy(buf[0..cwd.len], cwd);
            return buf[0..cwd.len];
        }
    }
    return procCwdCached(self, term, buf);
}

/// 커널 cwd 폴백 + 저주기 캐시. 매 프레임 `proc_pidinfo`를 부르면 OSC 7이 없는 셸에서 프레임마다 syscall이 된다.
///
/// **캐시는 Term별이다**(`term.rt.proc_cwd_*`). 예전에는 AppSession에 한 칸뿐이었고 "그 칸이 어느 Term 것인가"를
/// 들고 있다가 다르면 주기를 무시하고 다시 물었다 — 활성 Term 하나만 물어보던 시절의 보정이다. 사이드바가 같은
/// 규칙을 쓰면서 rebuild가 모든 Term을 훑게 되자 그 한 칸은 Term들이 서로 밀어내는 자리가 됐다(캐시가 무의미해지고
/// rebuild마다 Term 수만큼 syscall). Term별로 두면 그 보정 자체가 필요 없다 — 각 Term이 자기 시각으로 자기 답을 한다.
fn procCwdCached(self: *AppSession, term: *Term, buf: []u8) ?[]const u8 {
    const now = std.Io.Clock.awake.now(self.io).nanoseconds;
    if (now - term.rt.proc_cwd_polled_ns >= proc_cwd_poll_interval_ns) {
        term.rt.proc_cwd_polled_ns = now;
        term.rt.proc_cwd_len = 0;
        if (self.backendFor(term).processCwd(term.rt.handle, &term.rt.proc_cwd_buf)) |cwd| {
            term.rt.proc_cwd_len = cwd.len;
        }
    }
    const len = term.rt.proc_cwd_len;
    if (len == 0 or len > buf.len) return null;
    @memcpy(buf[0..len], term.rt.proc_cwd_buf[0..len]);
    return buf[0..len];
}

/// 사이드바 카드·에이전트 행·상태바의 **경로줄이 표시할 cwd**. `termCwd`와 같은 2단 규칙에 **원격 표시**만
/// 더한 것이다.
///
/// 원격을 따로 가르는 이유: `termCwd`는 원격에서 null을 낸다(커널 조회가 로컬 ssh 클라이언트의 cwd를 답해
/// 남의 저장소를 원격인 척 보여 주기 때문 — 그 판단은 저장소 선택에 맞다). 그런데 **표시**는 다른 문제다.
/// 원격 세션에서 이 줄은 "지금 어느 호스트의 어디에 있나"를 알려 주는 유일한 자리이므로, 관측이 준 경로를
/// 그대로 쓰고 호출자가 host 접두를 붙인다(docs/ssh-integration.md §9.3). 그 경로로 로컬 `.git`을 읽지는
/// 않는다 — 브랜치 파생은 계속 `termCwd`(원격이면 null)를 거친다.
pub fn termCwdForDisplay(self: *AppSession, term: *Term, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (term.kind != .terminal) return null;
    term_ops.refreshTermObservation(self, term, false, false);
    if (app_session_mod.termCwdIsRemote(term)) {
        if (term.rt.observation.availability == .unavailable) return null;
        // **규칙은 `remoteCwd` 가 소유한다**(훅 우선 · 신선함 · 같은 기계). 예전에는 그 세 줄이 이
        // 함수 안에 있었고, 그래서 이 함수를 **안 지나는** 소비처(원격 SCM·창 제목)가 관측만 보며
        // 다른 답을 냈다 — 같은 화면에서 폴더줄은 진짜 경로, 도크는 홈이던 자리가 그것이다.
        const cwd = remoteCwd(self, term);
        if (cwd.len == 0 or cwd.len > buf.len) return null;
        @memcpy(buf[0..cwd.len], cwd);
        return buf[0..cwd.len];
    }
    return termCwd(self, term, buf);
}

/// 목록이 대상으로 삼을 **저장소 루트**. 우선순위가 곧 제품 동작이라 순서를 지킨다
/// (docs/editor-surface-dock.md §3.5 "대상 저장소를 정하는 규칙").
///
/// 1. **활성 터미널의 cwd.** 사용자가 "지금 보고 있는 것"의 권위다. 파일 탐색기도 같은 축으로 움직인다
///    (docs/file-explorer.md §1 — 활성 터미널 cwd를 따라 reveal한다). 두 뷰가 다른 저장소를 보면 안 된다.
/// 2. **직전에 목록을 읽은 저장소**(`git_repo`). 터미널이 cwd를 모를 때 쓴다 — 특히 **diff를 열면 활성 Term이
///    웹 Term이 되어 1번이 null**이 되는데, 그때 3번으로 떨어지면 열려 있는 diff와 목록이 다른 저장소를 가리킨다.
/// 3. **파일 탐색기 root.** 터미널이 아직 아무것도 보고하지 않은 첫 진입(창을 열자마자 도크를 편 경우)의 바닥값.
///
/// 셋 다 실패하면 null이고 뷰는 빈 안내를 낸다.
///
/// **"없다"와 "모른다"를 구별해야 하는 호출자는 `gitRepoTarget`을 쓴다.** 이 함수는 둘을 같은 null로 뭉갠다.
/// 그 경로가 **무시 규칙 파일**인가 — 바뀌면 이미 받아 둔 흐림 판정이 전부 낡는다.
///
/// `.gitignore` 는 어느 디렉터리에나 있을 수 있고 그 아래 전체에 걸리므로 **이름으로** 판정한다.
/// `.git/info/exclude` 는 여기서 안 본다 — `.git` 안쪽은 위에서 이미 git 신호로 갈라져 나간다.
/// 전역 `core.excludesFile` 은 우리가 감시하는 나무 밖이라 이 경로로는 오지 않는다.
pub fn isIgnoreRuleFile(changed_path: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(changed_path), ".gitignore");
}

/// 탐색기 뷰로 **들어올 때** git 백엔드를 세운다 — `.gitignore` 흐림 질의가 나갈 곳을 만든다.
///
/// **왜 여기인가.** 흐림 질의(`pumpIgnoreQueries`)는 tick 마다 도는 **드레인 경로**다. 거기서
/// 백엔드를 만들면 파일 트리를 훑기만 하던 판정자 수십 개가 갑자기 실제 `check-ignore` 프로세스를
/// 띄우게 되고, 실제로 그렇게 해 봤다가 **샤드가 죽었다**(exit 134).
///
/// 그래서 **뷰 진입**에 붙인다 — `setDockView` 가 소스 컨트롤에 들어올 때 `refreshGitStatus` 를
/// 부르는 것과 **같은 자리·같은 규율**이고(§3.5 갱신 시점 ①), 폴링이 아니라 한 번이다.
/// `onDockViewPresented` 는 뷰가 바뀌지 않아도 불리므로, 창이 **이미 탐색기인 채로 복원된** 경우에도
/// 선다(`setDockView` 는 같은 뷰면 첫 줄에서 되돌아간다).
///
/// 실패는 조용히 넘어간다 — 흐림은 **부가 정보**라, 백엔드를 못 세웠다고 탐색기가 안 뜰 이유가 없다.
/// 그러면 `ignoredKnown` 이 거짓으로 남아 「모르면 흐리게 하지 않는다」가 그대로 지켜진다.
pub fn ensureIgnoreBackend(self: *AppSession) void {
    if (self.git_backend != null) return;
    self.git_backend = git_backend_mod.Backend.initWithTrust(self.io, self.gitTrustCheck()) catch return;
}

/// 그 디렉터리를 **다시 물어야 한다**고 적어 둔다(커서를 0 으로). 스캔이 끝났을 때 불린다.
///
/// ⚠️ **여기서 목록을 받지 않는다.** 물어볼 자식은 트리가 소유하고(방금 `applySnapshot` 이 넣어 준
/// 그것), 이 함수는 「그 디렉터리가 새로 읽혔다」는 **신호**만 받는다. 출처를 트리 하나로 두는 근거는
/// docs/file-explorer.md §4 — 이어 묻기·거절 후 재시도·안 볼 때 미루기가 전부 커서 하나로 접힌다.
///
/// 같은 디렉터리가 이미 줄에 있으면 **커서를 0 으로 되돌린다**: 새 스캔은 그 목록을 통째로 갈아엎으므로
/// 옛 순번은 뜻이 없다(슬라이스 수명과 순번이 함께 리셋되는 자리가 여기 하나다).
pub fn noteIgnoredScan(self: *AppSession, dir_path: []const u8) void {
    for (self.git_ignore_pending.items) |*pending| {
        if (std.mem.eql(u8, pending.dir, dir_path)) {
            pending.next = 0;
            return pumpIgnoreQueries(self);
        }
    }
    if (self.git_ignore_pending.items.len >= max_ignore_pending) return;
    const owned = self.allocator.dupe(u8, dir_path) catch return;
    self.git_ignore_pending.append(self.allocator, .{ .dir = owned, .next = 0 }) catch {
        self.allocator.free(owned);
        return;
    };
    pumpIgnoreQueries(self);
}

/// 줄에 세워 둘 디렉터리 수. 넘으면 **더 넣지 않는다** — 못 들어간 디렉터리는 판정 없이 남을 뿐이고
/// (모르면 흐리게 하지 않는다), 접었다 펴면 그 스캔이 다시 신호를 준다.
const max_ignore_pending = 256;

/// 줄에 선 디렉터리 하나에 **다음 배치**를 보낸다. tick 이 부른다.
///
/// ⚠️ **탐색기를 보고 있을 때만 나간다.** 흐림은 그 뷰에서만 쓰이므로, 다른 뷰이거나 도크가 닫혀 있으면
/// 커서만 남기고 아무 프로세스도 안 띄운다 — 목록 읽기를 `dock.view == .source_control` 로 거는 것과
/// 같은 규율이다. 돌아오면 **그 자리에서** 이어 묻는다(재스캔 없음).
///
/// **한 tick 에 한 배치다.** 백엔드는 `check-ignore` 자리가 하나라 더 보내 봐야 거절이고, 거절을
/// 되살리는 길이 다시 필요해진다.
pub fn pumpIgnoreQueries(self: *AppSession) void {
    if (self.git_ignore_pending.items.len == 0) return;
    if (!dock_ops.dockVisible(self) or self.dock.view != .explorer) return;
    var backend = &(self.git_backend orelse return);
    if (backend.ignoreBusy()) return;

    const pending = &self.git_ignore_pending.items[0];
    const total = self.file_tree.childCountOf(pending.dir);
    // 트리가 그 디렉터리를 모르거나(부모가 사라짐·신원 어긋남) 다 물었으면 줄에서 뺀다.
    if (pending.next >= total) return dropFirstIgnorePending(self);

    // ⚠️ **저장소는 «그 디렉터리»에서 나온다 — 도크가 기억하는 것이 아니다.**
    //
    // 예전에는 `gitRepoRoot` 를 썼는데 그 함수의 2 순위는 **도크가 직전에 목록을 읽은 저장소**
    // (`git_repo`)다. 그 값은 원격일 수 있고(원격 SCM), 원격이 아니어도 탐색기가 보는 것과 **다른
    // 저장소**일 수 있다 — 그러면 아래 `relativeUnderRoot` 가 전부 null 을 내 **질의가 통째로 사라진다.**
    // 사용자에게는 「어느 순간부터 `.gitignore` 흐림이 안 된다」로만 보이고, 화면 어디에도 그 사실이 없다.
    //
    // **캐시(`repoRootForCached`)를 안 쓴다**: 그쪽은 터미널 cwd 하나를 키로 드는 한 칸짜리라, 여기서
    // 다른 경로로 부르면 매번 서로를 밀어낸다. 이 경로는 프레임마다가 아니라 **배치마다** 돌고 바로
    // 뒤에서 git 프로세스를 띄우므로, walk-up 의 `access(2)` 여덟 번은 그 비용에 묻힌다.
    var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = AppSession.repoRootFor(pending.dir, &repo_buf) orelse return dropFirstIgnorePending(self);
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const git_exe = git_backend_mod.locate(&exe_buf) orelse return;

    // 자식 절대경로를 **트리에서 그대로 빌린다** — 복사하지 않는다. 이 tick 안에서만 쓰고 백엔드가
    // 제출 때 자기 사본을 뜬다(`submitCheckIgnore`). 예전에는 이름을 한 버퍼에 이어 붙였는데, 그
    // 버퍼가 항목마다 자라 앞서 담은 슬라이스가 **전부 댕글링**이 되고 그 바이트가 자식 stdin 으로
    // 나갔다(적대적 검증 8 회차). 빌려 쓰면 그 함정 자체가 없다.
    var child_buf: [git_command.check_ignore_batch][]const u8 = undefined;
    const got = self.file_tree.childPathsFrom(pending.dir, pending.next, &child_buf);
    if (got == 0) return dropFirstIgnorePending(self);

    self.git_ignore_query_paths.clearRetainingCapacity();
    var consumed: usize = 0;
    for (child_buf[0..got]) |abs| {
        // 저장소 루트 접두를 떼어 상대경로로 만든다. 밖이면 **건너뛰되 소비한 것으로 센다** —
        // 안 그러면 커서가 그 자리에 멈춰 같은 배치를 영원히 다시 보낸다.
        //
        // **`startsWith` 만으로는 부족하다** — 그것은 `/a/proj` 를 `/a/project/x` 의 루트로 통과시켜
        // `rel = "ect/x"` 라는 쓰레기를 만든다. 경계 검사와 후행 구분자 처리를 함께 갖는
        // `path_shape.relativeUnderRoot` 가 단일 출처다.
        consumed += 1;
        const rel = path_shape.relativeUnderRoot(abs, repo) orelse continue;
        if (rel.len == 0) continue;
        self.git_ignore_query_paths.append(self.allocator, rel) catch break;
    }
    if (self.git_ignore_query_paths.items.len == 0) {
        pending.next += consumed; // 물을 것이 하나도 없던 구간도 지나간다
        return;
    }
    self.git_ignore_request_id +%= 1;
    // 거절되면(자리가 차 있음) **커서를 그대로 둔다** — 다음 tick 이 같은 배치를 다시 보낸다.
    // 목록이 트리에 있으므로 디스크를 다시 읽을 일이 없다.
    if (!backend.submitCheckIgnore(git_exe, repo, self.git_ignore_query_paths.items, self.git_ignore_request_id)) return;
    pending.next += consumed;
    if (pending.next >= total) dropFirstIgnorePending(self);
}

fn dropFirstIgnorePending(self: *AppSession) void {
    const pending = self.git_ignore_pending.orderedRemove(0);
    self.allocator.free(pending.dir);
}

/// `check-ignore` 결과를 트리에 반영한다. 무시된 것으로 돌아온 경로만 표시하고, 이번 배치에서 물었던
/// 나머지는 **표시를 지운다** — 그렇게 해야 `.gitignore` 를 고쳐 무시가 풀린 항목이 흐린 채로 남지 않는다.
pub fn drainIgnoreResults(self: *AppSession) void {
    var backend = &(self.git_backend orelse return);
    while (backend.takeIgnoreResult()) |taken| {
        var res = taken;
        defer res.deinit(git_backend_mod.worker_allocator);
        if (!res.ok) continue;
        // ⚠️ **틀은 답이 들고 온 것을 쓴다 — 여기서 다시 고르지 않는다**(`IgnoreResult.repo` 주석).
        // 예전에는 `gitRepoRoot` 로 루트를 다시 골랐는데, 그 값은 **도크가 기억하는 저장소**라 물을
        // 때 쓴 저장소와 다를 수 있다(탐색기가 터미널과 다른 저장소를 볼 때·원격 SCM 목록을 본 뒤).
        // 그러면 상대경로가 **엉뚱한 루트**에 붙어 흐림이 안 서거나 남의 행이 흐려진다.
        if (res.repo.len == 0) continue; // 틀을 모르면 그 답은 버린다(모르면 흐리게 하지 않는다)
        // **답이 왔다** — 이제 흐림을 그려도 되는 상태다(`git_ignore_answered` 주석). 이 자리가
        // 「물어봤나」의 유일한 출처다: 거절·실패는 여기 못 오므로 그때는 여전히 거짓이다.
        self.git_ignore_answered = true;
        // 물었던 경로를 먼저 지우고(이번 답이 권위다), 무시된 것만 다시 세운다.
        //
        // ⚠️ **그 목록도 답이 들고 온 것을 쓴다**(`IgnoreResult.asked`). 세션 버퍼
        // (`git_ignore_query_paths`)는 **배치마다** 비워지고 덮이는데 백엔드는 답이 하나 걸려 있는 동안
        // 새 요청을 **거절**한다 — 「A 를 물어 둔 채 B 를 담」으면 버퍼는 B 것이 되고, 뒤늦게 온 A 의
        // 답이 **B 의 행들을 지운다**(아무도 안 물어본 행의 흐림이 풀린다 — 적대적 검증 10 회차).
        for (res.asked) |rel| {
            var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (joinRepoPath(res.repo, rel, &abs_buf)) |abs| self.file_tree.markIgnored(abs, false);
        }
        var it = git_status.iterateIgnored(res.text);
        while (it.next()) |rel| {
            var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (joinRepoPath(res.repo, rel, &abs_buf)) |abs| self.file_tree.markIgnored(abs, true);
        }
        self.file_tree_rows_dirty = true;
        self.metal_dirty = true;
    }
}

/// 저장소 루트 기준 상대경로를 트리가 쓰는 절대경로로 되돌린다.
///
/// **루트를 인자로 받는다** — 세션에서 다시 고르면 「물을 때」와 「답이 올 때」가 갈려, 한쪽이 낡는
/// 순간 답이 엉뚱한 자리에 붙는다(`IgnoreResult.repo` 주석).
fn joinRepoPath(repo: []const u8, rel: []const u8, buf: []u8) ?[]const u8 {
    if (repo.len == 0 or rel.len == 0) return null;
    if (repo.len + 1 + rel.len > buf.len) return null;
    @memcpy(buf[0..repo.len], repo);
    buf[repo.len] = '/';
    @memcpy(buf[repo.len + 1 ..][0..rel.len], rel);
    return buf[0 .. repo.len + 1 + rel.len];
}

pub fn gitRepoRoot(self: *AppSession, buf: []u8) ?[]const u8 {
    return switch (gitRepoTarget(self, buf)) {
        .repo => |found| found,
        .none, .unknown => null,
    };
}

/// 위 판정의 **3-상태 결과**(docs/editor-surface-dock.md §3.5 "판정은 3-상태다").
///
/// `?[]const u8` 하나로는 표현할 수 없는 구별이 있다 — 두 결론이 호출자에게 **반대되는** 행동을 요구하기 때문이다:
/// `.none`은 화면에 남은 목록을 **버려야** 하고, `.unknown`은 직전 판단을 **유지해야** 한다. 같은 null로 돌려주던
/// 동안 호출자는 구별할 수 없어 안전한 쪽(유지)으로만 읽었고, 그래서 저장소 아닌 폴더로 `cd` 하면 옛 목록이 그대로
/// 남았다(사용자 보고 2026-08-12 — 아래 `gitRepoTarget`의 1순위 주석이 금지한 상태가 호출자 쪽에서 재현된 것이다).
pub const RepoTarget = union(enum) {
    /// 대상 저장소가 확정됐다. slice는 호출자가 넘긴 `buf` 안을 가리킨다.
    repo: []const u8,
    /// **터미널이 답했고 그 폴더는 저장소가 아니다.** 확정된 "저장소 없음"이라 2·3순위로 내려가지 않는다.
    none,
    /// **아무도 답을 못 줬다**(파일 Term·원격 세션이고 2·3순위도 비었다). 모르는 것이므로 직전 판단을 유지한다.
    unknown,
};

/// 활성 pane 이 **원격 기계에 붙어 있는가.** `scmTargetIsRemote`(목록이 원격인가)와 **다른 질문**이고,
/// 그 둘이 갈리는 구간이 이 함수가 있는 이유다 — 위 `gitRepoTarget` 주석 참조.
///
/// 판정은 재구현하지 않는다: `termCwdIsRemote` 하나가 표시·안전 전부의 단일 출처다.
fn activePaneIsRemote(self: *AppSession) bool {
    if (builtin.os.tag != .macos) return false;
    if (!self.surface_initialized or self.tabs.items.len == 0) return false;
    const term = pane_ops.activePane(self).activeTerm();
    if (term.kind != .terminal) return false;
    term_ops.refreshTermObservation(self, term, false, false);
    return app_session_mod.termCwdIsRemote(term);
}

/// 활성 pane 이 **원격인데 그 기계로 가는 길이 없다** — control socket 이 없다.
///
/// **왜 이 구별이 필요한가**(적대적 검증 2026-09-14). `ControlPersist` 가 만료되거나 네트워크가 끊기면
/// 도크는 「저장소를 확인할 수 없습니다」 하나로 접힌다. 그 문구는 **저장소를 가리키므로** 사용자는
/// 폴더를 의심하며 시간을 쓰는데, 사실은 **연결 이야기**다. §2.2 ⑸ 는 「소켓이 없으면 원격 SCM 은
/// 꺼진 채로 **그 사실을 말한다**」고 정해 뒀고, 그 약속이 이 자리에서 안 지켜지고 있었다.
///
/// **`.unknown` 전부를 이 문구로 덮지 않는다.** 파일 Term·웹 Term 처럼 «물어볼 곳이 없다» 인 경우는
/// 연결과 무관하므로 옛 문구가 맞다 — 그래서 소켓을 **직접 확인**하고, 원격이 아니면 곧바로 거짓이다.
fn activeRemoteHasNoControlSocket(self: *AppSession) bool {
    if (builtin.os.tag != .macos) return false;
    if (!self.surface_initialized or self.tabs.items.len == 0) return false;
    const term = pane_ops.activePane(self).activeTerm();
    if (term.kind != .terminal) return false;
    term_ops.refreshTermObservation(self, term, false, false);
    if (!term.rt.observation.ssh_remote_dest_present) return false;
    const dest = term.rt.observation.ssh_remote_dest.items;
    if (dest.len == 0) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return remoteControlSocketFor(self, dest, &buf) == null;
}

/// 판정자용: 위 술어를 그대로 묻는다(제품 경로가 쓰는 그 함수다).
pub fn activeRemoteHasNoControlSocketForTest(self: *AppSession) bool {
    return activeRemoteHasNoControlSocket(self);
}

pub fn gitRepoTarget(self: *AppSession, buf: []u8) RepoTarget {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (activeTerminalCwd(self, &cwd_buf)) |cwd| {
        // **터미널이 답했으면 그 답으로 끝난다.** 그 폴더가 저장소가 아니면 결론은 "저장소 없음"이지
        // "아래 순위로 내려간다"가 아니다 — 내려가면 저장소 아닌 곳으로 `cd` 했을 때 옛 저장소에 영영
        // 고정돼(2·3순위가 계속 답을 준다) 탐색기는 새 폴더를, 목록은 옛 저장소를 가리키게 된다.
        // 아래 두 순위는 **터미널이 답을 못 준 경우**(파일 Term·원격 세션)의 것이다.
        if (repoRootForCached(self, cwd, buf)) |found| return .{ .repo = found };
        return .none;
    }
    // **원격 pane 을 보는 동안에는 로컬 순위로 내려가지 않는다**(RS2). `git_repo` 에 든 것이 원격 경로라
    // 로컬 walk-up 은 뜻이 없고, 우연히 같은 경로가 로컬에 있으면 남의 저장소를 답한다. 「모른다」가
    // 정확한 답이고, 호출자는 그때 직전 판단을 유지한다.
    //
    // ⚠️ **두 가지를 함께 묻는다 — 예전에는 앞의 하나뿐이었다.**
    //
    // - `scmTargetIsRemote` = 「**지금 보고 있는 목록**이 원격인가」(`git_repo_dest != null`)
    // - `activePaneIsRemote` = 「**이 pane** 이 원격인가」(활성 Term 의 관측)
    //
    // 앞의 것만 물으면 **원격 pane 인데 목록을 아직 못 읽은 구간**이 로컬로 샌다. `git_repo_dest` 는
    // 원격 읽기가 **성공한 뒤에야** 서기 때문이다(`submitGitRead`). 그 구간은 실재한다:
    // ⑴ control socket 이 죽었을 때(`ControlPersist` 만료·네트워크 끊김) ⑵ ssh 진입 직후 첫 읽기 전.
    //
    // 그때 3 순위(`file_tree.roots`)가 **로컬 저장소**를 답했고, 화면에는 그 사실이 **아무 데도 없었다** —
    // 브랜치 줄의 `user@host` 는 목록이 원격일 때만 붙으므로 함께 사라진다. 그 상태에서 누른 스테이지는
    // 보고 있지도 않은 **로컬 파일**을 바꾼다(§2.2 ⑸ 가 「소켓이 없으면 꺼진 채로 그 사실을 말한다」고
    // 정한 자리다). 제품 렌더 캡처로 재현했다(2026-09-02).
    if (scmTargetIsRemote(self) or activePaneIsRemote(self)) return .unknown;
    // **2순위도 캐시를 거친다.** diff를 열어 둔 상태(활성 Term이 파일 Term)는 흔한데, 그때 1순위가 null이라
    // 매 tick 여기로 내려온다 — 캐시 없이 두면 walk-up syscall이 그 상태에서 프레임마다 그대로 돈다.
    if (self.git_repo) |current| {
        if (repoRootForCached(self, current, buf)) |found| return .{ .repo = found };
    }
    // 3순위는 캐시하지 않는다 — 1·2순위가 **둘 다** 답을 못 준 첫 진입에만 도는 경로라 매 프레임 반복되지 않고,
    // root가 여러 개면 캐시 슬롯 하나로는 오히려 서로를 밀어낸다.
    for (self.file_tree.roots.items) |root| {
        if (repoRootFor(root.path, buf)) |found| return .{ .repo = found };
    }
    return .unknown;
}

/// 저장소 판정이 사용자에게 보이는 **두 문구**. 도크의 빈 안내와 브랜치 메뉴가 같은 판정을 쓰므로 문자열도
/// 한 자리에 둔다 — 복붙해 두면 한쪽만 고쳐져 같은 상태를 두 가지로 말한다(적대적 검증에서 브랜치 메뉴가
/// 실제로 옛 단정에 남아 있었다).
pub fn noticeNotARepo() []const u8 {
    return maru.i18n.t(.git_not_a_repo);
}
pub fn noticeRepoUnknown() []const u8 {
    return maru.i18n.t(.git_repo_unknown);
}
/// 읽기는 성공했고 바뀐 것이 없다. **위 둘과 같은 표에 둔다** — 사용자에게는 셋 다 "목록이 비었다"로
/// 보이지만 서로 다른 사실이고, 문구를 흩어 두면 한쪽만 고쳐져 같은 화면이 두 가지를 말한다.
/// 이 문장만 목록 컴포넌트가 그린다(나머지 둘은 목록을 그리기 전에 나온다).
pub fn noticeNoChanges() []const u8 {
    return maru.i18n.t(.git_no_changes);
}

/// 목록이 비었을 때 도크가 낼 **안내 문구**. 우선순위는 실행할 수 없음 → 볼 것이 없음 → 실패 → 진행 중이다.
///
/// **`gitRepoRoot`가 아니라 `gitRepoTarget`을 본다.** 전자는 "저장소가 아니다"(`.none`)와 "모른다"(`.unknown` —
/// 원격 세션·파일 Term이라 물어볼 곳이 없다)를 같은 null로 뭉개므로, 그걸로 문구를 고르면 후자까지 "저장소가
/// 아닙니다"로 단정해 **저장소 안에 서 있는 사용자에게 없는 사실을 알린다**(사용자 보고 2026-08-13: 로컬 세션이
/// 원격으로 오판된 동안 이 문구가 진짜 원인을 가렸다).
///
/// 렌더 안 표현식으로 두지 않고 함수로 뺀 이유도 그것이다 — 세 상태를 테스트에서 각각 짚을 수 있어야 두 결론이
/// 다시 한 문구로 접히는 회귀를 단위로 잡는다.
pub fn scmEmptyNotice(self: *AppSession, probe: []u8) []const u8 {
    // ⚠️ **원격 목록에는 로컬 이야기를 안 한다**(적대적 검증 5회차). 원격 읽기는 로컬 git 을 안 쓰므로
    // (`buildRemote` 가 `argv[0]` 을 버린다), 그 화면에서 「git 이 설치되어 있지 않습니다」는 **엉뚱한
    // 기계**를 가리킨다. 제출부가 그 깃발을 지우지만, **첫 제출 전 창**이 남는다 — 여기서 닫는다.
    if (self.git_missing and !scmTargetIsRemote(self)) return maru.i18n.t(.git_not_installed);
    return switch (gitRepoTarget(self, probe)) {
        .none => noticeNotARepo(),
        // **「모른다」의 이유가 연결이면 그렇게 말한다**(적대적 검증 2026-09-14 — §2.2 ⑸).
        // 「저장소를 확인할 수 없습니다」는 폴더를 가리키는 문구라, `ControlPersist` 가 만료된 사용자는
        // 엉뚱한 곳을 뒤진다. 소켓이 없다는 것은 **저장소 이야기가 아니라 연결 이야기**다.
        .unknown => if (activeRemoteHasNoControlSocket(self))
            maru.i18n.t(.scm_remote_transport_failed)
        else
            noticeRepoUnknown(),
        // **읽기 실패는 이유를 말한다**(RS4 §2.2 ⑺). 셋은 사용자가 할 일이 각각 다르다:
        // 원격에 git 을 깐다 · 연결을 다시 붙인다 · (그 밖) 저장소를 본다.
        .repo => if (self.git_failed) switch (self.git_failure) {
            .remote_git_missing => maru.i18n.t(.scm_remote_git_missing),
            .remote_transport => maru.i18n.t(.scm_remote_transport_failed),
            .partial_clone => partialCloneNotice(self),
            .repo_filters => repoFiltersNotice(self),
            .generic => maru.i18n.t(.git_read_failed),
        } else maru.i18n.t(.scm_loading),
    };
}

/// 그 surface를 든 Term의 에이전트 종류(없으면 `.none`). 스냅샷은 surface_id만 싣고 오므로 여기서
/// 되찾는다 — Term이 그 사이 닫혔으면 `.none`이고, 그건 "모른다"가 아니라 "그 값을 잃었다"이다.
/// «직전에 본 에이전트 세션» 을 갱신한다. 같은 값이면 아무것도 하지 않는다(할당을 아낀다).
pub fn rememberAgentSession(self: *AppSession, identity: []const u8) void {
    if (identity.len == 0) return;
    const remembered = self.last_agent_session orelse "";
    if (std.mem.eql(u8, remembered, identity)) return;
    const owned = self.allocator.dupe(u8, identity) catch return;
    if (self.last_agent_session) |old_sid| self.allocator.free(old_sid);
    self.last_agent_session = owned;
    self.workspaceChanged(.agent_session); // 창 상태다(AT7) — 체크포인트가 `last-agent-session` 을 적는다
}

/// 목록·비교가 볼 **세션 신원**. 활성 Term 에 에이전트가 있으면 그것이고, 없으면 **직전에 본 세션**이다.
///
/// 폴백이 필요한 이유는 diff 다: 턴 목록에서 파일을 클릭하면 활성 Term 이 파일 Term 이 되어 신원이 비는데,
/// 사용자는 **그 diff 를 보면서 목록을 봐야 한다.** 활성만 보면 그 순간 목록과 비교 기준이 함께 사라진다
/// (적대적 검증 4회차 — 통합 테스트가 잡았다). [§3.5](../../../docs/editor-surface-dock.md)가 저장소 판정에
/// «직전에 목록을 읽은 저장소» 를 2순위로 두는 것과 같은 규율이다.
///
/// **조회가 한 자리인 것이 중요하다.** 처음에는 화면 쪽에만 폴백을 넣었는데, 비교 기준을 만드는 이쪽
/// 경로가 여전히 활성만 보아 diff 를 열면 턴 범위가 비었다.
pub fn activeOrLastSessionIdentity(self: *AppSession) []const u8 {
    if (self.surface_initialized) {
        const live = sessionIdentityFor(self, term_ops.activeSurface(self).id);
        if (live.len > 0) {
            rememberAgentSession(self, live);
            return live;
        }
    }
    return self.last_agent_session orelse "";
}

/// 어느 링에도 **가리켜지지 않는** 그림자 사본을 해제한다(계약 §4.4).
///
/// **「지우는 호출」로 두지 않는 이유**: 턴이 사라지는 길이 넷이고 호출 방식은 셋을 흘린다.
/// ⑴ `Ring.push` 가 8칸을 넘겨 덮는다 ⑵ `RingMap.victim()` 이 세션을 통째로 밀어낸다
/// ⑶ `ringFor` 가 저장소 전환에 링을 **대입 한 줄로** 갈아 끼운다(호출을 끼울 자리가 없다)
/// ⑷ `push` 가 dedup 으로 거절한다(봉인·발급 **직후**라 그 순간 고아가 된다).
///
/// 넷을 질문 하나로 덮는다 — 「이 사본을 아직 가리키는 스냅샷이 있나」. 규모는 세션 8 × 링 8 = 64라
/// 매 수확마다 돌려도 공짜다.
pub fn sweepTurnCaptures(self: *AppSession) void {
    var live: [maru.session.turn_snapshot.max_sessions * maru.session.turn_snapshot.capacity + 1]u64 = undefined;
    var n: usize = 0;
    // ⚠️ **아직 링에 없지만 살아 있는 것이 하나 있다.** 봉인된 사본은 `submitSnapshot` 이 받아들여진 뒤
    // **harvest 가 돌 때까지** 링에 안 들어간다(git worker 가 tree 를 뜨는 동안). 그 창에 다음 턴이
    // 끝나면 sweep 이 **아직 쓸 사본을 해제**하고, 그 뒤 harvest 가 그 id 로 push 해도
    // `sealedTurn` 이 null 이라 그 턴의 `✎` 와 셸 고지가 **조용히 사라진다.**
    //
    // 그래서 요청 중인 id 를 살아 있는 것으로 친다 — `turn_snapshot_session`·`_repo`·`_key` 를 요청
    // 시점에 붙들어 두는 것과 **같은 규율**이다(수확 때 다시 만들지 않는다).
    if (self.turn_snapshot_capture != 0) {
        live[n] = self.turn_snapshot_capture;
        n += 1;
    }
    for (&self.turn_rings.entries) |*entry| {
        if (entry.used == 0) continue;
        var back: usize = 0;
        while (back < entry.ring.len) : (back += 1) {
            const snap = entry.ring.nth(back) orelse break;
            if (snap.capture_id == 0) continue;
            if (n == live.len) break;
            live[n] = snap.capture_id;
            n += 1;
        }
    }
    self.turn_captures.sweep(self.allocator, live[0..n]);
}

/// 그 surface 의 **provider 세션 신원**(없으면 빈 슬라이스). 링의 키다(§6.1 AT0).
///
/// 훅 모드에서는 `applyHookEvent` → `adoptHookSessionIdentity` 가 payload 의 `session_id` 로 채워 두므로
/// 턴이 끝나는 순간 이미 있다(AT1).
/// 관측 모드에서는 자식 프로세스 env 폴링에 기대는데 그 창을 대부분 놓치므로(1초 폴링 ↔ 짧은 도구)
/// 비어 있는 것이 정상이다 — 그때는 링을 만들지 않는다.
pub fn sessionIdentityFor(self: *AppSession, surface_id: u64) []const u8 {
    for (self.tabs.items) |tab| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items) |term| {
                if (term.surface.id == surface_id) return agent_ops.primaryHookSlot(self, term).transcript.identity(); // pane 슬롯이 있으면 최근 pane(RA7)
            }
        }
    }
    return "";
}

fn agentKindForSurface(self: *AppSession, surface_id: u64) app_session_mod.AgentKind {
    for (self.tabs.items) |tab| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items) |term| {
                if (term.surface.id == surface_id) return term.agent_kind;
            }
        }
    }
    return .none;
}

/// `repoRootFor`의 walk-up을 저주기로 캐시한다. **매 프레임 도는 경로이기 때문**이다: `repoRootFor`는 루트까지
/// 올라가며 경로 구성요소마다 `access(2)`를 한 번씩 쓴다(깊은 cwd면 호출당 여덟 번쯤). tick이 이걸 프레임마다
/// 돌리면 blocking syscall이 초당 수천 번이 되어 프레임 페이싱과 배터리를 갉는다.
///
/// 캐시 키는 cwd 문자열이고, cwd가 그대로여도 `proc_cwd_poll_interval_ns`마다 다시 걷는다 — 같은 폴더에서
/// `git init`을 하면 답이 바뀌므로 영구 캐시는 틀린다. 이 주기가 그 반영 지연의 상한이다.
///
/// 결과는 항상 cwd의 **접두**다(walk-up이 상위로만 간다). 그래서 root를 따로 저장하지 않고 길이만 들고 있는다.
fn repoRootForCached(self: *AppSession, cwd: []const u8, buf: []u8) ?[]const u8 {
    const now = std.Io.Clock.awake.now(self.io).nanoseconds;
    const same_cwd = self.repo_root_cwd_len == cwd.len and
        std.mem.eql(u8, self.repo_root_cwd_buf[0..self.repo_root_cwd_len], cwd);
    if (!same_cwd or now - self.repo_root_walked_ns >= proc_cwd_poll_interval_ns) {
        self.repo_root_walked_ns = now;
        self.repo_root_cwd_len = 0;
        self.repo_root_len = 0;
        if (cwd.len <= self.repo_root_cwd_buf.len) {
            @memcpy(self.repo_root_cwd_buf[0..cwd.len], cwd);
            self.repo_root_cwd_len = cwd.len;
            var probe: [std.fs.max_path_bytes]u8 = undefined;
            if (repoRootFor(cwd, &probe)) |root| {
                // **접두임을 확인하고서만 길이로 줄인다.** walk-up이 상위로만 가므로 접두인 것이 맞지만,
                // 그 가정이 틀리면 `cwd[0..len]`은 조용히 **실재하는 다른 디렉터리**가 되어 남의 저장소를
                // 보여 준다. 가정을 검사로 바꾼다 — 어긋나면 캐시하지 않고 이번 답만 그대로 쓴다.
                if (root.len <= cwd.len and std.mem.eql(u8, root, cwd[0..root.len])) {
                    self.repo_root_len = root.len;
                } else {
                    self.repo_root_cwd_len = 0; // 캐시 무효 — 다음 호출도 직접 걷는다
                    if (root.len > buf.len) return null;
                    @memcpy(buf[0..root.len], root);
                    return buf[0..root.len];
                }
            }
        }
    }
    if (self.repo_root_len == 0 or self.repo_root_len > buf.len) return null;
    @memcpy(buf[0..self.repo_root_len], self.repo_root_cwd_buf[0..self.repo_root_len]);
    return buf[0..self.repo_root_len];
}

/// 목록 모델을 만든다. **렌더·포인터·스크롤 상한이 전부 이 함수를 지난다** — 각자 `scm_view.build`를
/// 부르던 동안에는 인자 하나만 어긋나도 그린 자리와 눌리는 자리가 갈렸다(입력을 한 곳에서 고른다).
///
/// **증감의 출처는 셋이다**: 행은 자기가 선 섹션의 범위(`--cached` / 작업트리)를 쓰고, 요약 줄의 합계만
/// `HEAD ↔ 작업트리` 한 범위에서 낸다 — 두 섹션의 numstat을 더하면 `MM` 파일이 두 번 세어진다.
///
/// **합계의 폴백 조건이 "출력이 비었나"가 아니라 "unborn인가"인 이유**(적대적 검증 2026-08-14): 평범한
/// 저장소에서 `numstat_head`가 실패해도 출력은 똑같이 비어 있다. 빈 값으로 갈아타면 **index 기준 숫자를
/// HEAD 기준인 척** 보여 준다 — 사용자는 커밋 직전에 그 숫자를 본다.
pub fn buildScmModel(self: *AppSession, out: []scm_view.Row, scratch: []u8) ?scm_view.Model {
    const result = self.git_result orelse return null;
    const total = if (maru.session.git_status.parseHead(result.status).unborn)
        result.numstat_staged
    else
        result.numstat_head;
    // **잘림은 모델까지 간다.** 플래그를 여기서 삼키면 화면이 "변경이 없다"와 같은 모습이 되는데 원인은 정반대다.
    // **마커 판정도 모델까지 간다**(S4). 판정을 못 했으면 `null` — 충돌 행은 전부 `→` 다.
    return scm_view.buildWithMarkers(
        result.status,
        if (result.conflict_scan_ok) result.conflict_markers else null,
        result.numstat_staged,
        result.numstat_worktree,
        total,
        self.scm_collapsed,
        self.scm_expanded,
        result.truncated,
        out,
        scratch,
    );
}

/// **셀 그리드 히트테스트(`scmRowAt`·`scmRowAtIndex`·`scmTotalRows`)는 P1b에서 제거했다.** 좌표를 행
/// 인덱스로 바꾸는 일은 이제 published component tree 하나가 하고(`scm_dock.zig`), 그 tree가 렌더와
/// 같은 기하를 쓴다 — 두 곳이 각자 행 높이를 곱하던 것이 "그린 자리와 눌리는 자리"가 어긋난 원인이었다.
/// 그 행이 가리키는 비교를 연다. 경로는 저장소 루트 기준이므로 절대경로를 만들어 Term identity로 쓴다.
pub fn openDiffForScmRow(self: *AppSession, repo_override: ?[]const u8, row: scm_view.FileRow) void {
    // git 출력이 이상하거나 우리 파싱이 어긋나면 루트 밖 경로가 여기까지 올 수 있다. **여는 단계에서** 막는다 —
    // 백엔드도 같은 판정을 하지만, 열지 말아야 할 것으로 Term을 만들면 사용자에게 빈 화면이 남는다(§6 심층 방어).
    if (!maru.session.repo_path.isSafeRelative(row.path)) {
        self.showNoticeKey(.git_path_outside_repo);
        return;
    }
    // **목록을 읽은 그 저장소**를 쓴다. 여기서 다시 구하면 첫 diff가 열린 뒤 활성 Term이 웹 Term이라
    // cwd 폴백이 빈 값을 보고 null이 되어 두 번째 행부터 조용히 무시된다(손 확인에서 그랬다).
    var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
    // **그 행이 선 저장소**를 쓴다(②d — 목록에 저장소가 여럿이고 비활성 저장소도 파일 줄을 낸다).
    // 없으면 목록을 읽은 그 저장소로 떨어진다: 여기서 다시 구하면 첫 diff가 열린 뒤 활성 Term이 웹
    // Term이라 cwd 폴백이 빈 값을 보고 null이 되어 두 번째 행부터 조용히 무시된다(손 확인에서 그랬다).
    const repo = repo_override orelse self.git_repo orelse (gitRepoRoot(self, &repo_buf) orelse return);
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ repo, row.path }) catch return;
    // 하위 모듈은 텍스트 비교가 없다(커밋 포인터라 blob이 없고 작업트리 쪽은 디렉터리다 — 실측).
    // 빈 화면을 여느니 이유를 말한다.
    if (row.submodule) {
        self.showNoticeKey(.git_submodule_no_diff);
        return;
    }
    // **섹션이 곧 기준이다**(§3.5.2 — 2026-08-14 2차 결정으로 복귀). 행이 선 그룹이 비교 범위를 정하므로
    // 위 행(스테이지된 변경)은 `HEAD ↔ index`, 아래 행(변경 사항)은 `index ↔ 작업트리`를 연다. 같은 파일이
    // 양쪽에 있어도 base가 유일성 키에 들어 서로를 덮지 않는다.
    const base: dock_panel.DiffBase = if (row.conflicted)
        .conflict
    else if (row.untracked)
        .untracked
    else switch (row.section) {
        .staged => .staged,
        .changes => .unstaged,
    };
    // rename은 왼쪽이 옛 경로다(`R` 행의 orig_path). 스테이지된 rename만 그 구분이 의미 있다.
    openDiffTerm(self, repo, abs, row.path, row.orig_path, base);
}

/// 그 충돌 행의 파일을 **편집 가능하게** 연다(S1 — docs/editor-merge-conflicts.md §5).
///
/// **비교를 여는 길(`openDiffForScmRow`)은 그대로다.** 「무엇이 충돌했나」를 보는 것과 「고치는 것」은
/// 다른 일이라 행에 길이 둘이고, 기본 클릭은 지금까지대로 비교를 연다 — 충돌 행에서만 뜨는 동작
/// 버튼이 이쪽이다. 뺏으면 「훑어본다」가 사라진다(그 결정은 그 문서 §7 ①이 든다).
///
/// **새 문서 모델을 만들지 않는다.** 작업트리의 평범한 파일이므로 탐색기가 파일을 여는 그 함수
/// (`file_panel_ops.openFilePanelPathAs`)를 그대로 탄다 — 절대경로 검사·`stat`·중복 Term 재사용·
/// 프로젝트 트리 기록이 이미 거기 있고, 여기서 다시 적으면 그 중 하나가 조용히 빠진다.
///
/// **다만 종류는 `.text`로 못박는다**(실측 2026-09-12). 확장자 분류를 그대로 쓰면 `.md`·`.svg`가 기본
/// 모드 `.read`로 열려 **렌더된 화면**이 되는데, 거기에는 `<<<<<<<` 마커가 **아예 안 보인다** — 고치러
/// 연 화면이 고칠 것을 감춘다. 충돌 해결은 언제나 원문을 본다.
///
/// **앞쪽 두 거부는 비교 경로와 같은 판정이다**(루트 밖 경로·하위 모듈). 같은 행의 두 길이 서로 다른
/// 것을 막으면, 한쪽으로 막힌 파일이 다른 쪽으로 열린다.
pub fn openEditorForScmRow(self: *AppSession, repo_override: ?[]const u8, row: scm_view.FileRow) void {
    if (!maru.session.repo_path.isSafeRelative(row.path)) {
        self.showNoticeKey(.git_path_outside_repo);
        return;
    }
    // 하위 모듈은 디렉터리다 — 열면 `stat`이 `.file`이 아니라 조용히 실패한다. 이유를 말한다.
    if (row.submodule) {
        self.showNoticeKey(.git_submodule_no_diff);
        return;
    }
    var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = repo_override orelse self.git_repo orelse (gitRepoRoot(self, &repo_buf) orelse return);
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ repo, row.path }) catch return;
    // **글로 못 고치는 것은 열지 않는다.** 이진 확장자(분류가 `null`)와 이미지·미디어·PDF는 열어 봐야
    // 편집이 없는 뷰어이고, 그 화면은 「해결하러 왔는데 아무것도 못 한다」가 된다 — 이유를 말한다.
    // 나머지(텍스트·마크다운·SVG·HTML)는 전부 **원문**으로 연다.
    const classified = maru.session.file_panel_bridge.openKindForPath(abs) orelse {
        self.showNoticeKey(.git_conflict_not_editable);
        return;
    };
    switch (classified) {
        .text, .markdown, .svg, .html => {},
        .image, .media, .pdf => {
            self.showNoticeKey(.git_conflict_not_editable);
            return;
        },
    }
    // **둘을 가른다**(§3.8 규율 — 저하는 말한다). 여기 오는 `.unsupported`는 위에서 이미 걸러졌으므로
    // 남는 것은 "열지 못했다"뿐이지만, 갈래를 지워 두면 분류가 바뀌는 날 조용히 아무 말도 안 하게 된다.
    switch (file_panel_ops.openFilePanelPathAs(self, abs, .text)) {
        // **연 Term 을 병합 모드로 세운다**(S3b-1). 화면은 아직 편집기 하나지만, 세 판을 이 시점에
        // 걸어 둬야 pane 넷(S3b-2)이 그릴 것을 들고 선다 — 그리기 전에 «누가 들고 언제 버리나»가
        // 정해져야 그 답이 그리는 코드 안으로 숨지 않는다(계약 §5 S3b).
        .opened => {
            const term = pane_ops.activePane(self).activeTerm();
            // **방금 연 그 Term 인지 확인한다.** 이미 열려 있던 Term 을 활성화한 경우에도 같은
            // 경로이므로 모드를 다시 세우는 것이 맞다 — 다른 파일이면 세우지 않는다.
            const entry = term.file_entry orelse return;
            // 정직하게: 이 대조는 **오늘 관측되지 않는다**(적대적 4·5회차 — 등가). 바로 위에서
            // `.opened` 를 받았으면 활성 Term 이 그 파일이기 때문이다. 그래도 두는 이유는 이 줄이
            // 없으면 여는 쪽이 「다른 pane 을 활성으로 둔다」로 바뀌는 날 **남의 Term 이 병합 모드로
            // 표시**되고, 그 사고는 화면에서만 드러나기 때문이다.
            if (!std.mem.eql(u8, entry.path, abs)) return;
            // **충돌 행일 때만 병합 모드다.** 이 함수는 오늘 `.resolve` 동작에서만 불리지만, 그
            // 사실은 **호출자 쪽 사정**이다 — 여기서 안 가르면 이 길이 하나 더 생기는 날 평범한
            // 파일이 병합 Term 으로 열린다(판정자 `MRG7` 의 대조군이 그 자리를 잡았다).
            if (!row.conflicted) return;
            editor_merge_ops.begin(self, term, repo, row.path);
        },
        .unsupported => self.showNoticeKey(.git_conflict_not_editable),
        .failed => self.showNoticeKey(.git_conflict_open_failed),
    }
}

/// 히스토리에서 고른 **커밋 하나의 파일** 비교를 연다(P4b). 커밋 OID까지 유일성 키에 넣어야 다른
/// 커밋의 같은 파일이 서로를 덮지 않는다.
pub fn openCommitDiffTerm(
    self: *AppSession,
    repo: []const u8,
    abs_path: []const u8,
    rel_path: []const u8,
    orig_rel_path: ?[]const u8,
    commit_oid: []const u8,
) void {
    openRevDiffTerm(self, .commit, repo, abs_path, rel_path, orig_rel_path, commit_oid);
}

/// 커밋 하나를 든 비교 — `.commit`(그 커밋이 바꾼 것)과 `.task`(그 커밋 ↔ 작업트리, 작업이 갈라진 자리부터 전부).
pub fn openRevDiffTerm(
    self: *AppSession,
    base: dock_panel.DiffBase,
    repo: []const u8,
    abs_path: []const u8,
    rel_path: []const u8,
    orig_rel_path: ?[]const u8,
    commit_oid: []const u8,
) void {
    if (diffTermForCommit(self, abs_path, base, commit_oid)) |existing| {
        _ = self.activateExistingFileTerm(existing);
        return;
    }
    const opened = pane_ops.openFileTermInActivePane(self, abs_path, .diff) catch return;
    const entry = opened.term.file_entry orelse return;
    entry.diff_base = base;
    self.freeDiffPaths(entry);
    entry.diff_rel_path = self.allocator.dupe(u8, rel_path) catch &.{};
    entry.diff_orig_rel_path = if (orig_rel_path) |o| (self.allocator.dupe(u8, o) catch &.{}) else &.{};
    entry.diff_repo = self.allocator.dupe(u8, repo) catch &.{};
    stampDiffRemote(self, entry, repo);
    // **이 비교가 어느 커밋인지**는 열 때 정해 들고 다닌다 — 나중에 다시 구하면 그 사이 다른 커밋을
    // 펼쳤을 때 남의 커밋을 읽는다.
    entry.diff_commit_oid = self.allocator.dupe(u8, commit_oid) catch &.{};
    self.requestDiffContent(entry);
    editor_diff_ops.markRequested(self, opened.term);
}

/// 에이전트 타임라인에서 고른 **턴 하나의 파일** 비교를 연다(P5). 유일성 키에 두 tree가 들어간다 —
/// 턴마다 다른 탭이어야 두 턴을 나란히 놓고 볼 수 있다.
pub fn openTurnDiffTerm(
    self: *AppSession,
    repo: []const u8,
    abs_path: []const u8,
    rel_path: []const u8,
    orig_rel_path: ?[]const u8,
    base_tree: []const u8,
    head_tree: []const u8,
) void {
    if (diffTermForTurn(self, abs_path, base_tree, head_tree)) |existing| {
        _ = self.activateExistingFileTerm(existing);
        return;
    }
    const opened = pane_ops.openFileTermInActivePane(self, abs_path, .diff) catch return;
    const entry = opened.term.file_entry orelse return;
    entry.diff_base = .turn_range;
    self.freeDiffPaths(entry);
    entry.diff_rel_path = self.allocator.dupe(u8, rel_path) catch &.{};
    entry.diff_orig_rel_path = if (orig_rel_path) |o| (self.allocator.dupe(u8, o) catch &.{}) else &.{};
    entry.diff_repo = self.allocator.dupe(u8, repo) catch &.{};
    stampDiffRemote(self, entry, repo);
    entry.diff_commit_oid = self.allocator.dupe(u8, base_tree) catch &.{};
    entry.diff_right_oid = self.allocator.dupe(u8, head_tree) catch &.{};
    self.requestDiffContent(entry);
    editor_diff_ops.markRequested(self, opened.term);
}

/// 같은 파일이라도 **턴이 다르면 다른 탭**이다(커밋과 같은 규율).
pub fn diffTermForTurn(self: *AppSession, abs_path: []const u8, base_tree: []const u8, head_tree: []const u8) ?*Term {
    for (self.tabs.items) |tab| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items) |term| {
                const entry = term.file_entry orelse continue;
                if (entry.kind != .diff or entry.diff_base != .turn_range) continue;
                if (!std.mem.eql(u8, entry.diff_commit_oid, base_tree)) continue;
                if (!std.mem.eql(u8, entry.diff_right_oid, head_tree)) continue;
                if (std.mem.eql(u8, entry.path, abs_path)) return term;
            }
        }
    }
    return null;
}

/// 소스 컨트롤 행을 눌렀을 때 그 비교를 여는 지점. **유일성 키는 `(경로, kind, base)`**라 같은 파일의
/// 스테이지·미스테이지 diff가 서로를 덮지 않는다(docs/editor-surface-dock.md §3.5).
pub fn openDiffTerm(
    self: *AppSession,
    repo: []const u8,
    abs_path: []const u8,
    rel_path: []const u8,
    orig_rel_path: ?[]const u8,
    base: dock_panel.DiffBase,
) void {
    if (diffTermFor(self, abs_path, base)) |existing| {
        _ = self.activateExistingFileTerm(existing);
        return;
    }
    const opened = pane_ops.openFileTermInActivePane(self, abs_path, .diff) catch return;
    const entry = opened.term.file_entry orelse return;
    entry.diff_base = base;
    // 옛 값이 있으면 먼저 푼다 — 대입만 하면 그 할당이 회수 불가가 된다(리뷰에서 잡힌 누수).
    self.freeDiffPaths(entry);
    entry.diff_rel_path = self.allocator.dupe(u8, rel_path) catch &.{};
    // rename은 왼쪽이 **옛 경로**다. 새 경로로 `HEAD:`를 읽으면 그 blob이 없어 비교가 통째로 실패한다.
    entry.diff_orig_rel_path = if (orig_rel_path) |o| (self.allocator.dupe(u8, o) catch &.{}) else &.{};
    // **저장소 루트는 호출자에게서 받는다.** 여기서 다시 구하면 방금 활성화된 diff 웹 Term의 cwd(빈 값)를 보고
    // null이 되어 영영 실패로 굳는다(리뷰에서 잡힌 결함) — 목록을 만든 그 루트를 그대로 쓴다.
    entry.diff_repo = self.allocator.dupe(u8, repo) catch &.{};
    stampDiffRemote(self, entry, repo);
    self.requestDiffContent(entry);
    // 재시도 창(6초)은 **요청 시점**부터 흐른다. 네이티브가 아니면 무동작이다.
    editor_diff_ops.markRequested(self, opened.term);
}

pub fn diffTermFor(self: *AppSession, abs_path: []const u8, base: dock_panel.DiffBase) ?*Term {
    return diffTermForCommit(self, abs_path, base, "");
}

/// 위와 같되 **커밋 기준은 그 커밋까지** 본다(P4b 적대적 검증).
///
/// 유일성 키가 `(경로, kind, base)`뿐이면 **다른 커밋의 같은 파일이 같은 탭을 재사용**한다 — 사용자는
/// 방금 누른 커밋을 눌렀는데 앞서 본 커밋의 내용을 보게 된다. 커밋마다 다른 탭이어야 두 커밋을 나란히
/// 놓고 볼 수도 있다.
pub fn diffTermForCommit(self: *AppSession, abs_path: []const u8, base: dock_panel.DiffBase, commit_oid: []const u8) ?*Term {
    for (self.tabs.items) |tab| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items) |term| {
                const entry = term.file_entry orelse continue;
                if (entry.kind != .diff or entry.diff_base != base) continue;
                if ((base == .commit or base == .task) and !std.mem.eql(u8, entry.diff_commit_oid, commit_oid)) continue;
                if (std.mem.eql(u8, entry.path, abs_path)) return term;
            }
        }
    }
    return null;
}

/// term의 git 브랜치(owned 캐시). 그 surface의 cwd(OSC 7)가 바뀌었을 때만 .git/HEAD를 walk-up해 재계산한다
/// (사이드바는 매 프레임 빌드되므로 fs 읽기를 cwd 변경으로 게이트). 없으면 null. 반환은 term 소유(다음 cwd 변경/
/// teardown까지 유효). 파생값이라 영속 안 함 — restore가 cwd에서 재도출.
pub fn termGitBranch(self: *AppSession, term: *Term) ?[]const u8 {
    // 관측만 보던 자리다. 이제 소스 컨트롤·탐색기와 **같은 2단 규칙**을 쓴다 — 그래야 같은 화면에서 목록은
    // 저장소를 찾았는데 사이드바 카드만 브랜치를 못 찾는 일이 없다. `termCwd`가 관측 refresh와 원격 가드를
    // 모두 맡으므로 여기서 다시 하지 않는다.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = termCwd(self, term, &buf) orelse "";
    return termGitBranchForCwd(self, term, cwd);
}

/// 브랜치 캐시의 **백스톱** 주기. 이 값이 갱신의 1차 수단이 아니다 — `.git` 변경 이벤트가 1차이고
/// (`invalidateTermGitBranches`), 이 주기는 **그 이벤트가 닿지 않는 저장소**를 위한 마지막 그물이다: 터미널만
/// 그 폴더에 있고 탐색기 root도 SCM 뷰도 아닌 저장소는 감시 대상이 아니라 이벤트가 오지 않는다.
///
/// 그래서 `proc_cwd_poll_interval_ns`(0.5초)보다 훨씬 길게 잡는다. 사이드바는 매 프레임, **term마다** 이 경로를
/// 부르므로 짧은 주기는 tick 귀속 blocking FS(walk-up `access` + `.git/HEAD` open/read/alloc)를 term 수만큼
/// 만든다 — `docs/performance-budget.md`가 FS를 tick 귀속 0으로 지향하는 것과 반대 방향이다.
pub const git_branch_backstop_interval_ns: i128 = 5 * std.time.ns_per_s;

/// `.git` 이벤트가 앞당기는 재계산의 **하한**. 이벤트 하나하나를 즉시 재계산으로 바꾸면 rebase·대량 checkout이
/// `.git`을 수백 번 건드리는 동안 프레임마다 term 수만큼 fs를 읽는다(폴링보다 나빠진다). `refreshGitStatus`가
/// in-flight 가드로 이벤트 몰림을 흡수하는 것과 같은 규율이다.
pub const git_branch_event_floor_ns: i128 = 200 * std.time.ns_per_ms;

/// `.git`이 바뀌었다 — 모든 term의 브랜치 캐시 만료를 **앞당긴다**(갱신의 1차 경로).
///
/// `git checkout`은 cwd를 바꾸지 않으므로 OSC 7으로는 감지되지 않고, 브랜치가 든 `.git/HEAD`만 바뀐다. 그 변경은
/// 이미 `fileTreeChanged`로 들어와 SCM 목록을 다시 읽게 하고 있었다 — 같은 신호를 브랜치 표시에도 연결해 두
/// 표시가 **같은 이벤트로** 움직이게 한다(그러지 않으면 목록은 갱신됐는데 상태바만 옛 브랜치가 남는다).
///
/// 값을 0으로 밀지 않는 이유는 `git_branch_event_floor_ns` 주석에 있다.
pub fn invalidateTermGitBranches(self: *AppSession) void {
    const now = std.Io.Clock.awake.now(self.io).nanoseconds;
    const target = now - git_branch_backstop_interval_ns + git_branch_event_floor_ns;
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        // **앞당기기만 한다.** 이미 더 이른 만료(오래 안 읽은 term·아직 안 읽은 0)를 이 값으로 덮으면 이벤트가
        // 오히려 갱신을 **늦춘다** — 무효화가 지연 장치가 되는 역전이다.
        if (term.git_branch_polled_ns > target) term.git_branch_polled_ns = target;
    };
    self.metal_dirty = true; // 다음 프레임에 다시 그려야 새 브랜치가 보인다
}

/// 이미 확보한 runtime observation `cwd`로 git 브랜치 캐시를 계산한다. blocking .git/HEAD 읽기와 runtime 관측을
/// 분리하며, sidebar와 control-plane이 이 단일 파생 경로를 공유한다. 캐시 키·재계산 로직은 단일 출처(재구현 금지).
pub fn termGitBranchForCwd(self: *AppSession, term: *Term, cwd: []const u8) ?[]const u8 {
    if (cwd.len == 0) return null;
    // 원격 cwd에는 로컬 `.git`이 없다. 읽어 봐야 항상 실패인데다, 같은 경로가 로컬에도 우연히 있으면 **엉뚱한
    // repo의 브랜치**를 원격 세션 카드에 붙인다. 그래서 파일을 열기 전에 끊는다(ssh-integration.md §9.4).
    if (app_session_mod.termCwdIsRemote(term)) return null;
    const now = std.Io.Clock.awake.now(self.io).nanoseconds;
    if (term.git_branch_cwd) |c| {
        // 캐시 적중은 **cwd가 같고 백스톱 주기 안일 때만**이다. cwd만 키로 쓰면 같은 폴더에서 일어난 변화가
        // 영영 반영되지 않는다 — `git checkout`으로 브랜치를 바꿔도, `git init`으로 저장소를 만들어도, 저장소를
        // 지워도 cwd는 그대로다(마지막 경우가 실제로 드러났다: 도크는 "git 저장소가 아닙니다"인데 상태바는 옛
        // 브랜치를 계속 표시).
        //
        // **갱신의 1차 경로는 이 주기가 아니라 `.git` 변경 이벤트**(`invalidateTermGitBranches`)다. 사이드바는
        // 매 프레임, term마다 이 함수를 부르므로 주기를 짧게 잡으면 그 자체가 tick 귀속 blocking FS가 된다.
        if (std.mem.eql(u8, c, cwd) and now - term.git_branch_polled_ns < git_branch_backstop_interval_ns)
            return term.git_branch;
    }
    term.git_branch_polled_ns = now;
    // cwd 변경 또는 백스톱 만료 → 재계산(옛 캐시 해제 후 갱신).
    if (term.git_branch) |b| self.allocator.free(b);
    if (term.git_branch_cwd) |c| self.allocator.free(c);
    term.git_branch = readGitBranch(self.io, self.allocator, cwd);
    term.git_branch_cwd = self.allocator.dupe(u8, cwd) catch null;
    if (diag_gate.maruDebugEnabled()) std.log.scoped(.git).info("branch: cwd={s} -> {?s}", .{ cwd, term.git_branch });
    return term.git_branch;
}

// --- `app_session.zig`에서 함께 옮겨 온 파일 레벨 헬퍼 ---
// 이 그룹만 쓰고 허브 제품 경로는 쓰지 않는다(실측). 허브에 두면 그 pub 표면만 넓힌다.

/// cwd(OSC 7 보고)에서 부모로 올라가며 `<dir>/.git/HEAD`를 찾아 git 브랜치명을 도출한다(owned 슬라이스, 호출자 해제).
/// `ref: refs/heads/<branch>`면 그 branch, detached(raw SHA)면 짧게 7자. 못 찾으면 null(브랜치 표시 없음).
/// 절대 경로만, walk-up은 루트까지(깊이 128 가드). 베이스: git이 cwd부터 부모로 .git을 찾는 방식. worktree(.git가
/// gitdir: 파일)는 best-effort 미지원(.git/HEAD 못 읽으면 null) — 후속. fs 읽기는 cwd 변경 시에만(termGitBranch 캐시).
pub fn readGitBranch(io: std.Io, allocator: std.mem.Allocator, cwd: []const u8) ?[]const u8 {
    if (cwd.len == 0 or cwd.len >= std.fs.max_path_bytes or !std.fs.path.isAbsolute(cwd)) return null;
    var dir: []const u8 = cwd;
    var depth: usize = 0;
    while (depth < 128) : (depth += 1) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const head_path = std.fmt.bufPrint(&buf, "{s}/.git/HEAD", .{dir}) catch return null;
        if (std.Io.Dir.cwd().readFileAlloc(io, head_path, allocator, .limited(4096))) |data| {
            defer allocator.free(data);
            // .git/HEAD가 있으니 이미 repo 안 — 파싱 결과가 null이어도 더 올라가지 않는다.
            return if (parseGitHead(data)) |b| (allocator.dupe(u8, b) catch null) else null;
        } else |_| {}
        // ⚠️ **워크트리에서는 `.git` 이 디렉터리가 아니라 파일이다**(`gitdir: <경로>` 한 줄). 위 읽기가
        // 실패하는 것이 그 때문인데, 예전에는 그대로 **부모로 올라갔다** — 그리고 워크트리를 저장소
        // 안에 두면(`.claude/worktrees/…` 가 그 모양이다) 부모의 `.git/HEAD` 에 닿아 **성공**한다.
        // 즉 결과가 「없음」이 아니라 **남의 브랜치**였다(격리 재현 2026-09-08: 폴더는 `feature2` 인데
        // 화면은 `main`). 감시 축은 이미 이 파일을 풀어 보고 있었고(`gitWatchTarget`), 브랜치 축만
        // 그 규율 밖에 있었다.
        // **`.git` 을 한 번만 잰다**(적대적 검증 4 회차 — 읽기와 존재 확인을 따로 하면 저장소 밖
        // cwd 에서 레벨마다 syscall 이 둘씩 는다. 그 walk-up 은 루트까지 갈 수 있다).
        switch (dotGitKind(io, dir)) {
            // 없으면 여기가 저장소 루트가 아니다 — 위로 간다.
            .missing => {},
            // 파일이면 **워크트리**다: 포인터를 풀어 그 HEAD 를 읽는다.
            .file => return readGitDirHead(io, allocator, dir, &buf),
            // 디렉터리인데 위에서 `HEAD` 를 못 읽었다 = 이 저장소의 답이 **없다**.
            //
            // **여기서 멈추는 것이 이 수정의 절반이다.** 더 올라가면 부모 저장소의 브랜치를 말하게
            // 된다 — 「모른다」와 「남의 값」은 다르고 뒤엣것이 훨씬 나쁘다(§9.4 가 원격 축에서 막아
            // 둔 그 함정과 같은 결).
            .directory => return null,
        }
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (parent.len >= dir.len) return null; // 진전 없음(루트 도달)
        dir = parent;
    }
    return null;
}

/// 워크트리의 `.git` **파일**을 풀어 그 git 디렉터리의 `HEAD` 를 읽는다. 아니면 null.
///
/// **경로 해석은 `repo_path.gitDirFromDotGitFile` 하나가 소유한다** — 감시 축이 쓰는 그 함수다.
/// 두 벌로 두면 「감시는 워크트리를 아는데 브랜치는 모른다」 같은 어긋남이 다시 생긴다.
fn readGitDirHead(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: []const u8,
    buf: []u8,
) ?[]const u8 {
    var dot_git_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dot_git = std.fmt.bufPrint(&dot_git_buf, "{s}/.git", .{dir}) catch return null;
    // 디렉터리면 읽기가 실패한다 — 그게 일반 저장소이고, 그때는 이 갈래가 아니다.
    const content = std.Io.Dir.cwd().readFileAlloc(io, dot_git, allocator, .limited(4096)) catch return null;
    defer allocator.free(content);
    var git_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const git_dir = maru.session.repo_path.gitDirFromDotGitFile(content, dir, &git_dir_buf) orelse return null;
    const head_path = std.fmt.bufPrint(buf, "{s}/HEAD", .{git_dir}) catch return null;
    const data = std.Io.Dir.cwd().readFileAlloc(io, head_path, allocator, .limited(4096)) catch return null;
    defer allocator.free(data);
    return if (parseGitHead(data)) |b| (allocator.dupe(u8, b) catch null) else null;
}

/// 이 폴더의 `.git` 이 무엇인가 — walk-up 의 세 갈래를 한 번의 `stat` 으로 가른다.
///
/// **심링크는 따라간다.** `.git` 이 링크면 가리키는 실체(디렉터리든 워크트리 포인터 파일이든)가
/// 곧 답이고, 링크 자신은 답이 아니다.
const DotGitKind = enum { missing, file, directory };

fn dotGitKind(io: std.Io, dir: []const u8) DotGitKind {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dot_git = std.fmt.bufPrint(&buf, "{s}/.git", .{dir}) catch return .missing;
    const st = std.Io.Dir.cwd().statFile(io, dot_git, .{}) catch return .missing;
    return if (st.kind == .file) .file else .directory;
}

// --- `app_session.zig`에서 함께 옮겨 온 파일 레벨 헬퍼 ---
// 이 그룹만 쓰고 허브 제품 경로는 쓰지 않는다(실측). 허브에 두면 그 pub 표면만 넓힌다.

/// `.git/HEAD` 내용에서 브랜치명을 뽑는 순수 파서(입력 슬라이스 참조 반환 — 할당 없음). `ref: refs/heads/<branch>`면
/// branch, detached(raw SHA ≥7 hex)면 짧게 7자, 그 외(빈 ref·쓰레기)면 null. readGitBranch가 fs 읽은 뒤 호출·dupe.
pub fn parseGitHead(content: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, content, &std.ascii.whitespace);
    const ref_prefix = "ref: refs/heads/";
    if (std.mem.startsWith(u8, trimmed, ref_prefix)) {
        const branch = trimmed[ref_prefix.len..];
        return if (branch.len == 0) null else branch;
    }
    return if (isHexStr(trimmed) and trimmed.len >= 7) trimmed[0..7] else null;
}

// --- `app_session.zig`에서 함께 옮겨 온 파일 레벨 헬퍼 ---
// 이 그룹만 쓰고 허브 제품 경로는 쓰지 않는다(실측). 허브에 두면 그 pub 표면만 넓힌다.

pub fn isHexStr(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return s.len > 0;
}
