//! 새 작업을 띄우고, 끝나면 정리한다. 이름·경로·실행 인자 같은 순수한 규칙은 `maru.session.task_launch` 에 있다.
//!
//! 정리의 약속: **아무것도 잃지 않는다.** `git worktree remove` 에 `--force` 를 주지 않는다 — 저장 안 한 변경이나 추적 안 된 파일이
//! 있으면 git 이 거절해 폴더가 남는다. 합쳐졌는지 모르는 커밋이 있으면 브랜치가 남는다(`pure.forget_script`). 지워지는 것은
//! 변경이 없는 폴더와 그 안의 `.gitignore` 된 산출물(빌드 캐시 등)뿐이다. 우리가 복사해 준 무시된 파일(`.env`)을 여기서 고쳤으면 그것은
//! 이 폴더에만 있으므로 역시 남긴다(`.checking`).
const std = @import("std");
const maru = @import("maru");
const root = @import("../app_session.zig");
const format_process = @import("../format_process.zig");
const git_backend = @import("../git_backend.zig");
const git_ops = @import("git.zig");
const pane_ops = @import("pane.zig");
const scm_dock = @import("scm_dock.zig");
const sidebar_ops = @import("sidebar.zig");
const tab_ops = @import("tab.zig");
const task_chief = @import("task_chief.zig");
const task_leftover = @import("task_leftover.zig");
const task_merge = @import("task_merge.zig");
const task_setup = @import("task_setup.zig");
const term_ops = @import("term.zig");
const pure = maru.session.task_launch;
const remote = @import("task_remote.zig");
const setup_rules = maru.session.task_setup;
const AppSession = root.AppSession;
const Term = root.Term;
const PathBuf = [std.fs.max_path_bytes]u8;

/// 아래 두 목록은 창보다 오래 살고 **모든 창이 함께 본다**(메인 스레드에서만 만진다 — 잠금이 없다).
const gpa = std.heap.smp_allocator;

pub const Provider = maru.agent_role.Provider;
/// 어디서 돌리나: `worktree` = 저장소 옆에 새 폴더와 브랜치를 만든다, `here` = 지금 폴더 그대로.
pub const Place = enum { worktree, here };
pub const Request = struct {
    /// 사용자가 적은 할 일(비면 AI 만 띄운다).
    prompt: []const u8,
    provider: Provider,
    place: Place,
    /// 이 프로젝트 폴더에서(주 저장소 루트이거나, 저장소가 아니면 그 폴더). null 이면 지금 보고 있는 터미널의 자리다.
    at: ?[]const u8 = null,
    ssh: ?remote.Target = null,
    /// 작업의 이름. 비면 할 일 글에서 짓는다.
    title: []const u8 = "",
    /// 이 작업만의 모델과 effort. 비면 설정(`agent.task-*`), 그것도 비면 평소대로다.
    pick: maru.session.task_chief.Pick = .{},
};

/// 새 작업이 돌 프로젝트 폴더 — 활성 터미널의 git 저장소 루트(연결된 worktree 안이면 **주 저장소** 루트). git 저장소가 아니면
/// 터미널의 폴더 그대로이고 `is_repo=false`(그때 독립 폴더를 만들 수 없다).
pub const Project = struct { path: []const u8, name: []const u8, is_repo: bool };
pub fn project(self: *AppSession, buf: []u8) ?Project {
    var cwd_buf: PathBuf = undefined;
    const cwd = activeCwd(self, &cwd_buf) orelse return null;
    var repo_buf: PathBuf = undefined;
    const repo = mainRepo(self, cwd, &repo_buf);
    const source = repo orelse cwd;
    if (source.len > buf.len) return null;
    @memcpy(buf[0..source.len], source);
    const path = buf[0..source.len];
    const base = std.fs.path.basename(path);
    return .{ .path = path, .name = if (base.len == 0) path else base, .is_repo = repo != null };
}

/// 작성창의 표시와 실제 실행이 똑같은 원격 대상 판정을 쓴다. 원격이라는 사실을
/// 안 뒤 연결이나 폴더를 확인할 수 없을 때는 로컬 작업으로 바꾸지 않는다.
pub fn currentRemote(self: *AppSession, a: std.mem.Allocator) !?remote.Target {
    if (self.tabs.items.len == 0) return null;
    const term = term_ops.cwdSourceTerm(self) orelse return null;
    term_ops.refreshTermObservation(self, term, false, false);
    if (root.termCwdIsRemote(term)) return try remote.resolve(a, .{ .owner = self, .term = term });
    if (term.task.chief) {
        if (@import("project_view.zig").filterOf(self)) |filter| {
            const name = try task_chief.nameOf(filter, a) orelse return error.NoSuchProject;
            return remote.named(a, name);
        }
    }
    return null;
}

/// 새 워크스페이스에 AI 를 띄운다. 느린 일(git worktree add)은 그 터미널 안에서 돈다 — 화면을 멈추지 않는다.
pub fn start(self: *AppSession, request: Request) !void {
    _ = try begin(self, request);
}

/// 위와 같고, 새로 뜬 터미널의 번호를 돌려준다.
pub fn begin(self: *AppSession, request: Request) !u64 {
    if (self.tabsBlocked()) return error.TabsBlocked;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = &self.loaded_config.config;

    const ssh = if (request.at == null and request.ssh == null) try currentRemote(self, a) else request.ssh;
    if (ssh != null and request.place != .here) return error.RemoteWorktreeUnavailable;
    const name = if (request.title.len > 0) request.title else request.prompt;
    var place_buf: PathBuf = undefined;
    var launch: pure.Launch = .{
        .folder = "",
        .provider = request.provider,
        .prompt = request.prompt,
        .shell = root.resolveConfiguredShell(config.shell.command),
        .failed_text = maru.i18n.t(.task_folder_add_failed),
    };
    switch (request.place) {
        .here => launch.folder = if (ssh) |target| target.cwd else request.at orelse activeCwd(self, &place_buf) orelse return error.NoFolder,
        .worktree => {
            const repo = if (request.at) |at| at: {
                break :at mainRepo(self, at, &place_buf) orelse return error.NotRepository;
            } else active: {
                const target = project(self, &place_buf) orelse return error.NoFolder;
                break :active if (target.is_repo) target.path else return error.NotRepository;
            };
            const picked = try pickName(self, a, repo, name);
            launch.repo = repo;
            launch.folder = picked.folder;
            launch.branch = picked.branch;
            launch.setup = try task_setup.read(self, a, repo, name);
        },
    }
    // 이 프로젝트에 정해 둔 지침과 기억. 못 읽으면 없이 띄운다.
    var root_buf: PathBuf = undefined;
    const context = if (ssh) |target| blk: {
        var data = task_chief.notesAt(self, a, try remote.dir(self, a, target.dest, target.cwd));
        if (@import("task_project.zig").forRemote(self, target.dest, target.cwd)) |e| data.about = try maru.session.task_project.about(a, e, "", &.{}, false);
        break :blk data;
    } else task_chief.notes(self, a, if (launch.repo.len > 0) launch.repo else mainRepo(self, launch.folder, &root_buf) orelse launch.folder);
    launch.extra = try maru.session.task_chief.taskOptions(a, request.provider, context, .{
        .model = if (request.pick.model.len > 0) request.pick.model else if (request.provider == .codex) config.agent.task_codex_model else config.agent.task_claude_model,
        .effort = if (request.pick.effort.len > 0) request.pick.effort else config.agent.task_effort,
        .unattended = task_chief.unattended(self, request.provider),
    });
    return open(self, a, launch, .{ .ssh = ssh, .prompt = name, .cwd = if (request.place == .worktree) launch.repo else launch.folder, .reserve = request.place == .worktree });
}

/// 남은 작업 폴더에서 새 터미널을 열어 하던 대화를 잇는다.
pub fn resumeFolder(self: *AppSession, folder: []const u8, provider: Provider, name: []const u8) !void {
    if (self.tabsBlocked()) return error.TabsBlocked;
    if (!isTaskFolder(self, folder)) return error.NoFolder;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shell = root.resolveConfiguredShell(self.loaded_config.config.shell.command);
    _ = try open(self, a, .{
        .folder = folder,
        .provider = provider,
        .prompt = "",
        .shell = shell,
        .failed_text = maru.i18n.t(.task_folder_add_failed),
        .resume_args = try pure.resumeArgs(a, provider, shell, task_chief.unattended(self, provider)),
    }, .{ .prompt = name, .cwd = folder, .reserve = true, .resumed = true });
}

/// 총괄 대화의 터미널을 띄운다. 인자는 부르는 쪽(`task_chief.zig`)이 `resume_args` 에 다 지어 온다.
pub fn openChief(self: *AppSession, a: std.mem.Allocator, launch: pure.Launch, bundle: u32) !u64 {
    if (self.tabsBlocked()) return error.TabsBlocked;
    const name = if (@import("task_project.zig").get(self, bundle)) |e| e.name else maru.i18n.t(.chief_title);
    return open(self, a, launch, .{ .prompt = name, .bundle = bundle, .cwd = launch.folder, .resumed = true, .chief = true });
}

const Opening = struct {
    ssh: ?remote.Target = null,
    /// 이름을 지을 글. 할 일 글이거나, 따로 준 이름이거나, 이어 여는 폴더의 이름이다.
    prompt: []const u8,
    cwd: []const u8,
    /// 터미널이 그 폴더에 설 때까지 예약한다 — 새 이름이 겹치지 않고, 이어 여는 폴더가 「남은 폴더」에 남지 않게.
    reserve: bool = false,
    /// 하던 대화를 잇는다.
    resumed: bool = false,
    chief: bool = false,
    bundle: u32 = 0,
};

fn open(self: *AppSession, a: std.mem.Allocator, launch: pure.Launch, how: Opening) !u64 {
    const config = &self.loaded_config.config;
    var plan = try maru.agent_shell.Plan.init(a, .{ .shell = launch.shell, .argv = if (how.ssh) |target| try remote.argv(a, target, launch) else try pure.argv(a, launch) });
    defer plan.deinit();

    // 예약은 터미널이 생긴 뒤에 적는다(번호가 그 터미널의 것이다) — 실패할 수 있는 일은 그 앞에서 끝낸다.
    const reserved: ?[]u8 = if (how.reserve) try gpa.dupe(u8, launch.folder) else null;
    errdefer if (reserved) |folder| gpa.free(folder);
    try reservations.ensureUnusedCapacity(gpa, 1);

    const cfg = self.new_tab_config;
    // 새 탭은 터미널 영역 전체를 차지한다(`tab_ops.newTab` 과 같은 크기).
    const full = pane_ops.paneTermRect(self, self.termRect());
    const size = root.layout_math.gridFromRectPx(self.cell_width_px, self.cell_height_px, full.w, full.h);
    var req = root.spawnRequest(cfg, config.term, config.term_program, config.shell, config.env, self.shellIntegrationDir(), self.new_tab_ssh_bin);
    req.command = launch.shell;
    req.args = plan.args;
    req.login = true;
    if (how.ssh == null) req.cwd = how.cwd;
    req.env_overrides = try std.mem.concat(a, []const u8, &.{ req.env_overrides, plan.env });
    const tab = try tab_ops.createTab(self, req, size, cfg.queue_capacity, launch.provider.label(), @tagName(launch.provider));
    const mark = &tab.activePane().activeTerm().task;
    mark.launched = true; // AI 가 뜨기 전(폴더 만드는 중)과 끝난 뒤에도 작업 목록에 남는다
    mark.provider = switch (launch.provider) {
        .claude => .claude,
        .codex => .codex,
    };
    mark.prompted = !how.resumed and std.mem.trim(u8, launch.prompt, " \t\r\n").len > 0;
    mark.worked = how.resumed and !how.chief; // 꺼지면 처음부터가 아니라 다시 그 대화로
    mark.chief = how.chief;
    mark.bundle = how.bundle;
    if (reserved) |folder| reservations.appendAssumeCapacity(.{ .folder = folder, .surface = tab.activePane().activeTerm().surface.id });

    var title_buf: [pure.max_title_bytes]u8 = undefined;
    // 이름은 덤이다 — 못 붙여도 이미 뜬 작업을 무르지 않는다.
    tab.custom_name = self.dupeCustomName(pure.title(how.prompt, &title_buf)) catch null;
    // 총괄은 하는 말이 바뀌어도 늘 같은 이름이다 — 터미널 탭도 그렇게.
    if (how.chief) tab.activePane().activeTerm().surface.custom_name = self.dupeCustomName(how.prompt) catch null;
    sidebar_ops.rebuildSidebar(self) catch {};
    self.metal_dirty = true;
    self.workspaceChanged(.naming);
    return tab.activePane().activeTerm().surface.id;
}

/// 이 터미널이 우리가 만든 작업 폴더에서 돌고 있으면 그 폴더 경로(호출자 버퍼). 심링크를 푼 경로라 같은 폴더면 글자도 같다.
pub fn taskFolder(self: *AppSession, term: *Term, buf: []u8) ?[]const u8 {
    var cwd_buf: PathBuf = undefined;
    const cwd = standingAt(self, term, &cwd_buf) orelse return null;
    var real_buf: PathBuf = undefined;
    var dir = realPath(cwd, &real_buf) orelse return null;
    if (std.mem.indexOf(u8, dir, pure.container_suffix ++ "/") == null) return null;
    // 안쪽에 다른 저장소가 있어도 끝까지 올라간다 — 거기 선 터미널도 이 작업 폴더를 쓰고 있다.
    while (true) {
        if (isTaskFolder(self, dir)) {
            if (dir.len > buf.len) return null;
            @memcpy(buf[0..dir.len], dir);
            return buf[0..dir.len];
        }
        dir = parentOf(dir) orelse return null;
    }
}

// ── 이름 고르기 ──

/// 아직 폴더가 없는 새 작업의 자리. git 이 폴더를 만드는 것은 터미널 안에서 나중에 일어나, 거의 동시에 띄운 두 작업은 디스크만
/// 보면 같은 이름을 고른다. 폴더가 생기거나(그때부터는 디스크가 말한다) 그 터미널이 사라지면 푼다.
const Reservation = struct { folder: []u8, surface: u64 };
var reservations: std.ArrayList(Reservation) = .empty;

fn releaseReservations() void {
    var i: usize = 0;
    while (i < reservations.items.len) {
        const held = reservations.items[i];
        if (exists(held.folder) or !surfaceAlive(held.surface)) {
            gpa.free(held.folder);
            _ = reservations.swapRemove(i);
        } else i += 1;
    }
}

const Picked = struct { folder: []const u8, branch: []const u8 };

/// 폴더도 브랜치도 예약도 없는 첫 이름. 여기서 놓친 것(다른 프로그램이 그 사이 만들었다 · reftable 저장소라 파일로 안 보인다)은
/// `git worktree add` 가 거절하고, 그러면 AI 는 뜨지 않는다.
fn pickName(self: *AppSession, a: std.mem.Allocator, repo: []const u8, prompt: []const u8) !Picked {
    releaseReservations();
    var base_buf: [pure.max_slug]u8 = undefined;
    const base = pure.slug(prompt, &base_buf) orelse pure.timeSlug(localTime(self), &base_buf);
    const packed_refs = readFile(self, a, try std.fmt.allocPrint(a, "{s}/.git/packed-refs", .{repo}), 32 << 20) orelse "";
    for (0..99) |attempt| {
        var name_buf: [pure.max_name]u8 = undefined;
        const name = pure.numbered(base, attempt, &name_buf) orelse return error.NoFolder;
        var folder_buf: PathBuf = undefined;
        const folder = pure.folderPath(repo, name, &folder_buf) orelse return error.NoFolder;
        const branch = try std.fmt.allocPrint(a, pure.branch_prefix ++ "{s}", .{name});
        if (exists(folder) or exists(try std.fmt.allocPrint(a, "{s}/.git/refs/heads/{s}", .{ repo, branch }))) continue;
        if (pure.packedRefsHas(packed_refs, branch)) continue;
        for (reservations.items) |held| {
            if (std.mem.eql(u8, held.folder, folder)) break;
        } else return .{ .folder = try a.dupe(u8, folder), .branch = branch };
    }
    return error.TooManyTasks;
}

fn localTime(self: *AppSession) pure.LocalTime {
    const now: i64 = @intCast(@divFloor(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, now + scm_dock.utcOffsetAt(now))) };
    const date = seconds.getEpochDay().calculateYearDay().calculateMonthDay();
    const day = seconds.getDaySeconds();
    return .{ .month = date.month.numeric(), .day = @as(u8, date.day_index) + 1, .hour = day.getHoursIntoDay(), .minute = day.getMinutesIntoHour() };
}

// ── 정리 ──

/// 닫힌 작업 폴더 하나. 닫기를 적고(`waiting`) → 고친 복사본이 있나 보고(`checking`) → 폴더를 지우고 → 브랜치를 지운다. git 은 작업 스레드에서 돈다(`format_process`).
/// 앱이 그 사이 끝나면 여기서 그친다 — 이미 띄운 git 은 제 일을 마치고, 안 띄운 것은 폴더가 그대로 남는다.
const Cleanup = struct {
    surface: u64,
    /// 닫은 창 — 알림을 먼저 보일 곳. 그 창이 사라졌을 수 있어 `liveWindows` 와 견줄 때만 쓴다.
    origin: *AppSession,
    folder: []u8,
    noted_ms: u64,
    /// 닫을 때 이미 합쳐졌다고 확인한 커밋 — 브랜치 끝이 이것일 때만 스쿼시로 합친 브랜치도 지운다.
    landed: task_merge.Commit,
    phase: enum { waiting, checking, removing, branch } = .waiting,
    job: u64 = 0,

    fn repo(self: Cleanup) []const u8 {
        return pure.repoForFolder(self.folder).?; // `taskFolder` 가 이 모양만 낸다
    }
};
var cleanups: std.ArrayList(Cleanup) = .empty;

/// 닫힌 터미널의 프로세스가 물러날 틈 — 곧바로 지우면 AI 가 끝나며 쓰는 파일과 부딪쳐 폴더가 반만 남는다.
/// 판정자만 줄인다.
pub var settle_ms: u64 = 1500;
/// 닫기가 거절됐거나 미뤄져 터미널이 아직 있으면 이만큼 기다리고 없던 일로 한다.
const give_up_ms = 15_000;
/// `worktree remove` 는 큰 빌드 폴더를 지우느라 오래 걸린다 — 중간에 끊으면 폴더가 반만 남아 넉넉히 준다.
const git_timeout_ms = 30 * 60 * 1000;

/// 사용자가 수락한 닫기(`executeClose`) — 그 범위의 터미널을 모두 적는다. 창 이동·복원 실패·세션 호스트 분리·앱 종료는 이 길로
/// 오지 않는다.
pub fn noteClose(self: *AppSession, target: root.PendingClose) void {
    const scope = self.resolveCloseScope(target);
    // 마지막 창을 닫는 것은 곧 앱 종료다.
    if (scope == .session and self.is_last_window and self.quitsAfterLastWindowClosed()) return;
    if (target == .agent_term) switch (scope) {
        // 이 둘은 활성 자리로 풀려 다른 터미널을 가리킨다(`executeClose` 의 같은 주석) — 자리 번호로 짚는다.
        .term, .pane => {
            const at = target.agent_term;
            return noteTermClosing(self, self.tabs.items[at.tab].panes.items[at.pane].terms.items[at.term]);
        },
        else => {},
    };
    self.forEachTermInScope(scope, self, noteTermClosing);
}

/// 셸이 스스로 끝나 닫히는 터미널(`exit`·⌃D). 종료 코드 0 만 사용자가 닫은 것으로 본다 — 앱이나 Mac 이 끝나며 끊긴 셸도 0 이
/// 아닌 값으로 「끝났다」고 보고한다.
pub fn noteTermExited(self: *AppSession, term: *Term) void {
    const ended = term.rt.finish_ended orelse return;
    if (ended == .exited and ended.exited == .exited and ended.exited.exited == 0) noteTermClosing(self, term);
}

/// 사용자가 이 터미널을 닫는다 — 작업 폴더에 서 있었으면 정리할 후보로 적는다. 실제로 지울지는 터미널이 사라진 뒤
/// `pump` 가 정한다.
pub fn noteTermClosing(self: *AppSession, term: *Term) void {
    if (term.kind != .terminal or quitting()) return;
    task_chief.forgetClosed(self, term);
    var buf: PathBuf = undefined;
    const folder = taskFolder(self, term, &buf) orelse return;
    for (cleanups.items) |item| if (item.surface == term.surface.id) return;
    const owned = gpa.dupe(u8, folder) catch return;
    cleanups.append(gpa, .{ .surface = term.surface.id, .origin = self, .folder = owned, .noted_ms = root.monotonicMs(), .landed = task_merge.landed(self, term.surface.id) }) catch gpa.free(owned);
}

/// 판정자 관측: 끝나지 않은 정리 수.
pub fn pendingCleanups() usize {
    return cleanups.items.len;
}

/// 창의 tick 이 부른다. 목록은 앱 전역이라 어느 창이 불러도 같다.
pub fn pump(self: *AppSession) void {
    if (cleanups.items.len == 0 or quitting()) return;
    var i: usize = 0;
    while (i < cleanups.items.len) {
        if (advance(self, &cleanups.items[i])) {
            gpa.free(cleanups.items[i].folder);
            _ = cleanups.orderedRemove(i);
            task_leftover.markStale(); // 남았으면 「남은 폴더」에 나타난다
        } else i += 1;
    }
}

/// 한 걸음. 이 정리가 끝났으면 true.
fn advance(self: *AppSession, item: *Cleanup) bool {
    switch (item.phase) {
        .waiting => {
            const waited = root.monotonicMs() -| item.noted_ms;
            if (surfaceAlive(item.surface)) return waited > give_up_ms;
            if (waited < settle_ms) return false;
            // 같은 저장소의 git 은 한 번에 하나만 — 둘이 함께 돌면 worktree 잠금에서 하나가 진다.
            for (cleanups.items) |other| {
                if (other.phase != .waiting and std.mem.eql(u8, other.repo(), item.repo())) return false;
            }
            if (!isTaskFolder(self, item.folder) or inUse(item.folder)) return true;
            if (!onBranch(self, item.folder)) {
                notify(self, item, .task_folder_kept_changes);
                return true;
            }
            var git_dir_buf: PathBuf = undefined;
            const git_dir = linkedGitDir(self, item.folder, &git_dir_buf) orelse return true;
            var copied_buf: PathBuf = undefined;
            const copied = std.fmt.bufPrint(&copied_buf, "{s}/" ++ setup_rules.copied_name, .{git_dir}) catch return true;
            if (!exists(copied)) return remove(self, item);
            item.job = format_process.start(.{
                .argv = &.{ "/bin/sh", "-c", setup_rules.check_script, "maru-check", item.repo(), item.folder, git_dir },
                .cwd = item.folder,
                .envp = null,
                .stdin = "",
                .timeout_ms = git_timeout_ms,
            }) orelse {
                notify(self, item, .task_folder_remove_failed);
                return true;
            };
            item.phase = .checking;
            return false;
        },
        .checking => {
            const result = format_process.take(item.job) orelse return false;
            defer result.deinit();
            // 못 봤으면 잃을 것이 있는지 모른다 — 남긴다.
            if (result.outcome != .exited or result.outcome.exited.code != 0) {
                notify(self, item, .task_folder_remove_failed);
                return true;
            }
            const edited = std.mem.trimEnd(u8, result.outcome.exited.stdout, "\n");
            if (edited.len > 0) {
                const first = edited[0 .. std.mem.indexOfScalar(u8, edited, '\n') orelse edited.len];
                noticeWindow(self, item.origin).showResponseNotice(.task_folder_kept_edited, &.{ .{ .s = std.fs.path.basename(item.folder) }, .{ .s = first } });
                return true;
            }
            // 확인하는 사이에 누가 이 폴더를 다시 열었을 수 있다.
            return inUse(item.folder) or remove(self, item);
        },
        .removing => {
            const result = format_process.take(item.job) orelse return false;
            defer result.deinit();
            if (exists(item.folder)) {
                const dirty = result.outcome == .exited and
                    std.mem.indexOf(u8, result.outcome.exited.stderr, "modified or untracked files") != null;
                notify(self, item, if (dirty) .task_folder_kept_changes else .task_folder_remove_failed);
                return true;
            }
            // 마지막 작업이었으면 빈 `<저장소>.tasks` 도 거둔다. 비지 않았으면 실패하고 그대로다.
            var buf: PathBuf = undefined;
            if (sentinel(std.fs.path.dirname(item.folder).?, &buf)) |container| _ = std.c.rmdir(container);
            var branch_buf: [pure.branch_prefix.len + std.fs.max_name_bytes]u8 = undefined;
            const branch = std.fmt.bufPrint(&branch_buf, pure.branch_prefix ++ "{s}", .{std.fs.path.basename(item.folder)}) catch return true;
            item.job = runScript(item, pure.forget_script, &.{ branch, item.landed.name() }) orelse return true;
            item.phase = .branch;
            return false;
        },
        .branch => {
            // 남은 것(합쳐졌는지 모르는 커밋)은 약속대로다 — 일은 브랜치에 있고, 알릴 것이 없다.
            const result = format_process.take(item.job) orelse return false;
            result.deinit();
            return true;
        },
    }
}

/// 폴더 지우기를 시작한다. 시작하지 못해 이 정리가 끝났으면 true.
fn remove(self: *AppSession, item: *Cleanup) bool {
    item.job = runScript(item, "\"$3\" -C \"$1\" worktree remove \"$2\"", &.{item.folder}) orelse {
        notify(self, item, .task_folder_remove_failed);
        return true;
    };
    item.phase = .removing;
    return false;
}

/// 고정 스크립트를 돌린다. 인자는 주 저장소, `args`, git 차례다.
fn runScript(item: *const Cleanup, script: []const u8, args: []const []const u8) ?u64 {
    var git_buf: PathBuf = undefined;
    const git = git_backend.locate(&git_buf) orelse return null;
    // 앱이 물려받은 `GIT_*` 는 `-C` 를 이긴다 — 남으면 다른 저장소를 만진다. 저장소가 그 사이 사라졌어도 위의 다른 저장소로 올라가지
    // 않게 천장을 둔다(같은 이름의 브랜치를 거기서 지울 수 있다). 거절한 까닭을 읽으려고 말을 영어로 묶는다.
    var ceiling_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const ceiling = std.fmt.bufPrint(&ceiling_buf, "GIT_CEILING_DIRECTORIES={s}", .{std.fs.path.dirname(item.repo()) orelse "/"}) catch return null;
    const prefix = [_][]const u8{
        "/usr/bin/env", "-u",    "GIT_DIR", "-u", "GIT_WORK_TREE", "-u",   "GIT_INDEX_FILE", "-u", "GIT_COMMON_DIR",
        "LC_ALL=C",     ceiling, "/bin/sh", "-c", script,          "maru", item.repo(),
    };
    var argv: [prefix.len + 3][]const u8 = undefined;
    @memcpy(argv[0..prefix.len], &prefix);
    @memcpy(argv[prefix.len..][0..args.len], args);
    argv[prefix.len + args.len] = git;
    return format_process.start(.{ .argv = argv[0 .. prefix.len + args.len + 1], .cwd = item.repo(), .envp = null, .stdin = "", .timeout_ms = git_timeout_ms });
}

/// 이 폴더를 곧 쓰거나 지우는 중인가(터미널은 아직·이미 없다) — 「남은 폴더」에 잠깐 나타났다 사라지지 않게.
pub fn inFlight(folder: []const u8) bool {
    for (reservations.items) |held| if (std.mem.eql(u8, held.folder, folder) and surfaceAlive(held.surface)) return true;
    for (cleanups.items) |item| if (std.mem.eql(u8, item.folder, folder)) return true;
    return false;
}

/// 어느 창에든 그 폴더에 선 터미널이 남아 있나.
pub fn inUse(folder: []const u8) bool {
    for (root.liveWindows()) |window| for (window.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        var buf: PathBuf = undefined;
        if (taskFolder(window, term, &buf)) |used| if (std.mem.eql(u8, used, folder)) return true;
    };
    return false;
}

fn surfaceAlive(id: u64) bool {
    for (root.liveWindows()) |window| if (term_ops.findTermWhere(window, id, isSurface) != null) return true;
    return false;
}

fn isSurface(id: u64, term: *Term) bool {
    return term.surface.id == id;
}

/// 앱이 끝나는 중인가 — 그때 닫히는 터미널은 사용자가 닫은 것이 아니다.
fn quitting() bool {
    if (root.appQuitting()) return true;
    for (root.liveWindows()) |window| if (window.pending_app_quit_shutdown.lifecycle_raw != 0) return true;
    return false;
}

/// 알림을 보일 창 — 지금 보고 있는 창. 다른 창의 목록에서도 닫을 수 있어, 작업이 있던 창은 뒤에 숨어 있을 수 있다. 앱이 뒤에 있으면 그 작업이
/// 있던 창이고, 그 창도 닫혔으면 부른 창이다.
pub fn noticeWindow(self: *AppSession, origin: *const AppSession) *AppSession {
    var found = self;
    for (root.liveWindows()) |window| {
        if (window.window_focused and !window.is_quick and !window.devtools_window) return window;
        if (window == origin) found = window;
    }
    return found;
}

fn notify(self: *AppSession, item: *const Cleanup, key: maru.i18n.Key) void {
    // 몇 초 늦게 오는 알림이다 — 그 사이 사용자가 연 입력창·확인창을 닫지 않는다.
    noticeWindow(self, item.origin).showResponseNotice(key, &.{.{ .s = std.fs.path.basename(item.folder) }});
}

// ── 파일 ──

/// 활성 터미널이 선 폴더. 웹·편집기 탭이 활성이면 같은 pane 의 터미널을 본다.
fn activeCwd(self: *AppSession, buf: *PathBuf) ?[]const u8 {
    if (self.tabs.items.len == 0) return null;
    if (pane_ops.activePane(self).activeTerm().task.chief) return task_chief.recentFolder(self, buf);
    const cwd = standingAt(self, term_ops.cwdSourceTerm(self) orelse return null, buf) orelse return null;
    return if (kindOf(self, cwd) == .directory) cwd else null;
}

/// 터미널이 선 폴더. 세션 호스트의 터미널에서 AI 가 화면을 쥐고 있으면 `termCwd` 가 모를 수 있다(프롬프트가 없어 OSC 7 도 없고, 그
/// backend 는 커널 조회가 없다 — 대화를 이어 연 터미널이 그렇다). 모르는 채로 두면 그 AI 가 쓰는 폴더를 빈 폴더로 알고 지운다.
pub fn standingAt(self: *AppSession, term: *Term, buf: *PathBuf) ?[]const u8 {
    if (git_ops.termCwd(self, term, buf)) |cwd| return cwd;
    if (term.kind != .terminal or term.rt.terminated or root.termCwdIsRemote(term)) return null;
    return maru.pty.processCwdForPid(term.rt.observation.foreground_pgid orelse return null, buf);
}

/// `cwd` 를 담은 저장소의 주 저장소 루트. submodule·bare 저장소는 null 이다(작업 폴더를 둘 뚜렷한 자리가 없다).
pub fn mainRepo(self: *AppSession, cwd: []const u8, buf: *PathBuf) ?[]const u8 {
    var real_buf: PathBuf = undefined;
    var dir = realPath(cwd, &real_buf) orelse return null;
    while (true) {
        var path_buf: PathBuf = undefined;
        const dot_git = std.fmt.bufPrint(&path_buf, "{s}/.git", .{dir}) catch return null;
        if (kindOf(self, dot_git)) |kind| {
            if (kind != .directory) return linkedRepo(self, dir, buf);
            var head_buf: PathBuf = undefined;
            if (exists(std.fmt.bufPrint(&head_buf, "{s}/HEAD", .{dot_git}) catch return null)) return realPath(dir, buf);
        } else if (looksBare(dir)) return null;
        dir = parentOf(dir) orelse return null;
    }
}

/// git 디렉터리 자신인가(bare 저장소, 또는 `.git` 안) — 그 위에 다른 저장소가 있어도 그것은 답이 아니다.
fn looksBare(dir: []const u8) bool {
    for ([_][]const u8{ "HEAD", "objects", "refs" }) |name| {
        var buf: PathBuf = undefined;
        if (!exists(std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return false)) return false;
    }
    return true;
}

/// `.git` 이 파일인 폴더가 연결된 worktree 이면 그 주 저장소.
fn linkedRepo(self: *AppSession, dir: []const u8, buf: *PathBuf) ?[]const u8 {
    var git_dir_buf: PathBuf = undefined;
    const repo = pure.mainRepoFromGitDir(linkedGitDir(self, dir, &git_dir_buf) orelse return null) orelse return null;
    return realPath(repo, buf);
}

fn linkedGitDir(self: *AppSession, dir: []const u8, buf: *PathBuf) ?[]const u8 {
    var path_buf: PathBuf = undefined;
    const content = readFile(self, gpa, std.fmt.bufPrint(&path_buf, "{s}/.git", .{dir}) catch return null, 8192) orelse return null;
    defer gpa.free(content);
    return maru.session.repo_path.gitDirFromDotGitFile(content, dir, buf);
}

/// 우리가 만든 작업 폴더인가 — 자리(`<저장소>.tasks/<slug>`)와 `.git` 이 가리키는 주 저장소가 함께 맞아야 한다.
fn isTaskFolder(self: *AppSession, dir: []const u8) bool {
    const expected = pure.repoForFolder(dir) orelse return false;
    var buf: PathBuf = undefined;
    return std.mem.eql(u8, linkedRepo(self, dir, &buf) orelse return false, expected);
}

/// 그 worktree 가 브랜치 위에 서 있나. 아니면(detached — 커밋이 어느 브랜치에도 없을 수 있다) git 은 말없이 지우므로 우리가 남긴다.
fn onBranch(self: *AppSession, folder: []const u8) bool {
    var git_dir_buf: PathBuf = undefined;
    const git_dir = linkedGitDir(self, folder, &git_dir_buf) orelse return false;
    var path_buf: PathBuf = undefined;
    const head = readFile(self, gpa, std.fmt.bufPrint(&path_buf, "{s}/HEAD", .{git_dir}) catch return false, 8192) orelse return false;
    defer gpa.free(head);
    return std.mem.startsWith(u8, head, "ref: refs/heads/");
}

fn parentOf(dir: []const u8) ?[]const u8 {
    const parent = std.fs.path.dirname(dir) orelse return null;
    return if (parent.len < dir.len) parent else null;
}

pub fn readFile(self: *AppSession, a: std.mem.Allocator, path: []const u8, limit: usize) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(limit)) catch null;
}

pub fn kindOf(self: *AppSession, path: []const u8) ?std.Io.File.Kind {
    const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
    return stat.kind;
}

fn sentinel(path: []const u8, buf: *PathBuf) ?[*:0]const u8 {
    return (std.fmt.bufPrintSentinel(buf, "{s}", .{path}, 0) catch return null).ptr;
}

pub fn exists(path: []const u8) bool {
    var buf: PathBuf = undefined;
    return std.c.access(sentinel(path, &buf) orelse return false, std.posix.F_OK) == 0;
}

fn realPath(path: []const u8, buf: *PathBuf) ?[]const u8 {
    var path_buf: PathBuf = undefined;
    return std.mem.span(std.c.realpath(sentinel(path, &path_buf) orelse return null, buf) orelse return null);
}
