//! LSP seam 1단의 제품 쪽(docs/editor-surface-tooling.md §8.2a) — 서버 수명·신뢰 프롬프트·문서 동기화·진단 합치기·상태바 상태.
//!
//! 한 클라이언트 = `(root, 서버 실행 파일)`. 세션 tick 마다 `pump` 가 ① 죽은 자식·재시작 예약 ② 밀린 쓰기 ③ 비차단 읽기 → 프레임 →
//! JSON-RPC 갈래 ④ 열린 편집기 Term 의 동기화(didOpen / 이 프레임에 바뀐 문서의 didChange 한 번)를 돈다. 스레드는 없다 — 원격
//! 에이전트 스트리머와 같은 결이다.
//!
//! **신뢰가 먼저다.** 서버를 찾아도 그 저장소의 결정이 없으면 신뢰 시트(confirm 모달)로 묻고(`pending_confirm = .lsp_trust`), 답을
//! 앱 전역 표에 둔다(`trust_store` — 키는 실제 경로·볼륨, 파일은 Application Support). 거부한 저장소는 안 띄우고 안 묻는다 — 상태바
//! 항목을 누르면 다시 묻는다. 한 창의 결정은 다른 창에도 선다(`applyTrustChanges`), 한 저장소는 한 창만 묻는다.

const std = @import("std");
const builtin = @import("builtin");
const maru = @import("maru");
const app_session_mod = @import("../../app_session.zig");
const AppSession = app_session_mod.AppSession;
const Term = app_session_mod.Term;
const lsp_process = @import("../../lsp_process.zig");
const tool_env = @import("../../tool_env.zig");
const lsp = maru.session.editor.lsp;
const diagnostic = maru.session.editor.diagnostic;
const language = maru.session.editor.language;
const pane_ops = @import("../pane.zig");
const tab_ops = @import("../tab.zig");
const input_ops = @import("../input.zig");
const term_ops = @import("../term.zig");
const file_tree_backend = @import("../../file_tree_backend.zig");
const trust_store = @import("trust_store.zig");
const git_ops = @import("../git.zig"); // 원격 저장소의 신뢰 대상(계획 workspace-trust WT7b)
const editor_hover = @import("hover.zig");
const editor_ops = @import("mod.zig");
const editor_definition = @import("definition.zig");
const editor_signature = @import("signature.zig");
const editor_format = @import("format.zig");
const editor_save_actions = @import("save_actions.zig");
const editor_rename = @import("rename.zig");
const editor_completion = @import("completion.zig");
const editor_semantic = @import("semantic.zig");
const editor_fold_lsp = @import("fold_lsp.zig");
const editor_references = @import("references.zig");
const editor_inlay = @import("inlay.zig");
const editor_symbols = @import("symbols.zig");
const editor_highlight = @import("highlight.zig");
const editor_smart_select = @import("smart_select.zig");
const editor_code_action = @import("code_action.zig");
const external_formatter = @import("external_formatter.zig"); // 저장소 설정 감지가 보는 파일 시스템(보조 서버 §8.2u)

pub const Phase = enum {
    /// 실행 파일을 못 찾았다(PATH·통상 설치 위치) — 상태바 「설치」. 사용자 셸 환경을 못 읽었으면(`tool_env` 실패) 그렇다고 보이고
    /// 누르면 다시 읽는다.
    missing,
    /// 사용자 셸 환경을 담는 중(계획 workspace-trust WT3b) — 그동안은 「없음」을 판정하지 않는다(앱의 짧은 PATH 로 먼저 「없음」을 정해
    /// 신뢰를 묻지도 않던 것). 담으면 다시 찾는다.
    preparing,
    /// 신뢰를 묻는 중(모달이 떠 있다).
    asking,
    /// 사용자가 거부했다(기억됨) — 상태바 「거부됨 — 다시 묻기」.
    denied,
    /// 띄웠고 `initialize` 응답을 기다린다.
    starting,
    /// 연결됐다.
    ready,
    /// 죽어서 재시작을 기다린다(backoff).
    restarting,
    /// 세 번 죽었다 — 클릭으로 재시도.
    failed,
    /// 묻지 않는 root(계획 WT2b): 홈이거나 그 위(`/` 포함) — 홈의 dotfiles `.git` 이 홈 아래 모든 파일의 root 가 된다. 홈 전체를 한 번의
    /// 허락으로 열지 않는다. 클릭하면 다시 본다.
    home_root,
    /// 신뢰 결정을 잊었다(계획 WT4 「잊기」) — 서버를 내리고 묻지 않은 채 둔다. 클릭하면 묻는다(다음에 앱을 열면 열 때 묻는다).
    unasked,
    /// 묻지 않는 root(계획 WT2b): git 저장소 밖 — 가장 가까운 `.git` 이 없어 파일의 부모 폴더가 root 가 됐다. 클릭하면 다시 본다
    /// (그 사이 `git init` 했으면 묻는다).
    outside_repo,
};

pub const max_restarts: u8 = 3;
pub const backoff_ms = [_]u64{ 1000, 2000, 4000 };
/// 한 tick 에 읽는 상한 — 서버가 폭주해도 프레임을 안 잡아먹는다(§8.2 「bounded push」).
const read_budget_per_tick: usize = 1 << 20;
/// 마지막 문서가 닫힌 뒤 서버를 얼마나 살려 두나(§8.2a).
pub const idle_shutdown_ms: u64 = 30_000;
const kill_grace_ms: u64 = 5_000;
/// `initialize` 응답을 기다리는 상한(§8.2a 「수명·재시작」). 실서버는 색인을 응답 **뒤에** 하므로 응답 자체는 빠르다 — 넘기면 멈춘
/// 서버로 보고 재시작 경로(backoff → 「실패」)를 탄다. 없으면 답하지 않는 서버가 상태바 「시작 중」에 영원히 남고, 그 상태는
/// 클릭으로도 못 푼다.
pub const initialize_timeout_ms: u64 = 30_000;
/// 세션 종료(창 닫기·앱 종료)·`lsp.enabled` 끄기에서 서버가 stdin EOF 를 보고 스스로 내려가기를 기다리는 상한 — 그 세션의 서버
/// **합쳐서**. 넘기면 그룹째 SIGKILL 한다(그 뒤 거두기는 서버마다 `lsp_process.reap_after_kill_ms`). 이 기다림은 거두기 스레드가
/// 하고(`lowerOffMain`), 앱 종료가 확정됐을 때만 이 자리에서 한다(§8.2a).
pub const quit_grace_ms: u64 = 500;

comptime {
    // 밀린 쓰기 상한은 바쁜 서버가 못 읽는 사이의 편집 몇 번(위치 요청 직전 동기화는 편집마다 전문을 보낸다)을 담아야 한다 —
    // 문서 상한의 몇 배여야 정상 서버를 「멈췄다」로 오판하지 않는다(`lsp_process.max_pending_bytes`).
    std.debug.assert(lsp_process.max_pending_bytes >= 8 * max_sync_bytes);
}

const OpenDoc = struct {
    surface_id: u64,
    retiring: bool = false,
    /// 등록된 문서는 서버 연결 동안 read pin으로 살린다. 대표 뷰는 바뀔 수 있다.
    document: ?maru.session.editor.document_registry.Lease = null,
    uri: []u8,
    /// 서버에 보낸 마지막 version.
    sent_version: u64,
    /// 서버에 보낸 마지막 본문의 끝(§8.2a 「동기화」 — 다음 didChange 의 range 끝, 협상한 단위). `null` 이면 그 본문에 서버마다 줄 수가 갈리는
    /// 글자가 있었다 — 다음 didChange 는 range 없는 전문이다. 보내는 세 자리가 `markSent` 하나로 sent_version 과 함께 갱신한다.
    sent_end: ?lsp.rpc.Position = null,
    /// pull 진단(§8.2u) — 대기 중인 요청의 seq(0 = 없음), 그때 서버가 본 version, 기다리는 사이 다시 보냈다(답을 버리고 다시 묻는다).
    pull_seq: u32 = 0,
    pull_version: u64 = 0,
    pull_dirty: bool = false,
    pull_retry: maru.session.editor.lsp_requests.DiagnosticRetry = .{},
    /// pull 앞의 장벽(`Server.pull_barrier`) — 대기 중인 장벽 요청의 seq(0 = 없음, pull 과 같은 칸·같은 seq 열), 기다리는 사이 다시 보냈다(답이
    /// 와도 묻지 않고 장벽을 다시 친다).
    barrier_seq: u32 = 0,
    barrier_dirty: bool = false,

    /// 이 문서를 서버에 보냈다(didOpen·didChange) — version 과 그 본문의 끝을 함께 적는다.
    fn markSent(self: *OpenDoc, version: u64, content: []const u8, lines: maru.session.editor.line_index.LineIndex, enc: lsp.rpc.PositionEncoding) void {
        self.sent_version = version;
        self.sent_end = lsp.position.wholeRangeEnd(content, lines, enc);
    }

    fn matches(self: OpenDoc, term: *Term) bool {
        if (self.retiring) return false;
        if (term.kind != .editor or term.rt.editor_diff != null) return false;
        if (self.document) |pin| {
            const lease = term.rt.editor_document_lease orelse return false;
            return pin.owner == lease.owner and std.meta.eql(pin.document, lease.document);
        }
        return self.surface_id == term.surfaceId();
    }

    fn release(self: OpenDoc, allocator: std.mem.Allocator) void {
        allocator.free(self.uri);
        if (self.document) |pin| _ = @constCast(pin.owner).release(pin) catch false;
    }
};

/// 클라이언트의 역할(tooling §8.2u) — 주 서버는 그 문법의 모든 기능을, 보조 서버(린트)는 진단과 code action 만 맡는다.
pub const Role = enum { primary, auxiliary };

pub const Client = struct {
    root: []u8,
    server: lsp.servers.Server,
    role: Role = .primary,
    /// 보조 서버의 저장소 안 실행 파일(절대 경로, 소유 — 그 클라이언트를 세운 문서의 폴더에서 루트까지 `.venv/bin` 등). 없으면 PATH 의 이름.
    local_exe: ?[]u8 = null,
    /// 보조 서버를 띄운 까닭인 저장소 설정 파일(절대 경로, 소유 — 정보 명령이 보인다).
    aux_config: ?[]u8 = null,
    /// `workspace/configuration` 에 답하는 서버(보조 서버 표 — ESLint). pull 진단은 서버 표의 칸(`server.pull_diagnostics`)이다 — `initialize` 의
    /// 능력이 둘을 알린다.
    answers_configuration: bool = false,
    /// 서버가 `diagnosticProvider` 를 냈다(그래야 묻는다).
    diagnostic_provider: bool = false,
    /// 그 `diagnosticProvider` 가 `interFileDependencies` 를 알렸다(tsgo) — 문서를 보낼 때마다 다른 열린 문서도 다시 묻는다(`pullAfterSend`).
    diagnostic_inter_file: bool = false,
    diagnostic_seq: u32 = 0,
    phase: Phase = .missing,
    proc: ?lsp_process.Process = null,
    /// A launch identity survives PID reuse and is never reset with restart backoff.
    process_generation: u64 = 0,
    inbuf: std.ArrayList(u8) = .empty,
    encoding: lsp.rpc.PositionEncoding = .utf16,
    restarts: u8 = 0,
    retry_at_ms: u64 = 0,
    docs: std.ArrayList(OpenDoc) = .empty,
    /// 마지막 문서가 닫힌 시각(0 = 열린 문서가 있다).
    idle_since_ms: u64 = 0,
    /// `shutdown` 을 보낸 시각(0 = 아니다). 응답이 오거나 시간이 지나면 `exit`/SIGKILL.
    shutdown_at_ms: u64 = 0,
    /// 이번 프로세스를 띄운 시각 — `.starting` 이 `initialize_timeout_ms` 를 넘기는지 잰다.
    started_at_ms: u64 = 0,
    /// 신뢰 결정을 기다린다(이 root 의 모달이 떠 있거나, 다른 root 의 모달이 먼저거나, 다른 창이 같은 저장소를 묻는다) — 띄우지 않는다.
    trust_pending: bool = false,
    /// 이 저장소의 셸 환경을 읽는 중이라 띄우기를 미뤘다(`.preparing` — 계획 workspace-trust WT5b-2). `pumpClient` 가 다시 띄우기를 건다
    /// (문서 없이 재시작을 기다리던 클라이언트는 gate 를 안 지난다).
    root_env_wait: bool = false,
    /// 이 root 의 신뢰 키(실제 경로·볼륨 — `trust_store.keyFor`). 처음 신뢰를 볼 때 구해 굳힌다.
    trust_key: ?OwnedKey = null,
    /// 실제로 띄운 실행 파일 경로(소유) — `spawnClient` 가 띄울 때 굳힌다(gate 가 찾은 경로와 다를 수 있다 — 그 사이 셸 환경을 다시
    /// 읽었거나 다른 후보로 바꿨다). 정보 명령·로그가 쓴다(계획 workspace-trust WT5a 「해결된 executable 표시」). 아직 안 띄웠으면 `null`.
    launched_path: ?[]u8 = null,
    /// 띄운 실행 파일의 출처 — 띄울 때(그 서버가 받은 셸 환경으로) 굳힌다. 정보 명령이 나중에 다시 재면 셸 환경을 다시 읽는 동안
    /// 자리 변수가 비어 「그 밖」으로 보인다(적대적 검증).
    launched_origin: lsp.exe_origin.Origin = .plain,
    /// 서버가 `initialize` 에서 알려 준 이름·버전(소유 — 선택 필드라 없을 수 있다; 다시 띄우면 지운다).
    server_name: ?[]u8 = null,
    server_version: ?[]u8 = null,
    /// 묻는 root 임을 이미 봤다(`refusalFor` — root 는 클라이언트마다 고정이라 한 번이면 된다; 기다리는 클라이언트가 tick 마다
    /// 파일 시스템을 다시 보지 않게). 거부된 클라이언트는 거짓으로 남아, 상태바를 누르면 다음 gate 가 다시 본다.
    scope_checked: bool = false,
    /// 기억된 결정을 두고 다시 묻는다(상태바 「거부됨 — 다시 묻기」). 이 창이 답하거나(`answerTrust` — 같은 저장소의 클라이언트 전부)
    /// 다른 창의 답이 그 뒤에 서면(`applyTrustChanges` — `reask_gen` 보다 늦게 바뀐 결정) 내린다. 답 없이 닫힌 모달(다른 오버레이가
    /// 덮었다)은 답이 아니라 그대로 두어 다음 gate 가 다시 묻는다.
    reask: bool = false,
    /// 「다시 묻기」를 누른 때의 앱 전역 표 세대.
    reask_gen: u64 = 0,
    /// 마지막으로 보낸 hover 요청의 seq(§8.2b — 응답은 `editor_hover` 가 「지금 기다리는 seq」와 대조한다).
    hover_seq: u32 = 0,
    /// 마지막으로 보낸 definition 요청의 seq(§8.2c).
    definition_seq: u32 = 0,
    references_seq: u32 = 0,
    /// 구현·타입 정의·선언(§8.2m) — seq 는 종류마다, provider 도 종류마다.
    implementation_seq: u32 = 0,
    type_definition_seq: u32 = 0,
    declaration_seq: u32 = 0,
    implementation_supported: bool = false,
    type_definition_supported: bool = false,
    declaration_supported: bool = false,
    /// 마지막으로 보낸 signatureHelp 요청의 seq(§8.2d)와 서버가 준 트리거 글자.
    signature_seq: u32 = 0,
    signature_triggers: lsp.rpc.SignatureTriggers = .{},
    /// 마지막으로 보낸 formatting 요청의 seq(§8.2e)와 서버의 지원 여부.
    formatting_seq: u32 = 0,
    formatting_supported: bool = false,
    /// rename(§8.2f).
    rename_seq: u32 = 0,
    rename_supported: bool = false,
    /// completion(§8.2g).
    completion_seq: u32 = 0,
    completion_resolve_seq: u32 = 0,
    completion_triggers: lsp.rpc.CompletionTriggers = .{},
    /// code action(§8.2h).
    code_action_seq: u32 = 0,
    code_action_resolve_seq: u32 = 0,
    code_action_caps: lsp.rpc.CodeActionCaps = .{},
    /// 이 클라이언트를 만든 문법(후보가 여럿인 언어에서 「없음」일 때 다시 고르는 데 쓴다 — §8.2a 「서버 찾기」).
    grammar: maru.session.editor.language.Grammar = .none,
    /// semantic tokens(§8.2i) — legend 를 우리 색으로 옮긴 표를 든다(소유).
    semantic_seq: u32 = 0,
    semantic_caps: lsp.semantic.Caps = .{},
    /// 접힘 3층(§8.2j) — `foldingRangeProvider`.
    fold_seq: u32 = 0,
    fold_supported: bool = false,
    /// 저장 통지(§8.2k) — `textDocumentSync.save`.
    save_caps: lsp.rpc.SaveCaps = .{},
    /// 인레이 힌트(§8.2n) — `inlayHintProvider`.
    inlay_seq: u32 = 0,
    /// 심볼 2층(§8.2o).
    symbols_seq: u32 = 0,
    symbols_supported: bool = false,
    /// 같은 낱말 강조(§8.2p).
    highlight_seq: u32 = 0,
    highlight_supported: bool = false,
    /// 구조 기반 선택 확장(§8.2q).
    selection_range_seq: u32 = 0,
    selection_range_supported: bool = false,
    inlay_supported: bool = false,

    fn deinit(self: *Client, allocator: std.mem.Allocator) void {
        if (self.proc) |*p| lsp_process.stopNow(p, allocator); // 그룹째 — 서버가 띄운 빌드까지(보통은 `lowerServers` 가 먼저 내렸다)
        self.semantic_caps.deinit(allocator);
        for (self.docs.items) |d| d.release(allocator);
        self.docs.deinit(allocator);
        self.inbuf.deinit(allocator);
        if (self.trust_key) |k| k.deinit(allocator);
        if (self.launched_path) |p| allocator.free(p);
        if (self.server_name) |n| allocator.free(n);
        if (self.server_version) |v| allocator.free(v);
        if (self.local_exe) |p| allocator.free(p);
        if (self.aux_config) |p| allocator.free(p);
        allocator.free(self.root);
    }

    pub fn findDoc(self: *Client, term: *Term) ?*OpenDoc {
        for (self.docs.items) |*d| if (d.matches(term)) return d;
        return null;
    }
};

/// 신뢰 키의 소유본(`lsp.trust.Key` 는 경로·목적지를 빌린다).
pub const OwnedKey = struct {
    volume: u64,
    path: []u8,
    /// 원격 키의 목적지(로컬이면 빈 조각 — 계획 workspace-trust WT7a).
    dest: []u8,

    pub fn key(self: OwnedKey) lsp.trust.Key {
        return .{ .volume = self.volume, .path = self.path, .dest = self.dest };
    }

    fn dupe(allocator: std.mem.Allocator, k: lsp.trust.Key) !OwnedKey {
        const path = try allocator.dupe(u8, k.path);
        errdefer allocator.free(path);
        return .{ .volume = k.volume, .path = path, .dest = try allocator.dupe(u8, k.dest) };
    }

    fn deinit(self: OwnedKey, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.dest);
    }
};

/// 신뢰 키를 사람에게 보이는 이름으로(관리 상자·관리 목록 — 계획 WT7a): 로컬은 홈을 `~` 로 줄인 경로, 원격은 `목적지:경로`(그 경로는 저쪽
/// 기계의 것이라 이 기계의 홈으로 줄이지 않는다). `buf` 가 모자라면 경로만.
pub fn trustKeyLabel(key: lsp.trust.Key, buf: []u8) []const u8 {
    if (key.isRemote()) return std.fmt.bufPrint(buf, "{s}:{s}", .{ key.dest, key.path }) catch key.path;
    return app_session_mod.homeTildeInto(key.path, buf);
}

pub const State = struct {
    clients: std.ArrayList(Client) = .empty,
    /// Kept across stopAll/client replacement while displayed actions may survive.
    last_process_generation: u64 = 0,
    /// 문법마다 고른 서버(§8.2a 「서버 찾기」 — 찾아지는 첫 후보). 세션 동안 기억하고, 「없음」이면 gate 가 다시 고른다.
    resolved: std.EnumArray(maru.session.editor.language.Grammar, ?lsp.servers.Server) = .initFill(null),
    /// 묻는 중인 root(모달의 주인 — 시트의 경로 줄)와 그 신뢰 키. 답이 오면 그 키의 클라이언트가 움직인다.
    asking_root: ?[]u8 = null,
    asking_key: ?OwnedKey = null,
    /// 마지막으로 적용한 앱 전역 신뢰 표의 세대(`applyTrustChanges`).
    seen_trust_generation: u64 = 0,
    /// 마지막으로 본 도구 환경의 바뀐 횟수(`tool_env.changeCount` — 읽기 시작·다 됨에 이 창의 상태바를 다시 그린다).
    seen_env_change: u64 = 0,
    /// 신뢰 관리 확인 상자(계획 WT4)의 대상과 두 자리의 동작 — 상자가 떠 있는 동안만. 안내 줄은 상자가 빌려 그린다.
    manage_key: ?OwnedKey = null,
    manage_primary: ManageAction = .forget,
    manage_alternate: ?ManageAction = null,
    manage_root_note_buf: [std.fs.max_path_bytes + lsp.trust.max_dest_bytes + 64]u8 = undefined,
    manage_notes: [5]maru.chrome.components.confirm.Note = undefined,
    /// 신뢰 시트의 안내 줄(`setTrustSheetNotes`) — 모달이 빌려 그리므로 모달이 떠 있는 동안 여기 산다. 경로 두 줄과 shim 출처
    /// 경고(도구 이름)는 버퍼를 쓰고 나머지는 번역 표의 정적 문장이다.
    trust_root_note_buf: [std.fs.max_path_bytes + lsp.trust.max_dest_bytes + 64]u8 = undefined,
    /// 실행 파일 줄(경로 — 계획 WT5a)과 그 출처 경고(shim·저장소 안일 때만).
    trust_exe_note_buf: [std.fs.max_path_bytes + 64]u8 = undefined,
    trust_origin_note_buf: [256]u8 = undefined,
    /// 설정 파일 줄(계획 WT5b-3 — 그 서버가 읽는 자리의 저장소 설정).
    trust_config_note_buf: [std.fs.max_path_bytes + 128]u8 = undefined,
    trust_notes: [7]maru.chrome.components.confirm.Note = undefined,
    /// 지금 시트를 **SCM 이 열었다**(계획 workspace-trust WT6b-2a — 도크 줄·팔레트 「이 저장소 신뢰…」). 사용자가 스스로 연 시트라
    /// 취소(Esc)는 「거부」로 기억하지 않고 닫기만 한다 — 거부로 기억하면 그 저장소의 언어 서버가 묻지도 않고 「거부됨」이 된다.
    asking_scm: bool = false,
    /// 판정자가 켜는 스위치 — 프롬프트 없이 이 답으로 간주한다. **테스트 빌드에서만 읽는다**(`gateTrust`) — 제품에서는 이 값이
    /// 무엇이든 신뢰는 사용자의 클릭으로만 선다(계획 WT2, LSPB23). `null` 이면 정상(모달).
    auto_trust_answer: ?lsp.trust.Decision = null,
    /// 판정자 관측: 보낸 didChange 수·받은 publishDiagnostics 수·거부한 서버 요청 수.
    sent_changes: u64 = 0,
    received_diagnostics: u64 = 0,
    rejected_requests: u64 = 0,
    /// 판정자 관측: 보낸 pull 진단 수·답한 `workspace/configuration` 수(§8.2u).
    sent_pulls: u64 = 0,
    /// 보낸 pull 앞 장벽 수(`Server.pull_barrier`).
    sent_pull_barriers: u64 = 0,
    answered_configurations: u64 = 0,
    diag_refreshes: u64 = 0,
    /// 판정자 관측: 보조 서버가 보낸 청하지 않은 응답(진단·code action 밖)을 버린 수(§8.2u).
    aux_dropped_responses: u64 = 0,
    /// 판정자 관측: 보낸 hover 요청 수·받은 hover 응답 수(§8.2b).
    sent_hovers: u64 = 0,
    received_hovers: u64 = 0,
    sent_definitions: u64 = 0,
    received_definitions: u64 = 0,
    sent_references: u64 = 0,
    received_references: u64 = 0,
    sent_signatures: u64 = 0,
    received_signatures: u64 = 0,
    sent_formattings: u64 = 0,
    received_formattings: u64 = 0,
    sent_renames: u64 = 0,
    received_renames: u64 = 0,
    sent_completions: u64 = 0,
    received_completions: u64 = 0,
    sent_completion_resolves: u64 = 0,
    sent_code_actions: u64 = 0,
    received_code_actions: u64 = 0,
    sent_code_action_resolves: u64 = 0,
    sent_semantic: u64 = 0,
    received_semantic: u64 = 0,
    sent_folding: u64 = 0,
    received_folding: u64 = 0,
    sent_saves: u64 = 0,
    sent_inlay: u64 = 0,
    received_inlay: u64 = 0,
    /// 서버의 `workspace/inlayHint/refresh` 를 받아 `null` 로 답한 수(§8.2n).
    inlay_refreshes: u64 = 0,
    sent_symbols: u64 = 0,
    received_symbols: u64 = 0,
    sent_highlight: u64 = 0,
    received_highlight: u64 = 0,
    sent_selection_range: u64 = 0,
    received_selection_range: u64 = 0,
    sent_configs: u64 = 0,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        for (self.clients.items) |*c| c.deinit(allocator);
        self.clients.deinit(allocator);
        if (self.asking_root) |r| allocator.free(r);
        if (self.asking_key) |k| k.deinit(allocator);
        if (self.manage_key) |k| k.deinit(allocator);
        self.* = .{};
    }
};

// ── root·문서 ─────────────────────────────────────────────────────────────────

/// 그 Term 의 문서가 속한 root(§8.2a). 파일 트리 root 가 없거나 문서가 그 밖이면 `null` — 서버를 안 띄운다.
fn rootFor(self: *AppSession, term: *Term) ?[]const u8 {
    if (term.rt.editor_lsp_root) |r| return r;
    const path = termPath(term) orelse return null;
    // 파일 트리와 **같은 규칙**(`projectRootForFile`): 가장 가까운 `.git` 의 디렉터리, 없으면 파일의 디렉터리. 한 번 정해 굳힌다.
    const root = file_tree_backend.projectRootForFile(self.allocator, self.io, path) catch return null;
    if (root.len == 0 or !maru.session.repo_path.underRoot(path, root)) {
        self.allocator.free(root);
        return null;
    }
    term.rt.editor_lsp_root = root;
    return root;
}

/// 외부 포매터(tooling §8.2t)가 쓰는 문서의 저장소 루트 — 언어 서버와 **같은 판정**(`rootFor`)이다(두 벌이면 한쪽만 낡는다).
pub fn documentRoot(self: *AppSession, term: *Term) ?[]const u8 {
    return rootFor(self, term);
}

/// 외부 포매터(tooling §8.2t)가 자식에 줄 그 저장소의 도구 환경 — 언어 서버를 띄울 때와 **같은 것**(사용자 셸 환경·제외 목록·저장소 셸
/// 환경 스위치, §8.1). 아직 담는 중이면 `null` 이고 담기를 시작한다(처음이면 — `gateTrust` 와 같은 순서: 제외 목록을 먼저 정한다).
pub fn toolEnvironment(self: *AppSession, root: []const u8) ?tool_env.View {
    if (!ensureToolEnvironment(self)) return null;
    return tool_env.rootView(root, repoEnvironmentEnabled(self));
}

/// 저장소와 관계없는 사용자의 셸 환경 — 작업 합치기가 훅·서명 도구·`gh` 에 준다. 아직 담는 중이면 `null` 이고 담기를 시작한다.
pub fn userEnvironment(self: *AppSession) ?tool_env.View {
    if (!ensureToolEnvironment(self)) return null;
    return .{ .envp = tool_env.envp() orelse return null, .path = tool_env.path() };
}

/// 사용자 셸 환경을 담기 시작하고(처음이면 — 제외 목록을 먼저 이 창의 설정으로 정한다, 계획 WT5b-1) 다 담았나. 언어 서버의 gate 와
/// 외부 포매터(§8.2t)가 **이 하나**를 지난다 — 두 벌이면 한쪽만 순서가 낡는다(LSPE17 이 자리를 센다).
fn ensureToolEnvironment(self: *AppSession) bool {
    tool_env.initExcluded(self.loaded_config.config.lsp.environment_exclude);
    if (tool_env.settled()) return true;
    tool_env.tick(self.loaded_config.config.lsp.shell_environment);
    return tool_env.settled();
}

/// 문서의 절대 경로 — 편집기 Term 이 여는 순간 굳힌 `editor_document.path`(탭 라벨·컨트롤 플레인이 읽는 그것).
fn termPath(term: *const Term) ?[]const u8 {
    return term.rt.editorDocument().path;
}

// ── 신뢰 ──────────────────────────────────────────────────────────────────────

/// 앱 전역 표를 처음 한 번 읽는다 — 옛 자리(설정 파일 옆 `lsp-trust`)가 있으면 이관한다.
fn ensureTrustLoaded(self: *AppSession) void {
    loadTrust(self.io, self.configPath());
}

/// 창 없이도 읽을 수 있게(컨트롤 플레인 — 계획 WT4b) 설정 경로만 받는다. `null` 이면 옛 자리 이관을 건너뛴다.
fn loadTrust(io: std.Io, config_path: ?[]const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    trust_store.ensureLoaded(io, if (config_path) |p| trust_store.legacyPathFor(p, &buf) else null);
}

/// git 읽기가 묻는 「이 저장소를 신뢰했나」(계획 workspace-trust WT6b-1a) — 언어 서버와 같은 표·같은 키(`trust_store.keyFor` —
/// 실제 경로·볼륨)다. 표가 아직 안 읽혔으면 읽는다(SCM 이 언어 서버보다 먼저 물을 수 있다). 묻지 않는 root(홈·저장소 밖 —
/// WT2b)는 결정이 생길 수 없어 늘 신뢰 전이다. 허용만 신뢰다(거부·결정 없음은 신뢰 전).
pub fn repoTrusted(self: *AppSession, root: []const u8) bool {
    ensureTrustLoaded(self);
    var kb: [std.fs.max_path_bytes]u8 = undefined;
    const key = trust_store.keyFor(root, &kb) orelse return false;
    if (refusalFor(root, key.path) != null) return false;
    return trust_store.get(key) == .allow;
}

/// 도크의 저장소 신뢰 상태(계획 workspace-trust WT6b-2a) — 도크 머리 줄이 무엇을 말할지 가른다. `refused` 는 묻지 않는 root(홈·저장소
/// 밖 — WT2b)라 신뢰를 정할 수 없다. 판정은 `repoTrusted` 와 같은 표·같은 키·같은 거절이다.
pub const RepoTrustState = enum { trusted, untrusted, refused };

pub fn repoTrustState(self: *AppSession, root: []const u8) RepoTrustState {
    ensureTrustLoaded(self);
    var kb: [std.fs.max_path_bytes]u8 = undefined;
    const key = trust_store.keyFor(root, &kb) orelse return .refused;
    if (refusalFor(root, key.path) != null) return .refused;
    return if (trust_store.get(key) == .allow) .trusted else .untrusted;
}

pub const AskOutcome = enum {
    /// 시트를 띄웠다.
    asked,
    /// 이미 신뢰했다 — 물을 것이 없다.
    already_trusted,
    /// 묻지 않는 root — 신뢰를 정할 수 없다.
    refused,
    /// 이 창에 신뢰 시트가 떠 있거나(창마다 하나), 같은 저장소의 시트가 다른 창에 떠 있다(저장소마다 하나 — `trust_store.claim`).
    /// 묻기를 세울 메모리를 못 얻었을 때도 여기로 접는다(다시 누르면 된다 — 기록된 것은 없다).
    busy,
};

/// **SCM 이 신뢰를 묻는다**(계획 workspace-trust WT6b-2a — 도크 줄·팔레트). 언어 서버의 시트와 **같은 상자·같은 표·같은 키**다(신뢰 표는
/// 하나 — 2026-10-09 결정). 문구와 안내 줄만 저장소 단위로 묻는다(서버 이름·실행 파일 줄 없이). 사용자가 스스로 연 시트지만 **키보드
/// 방어(`guardAsync`)를 건다** — 팔레트에서 명령을 고른 Enter 가 반복되면 그대로 「신뢰」가 됐다(적대적 검증 1회차; 키 반복은 이벤트에서
/// 구별되지 않는다). 권한을 주는 시트는 늘 한 번 더 묻는다. 취소는 기억하지 않는다(`asking_scm`). 답은 `answerTrust` 가 기록한다 — 언어
/// 서버 클라이언트도 그 답을 따른다.
/// `pending_write` 면 시트가 쓰기 때문에 열렸다 — 안내에 「신뢰하면 누른 쓰기를 이어 한다」를 더한다(계획 WT6b-2b-i — 같은 질문이라 쓰기로
/// 열린 것이 안 보였다; 적대적 검증 2회차).
pub fn askTrustForRepo(self: *AppSession, root: []const u8, pending_write: bool) AskOutcome {
    ensureTrustLoaded(self);
    var kb: [std.fs.max_path_bytes]u8 = undefined;
    const key = trust_store.keyFor(root, &kb) orelse return .refused;
    if (refusalFor(root, key.path) != null) return .refused;
    if (trust_store.get(key) == .allow) return .already_trusted;
    if (self.editor_lsp.asking_key != null) return .busy;
    const owned_root = self.allocator.dupe(u8, root) catch return .busy;
    const owned_key = OwnedKey.dupe(self.allocator, key) catch {
        self.allocator.free(owned_root);
        return .busy;
    };
    if (!trust_store.claim(key, trustOwner(self))) {
        self.allocator.free(owned_root);
        owned_key.deinit(self.allocator);
        return .busy;
    }
    self.showConfirmText(.lsp_trust, maru.i18n.t(.scm_trust_prompt), .{ .confirm = .scm_trust_allow, .cancel = .common_cancel });
    self.chrome_host.confirm.guardAsync(maru.i18n.t(.scm_trust_recheck));
    // `show` 가 앞 시트를 닫으며(`cancelPendingConfirm` → `dismissTrustPrompt`) 묻던 자리를 비우므로 **그 뒤에** 세운다.
    self.editor_lsp.asking_root = owned_root;
    self.editor_lsp.asking_key = owned_key;
    self.editor_lsp.asking_scm = true;
    setScmTrustSheetNotes(self, owned_key.key(), root, pending_write);
    return .asked;
}

/// 원격 저장소의 신뢰 키(계획 workspace-trust WT7b — 목적지는 맞추고 경로는 원격 실제 루트). 못 맞추면(목적지가 키 모양이 아니다·루트가
/// 절대 경로가 아니다) null — 신뢰를 정할 수 없다.
fn remoteKey(t: git_ops.RemoteTrustTarget, dest_buf: *[lsp.trust.max_dest_bytes]u8) ?lsp.trust.Key {
    const dest = lsp.trust.normalizeDest(t.dest, dest_buf) orelse return null;
    if (t.root.len == 0 or t.root[0] != '/' or t.root.len > std.fs.max_path_bytes) return null;
    return .{ .volume = 0, .path = t.root, .dest = dest };
}

/// 원격 저장소의 묻지 않는 root(WT2b 와 같은 거절 — 원격 홈 자체나 그 위). 홈은 실제 경로다(`git_command.buildRemoteHome`). 저장소 밖은
/// 원격에선 목록이 안 서서(루트를 못 읽는다) 여기 오지 않는다.
fn remoteRefused(t: git_ops.RemoteTrustTarget) bool {
    return lsp.trust.remoteRootRefused(t.root, t.home);
}

/// 그 목적지에서 **허용한 원격 루트들**을 줄로 이어 `out` 에 담는다(계획 workspace-trust WT7c-2 — 원격 턴 스냅샷). 신뢰 표는 메인 스레드
/// 전용이라 워커가 못 읽는다 — 제출할 때 이 목록을 싣고, 워커가 그 왕복에서 읽은 루트·홈으로 판정한다(루트가 이 안에 있고 묻지 않는 root 가
/// 아닐 때만). 경로엔 개행이 없다(표의 줄 형식이 그런 경로를 받지 않는다 — `trust.line`). 목적지를 못 맞추거나 메모리가 모자라면 비운다
/// (찍지 않는 쪽).
pub fn allowedRemoteRoots(self: *AppSession, dest: []const u8, out: *std.ArrayList(u8)) void {
    ensureTrustLoaded(self);
    out.clearRetainingCapacity();
    var db: [lsp.trust.max_dest_bytes]u8 = undefined;
    const want = lsp.trust.normalizeDest(dest, &db) orelse return;
    var it = trust_store.decided();
    while (it.next()) |e| {
        if (e.decision != .allow or !std.mem.eql(u8, e.key.dest, want)) continue;
        out.appendSlice(self.allocator, e.key.path) catch return out.clearRetainingCapacity();
        out.append(self.allocator, '\n') catch return out.clearRetainingCapacity();
    }
}

/// 원격 저장소의 신뢰 상태(도크 머리 줄 — 계획 workspace-trust WT7b). 판정은 `remoteTrustedRoot` 와 같은 키·같은 거절이다.
pub fn remoteRepoTrustState(self: *AppSession, t: git_ops.RemoteTrustTarget) RepoTrustState {
    ensureTrustLoaded(self);
    var db: [lsp.trust.max_dest_bytes]u8 = undefined;
    const key = remoteKey(t, &db) orelse return .refused;
    if (remoteRefused(t)) return .refused;
    return if (trust_store.get(key) == .allow) .trusted else .untrusted;
}

/// git 읽기가 묻는 「이 원격 저장소를 신뢰했나」(계획 workspace-trust WT7b — `git_backend.Backend.remoteTrustedRoot`). 신뢰했으면 그 키의
/// 루트(세션이 든 조각), 아니면 null.
pub fn remoteTrustedRoot(self: *AppSession, t: git_ops.RemoteTrustTarget) ?[]const u8 {
    return if (remoteRepoTrustState(self, t) == .trusted) t.root else null;
}

/// **SCM 이 원격 저장소의 신뢰를 묻는다**(계획 workspace-trust WT7b — 도크 줄·팔레트). 로컬(`askTrustForRepo`)과 같은 상자·같은 표·같은
/// 키 규칙이고 키만 (목적지, 원격 실제 루트)다. 경로 줄은 `목적지:경로` 다(`trustKeyLabel`). `pending_write` 는 로컬과 같다(WT7c-1 —
/// 원격 쓰기도 시트부터).
pub fn askTrustForRemoteRepo(self: *AppSession, t: git_ops.RemoteTrustTarget, pending_write: bool) AskOutcome {
    ensureTrustLoaded(self);
    var db: [lsp.trust.max_dest_bytes]u8 = undefined;
    const key = remoteKey(t, &db) orelse return .refused;
    if (remoteRefused(t)) return .refused;
    if (trust_store.get(key) == .allow) return .already_trusted;
    if (self.editor_lsp.asking_key != null) return .busy;
    const owned_root = self.allocator.dupe(u8, t.root) catch return .busy;
    const owned_key = OwnedKey.dupe(self.allocator, key) catch {
        self.allocator.free(owned_root);
        return .busy;
    };
    if (!trust_store.claim(key, trustOwner(self))) {
        self.allocator.free(owned_root);
        owned_key.deinit(self.allocator);
        return .busy;
    }
    self.showConfirmText(.lsp_trust, maru.i18n.t(.scm_trust_prompt), .{ .confirm = .scm_trust_allow, .cancel = .common_cancel });
    self.chrome_host.confirm.guardAsync(maru.i18n.t(.scm_trust_recheck));
    self.editor_lsp.asking_root = owned_root;
    self.editor_lsp.asking_key = owned_key;
    self.editor_lsp.asking_scm = true;
    setScmTrustSheetNotes(self, owned_key.key(), t.root, pending_write);
    return .asked;
}

/// SCM 신뢰 시트의 안내 줄 — **어느 저장소인지가 맨 앞**이다: 질문이 「이 저장소를 신뢰할까요?」뿐이라 경로가 곧 대상이다(언어 서버
/// 시트는 질문이 서버 이름을 들어 경로를 맨 끝에 둔다; 신뢰 관리 상자 `setManageNotes` 와 같은 이유 — 적대적 검증 1회차: 낮은 창에선 끝
/// 줄부터 사라져 무엇을 신뢰하는지가 빠졌다). 그다음 무엇이 실행될 수 있는지·무엇에 서는지.
///
/// 원격 키면 경로 줄이 `목적지:경로` 이고 범위 줄이 원격의 것이다(계획 WT7b — 원격 쓰기는 신뢰해도 아직 터미널에 넣는다).
fn setScmTrustSheetNotes(self: *AppSession, key: lsp.trust.Key, root: []const u8, pending_write: bool) void {
    const st = &self.editor_lsp;
    var shown_buf: [std.fs.max_path_bytes + lsp.trust.max_dest_bytes + 1]u8 = undefined;
    // 로컬은 사용자가 보는 그 경로(심링크 그대로 — 홈을 `~` 로), 원격은 키 그대로(`목적지:원격 실제 루트`).
    const shown = if (key.isRemote()) trustKeyLabel(key, &shown_buf) else app_session_mod.homeTildeInto(root, &shown_buf);
    const root_line = maru.i18n.format(&st.trust_root_note_buf, maru.i18n.t(.lsp_trust_note_root), &.{.{ .s = shown }});
    var n: usize = 0;
    st.trust_notes[n] = .{ .text = root_line, .fit = .path };
    n += 1;
    // 쓰기로 열렸으면 그 사실이 경로 다음이다 — 좁으면 끝 줄부터 주므로 대가 줄보다 앞에 둔다(답이 무엇을 일으키는지가 먼저다).
    if (pending_write) {
        st.trust_notes[n] = .{ .text = maru.i18n.t(.scm_trust_note_pending_write) };
        n += 1;
    }
    st.trust_notes[n] = .{ .text = maru.i18n.t(.scm_trust_note_privileges) };
    st.trust_notes[n + 1] = .{ .text = maru.i18n.t(if (key.isRemote()) .scm_trust_note_scope_remote else .scm_trust_note_scope) };
    self.chrome_host.confirm.notes = st.trust_notes[0 .. n + 2];
}

/// 신뢰 표의 세대 — git 읽기의 다시 읽기 기준(`git.pumpTrustReread`).
pub fn trustGeneration() u64 {
    return trust_store.generation();
}

/// 앱 전역 묻는 자리에서 이 창을 가리키는 값.
fn trustOwner(self: *AppSession) usize {
    return @intFromPtr(self);
}

/// 그 클라이언트의 신뢰 키 — 처음 한 번 구해 굳힌다(작업 root 는 그대로 — URI·표시가 흔들리지 않게). 실제 경로를 못 구하면(root 가
/// 사라졌다·못 연다) `null`.
fn trustKey(self: *AppSession, c: *Client) ?lsp.trust.Key {
    if (c.trust_key) |k| return k.key();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const k = trust_store.keyFor(c.root, &buf) orelse return null;
    rekeyRoot(self, c.root, k); // 같은 root 의 다른 클라이언트가 옛 키를 들고 있으면 함께 맞춘다
    return (c.trust_key orelse return null).key();
}

/// root 의 신뢰 키가 `key` 다 — 그 root 의 이 창 클라이언트를 **모두** 그 키로 맞춘다(키는 root 의 것이지 클라이언트의 것이 아니다).
/// 다른 키를 들고 있던 클라이언트(심링크 대상이 그사이 바뀌었다)는 새 대상의 신뢰를 아직 모르므로: 떠 있던 서버를 내리고(옛 저장소의
/// 허용으로 새 저장소에서 돌면 안 된다) 신뢰를 다시 보게 두며(`trust_pending`), 「다시 묻기」도 내린다(옛 저장소에 대한 물음이었다).
/// 이 창이 옛 키를 묻고 있었으면 그 모달도 내린다 — 답이 옛 대상에 기록되지 않게. 키가 처음 서는 클라이언트는 그냥 받는다.
fn rekeyRoot(self: *AppSession, root: []const u8, key: lsp.trust.Key) void {
    const st = &self.editor_lsp;
    for (st.clients.items) |*o| {
        if (!std.mem.eql(u8, o.root, root)) continue;
        const old = o.trust_key orelse {
            o.trust_key = OwnedKey.dupe(self.allocator, key) catch continue;
            continue;
        };
        if (old.key().eql(key)) continue;
        if (st.asking_key) |ak| if (ak.key().eql(old.key())) dropTrustPrompt(self);
        tool_env.forgetRoot(root); // 그 저장소의 셸 환경도 옛 대상의 것이다(계획 WT5b-2)
        const owned = OwnedKey.dupe(self.allocator, key) catch continue;
        old.deinit(self.allocator);
        o.trust_key = owned;
        // 옛 대상의 서버·진단·연 문서를 걷는다 — 서버가 이미 죽어 있어도(재시작을 기다리며 문서를 들고 있다) 그 진단은 옛 저장소의 것이다.
        // 새 대상의 결정이 거부이거나 묻지 않는 root 여도 옛 밑줄이 남지 않게.
        dropProcess(self, o);
        clearClientDiagnostics(self, o);
        for (o.docs.items) |d| d.release(self.allocator);
        o.docs.clearRetainingCapacity();
        o.trust_pending = true;
        o.reask = false;
        o.scope_checked = false; // 새 대상이 홈이거나 저장소 밖일 수 있다 — 묻지 않는 root 판정부터 다시(계획 WT2b)
        o.phase = .restarting;
        o.retry_at_ms = 0;
    }
}

/// 묻던 모달을 답 없이 내린다 — 기억하지 않는다(다음에 다시 묻는다).
fn dropTrustPrompt(self: *AppSession) void {
    if (self.pending_confirm == .lsp_trust) {
        self.chrome_host.confirm.dismiss();
        self.pending_confirm = .none;
    }
    dismissTrustPrompt(self);
    self.metal_dirty = true;
}

/// 띄우기·묻기 직전에 신뢰 키를 다시 푼다 — root 가 심링크면 그 대상이 키를 구한 뒤에 바뀌었을 수 있다(`current → releases/…`). 그대로면
/// `true`. 바뀌었으면 그 root 를 새 키로 맞추고(`rekeyRoot`) 신뢰를 다시 보게 한다 — 다음 gate 가 새 키의 결정을 읽거나 묻는다. 못 풀면 「실패」.
fn trustKeyHolds(self: *AppSession, c: *Client) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const now = trust_store.keyFor(c.root, &buf) orelse {
        c.trust_pending = true;
        c.phase = .failed;
        return false;
    };
    if (c.trust_key) |k| if (k.key().eql(now)) return true;
    rekeyRoot(self, c.root, now); // 이 클라이언트도 — 새 키의 신뢰를 다시 본다
    return false;
}

/// 묻지 않는 root(계획 WT2b) — `null` 이면 묻는다. `real` 은 root 의 실제 경로(신뢰 키).
/// - root 에 `.git` 이 없다: 가장 가까운 `.git` 이 없어 파일의 부모 폴더가 root 가 됐다(`projectRootForFile` 의 폴백) — 저장소가 아니다.
///   허락의 단위(저장소)가 없으니 묻지 않는다(예전에는 그 폴더를 root 로 묻고, 허용하면 서버가 떴다 — 동작 변경).
/// - root 가 홈이거나 그 위(`/` 포함): 홈에 dotfiles `.git` 이 있으면 자기 `.git` 이 없는 홈 아래 모든 파일의 root 가 홈이다 — 홈 전체를
///   한 번의 허락으로 열지 않는다.
fn refusalFor(root: []const u8, real: []const u8) ?Phase {
    var gbuf: [std.fs.max_path_bytes + 8]u8 = undefined;
    const git_z = std.fmt.bufPrintSentinel(&gbuf, "{s}/.git", .{std.mem.trimEnd(u8, root, "/")}, 0) catch return .outside_repo;
    if (std.c.access(git_z.ptr, std.c.F_OK) != 0) return .outside_repo; // 디렉터리든 워크트리의 파일이든
    // HOME 을 못 구하면(없다·없는 경로) 홈 판정은 건너뛰고 묻는다 — `.git` 은 이미 있어 저장소 단위의 보통 묻기로 돌아간다. GUI 앱은
    // launchd 가 HOME 을 세운다.
    const home_z = std.c.getenv("HOME") orelse return null;
    var hbuf: [std.fs.max_path_bytes]u8 = undefined;
    const home = trust_store.keyFor(std.mem.span(home_z), &hbuf) orelse return null;
    if (selfOrAncestor(real, home.path)) return .home_root;
    return null;
}

/// `dir` 가 `path` 자신이거나 그 조상인가(경로 성분 경계에서 — `/Users/x` 는 `/Users/xyz` 의 조상이 아니다).
fn selfOrAncestor(dir: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, dir, path)) return true;
    if (std.mem.eql(u8, dir, "/")) return path.len > 0 and path[0] == '/';
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

test "LSPB41 실행 파일의 출처(제품 경로) — 같은 폴더의 rustup 과 같은 파일(하드 링크·심링크)이면 rustup shim(~/.cargo/bin·Homebrew rustup 의 bin), 같은 폴더의 다른 파일·rustup 없는 폴더는 그 밖; 저장소 안이 이긴다; 심링크 root·저장소 밖 링크 (계획 workspace-trust WT5a)" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "cargo/bin");
    try tmp.dir.createDirPath(std.testing.io, "brew/bin");
    try tmp.dir.createDirPath(std.testing.io, "other");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cargo/bin/rustup", .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cargo/bin/taplo", .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "brew/bin/rustup", .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other/rust-analyzer", .data = "#!/bin/sh\n" });
    var a_z: [std.fs.max_path_bytes + 1]u8 = undefined;
    var b_z: [std.fs.max_path_bytes + 1]u8 = undefined;
    // `~/.cargo/bin` 은 하드 링크, Homebrew rustup 은 심링크로 대리를 둔다.
    try std.testing.expectEqual(@as(c_int, 0), std.c.link((try std.fmt.bufPrintSentinel(&a_z, "{s}/cargo/bin/rustup", .{root}, 0)).ptr, (try std.fmt.bufPrintSentinel(&b_z, "{s}/cargo/bin/rust-analyzer", .{root}, 0)).ptr));
    try tmp.dir.symLink(std.testing.io, "rustup", "brew/bin/rust-analyzer", .{});
    var p_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(exe_origin.Origin{ .shim = .rustup }, exeOrigin(try std.fmt.bufPrint(&p_buf, "{s}/cargo/bin/rust-analyzer", .{root}), "", "/nonexistent-root"));
    try std.testing.expectEqual(exe_origin.Origin{ .shim = .rustup }, exeOrigin(try std.fmt.bufPrint(&p_buf, "{s}/brew/bin/rust-analyzer", .{root}), "", "/nonexistent-root"));
    try std.testing.expectEqual(exe_origin.Origin.plain, exeOrigin(try std.fmt.bufPrint(&p_buf, "{s}/cargo/bin/taplo", .{root}), "", "/nonexistent-root"));
    try std.testing.expectEqual(exe_origin.Origin.plain, exeOrigin(try std.fmt.bufPrint(&p_buf, "{s}/other/rust-analyzer", .{root}), "", "/nonexistent-root"));
    // 저장소 안이 이긴다.
    try std.testing.expectEqual(exe_origin.Origin.repo, exeOrigin(try std.fmt.bufPrint(&p_buf, "{s}/cargo/bin/rust-analyzer", .{root}), "", root));
    // 시트·정보 명령의 문장 — 경로 줄과 출처 경고(도구 이름).
    var line_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    var origin_buf: [256]u8 = undefined;
    const lines = exeLines(&line_buf, &origin_buf, try std.fmt.bufPrint(&p_buf, "{s}/cargo/bin/rust-analyzer", .{root}), .{ .shim = .rustup });
    try std.testing.expect(std.mem.indexOf(u8, lines.path_line, "rust-analyzer") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.origin_line.?, "rustup") != null);
    try std.testing.expect(exeLines(&line_buf, &origin_buf, try std.fmt.bufPrint(&p_buf, "{s}/cargo/bin/taplo", .{root}), .plain).origin_line == null);
    // 저장소 안 — PATH 표기(심링크를 거친 `alias/…` — `/tmp` → `/private/tmp` 처럼)와 root 의 실제 경로가 갈려도, 저장소 밖 심링크가
    // 저장소의 빌드 산출물을 가리켜도(적대적 검증).
    try tmp.dir.createDirPath(std.testing.io, "repo/zig-out/bin");
    try tmp.dir.createDirPath(std.testing.io, "outside");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/zig-out/bin/zls", .data = "#!/bin/sh\n" });
    try tmp.dir.symLink(std.testing.io, "../repo/zig-out/bin/zls", "outside/zls", .{});
    try tmp.dir.symLink(std.testing.io, "repo", "alias", .{});
    var repo_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo = try std.fmt.bufPrint(&repo_buf, "{s}/repo", .{root});
    var alias_buf: [std.fs.max_path_bytes]u8 = undefined;
    const shown_root = try std.fmt.bufPrint(&alias_buf, "{s}/alias", .{root});
    var q_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(exe_origin.Origin.repo, exeOrigin(try std.fmt.bufPrint(&q_buf, "{s}/zig-out/bin/zls", .{shown_root}), shown_root, repo));
    // 저장소 안의 링크가 저장소 밖을 가리키면 실제 경로로는 못 가른다 — 보이는 표기의 root 가 가른다(저장소가 그 링크를 정한다).
    try tmp.dir.symLink(std.testing.io, "/bin/sh", "repo/escape", .{});
    try std.testing.expectEqual(exe_origin.Origin.repo, exeOrigin(try std.fmt.bufPrint(&q_buf, "{s}/escape", .{shown_root}), shown_root, repo));
    try std.testing.expectEqual(exe_origin.Origin.repo, exeOrigin(try std.fmt.bufPrint(&q_buf, "{s}/outside/zls", .{root}), "", repo));
    try std.testing.expectEqual(exe_origin.Origin.plain, exeOrigin(try std.fmt.bufPrint(&q_buf, "{s}/outside/zls", .{root}), "", "/nonexistent-root"));
}

test "LSPB28a 묻지 않는 root 의 조상 판정 — 자신·조상은 참, 접두만 같은 형제·자식은 거짓, `/` 는 모든 절대 경로의 조상 (계획 WT2b)" {
    try std.testing.expect(selfOrAncestor("/Users/x", "/Users/x"));
    try std.testing.expect(selfOrAncestor("/Users", "/Users/x"));
    try std.testing.expect(selfOrAncestor("/", "/Users/x"));
    try std.testing.expect(!selfOrAncestor("/Users/x", "/Users/xyz"));
    try std.testing.expect(!selfOrAncestor("/Users/x/proj", "/Users/x"));
    try std.testing.expect(!selfOrAncestor("/Users/xy", "/Users/x"));
}

fn sameKey(c: *const Client, key: lsp.trust.Key) bool {
    const k = c.trust_key orelse return false;
    return k.key().eql(key);
}

fn trustOf(self: *AppSession, key: lsp.trust.Key) ?lsp.trust.Decision {
    ensureTrustLoaded(self);
    return trust_store.get(key);
}

/// 결정을 앱 전역 표에 둔다(파일에 한 줄 — 마지막 줄이 이긴다). 다른 창은 세대를 보고 따른다(`applyTrustChanges`).
/// 파일에 남지 못했으면 `false` — 이번 실행에만 먹는다(`trust_store.decide`). `origin` 은 감사 기록의 출처다(계획
/// workspace-trust-audit — 시트의 답·관리 상자·컨트롤 플레인).
fn recordTrust(io: std.Io, config_path: ?[]const u8, origin: trust_store.Origin, key: lsp.trust.Key, decision: lsp.trust.Decision) bool {
    loadTrust(io, config_path);
    return trust_store.decide(io, origin, key, decision);
}

/// 묻던 자리를 비운다 — 앱 전역 자리도 놓는다(그 키를 기다리던 다른 창이 다음 gate 에 묻는다).
fn clearAsking(self: *AppSession) void {
    const st = &self.editor_lsp;
    st.asking_scm = false;
    if (st.asking_key) |k| {
        trust_store.release(k.key(), trustOwner(self));
        k.deinit(self.allocator);
        st.asking_key = null;
    }
    if (st.asking_root) |r| {
        self.allocator.free(r);
        st.asking_root = null;
    }
}

/// 다른 창의 결정(앱 전역 표의 세대가 바뀌었다)을 이 창의 클라이언트에 적용한다 — pump 첫머리(`applyDecision`). 이 창이 지금 묻는
/// 저장소는 그 답이 정한다. 「다시 묻기」 중인 클라이언트는 누른 뒤에 그 저장소의 결정이 바뀌었을 때만 따른다(다른 창의 답이 이
/// 창의 물음에 대한 답이다 — 같은 답을 또 묻지 않는다). 키를 아직 안 구한 클라이언트는 gate 가 표를 직접 읽는다.
fn applyTrustChanges(self: *AppSession) void {
    const st = &self.editor_lsp;
    const gen = trust_store.generation();
    if (st.seen_trust_generation == gen) return;
    const prev = st.seen_trust_generation;
    st.seen_trust_generation = gen;
    for (st.clients.items) |*c| {
        const k = c.trust_key orelse continue;
        // 묻는 root 판정을 아직 안 거친 클라이언트(새로 생겼다·키가 바뀌었다·「꺼짐」을 눌렀다)는 gate 가 표를 직접 읽는다 — 여기서
        // 결정을 적용하면 묻지 않는 root 가 옛 결정(WT2b 이전의 거부)으로 「거부됨」이 된다.
        if (!c.scope_checked) continue;
        if (st.asking_key) |ak| if (ak.key().eql(k.key())) continue;
        if (c.reask) {
            if ((trust_store.changedAt(k.key()) orelse 0) <= c.reask_gen) continue;
            c.reask = false;
        }
        const decision = trust_store.get(k.key()) orelse {
            // 잊었다(계획 WT4) — 이 창이 마지막으로 본 뒤에 잊었으면 떠 있는 서버를 내리고 묻지 않은 채 둔다.
            if ((trust_store.changedAt(k.key()) orelse 0) > prev) forgetClient(self, c);
            continue;
        };
        applyDecision(self, c, decision);
    }
    self.metal_dirty = true;
}

/// 결정을 잊은 저장소의 클라이언트 — 서버를 유예 없이 그룹째 내리고(기다리던 요청도 놓는다 — `dropProcess`) 진단·연 문서를 걷어
/// 「결정 없음 — 묻기」로 둔다. 곧바로 묻지 않는다(잊기는 「다시 묻기」가 아니다 — 누르면 묻는다).
fn forgetClient(self: *AppSession, c: *Client) void {
    switch (c.phase) {
        .missing, .home_root, .outside_repo, .unasked => return,
        // 준비 중 — 다시 읽는 사이 죽은 서버는 문서·진단을 든 채 여기 있다(곧바로 묻지 않게 「결정 없음」으로 걷는다). 문서가 없어도
        // 「결정 없음」으로 — 그대로 두면 다 담은 뒤 gate 가 결정 없는 표를 읽고 **곧바로 묻는다**(잊기는 다시 묻기가 아니다 — 8회차; 서버가
        // 없던 클라이언트도 「결정 없음」이 되지만 누르면 root 부터 다시 봐 「없음」이 선다).
        .asking, .starting, .ready, .restarting, .failed, .denied, .preparing => {},
    }
    dropProcess(self, c);
    clearClientDiagnostics(self, c);
    for (c.docs.items) |d| d.release(self.allocator);
    c.docs.clearRetainingCapacity();
    c.trust_pending = false;
    c.reask = false;
    c.phase = .unasked;
}

/// 한 클라이언트에 결정을 적용한다(이 창의 답·다른 창의 답이 같은 길). 거부면 떠 있는 서버를 내리고 그 진단을 걷어 「거부됨」으로,
/// 허용이면 기다리던·묻던·거부됐던 클라이언트를 **잠든 채로** 둔다 — 열린 문서가 있으면 같은 pump 의 `syncDocuments` 가 깨워 띄우고,
/// 문서가 없는 클라이언트(닫힌 탭의 서버)는 띄우지 않는다. 이미 떠 있거나 재시작을 기다리는 클라이언트는 그대로다.
fn applyDecision(self: *AppSession, c: *Client, decision: lsp.trust.Decision) void {
    switch (decision) {
        .deny => switch (c.phase) {
            .missing, .denied, .home_root, .outside_repo => {},
            // 준비 중도 걷는다 — 다시 읽는 사이 죽은 서버의 클라이언트는 문서·진단을 든 채 여기 있다(거부 아래 옛 밑줄이 남지 않게). 걷을
            // 것이 없으면 그대로 둔다 — 다 담은 뒤 gate 가 표를 직접 읽는다(서버가 없으면 「없음」이 거부보다 먼저다 — 7회차).
            .preparing => if (c.docs.items.len > 0) denyClient(self, c),
            .asking, .starting, .ready, .restarting, .failed, .unasked => denyClient(self, c),
        },
        .allow => if (c.phase == .denied or c.phase == .asking or c.phase == .unasked or (c.phase == .restarting and c.trust_pending)) {
            c.trust_pending = false;
            c.phase = .restarting;
            c.retry_at_ms = std.math.maxInt(u64);
            c.restarts = 0;
        },
    }
}

/// 거부 — 떠 있는 서버를 내리고 진단·연 문서를 걷어 「거부됨」으로.
fn denyClient(self: *AppSession, c: *Client) void {
    dropProcess(self, c);
    clearClientDiagnostics(self, c);
    for (c.docs.items) |d| d.release(self.allocator);
    c.docs.clearRetainingCapacity();
    c.trust_pending = false;
    c.phase = .denied;
}

/// 그 클라이언트의 문서에 선 서버 진단을 걷는다(낡은 밑줄이 남지 않게 — 서버를 내릴 때).
fn clearClientDiagnostics(self: *AppSession, c: *Client) void {
    for (c.docs.items) |d| for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!d.matches(term)) continue;
        const diags = &term.rt.editor_diagnostics;
        // 그 서버의 칸만(보조 서버 §8.2u — 주 서버를 내려도 ruff 의 밑줄은 남는다).
        const set = serverDiagnostics(diags, c) orelse continue;
        set.list.clearRetainingCapacity();
        set.messages.clearRetainingCapacity();
        diags.lsp_dirty = true;
    };
}

/// 그 클라이언트의 진단 칸 — 주 서버는 `lsp`, 보조 서버는 그 실행 파일 이름의 칸(없으면 잡는다; 칸이 모자라면 `null`).
fn serverDiagnostics(diags: *editor_ops.diagnostics.State, c: *const Client) ?struct { list: *std.ArrayList(diagnostic.Diagnostic), messages: *std.ArrayList(u8) } {
    if (c.role == .primary) return .{ .list = &diags.lsp, .messages = &diags.lsp_messages };
    const set = diags.auxSet(c.server.exe) orelse return null;
    return .{ .list = &set.list, .messages = &set.messages };
}

/// 모달이 **답 없이** 닫혔다(다른 모달이 덮었다·앱이 끝난다) — 기억하지 않는다. 클라이언트는 다시 물을 수 있게 되돌린다.
/// 캡처 하니스가 이것을 잡았다: 종료 경로의 `cancelPendingConfirm` 이 「거부」를 파일에 적어 다음 실행이 서버를 안 띄웠다.
pub fn dismissTrustPrompt(self: *AppSession) void {
    const st = &self.editor_lsp;
    const ak = st.asking_key orelse return;
    defer clearAsking(self);
    for (st.clients.items) |*c| {
        if (!sameKey(c, ak.key()) or c.phase != .asking) continue;
        c.phase = .restarting;
        c.trust_pending = true; // 띄우지 않는다 — 다음 gate 가 다시 묻는다(「다시 묻기」였으면 그것도 그대로 — 답이 아니다)
    }
}

/// 신뢰 시트의 안내 줄(tooling §8.1 「sandbox 하지 못하는 한계를 확인 UX 에 명시」 — 계획 WT1). 무엇을 신뢰하는지(이 저장소의
/// 언어 서버 **전체** + root 경로 — 결정은 root 단위로 기억된다)와 무엇이 일어날 수 있는지(사용자 권한·격리 없음·저장소 밖·빌드
/// 스크립트·툴체인 다운로드)와 **무엇이 실행되는지**(찾아 낸 실행 파일 경로와 그 출처 — 저장소 안의 파일·버전 관리자의 shim, 계획
/// WT5a)를 밝힌다. 예전 문구(「‹서버› 를 실행할까요? … 설정을 읽고 빌드를 실행할 수 있습니다」)는 서버 하나를 묻는 것처럼, 영향이
/// 저장소 안에 머무는 것처럼 읽혔다. 실행 파일 줄은 묻는 클라이언트 하나의 것이다(허락은 저장소의 모든 서버에 선다 — 셋째 줄이
/// 그것을 말한다). 경로 줄은 모달이 가운데를 줄인다(뿌리·잎을 남긴다).
fn setTrustSheetNotes(self: *AppSession, root: []const u8, exe_path: []const u8, real_root: []const u8, config: []const u8) void {
    const st = &self.editor_lsp;
    var shown_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_line = maru.i18n.format(&st.trust_root_note_buf, maru.i18n.t(.lsp_trust_note_root), &.{.{ .s = app_session_mod.homeTildeInto(root, &shown_buf) }});
    const exe = exeLines(&st.trust_exe_note_buf, &st.trust_origin_note_buf, exe_path, exeOrigin(exe_path, root, real_root));
    // **순서가 곧 우선순위다** — 높이가 모자라면 모달이 안내를 끝부터 줄인다. 대가(사용자 권한·격리 없음·저장소 밖)를 맨 앞에,
    // 경로 줄을 맨 끝에 둔다(경로가 먼저 사라지고 경고는 남는다).
    // 출처 경고(shim·저장소 안)는 경고 줄이라 경로 줄보다 앞이다 — 좁으면 경로가 먼저 준다. 경로 두 줄은 한 행에 가운데를 줄인다.
    var n: usize = 0;
    // 그 서버가 읽는 자리의 저장소 설정(계획 WT5b-3 — 있을 때만): 무엇을 읽고 실행하는지(`build.zig`·`Cargo.toml` 처럼 코드를 돌리는 것도).
    // 경로 줄보다 앞이다(좁으면 경로가 먼저 준다).
    const config_line: ?[]const u8 = if (config.len > 0) maru.i18n.format(&st.trust_config_note_buf, maru.i18n.t(.lsp_trust_note_config), &.{.{ .s = config }}) else null;
    for ([_]?[]const u8{ maru.i18n.t(.lsp_trust_note_privileges), maru.i18n.t(.lsp_trust_note_build), maru.i18n.t(.lsp_trust_note_scope), exe.origin_line, config_line }) |line| {
        st.trust_notes[n] = .{ .text = line orelse continue };
        n += 1;
    }
    st.trust_notes[n] = .{ .text = exe.path_line, .fit = .path };
    st.trust_notes[n + 1] = .{ .text = root_line, .fit = .path };
    self.chrome_host.confirm.notes = st.trust_notes[0 .. n + 2];
}

// ── 실행 파일과 버전(계획 workspace-trust WT5a) ───────────────────────────────

const exe_origin = lsp.exe_origin;

/// 사용자 셸 환경(`tool_env.envp()`)의 변수 — 실행 파일의 출처를 그 환경의 자리 변수(`MISE_DATA_DIR` 등)로 가른다(앱 환경과 갈리면
/// 서버가 실제로 받은 자리와 어긋난다).
fn toolEnvValue(env: ?[*:null]const ?[*:0]const u8, name: []const u8) ?[]const u8 {
    const envp = env orelse return null;
    var i: usize = 0;
    while (envp[i]) |e| : (i += 1) {
        const s = std.mem.span(e);
        if (s.len > name.len and s[name.len] == '=' and std.mem.eql(u8, s[0..name.len], name)) return s[name.len + 1 ..];
    }
    return null;
}

/// 실행 파일의 출처 — 저장소 안·버전 관리자의 shim·그 밖. rustup 대리는 **같은 폴더의 `rustup` 과 같은 파일**(장치·inode — 하드 링크든
/// 심링크든)인지로 잰다 — 그 폴더(`~/.cargo/bin`·Homebrew rustup 의 bin)엔 `cargo install` 한 일반 바이너리도 있다. 사용자 셸 환경을
/// 담은 뒤에만 부른다(자리 변수).
fn exeOrigin(path: []const u8, root: []const u8, real_root: []const u8) exe_origin.Origin {
    return exeOriginIn(path, root, real_root, tool_env.envp());
}

/// `exeOrigin` + 그 서버가 받은 환경(`envp` — 저장소의 셸 환경일 수 있다, 계획 WT5b-2)의 자리 변수로.
fn exeOriginIn(path: []const u8, root: []const u8, real_root: []const u8, envp: ?[*:null]const ?[*:0]const u8) exe_origin.Origin {
    const home = toolEnvValue(envp, "HOME") orelse (if (std.c.getenv("HOME")) |h| std.mem.span(h) else "");
    const proxy = sameFileAsSibling(path, "rustup");
    // 저장소 안인지는 실행 파일의 실제 경로로도 본다(보이는 경로는 PATH 표기 그대로라 root 의 실제 경로와 표기가 갈린다 — 적대적 검증).
    var z: [std.fs.max_path_bytes + 1]u8 = undefined;
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_path: ?[]const u8 = if (std.fmt.bufPrintSentinel(&z, "{s}", .{path}, 0)) |pz| (if (std.c.realpath(pz.ptr, &real_buf)) |r| std.mem.sliceTo(r, 0) else null) else |_| null;
    return exe_origin.classify(path, real_path, &.{ root, real_root }, home, envp, toolEnvValue, proxy);
}

/// `path` 가 같은 폴더의 `name` 과 같은 파일인가(장치·inode — 링크를 따라간다).
fn sameFileAsSibling(path: []const u8, name: []const u8) bool {
    const parent = std.fs.path.dirname(path) orelse return false;
    var a_z: [std.fs.max_path_bytes + 1]u8 = undefined;
    var b_z: [std.fs.max_path_bytes + 1]u8 = undefined;
    const a = std.fmt.bufPrintSentinel(&a_z, "{s}", .{path}, 0) catch return false;
    const b = std.fmt.bufPrintSentinel(&b_z, "{s}/{s}", .{ std.mem.trimEnd(u8, parent, "/"), name }, 0) catch return false;
    var sa: std.c.Stat = undefined;
    var sb: std.c.Stat = undefined;
    if (std.c.fstatat(std.posix.AT.FDCWD, a.ptr, &sa, 0) != 0) return false;
    if (std.c.fstatat(std.posix.AT.FDCWD, b.ptr, &sb, 0) != 0) return false;
    return sa.dev == sb.dev and sa.ino == sb.ino;
}

/// 실행 파일의 두 줄 — 경로(`~` 로 줄임)와 출처 경고(shim·저장소 안일 때만). 신뢰 시트의 안내 줄과 정보 명령이 같은 문장을 쓴다.
const ExeLines = struct { path_line: []const u8, origin_line: ?[]const u8 };

fn exeLines(path_buf: []u8, origin_buf: []u8, path: []const u8, origin: exe_origin.Origin) ExeLines {
    var shown_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_line = maru.i18n.format(path_buf, maru.i18n.t(.lsp_trust_note_exe), &.{.{ .s = app_session_mod.homeTildeInto(path, &shown_buf) }});
    const origin_line: ?[]const u8 = switch (origin) {
        .plain => null,
        .repo => maru.i18n.t(.lsp_trust_note_exe_repo),
        .shim => |tool| maru.i18n.format(origin_buf, maru.i18n.t(.lsp_trust_note_exe_shim), &.{.{ .s = tool.name() }}),
    };
    return .{ .path_line = path_line, .origin_line = origin_line };
}

test "LSPB42 앱 로그의 경로 사본 — 제어 문자는 공백(서버 문자열·알림과 같은 규칙 `rpc.displayByte`) (계획 workspace-trust WT5a)" {
    var log_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/a b c", cleanCopy(&log_buf, "/a\nb\x1bc"));
}

/// 띄웠다 — 경로를 굳히고 지난 서버의 이름·버전을 지운다. 앱 로그에 한 줄(tooling §8.1 「실제 executable 을 trace 에 노출」).
fn recordLaunch(self: *AppSession, c: *Client, path: []const u8, envp: [*:null]const ?[*:0]const u8) void {
    if (c.launched_path) |p| self.allocator.free(p);
    c.launched_path = self.allocator.dupe(u8, path) catch null;
    c.launched_origin = exeOriginIn(path, c.root, if (c.trust_key) |k| k.path else c.root, envp);
    if (c.server_name) |n| self.allocator.free(n);
    if (c.server_version) |v| self.allocator.free(v);
    c.server_name = null;
    c.server_version = null;
    if (!builtin.is_test) {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        var rb: [std.fs.max_path_bytes]u8 = undefined;
        std.log.scoped(.lsp).info("started {s}: {s} (root {s})", .{ c.server.exe, cleanCopy(&pb, path), cleanCopy(&rb, c.root) });
    }
}

/// `initialize` 응답의 `serverInfo` 를 담는다(없으면 그대로 — 선택 필드다).
fn recordServerInfo(self: *AppSession, c: *Client, result: ?std.json.Value) void {
    const info = lsp.rpc.serverInfoFromResult(result) orelse return;
    if (c.server_name) |n| self.allocator.free(n);
    if (c.server_version) |v| self.allocator.free(v);
    c.server_name = lsp.rpc.dupeServerText(self.allocator, info.name);
    c.server_version = if (info.version) |v| lsp.rpc.dupeServerText(self.allocator, v) else null;
    if (!builtin.is_test) std.log.scoped(.lsp).info("{s} reports {s} {s}", .{ c.server.exe, c.server_name orelse "?", c.server_version orelse "(no version)" });
}

/// 팔레트 「Language Server: Show Server Info」 — 지금 편집기 문서의 서버: 상태·버전·실행 파일(출처)·저장소와 신뢰 결정·설정 파일(WT5b-3)을 알림으로
/// 보인다(다른 편집기의 `:LspInfo`·Output 패널 자리 — 계획 WT5a). 아직 안 띄웠으면 지금 환경에서 찾아 낸 경로를 보인다(찾기는
/// 실행이 아니다).
pub fn showServerInfo(self: *AppSession) void {
    if (!self.loaded_config.config.lsp.enabled) return self.showNoticeKey(.lsp_info_disabled);
    if (self.tabs.items.len == 0) return self.showNoticeKey(.lsp_info_unavailable);
    const term = pane_ops.activePane(self).activeTerm();
    if (term.kind != .editor or term.rt.editorDocument().opened == null or term.rt.editor_diff != null) return self.showNoticeKey(.lsp_info_unavailable);
    const server = serverForTerm(self, term) orelse return self.showNoticeKey(.lsp_info_unavailable);
    const view = statusFor(self, term) orelse return self.showNoticeKey(.lsp_info_unavailable);
    const root = rootFor(self, term);
    const c: ?*Client = if (root) |r| clientFor(self, r, server) else null;
    // 줄마다의 상한을 다 담는 크기 — 알림 상한(512)을 넘는 몫은 `showNotice` 가 글자 경계에서 자르고 「…」를 붙인다. 알림 상한으로
    // 잡으면 고정 writer 가 조용히 끊는다(글자 가운데에서도).
    var out: [status_text_cap + 3 * std.fs.max_path_bytes + 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    // ① 상태(상태바와 같은 문장)
    var status_buf: [status_text_cap]u8 = undefined;
    w.writeAll(statusText(view, &status_buf)) catch {};
    // **떠 있는** 서버만 띄운 경로·버전을 말한다 — 내린 뒤(재시작 대기·실패·거부·없음)의 지난 값은 지금의 것이 아니다; 그때는 「떠 있지 않음」(적대적 검증).
    const running: ?*Client = if (c) |cl| (if (cl.proc != null and cl.launched_path != null) cl else null) else null;
    // ② 버전 — 서버가 알려 준 것(없을 수 있다)·`initialize` 응답 기다림·아직 안 띄움
    var line_buf: [std.fs.max_path_bytes + 192]u8 = undefined;
    const version_line = if (running) |cl| blk: {
        if (cl.server_version) |v| {
            var nv: [lsp.rpc.server_text_cap * 2 + 2]u8 = undefined;
            const named = std.fmt.bufPrint(&nv, "{s} {s}", .{ cl.server_name orelse cl.server.exe, v }) catch v;
            break :blk maru.i18n.format(&line_buf, maru.i18n.t(.lsp_info_version), &.{.{ .s = named }});
        }
        if (cl.server_name) |n| break :blk maru.i18n.format(&line_buf, maru.i18n.t(.lsp_info_version_unknown_named), &.{.{ .s = n }}); // 이름만(버전은 선택 필드)
        break :blk maru.i18n.t(if (cl.phase == .starting) .lsp_info_version_pending else .lsp_info_version_unknown);
    } else maru.i18n.t(.lsp_info_not_running);
    printLine(&w, version_line);
    // ②-b 보조 서버(§8.2u) — 서버마다 한 줄(상태·설정 파일·실행 파일). 알림은 6 행에서 끝부터 잘리므로 주 서버의 저장소·경로 줄보다 앞이다.
    if (root) |r| printAuxLines(self, &w, term, r);
    // 묻는 root 일 때만 저장소·실행 파일 줄을 둔다 — 묻지 않는 root(저장소 밖·홈, root 를 못 구함)는 상태 줄이 그 이유를 말하고, 그 폴더를
    // 「저장소」라 하면 「저장소 안」 판정이 거짓이며(홈이면 홈 아래 모든 실행 파일) 셸 환경도 읽지 않아 「읽은 뒤에 찾습니다」는 오지 않을
    // 약속이다(적대적 검증). 둘 다 본다 — phase 만 보면 gate 가 root 를 보기 전(첫 pump 전·클릭 직후)에 새고, 지금의 root 만 보면 gate 가
    // 굳힌 상태 줄(「저장소 밖」 — 그 뒤 `git init` 해도 누르기 전엔 그대로)과 어긋난다. 떠 있는 서버는 root 를 다시 보지 않는다 — 그 뒤
    // `.git` 이 사라져도 지금 돌고 있는 실행 파일을 숨기지 않는다.
    if (view.phase == .outside_repo or view.phase == .home_root or (running == null and !askedRoot(root))) return self.showNotice(w.buffered());
    // ③ 저장소와 신뢰 결정 — 실행 파일 줄보다 앞이다: 알림은 6 행까지라 넘치면 끝부터 잘린다(앞의 상태·버전·저장소가 남는다 —
    // 아주 좁은 창에서는 경로 줄이 통째로 밀려날 수 있다, 적대적 검증).
    if (root) |r| {
        var shown_buf: [std.fs.max_path_bytes]u8 = undefined;
        const decision: ?lsp.trust.Decision = if (c) |cl| (if (cl.trust_key) |k| trustOf(self, k.key()) else null) else null;
        const word = if (decision) |d| maru.i18n.t(if (d == .allow) .lsp_trust_list_allowed else .lsp_trust_list_denied) else maru.i18n.t(.lsp_info_undecided);
        var repo_buf: [std.fs.max_path_bytes + 128]u8 = undefined;
        printLine(&w, maru.i18n.format(&repo_buf, maru.i18n.t(.lsp_info_repo), &.{ .{ .s = app_session_mod.homeTildeInto(r, &shown_buf) }, .{ .s = word } }));
        // 설정 파일(계획 WT5b-3) — 그 서버가 읽는 자리에 있는 저장소 설정(문서에서 가장 가까운 것·루트의 것). 실행 파일 줄보다 앞이다(넘치면 끝부터
        // 잘린다 — 경로가 먼저 준다).
        // 저장소 설정을 **읽지 않는** 서버(JSON·CSS·HTML·YAML·Dockerfile 서버 — `config_files` 의 빈 표)는 「찾지 못함」이 아니라 그렇다고 말한다.
        const info_exe = if (c) |cl| cl.server.exe else server.exe;
        var config_buf: [std.fs.max_path_bytes]u8 = undefined;
        const config = configFilesText(info_exe, r, termPath(term), &config_buf);
        var config_line_buf: [std.fs.max_path_bytes + 128]u8 = undefined;
        const reads_none = if (lsp.config_files.specsFor(info_exe)) |specs| specs.len == 0 else false;
        printLine(&w, if (config.len > 0)
            maru.i18n.format(&config_line_buf, maru.i18n.t(.lsp_info_config), &.{.{ .s = config }})
        else
            maru.i18n.t(if (reads_none) .lsp_info_config_not_read else .lsp_info_config_none));
    }
    // ④ 실행 파일 — 출처 경고, 그리고 경로를 맨 끝에. 떠 있으면 띄운 경로와 띄울 때 굳힌 출처, 아니면 지금 찾아 낸 경로 — 셸 환경을
    // 담기 전·다시 읽는 중에는 찾지도 재지도 않는다(그 PATH·자리 변수가 아직 없어 「찾지 못함」·「그 밖」이 된다 — 상태바가 「없음」을
    // 판정하지 않는 것과 같다, 적대적 검증).
    const real_root: []const u8 = if (c) |cl| (if (cl.trust_key) |k| k.path else cl.root) else (root orelse "");
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    var origin_buf: [256]u8 = undefined;
    const exe: ?ExeLines = if (running) |cl|
        exeLines(&line_buf, &origin_buf, cl.launched_path.?, cl.launched_origin)
    else if (!tool_env.settled())
        null
    else if (lsp_process.locate(if (c) |cl| cl.server.exe else server.exe, tool_env.path(), &pbuf)) |p|
        exeLines(&line_buf, &origin_buf, p, exeOrigin(p, root orelse "", real_root))
    else
        null;
    if (exe) |e| {
        if (e.origin_line) |o| printLine(&w, o);
        printLine(&w, e.path_line);
    } else printLine(&w, maru.i18n.t(if (running == null and !tool_env.settled()) .lsp_info_exe_pending else .lsp_info_exe_missing));
    self.showNotice(w.buffered());
}

/// 정보 명령의 보조 서버 줄(§8.2u): 「보조 서버 ‹상태› — 설정 ‹루트 기준 경로› · ‹실행 파일›」. 떠 있으면 띄운 경로, 아니면 지금 찾아 낸 경로
/// (셸 환경을 담기 전에는 찾지 않는다). 경로는 저장소 안이면 루트 기준, 밖이면 홈을 `~` 로.
fn printAuxLines(self: *AppSession, w: *std.Io.Writer, term: *Term, root: []const u8) void {
    const set = auxiliariesFor(self, term, root);
    for (lsp.auxiliary.forGrammar(term.rt.editor_grammar)) |aux| {
        if (!set.contains(aux.tool)) continue;
        const c = clientFor(self, root, aux.server);
        var status_buf: [status_text_cap]u8 = undefined;
        const status = statusText(.{ .phase = if (c) |cl| cl.phase else .restarting, .exe = aux.tool.displayName() }, &status_buf);
        var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cfg_abs: []const u8 = if (c) |cl| (cl.aux_config orelse "") else (auxConfigFor(self, term, root, aux.tool, &cfg_buf) orelse "");
        var cfg_show: [std.fs.max_path_bytes]u8 = undefined;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const exe: ?[]const u8 = if (c) |cl|
            (if (cl.proc != null and cl.launched_path != null) cl.launched_path.? else if (tool_env.settled()) locateFor(cl, tool_env.path(), &pbuf) else null)
        else
            null;
        var exe_show: [std.fs.max_path_bytes]u8 = undefined;
        var line_buf: [status_text_cap + 2 * std.fs.max_path_bytes + 64]u8 = undefined;
        const cfg_text = repoRelative(cfg_abs, root, &cfg_show);
        printLine(w, if (exe) |e|
            maru.i18n.format(&line_buf, maru.i18n.t(.lsp_info_aux), &.{ .{ .s = status }, .{ .s = cfg_text }, .{ .s = repoRelative(e, root, &exe_show) } })
        else
            maru.i18n.format(&line_buf, maru.i18n.t(.lsp_info_aux_no_exe), &.{ .{ .s = status }, .{ .s = cfg_text } }));
    }
}

/// 저장소 안 경로는 루트 기준으로, 밖이면 홈을 `~` 로 줄여(정보 줄).
fn repoRelative(path: []const u8, root: []const u8, buf: []u8) []const u8 {
    if (maru.session.repo_path.underRoot(path, root) and path.len > root.len + 1) return path[root.len + 1 ..];
    return app_session_mod.homeTildeInto(path, buf);
}

/// 그 서버가 읽는 자리에 있는 저장소 설정 파일(계획 workspace-trust WT5b-3 — `lsp.config_files`): 루트 기준 상대 경로를 쉼표로. `doc_path` 의
/// 폴더에서 「가장 가까운」 것을 찾는다(없으면 루트). 문서와 `root` 는 같은 철자다(`rootFor` 가 문서 경로에서 구하고 `underRoot` 로 묶는다).
///
/// **제어 문자는 공백으로**(`rpc.displayByte`) — 루트와 문서 사이 폴더 이름은 신뢰 전 저장소가 정하는 글자다. 확인 상자는 안내 줄을 `\n` 에서
/// 나누므로, 개행 든 폴더 이름이 신뢰 시트에 가짜 안내 줄(「• 이 저장소는 …」)을 끼울 수 있었다(적대적 검증 1회차).
fn configFilesText(exe: []const u8, root: []const u8, doc_path: ?[]const u8, out: []u8) []const u8 {
    const dir: ?[]const u8 = if (doc_path) |p| std.fs.path.dirname(p) else null;
    const text = lsp.config_files.describe(lsp.config_files.specsFor(exe) orelse &.{}, root, dir, {}, fileExists, out);
    for (out[0..text.len]) |*b| b.* = lsp.rpc.displayByte(b.*);
    return text;
}

fn fileExists(_: void, path: []const u8) bool {
    var z: [std.fs.max_path_bytes + 1]u8 = undefined;
    const pz = std.fmt.bufPrintSentinel(&z, "{s}", .{path}, 0) catch return false;
    return std.c.access(pz.ptr, std.c.F_OK) == 0;
}

/// 정보 명령의 root 가 묻는 root 인가 — gate 와 같은 판정(`refusalFor`)을 지금 한다(gate 가 아직 안 봤어도 — 첫 pump 전 등).
fn askedRoot(root: ?[]const u8) bool {
    const r = root orelse return false;
    var kb: [std.fs.max_path_bytes]u8 = undefined;
    const key = trust_store.keyFor(r, &kb) orelse return false;
    return refusalFor(r, key.path) == null;
}

/// 알림에 한 줄 — 앞에 줄바꿈, 제어 문자는 공백(`rpc.displayByte` — 폴더 이름에도 개행이 들 수 있다).
fn printLine(w: *std.Io.Writer, line: []const u8) void {
    w.writeByte('\n') catch return;
    for (line) |b| w.writeByte(lsp.rpc.displayByte(b)) catch return;
}

/// 앱 로그에 쓸 경로 사본 — 제어 문자는 공백(`rpc.displayByte` — 폴더 이름의 개행이 로그 줄을 위조하지 못하게).
fn cleanCopy(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    for (s[0..n], buf[0..n]) |b, *o| o.* = lsp.rpc.displayByte(b);
    return buf[0..n];
}

/// 신뢰 모달의 답(`confirm_accept` / 사용자의 취소) — `app_session` 의 pending_confirm 갈래가 부른다.
pub fn answerTrust(self: *AppSession, allow: bool) void {
    const st = &self.editor_lsp;
    const ak = st.asking_key orelse return;
    // SCM 이 연 시트의 취소는 기억하지 않는다(`asking_scm` 주석) — 묻기만 내린다. 그 사이 이 시트에 합류한(같은 저장소라 `.asking` 에서
    // 기다린) 언어 서버 클라이언트는 「결정 없음 — 누르면 묻는다」(`.unasked`)로 둔다: 그대로 두면 다시 물을 자리가 없어 세션 내내 「허락
    // 대기」에 갇히고(적대적 검증 1회차), 곧바로 다시 물으면 방금 취소한 시트가 언어 서버 문구로 다시 뜬다. 취소 때 아직 묻기 전이던
    // 클라이언트(`.preparing` — 셸 환경을 읽는 중)는 여기 없다: 환경이 다 담기면 제 문구(그 서버를 띄울지)로 묻는다(적대적 검증 2회차 —
    // 한계로 계획에 적었다).
    if (!allow and st.asking_scm) {
        for (st.clients.items) |*c| {
            if (!sameKey(c, ak.key()) or c.phase != .asking) continue;
            c.phase = .unasked;
            c.trust_pending = false;
        }
        clearAsking(self);
        return;
    }
    defer clearAsking(self);
    const decision: lsp.trust.Decision = if (allow) .allow else .deny;
    // 파일에 못 남은 답은 말하지 않는다 — 다음 실행이 다시 묻는다(계획 WT4a 「한계」: 「다시 묻기」의 거부만 옛 허용으로 돌아간다).
    _ = recordTrust(self.io, self.configPath(), .{ .source = .sheet }, ak.key(), decision);
    // 같은 저장소의 이 창 클라이언트 **전부** — 묻던 것만이 아니라 「다시 묻기」로 기다리던 것(문서가 닫혀 gate 를 안 지나는 것까지).
    for (st.clients.items) |*c| {
        if (!sameKey(c, ak.key())) continue;
        // 묻는 root 판정을 아직 안 거친 클라이언트(키가 바뀌었다·「꺼짐」을 눌렀다)는 gate 가 표를 직접 읽는다 — 여기서 「거부됨」으로
        // 세우면 다른 창의 허용이 와도 못 깨운다(`applyTrustChanges` 도 건너뛴다).
        if (!c.scope_checked) continue;
        c.reask = false;
        applyDecision(self, c, decision);
    }
    self.metal_dirty = true;
}

// ── 신뢰 관리(계획 WT4) ───────────────────────────────────────────────────────

/// 신뢰 관리 확인 상자의 동작 — **철회**는 거부로 기억(다시 안 묻는다), **잊기**는 결정을 지운다(다음에 열 때 묻는다). 둘 다 그
/// 저장소의 언어 서버를 모든 창에서 바로 내린다(`applyTrustChanges` — 거부·잊기 둘 다 그 길). 허용은 여기 없다 — 신뢰를 주는 것은
/// 신뢰 시트의 답뿐이다(LSPB23).
pub const ManageAction = enum { revoke, forget };

/// 신뢰 관리 확인 상자를 띄운다. `only` 가 없으면 결정에 맞춰 — 허용이면 [철회][잊기][취소], 거부면 [잊기][취소]; 있으면 그 동작
/// 하나만(팔레트의 「이 저장소」 명령).
fn askManage(self: *AppSession, key: lsp.trust.Key, decision: lsp.trust.Decision, only: ?ManageAction) void {
    const owned = OwnedKey.dupe(self.allocator, key) catch return;
    const primary: ManageAction = only orelse if (decision == .allow) .revoke else .forget;
    const alternate: ?ManageAction = if (only == null and decision == .allow) .forget else null;
    if (alternate) |alt| {
        self.showConfirmChoiceKeys(.lsp_trust_manage, .lsp_trust_manage_prompt, .{ .primary = manageLabel(primary), .alternate = manageLabel(alt) });
    } else {
        self.showConfirmText(.lsp_trust_manage, maru.i18n.t(.lsp_trust_manage_prompt), .{ .confirm = manageLabel(primary), .cancel = .common_cancel });
    }
    // **Enter 는 아무것도 바꾸지 않는다** — 두 동작 모두 모든 창의 서버를 내리므로 처음 포커스를 취소에 둔다(확인 상자 규칙: Enter
    // 자리에는 버리지 않는 것만). 고르는 것은 버튼·←/→ 다(Y 는 첫 버튼을 고른다는 명시적 키라 그대로).
    self.chrome_host.confirm.focused = .cancel;
    // `show` 가 앞 상자(같은 주인이면 그 대상까지 — `cancelPendingConfirm`)를 비운 **뒤에** 채운다.
    const st = &self.editor_lsp;
    if (st.manage_key) |k| k.deinit(self.allocator);
    st.manage_key = owned;
    st.manage_primary = primary;
    st.manage_alternate = alternate;
    setManageNotes(self, owned.key(), primary, alternate);
}

fn manageLabel(a: ManageAction) maru.i18n.Key {
    return switch (a) {
        .revoke => .lsp_trust_revoke,
        .forget => .lsp_trust_forget,
    };
}

/// 관리 상자의 안내 줄 — 저장소 경로, 고를 수 있는 동작마다 그 뜻, 모든 창에서 바로 내린다는 것, **되돌리지 않는 것**(서버가 이미
/// 만든 캐시·빌드 산출물, 적용한 포맷·수정, 따로 떠난 데몬). **경로가 맨 앞이다** — 높이가 모자라면 모달이 끝부터 줄이는데, 이 상자의
/// 질문은 「이 저장소의…?」뿐이라 경로가 대상을 알리는 유일한 줄이다(신뢰 시트는 반대로 경고를 앞에 둔다 — 그쪽 질문에는 서버 이름이
/// 있고, 줄어서 안 되는 것은 대가다). 「이 저장소」 명령은 사용자가 대상을 직접 고르지 않았다.
fn setManageNotes(self: *AppSession, key: lsp.trust.Key, primary: ManageAction, alternate: ?ManageAction) void {
    const st = &self.editor_lsp;
    var n: usize = 0;
    var shown_buf: [std.fs.max_path_bytes + lsp.trust.max_dest_bytes + 1]u8 = undefined;
    const root_line = maru.i18n.format(&st.manage_root_note_buf, maru.i18n.t(.lsp_trust_note_root), &.{.{ .s = trustKeyLabel(key, &shown_buf) }});
    st.manage_notes[n] = .{ .text = root_line, .fit = .path };
    n += 1;
    const offers_revoke = primary == .revoke or alternate == .revoke;
    const offers_forget = primary == .forget or alternate == .forget;
    if (offers_revoke) {
        st.manage_notes[n] = .{ .text = maru.i18n.t(.lsp_trust_manage_note_revoke) };
        n += 1;
    }
    if (offers_forget) {
        st.manage_notes[n] = .{ .text = maru.i18n.t(.lsp_trust_manage_note_forget) };
        n += 1;
    }
    st.manage_notes[n] = .{ .text = maru.i18n.t(.lsp_trust_manage_note_lower) };
    n += 1;
    st.manage_notes[n] = .{ .text = maru.i18n.t(.lsp_trust_manage_note_irreversible) };
    n += 1;
    self.chrome_host.confirm.notes = st.manage_notes[0..n];
}

/// 관리 상자의 답 — `primary`(Enter·첫 버튼) 또는 `alternate`.
pub fn answerManage(self: *AppSession, slot: enum { primary, alternate }) void {
    const st = &self.editor_lsp;
    const k = st.manage_key orelse return;
    defer clearManage(self);
    const action = switch (slot) {
        .primary => st.manage_primary,
        .alternate => st.manage_alternate orelse return,
    };
    // 상자를 띄운 뒤 다른 창·컨트롤 플레인(WT4b)이 결정을 바꿨을 수 있다 — **지금** 표로 다시 본다. 결정이 없어졌으면 아무것도 안 하고,
    // 철회인데 허용이 아니면 적지 않는다(결정이 없던 저장소에 거부를 새로 세우지 않는다 — `manageCurrent`·컨트롤 철회와 같은 규칙).
    const now_decision = trustOf(self, k.key()) orelse return self.showNoticeKey(.lsp_trust_current_none);
    if (action == .revoke and now_decision != .allow) return self.showNoticeKey(.lsp_trust_current_not_allowed);
    const saved = switch (action) {
        .revoke => recordTrust(self.io, self.configPath(), .{ .source = .manage }, k.key(), .deny),
        .forget => forgetTrust(self.io, self.configPath(), .{ .source = .manage }, k.key()),
    };
    // 파일에 못 남았다 — 표에는 서서 서버는 내렸지만 다음 실행은 파일의 옛 결정을 읽는다(철회했는데 허용이 돌아온다). 말 없이 두면
    // 사용자는 거둔 줄 안다.
    if (!saved) self.showNoticeKey(.lsp_trust_manage_not_saved);
    self.metal_dirty = true;
}

/// 관리 상자가 답 없이 닫혔다(취소·다른 상자가 덮었다) — 대상을 놓는다. 아무것도 안 바꾼다.
pub fn clearManage(self: *AppSession) void {
    const st = &self.editor_lsp;
    if (st.manage_key) |k| k.deinit(self.allocator);
    st.manage_key = null;
}

/// 결정을 잊는다(관리 상자의 답) — 앱 전역 표에 「잊었다」를 남긴다. 각 창이 세대를 보고 제 서버를 내린다(`forgetClient`).
/// 파일에 남지 못했으면 `false`.
fn forgetTrust(io: std.Io, config_path: ?[]const u8, origin: trust_store.Origin, key: lsp.trust.Key) bool {
    loadTrust(io, config_path);
    return trust_store.forget(io, origin, key);
}

/// 팔레트 「이 저장소 신뢰 철회·잊기」 — 지금 편집기 문서의 저장소. 할 것이 없으면(언어 서버를 쓰지 않는 문서·결정이 없다·이미 거부다)
/// 알림으로 말하고 상자를 띄우지 않는다.
pub fn manageCurrent(self: *AppSession, action: ManageAction) void {
    if (!self.loaded_config.config.lsp.enabled) return self.showNoticeKey(.lsp_trust_current_disabled);
    if (self.tabs.items.len == 0) return self.showNoticeKey(.lsp_trust_current_unavailable);
    const term = pane_ops.activePane(self).activeTerm();
    if (term.kind != .editor or term.rt.editorDocument().opened == null or term.rt.editor_diff != null) return self.showNoticeKey(.lsp_trust_current_unavailable);
    const root = rootFor(self, term) orelse return self.showNoticeKey(.lsp_trust_current_unavailable);
    // 보조 서버가 있는 문서엔 늘 주 서버도 있다(`auxiliary` 의 `AUX6`) — 신뢰는 저장소 단위라 주 서버의 열쇠로 족하다.
    const server = serverForTerm(self, term) orelse return self.showNoticeKey(.lsp_trust_current_unavailable);
    const c = clientFor(self, root, server) orelse return self.showNoticeKey(.lsp_trust_current_unavailable);
    const key = trustKey(self, c) orelse return self.showNoticeKey(.lsp_trust_current_unavailable);
    const decision = trustOf(self, key) orelse return self.showNoticeKey(.lsp_trust_current_none);
    if (action == .revoke and decision != .allow) return self.showNoticeKey(.lsp_trust_current_not_allowed);
    askManage(self, key, decision, action);
}

/// 신뢰 목록에서 고른 저장소의 관리 상자 — **지금** 표의 결정으로 띄운다. 목록은 연 순간의 사본이라 그 사이 다른 창이 잊었거나
/// 바꿨을 수 있다(사본대로 띄우면 결정이 없는 저장소를 「철회」해 거부가 새로 선다 — `manageCurrent` 가 거절하는 것). 결정이 없어졌으면
/// 알림.
pub fn manageListed(self: *AppSession, key: lsp.trust.Key) void {
    const decision = trustOf(self, key) orelse return self.showNoticeKey(.lsp_trust_current_none);
    askManage(self, key, decision, null);
}

/// 신뢰 목록이 그릴 표를 읽어 둔다(앱을 띄운 뒤 아직 아무 문서도 신뢰를 보지 않았을 수 있다).
pub fn loadTrustForList(self: *AppSession) void {
    ensureTrustLoaded(self);
}

// ── 컨트롤 플레인(계획 WT4b) ──────────────────────────────────────────────────

const control_trust = maru.session.control_lsp_trust;

/// 컨트롤 플레인 `lsp.trust.*` 에 답한다 — 앱 ABI 가 부른다(ABI 는 표를 모른다 — LSPB23). 창이 없어도 표를 읽는다(2026-10-09 사용자
/// 결정 — 옛 자리 이관에 쓸 설정 경로는 첫 창의 것, 창이 없으면 기본 자리). 효과는 관리 상자(WT4a)와 같은 길이다 — 표의 세대가 오르면
/// 각 창의 pump 가 `applyTrustChanges` 로 따른다(거부면 서버를 내리고, 잊으면 「결정 없음」 — 곧바로 묻지 않는다). **부여는 없다**:
/// 철회는 지금 허용인 결정만 거부로 적고, 잊기는 결정을 지울 뿐이다. 응답을 못 만들면(메모리) `null` — 호출자가 응답 없이 닫는다.
/// `peer` 는 그 요청을 보낸 소켓 상대 — 철회·잊기의 감사 기록에 남는다(계획 workspace-trust-audit TA2).
pub fn controlTrust(gpa: std.mem.Allocator, io: std.Io, session: ?*AppSession, request_bytes: []const u8, peer: ?lsp.trust_log.Peer) ?[]u8 {
    var owned_path: ?[]const u8 = null;
    defer if (owned_path) |p| gpa.free(p);
    const config_path: ?[]const u8 = if (session) |sess| sess.configPath() else blk: {
        owned_path = maru.config.loader.defaultConfigPath(gpa) catch null;
        break :blk owned_path;
    };
    loadTrust(io, config_path);
    var impl: ControlTrust = .{ .io = io, .config_path = config_path, .peer = peer };
    return control_trust.respond(gpa, request_bytes, &impl) catch null;
}

const ControlTrust = struct {
    io: std.Io,
    config_path: ?[]const u8,
    /// 감사 기록의 상대(빌린 이름 — 요청을 처리하는 동안만 산다).
    peer: ?lsp.trust_log.Peer,
    /// 맞은 키의 경로 사본 — 응답(`repository`)을 다 쓸 때까지 산다(`apply` 의 지역 버퍼면 응답을 쓸 때 이미 풀렸다 — 판정자 LSPB38 이
    /// 잡았다). 표를 고치는 동안 표가 빌려 준 경로를 쥐지 않으려고 복사한다.
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    /// 맞은 원격 키의 목적지 사본(계획 WT7a) — 경로와 같은 이유.
    dest_buf: [lsp.trust.max_dest_bytes]u8 = undefined,

    /// 결정이 있는 항목 전부(표가 빌려 준 경로 — 응답을 쓰는 동안만 산다).
    pub fn entries(_: *ControlTrust, gpa: std.mem.Allocator) ![]control_trust.Entry {
        var list: std.ArrayList(control_trust.Entry) = .empty;
        errdefer list.deinit(gpa);
        var it = trust_store.decided();
        while (it.next()) |e| try list.append(gpa, .{ .volume = e.key.volume, .path = e.key.path, .decision = wireDecision(e.decision), .host = e.key.dest });
        return list.toOwnedSlice(gpa);
    }

    /// 감사 기록 전체(`.1` 다음 지금 파일) — 응답을 쓴 뒤 `respond` 가 푼다.
    pub fn logText(self: *ControlTrust, gpa: std.mem.Allocator) ?[]u8 {
        return trust_store.readLog(self.io, gpa);
    }

    pub fn apply(self: *ControlTrust, op: control_trust.Op, target: control_trust.Target) control_trust.Outcome {
        const key = switch (findTrustKey(target, &self.path_buf, &self.dest_buf)) {
            .none => return .{ .none = .{ .containing = containingDecision(target, &self.dest_buf) } },
            .ambiguous => return .ambiguous,
            .one => |k| k,
        };
        const previous = trust_store.get(key).?; // `findTrustKey` 는 결정이 있는 키만 낸다
        const prev_wire = wireDecision(previous);
        const matched: control_trust.Key = .{ .volume = key.volume, .path = key.path, .host = key.dest };
        const saved = switch (op) {
            .list, .log => unreachable, // `respond` 가 목록은 `entries`, 기록은 `logText` 로 답한다
            // 철회는 지금 허용인 결정만 거부로 — 이미 거부면 그대로(다시 적지 않는다; 결정이 없던 저장소는 위에서 「없음」이다 — 관리 상자
            // `manageCurrent` 와 같은 규칙).
            .revoke => if (previous == .allow) recordTrust(self.io, self.config_path, .{ .source = .control, .peer = self.peer }, key, .deny) else return .{ .done = .{ .previous = prev_wire, .changed = false, .saved = true, .key = matched } },
            .forget => forgetTrust(self.io, self.config_path, .{ .source = .control, .peer = self.peer }, key),
        };
        return .{ .done = .{ .previous = prev_wire, .changed = true, .saved = saved, .key = matched } };
    }
};

/// 그 경로를 품은(자신이 아닌 조상인) 저장소의 결정 — 가장 가까운 것. 결정은 저장소 root 단위라 하위 폴더를 준 사용자에게 알려 준다(바꾸지는
/// 않는다). 경로는 실제 경로로 풀어 본다 — 풀리면 같은 볼륨의 것만(같은 접두의 다른 디스크를 알려 주지 않게), 못 풀면 글자 그대로. 표가
/// 빌려 준 경로를 돌려준다 — 응답을 쓰는 동안만 산다(그 사이 표를 고치지 않는다).
///
/// 원격 대상(`host`)이면 같은 목적지의 원격 항목만 보고 경로는 글자 그대로 본다(저쪽 기계의 경로라 여기서 풀지 않는다 — 계획 WT7a). 로컬
/// 대상은 원격 항목을 건너뛴다(같은 경로라도 다른 기계다).
fn containingDecision(target: control_trust.Target, dest_buf: *[lsp.trust.max_dest_bytes]u8) ?control_trust.Entry {
    const dest: ?[]const u8 = if (target.host) |h| (lsp.trust.normalizeDest(h, dest_buf) orelse return null) else null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = if (dest == null) trust_store.keyFor(target.path, &buf) else null;
    const real = if (resolved) |k| k.path else target.path;
    var best: ?control_trust.Entry = null;
    var it = trust_store.decided();
    while (it.next()) |e| {
        if (dest) |d| {
            if (!std.mem.eql(u8, e.key.dest, d)) continue;
        } else if (e.key.isRemote()) continue;
        if (resolved) |k| if (e.key.volume != k.volume) continue;
        if (std.mem.eql(u8, e.key.path, real) or !selfOrAncestor(e.key.path, real)) continue;
        if (best) |b| if (b.path.len >= e.key.path.len) continue;
        best = .{ .volume = e.key.volume, .path = e.key.path, .decision = wireDecision(e.decision), .host = e.key.dest };
    }
    return best;
}

fn wireDecision(d: lsp.trust.Decision) control_trust.Decision {
    return switch (d) {
        .allow => .allow,
        .deny => .deny,
    };
}

/// 요청이 가리키는 표의 키. 먼저 표에 **그 글자 그대로** 있는 결정(목록이 준 경로 — 지워진 저장소도 잊을 수 있게), 없으면 실제 경로로
/// 풀어 본다(심링크·`/tmp`↔`/private/tmp`·대소문자만 다른 이름 — 사용자가 친 경로). 같은 경로가 여러 볼륨에 있으면 `volume` 이 고른다.
/// 키의 경로는 `buf` 에 복사한다 — 표를 고치는 동안 빌린 경로를 쥐지 않는다.
///
/// 원격 대상(`host`)은 목적지를 키의 모양으로 맞춘 뒤(`normalizeDest`) 같은 목적지·같은 경로 글자의 원격 항목만 찾는다 — 실제 경로로 풀지
/// 않는다(저쪽 기계의 경로다). 로컬 대상은 원격 항목을 건너뛴다(경로만 같은 원격 항목과 섞여 「여러 볼륨」이 되지 않게 — 계획 WT7a).
fn findTrustKey(target: control_trust.Target, buf: *[std.fs.max_path_bytes]u8, dest_buf: *[lsp.trust.max_dest_bytes]u8) union(enum) { none, ambiguous, one: lsp.trust.Key } {
    if (target.host) |h| {
        const dest = lsp.trust.normalizeDest(h, dest_buf) orelse return .none;
        if (target.path.len > buf.len) return .none;
        const want: lsp.trust.Key = .{ .volume = 0, .path = target.path, .dest = dest };
        if (trust_store.get(want) == null) return .none;
        @memcpy(buf[0..target.path.len], target.path);
        return .{ .one = .{ .volume = 0, .path = buf[0..target.path.len], .dest = dest } };
    }
    var found: ?lsp.trust.Key = null;
    var n: usize = 0;
    var it = trust_store.decided();
    while (it.next()) |e| {
        if (e.key.isRemote()) continue;
        if (!std.mem.eql(u8, e.key.path, target.path)) continue;
        if (target.volume) |v| if (e.key.volume != v) continue;
        found = e.key;
        n += 1;
    }
    if (n > 1) return .ambiguous;
    if (found) |k| {
        if (k.path.len > buf.len) return .none;
        @memcpy(buf[0..k.path.len], k.path);
        return .{ .one = .{ .volume = k.volume, .path = buf[0..k.path.len] } };
    }
    const k = trust_store.keyFor(target.path, buf) orelse return .none;
    if (target.volume) |v| if (k.volume != v) return .none;
    if (trust_store.get(k) == null) return .none;
    return .{ .one = k };
}

// ── 클라이언트 찾기·띄우기 ───────────────────────────────────────────────────

fn clientFor(self: *AppSession, root: []const u8, server: lsp.servers.Server) ?*Client {
    for (self.editor_lsp.clients.items) |*c| {
        if (std.mem.eql(u8, c.root, root) and std.mem.eql(u8, c.server.exe, server.exe)) return c;
    }
    return null;
}

/// 그 문법의 서버 — 후보 중 찾아지는 첫 것(한 번 고르면 세션 동안 그대로). 이름표가 없으면 `null`. `forGrammar` 대신 **여기**를 쓴다 —
/// 후보가 여럿인 언어(TS 계열)에서 찾아보지 않으면 없는 것을 띄우려 든다.
pub fn serverFor(self: *AppSession, g: maru.session.editor.language.Grammar) ?lsp.servers.Server {
    if (self.editor_lsp.resolved.get(g)) |s| return s;
    // 도구 환경을 담기 전에는 기억하지 않는다(짧은 PATH 로 고른 것이 세션 내내 굳지 않게). 처음 담는 중이면 찾아보지 않고 첫 후보를
    // 내고, 다시 읽는 중이면 이미 담아 둔 환경으로 찾는다 — 첫 후보로 세우면 떠 있는 서버를 두고 새 클라이언트가 생겨 버려진다(7회차).
    if (!tool_env.settled()) {
        if (tool_env.path().len == 0) return lsp.servers.forGrammar(g);
        return lsp.servers.resolve(g, {}, struct {
            fn f(_: void, exe: []const u8) bool {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                return lsp_process.locate(exe, tool_env.path(), &buf) != null;
            }
        }.f);
    }
    const picked = lsp.servers.resolve(g, {}, struct {
        fn f(_: void, exe: []const u8) bool {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            return lsp_process.locate(exe, tool_env.path(), &buf) != null;
        }
    }.f) orelse return null;
    self.editor_lsp.resolved.set(g, picked);
    return picked;
}

/// 그 **문서**의 주 서버 — 문법의 서버(`serverFor`)이되 그 문서의 확장자를 다루지 않으면(`Server.serves` — Bash 서버의 `.zsh`) 없다. 문서를 보는
/// 자리(붙이기·호버·정보·신뢰 관리·상태바)는 전부 이것을 부른다 — 한 자리라도 문법만 보면 「붙지 않는데 상태바엔 설치 안내」처럼 갈린다.
pub fn serverForTerm(self: *AppSession, term: *Term) ?lsp.servers.Server {
    const s = serverFor(self, term.rt.editor_grammar) orelse return null;
    const path = termPath(term) orelse return s;
    return if (s.serves(path)) s else null;
}

/// 「없음」인 클라이언트가 다른 후보의 설치를 볼 수 있게 — 다시 골라 달라졌으면 그 서버로 바꾼다(프로세스는 아직 없으니 이름만 바뀐다). 바뀌었으면 true.
fn repickIfMissing(self: *AppSession, c: *Client) bool {
    // 보조 서버는 후보가 하나다 — 문법의 주 서버로 바꾸면 안 된다(§8.2u). Python(AS1)에선 주 서버 클라이언트가 늘 먼저 있어 아래
    // `clientFor` 가 막아 등가지만, 주 서버 후보가 여럿인 TS 에 ESLint 가 붙으면(계획 editor-auxiliary-servers AS3) 다시 고른 후보의
    // 클라이언트가 아직 없을 때 보조 클라이언트가 tsgo 로 바뀐다.
    if (c.role == .auxiliary) return false;
    const g = c.grammar;
    if (g == .none) return false;
    self.editor_lsp.resolved.set(g, null);
    const picked = serverFor(self, g) orelse return false;
    if (std.mem.eql(u8, picked.exe, c.server.exe)) return false;
    // 그 서버의 클라이언트가 이 root 에 이미 있다(다른 문법의 문서가 세웠다 — TS·JS) — 이름을 바꾸면 같은 (root, 서버) 가 둘이 된다
    // (설치하고 다시 읽는 흐름 — 8회차). 이것은 「없음」으로 남고 문서는 다음 sync 가 다시 고른 서버의 클라이언트로 보낸다.
    if (clientFor(self, c.root, picked) != null) return false;
    c.server = picked;
    return true;
}

fn ensureClient(self: *AppSession, root: []const u8, server: lsp.servers.Server, grammar: maru.session.editor.language.Grammar) ?*Client {
    if (clientFor(self, root, server)) |c| return c;
    // 셸 환경을 담기 전에 첫 후보 이름으로 만든 「준비 중」 클라이언트(`serverFor` 는 담기 전에 찾아보지 않는다) — 담은 뒤 고른 서버로
    // 이어 쓴다. 새로 만들면 그것이 gate 를 다시 안 지나 「준비 중」으로 버려진 채 남는다(TS 처럼 후보가 여럿인 언어 — 6회차 적대적 검증).
    // 문법이 아니라 그 **첫 후보 이름**으로 찾는다 — TS·TSX·JS 는 서버를 나눠 써 다른 문법의 문서가 세운 클라이언트일 수 있다(7회차).
    const tentative = lsp.servers.candidatesFor(grammar);
    if (tentative.len > 0) for (self.editor_lsp.clients.items) |*c| if (c.phase == .preparing and c.proc == null and std.mem.eql(u8, c.root, root) and std.mem.eql(u8, c.server.exe, tentative[0].exe)) {
        c.server = server;
        return c;
    };
    const owned = self.allocator.dupe(u8, root) catch return null;
    self.editor_lsp.clients.append(self.allocator, .{ .root = owned, .server = server, .phase = .restarting, .grammar = grammar }) catch {
        self.allocator.free(owned);
        return null;
    };
    return &self.editor_lsp.clients.items[self.editor_lsp.clients.items.len - 1];
}

/// 그 문서의 보조 서버 클라이언트(§8.2u) — `(root, exe)` 로 찾고, 없으면 그 문서의 폴더에서 저장소 실행 파일을 찾아 세운다(저장소 먼저,
/// 그다음 PATH — 2026-10-13 사용자 결정). `config` 는 감지한 설정 파일.
fn ensureAuxClient(self: *AppSession, root: []const u8, aux: lsp.auxiliary.Auxiliary, term: *Term, config: []const u8) ?*Client {
    if (clientFor(self, root, aux.server)) |c| return c;
    const owned = self.allocator.dupe(u8, root) catch return null;
    var c: Client = .{ .root = owned, .server = aux.server, .role = .auxiliary, .phase = .restarting, .grammar = term.rt.editor_grammar, .answers_configuration = aux.answers_configuration };
    c.aux_config = self.allocator.dupe(u8, config) catch null;
    if (termPath(term)) |path| {
        const fs: external_formatter.RealFs = .{ .io = self.io };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (maru.session.editor.external_format.findLocalBinIn(fs, aux.bin_dirs, aux.server.exe, std.fs.path.dirname(path) orelse root, root, &buf)) |p|
            c.local_exe = self.allocator.dupe(u8, p) catch null;
    }
    self.editor_lsp.clients.append(self.allocator, c) catch {
        c.deinit(self.allocator);
        return null;
    };
    return &self.editor_lsp.clients.items[self.editor_lsp.clients.items.len - 1];
}

/// 그 문서의 보조 서버들 — 저장소 설정을 찾은 것(문서마다 처음 한 번 감지해 굳힌다). 설정 파일 경로는 `config_out` 에 도구마다.
fn auxiliariesFor(self: *AppSession, term: *Term, root: []const u8) std.EnumSet(lsp.auxiliary.Tool) {
    if (term.rt.editor_lsp_aux) |set| return set;
    var set: std.EnumSet(lsp.auxiliary.Tool) = .empty;
    const path = termPath(term) orelse return set;
    const fs: external_formatter.RealFs = .{ .io = self.io };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for (lsp.auxiliary.forGrammar(term.rt.editor_grammar)) |aux| {
        if (!aux.appliesTo(path)) continue; // 그 문법 안에서도 다루지 않는 확장자(Biome 의 `scss`·`less`)
        if (lsp.auxiliary.detect(self.allocator, fs, aux.tool, std.fs.path.dirname(path) orelse root, root, &buf) != null) set.insert(aux.tool);
    }
    term.rt.editor_lsp_aux = set;
    return set;
}

/// 보조 서버의 설정 파일(정보·클라이언트 세우기) — 감지를 다시 돈다(설정 경로는 굳히지 않는다; 문서마다 한 번 세울 때만 부른다).
fn auxConfigFor(self: *AppSession, term: *Term, root: []const u8, tool: lsp.auxiliary.Tool, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    const path = termPath(term) orelse return null;
    const fs: external_formatter.RealFs = .{ .io = self.io };
    return lsp.auxiliary.detect(self.allocator, fs, tool, std.fs.path.dirname(path) orelse root, root, buf);
}

/// 그 클라이언트의 실행 파일을 찾는다 — 보조 서버의 저장소 실행 파일이 있으면 그것(실행할 수 있을 때), 아니면 `path` 에서 이름으로.
fn locateFor(c: *const Client, path: []const u8, buf: []u8) ?[]const u8 {
    if (c.local_exe) |p| if (p.len <= buf.len and external_formatter.isExecutableFile(p)) {
        @memcpy(buf[0..p.len], p);
        return buf[0..p.len];
    };
    return lsp_process.locate(c.server.exe, path, buf);
}

fn spawnClient(self: *AppSession, c: *Client, now_ms: u64) void {
    if (!trustKeyHolds(self, c)) return;
    // 환경을 담기 전에는 띄우지 않는다(gate 가 먼저 막지만 문서 없이 재시작을 기다리던 클라이언트도 여기로 온다). 이 저장소는 신뢰했다 —
    // 그 저장소의 셸 환경(계획 WT5b-2 — 루트로 `cd` 한 로그인 셸; 끄거나 못 읽으면 홈 환경)으로 찾고 띄운다. 읽는 중이면 미룬다.
    const view = tool_env.rootView(c.root, repoEnvironmentEnabled(self)) orelse {
        c.phase = .preparing;
        c.root_env_wait = true;
        return;
    };
    c.root_env_wait = false;
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = locateFor(c, view.path, &pbuf) orelse {
        c.phase = .missing;
        return;
    };
    const generation = maru.session.editor.lsp_response_owner.Connection.issue(&self.editor_lsp.last_process_generation) orelse {
        c.phase = .failed;
        return;
    };
    const proc = lsp_process.spawn(self.allocator, exe, c.server.args, c.root, view.envp) catch {
        scheduleRestart(self, c, now_ms);
        return;
    };
    c.proc = proc;
    c.process_generation = generation;
    recordLaunch(self, c, exe, view.envp);
    c.inbuf.clearRetainingCapacity();
    c.encoding = .utf16;
    c.shutdown_at_ms = 0;
    c.started_at_ms = now_ms;
    c.phase = .starting;
    // 열려 있던 문서는 다시 열어야 한다(새 프로세스는 모른다). 옛 프로세스에 걸어 둔 pull 진단도 끝났다.
    for (c.docs.items) |*d| {
        d.sent_version = 0;
        d.pull_seq = 0;
        d.pull_dirty = false;
        d.pull_retry.reset();
        d.barrier_seq = 0;
        d.barrier_dirty = false;
    }
    var uri_buf: [std.fs.max_path_bytes * 3]u8 = undefined;
    const root_uri = fileUriBuf(c.root, &uri_buf) orelse return;
    const msg = lsp.rpc.initializeRequest(self.allocator, root_uri, @intCast(std.c.getpid()), .{ .pull_diagnostics = c.server.pull_diagnostics, .configuration = c.answers_configuration, .enable_semantic_tokens = c.server.enable_semantic_tokens }) catch return;
    defer self.allocator.free(msg);
    _ = send(self, c, msg);
}

fn scheduleRestart(self: *AppSession, c: *Client, now_ms: u64) void {
    _ = self;
    if (c.restarts >= max_restarts) {
        c.phase = .failed;
        return;
    }
    c.retry_at_ms = now_ms + backoff_ms[@min(c.restarts, backoff_ms.len - 1)];
    c.restarts += 1;
    c.phase = .restarting;
}

fn dropProcess(self: *AppSession, c: *Client) void {
    if (c.proc) |*p| {
        // 곧바로 그룹째 내린다 — 서버만 죽이면 그 빌드(zig build·cargo check)가 고아로 남는다. 거두기는 메인 스레드 밖에서.
        var l = lsp_process.handOff(p, self.allocator);
        lowerOffMain(self, (&l)[0..1], 0);
        c.proc = null;
        releaseWaiting(self, c);
    }
    c.inbuf.clearRetainingCapacity();
}

/// 떼어 낸 서버들을 내린다. 제품에서는 **메인 스레드를 막지 않는다**(detach 된 거두기 스레드 — 창 닫기·끄기·죽은 서버) — 다만 앱
/// 종료가 확정됐으면 창이 이미 내려갔고 곧 프로세스가 끝나므로 이 자리에서 기다린다(스레드가 끝나기 전에 앱이 끝나면 그룹 SIGKILL 이
/// 안 간다). 판정자도 이 자리에서 기다린다(거두기가 판정자보다 오래 살지 않게 — `detached_worker_wait` 의 규율).
fn lowerOffMain(self: *AppSession, items: []lsp_process.Lowering, grace_ms: u64) void {
    _ = self;
    if (lowerWaitsInPlace(app_session_mod.appQuitting(), builtin.is_test)) lsp_process.lowerAll(items, grace_ms) else lsp_process.lowerDetached(items, grace_ms);
}

/// 내리기를 이 자리에서 기다리나(위 `lowerOffMain` 의 갈림 — 판정자가 앱 종료 갈래를 따로 잴 수 있게 떼어 둔다).
pub fn lowerWaitsInPlace(app_quitting: bool, in_test: bool) bool {
    return app_quitting or in_test;
}

/// 서버가 내려갔다 — 그 서버의 응답을 기다리던 요청을 놓는다. 응답은 오지 않으므로, 안 놓으면 그 문서의 semantic 색·인레이·
/// 심볼·접기·같은 낱말 강조·자동완성이 **다시는 요청되지 않는다**(각 모듈은 기다리는 동안 새 요청을 막고, 응답에서만 그 막음을
/// 푼다). 문서마다 다시 그리는 넷은 `dirty` 로 두어 다음 서버가 뜨면 다시 묻게 하고, 강조는 caret 의 조용 시계가, 자동완성은 다음
/// 타이핑이 다시 묻는다. 시그니처도 응답이 없으면 새 트리거가 dirty로 합쳐지므로 원본 서버의 대기를 hide로 놓는다.
/// 시한이 있는 hover·smart select와 새 요청을 막지 않는 나머지는 해당 없다.
fn releaseWaiting(self: *AppSession, c: *Client) void {
    for (c.docs.items) |d| for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!d.matches(term)) continue;
        const rt = &term.rt;
        // 막음 풀기는 L2 `lsp_requests.release` 하나다(`dirty` 가 있는 넷은 다시 묻게 두고, 강조는 caret 의 조용 시계가 다시 묻는다).
        const release = maru.session.editor.lsp_requests.release;
        // These gates belong to the primary connection. Sharing a document does
        // not give an auxiliary's shutdown ownership of the primary's requests.
        // proc is detached already; the live document binding still identifies it.
        if (c.role == .primary and boundClientFor(self, term) == c) {
            release(editor_semantic.gate(&rt.editor_semantic));
            release(editor_inlay.gate(&rt.editor_inlay));
            release(editor_symbols.gate(&rt.editor_symbols));
            release(editor_fold_lsp.gate(&rt.editor_fold_lsp));
            release(editor_highlight.gate(&rt.editor_highlight));
        }
        // proc is already detached here. Match the document binding, not ready state.
        editor_signature.onClientStopped(self, c, term);
        // A same-document auxiliary stop must not discard the primary's reply.
        editor_completion.onClientStopped(self, c, term);
    };
}

fn fileUriBuf(path: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    const prefix = "file://";
    if (buf.len < prefix.len) return null;
    @memcpy(buf[0..prefix.len], prefix);
    n = prefix.len;
    for (path) |ch| {
        const keep = std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '-' or ch == '_' or ch == '.' or ch == '~';
        if (keep) {
            if (n >= buf.len) return null;
            buf[n] = ch;
            n += 1;
        } else {
            if (n + 3 > buf.len) return null;
            _ = std.fmt.bufPrint(buf[n..], "%{X:0>2}", .{ch}) catch return null;
            n += 3;
        }
    }
    return buf[0..n];
}

/// 프레임을 씌워 보낸다. 자식이 죽었으면 `false`.
fn send(self: *AppSession, c: *Client, body: []const u8) bool {
    const p = &(c.proc orelse return false);
    var hdr: [64]u8 = undefined;
    const hn = lsp.framing.writeHeader(body.len, &hdr) orelse return false;
    if (!(lsp_process.write(p, self.allocator, hdr[0..hn]) catch return false)) return false;
    return lsp_process.write(p, self.allocator, body) catch false;
}

// ── tick ──────────────────────────────────────────────────────────────────────

/// 세션 tick — `AppSession.tick` 이 부른다.
pub fn pump(self: *AppSession) void {
    // 저장 시 code action·포맷의 시한(§8.2s·§8.2r) — 언어 서버를 꺼도 잰다(기다리던 저장이 남지 않게).
    editor_save_actions.tick(self, self.awakeMs());
    editor_code_action.tick(self, self.awakeMs()); // 메뉴가 늦은 서버를 기다리는 시한(§8.2u)
    editor_format.tick(self, self.awakeMs());
    if (!self.loaded_config.config.lsp.enabled) {
        // 꺼졌다 — 떠 있는 서버를 내린다. 그대로 두면 아무도 stdout 을 안 읽는 서버가 앱 종료까지 남는다.
        if (self.editor_lsp.clients.items.len > 0) stopAll(self);
        // 꺼져 있어도 SCM 이 연 시트는 있다 — 포커스 규칙(아래)은 설정과 무관하게 같다(적대적 검증 2회차: 이 갈래가 일찍 돌아가 꺼진
        // 설정에서만 시트가 남았다).
        if (self.editor_lsp.asking_key != null and !self.window_focused) dropTrustPrompt(self);
        return;
    }
    const now_ms = self.awakeMs();
    // 도구 환경(사용자 셸 환경 — 계획 WT3b)의 결과를 받기만 한다. **시작은 gate 가 한다** — 서버가 필요한 문서가 신뢰 범위 안에 생겼을
    // 때만(편집기를 안 쓰는 실행·홈 루트·저장소 밖 문서에서 사용자 셸 설정을 돌리지 않는다 — 계획 「언제」). 따로 다시 판정시킬 것은
    // 없다 — 「준비 중」·「없음」 클라이언트는 문서가 열려 있으면 gate 가 매 tick 다시 찾고(문서가 닫힌 것은 다시 열 때), 기억해 둔
    // 서버가 새 환경에서 없어지면 `repickIfMissing` 이 그 기억을 비운다. 읽기 시작했거나 다 됐으면(어느 창이 시작했든·받았든) 이 창의 상태바를 다시 그린다.
    tool_env.poll();
    if (tool_env.changeCount() != self.editor_lsp.seen_env_change) {
        self.editor_lsp.seen_env_change = tool_env.changeCount();
        self.metal_dirty = true;
    }
    applyTrustChanges(self);
    // 묻던 창이 포커스를 잃었다(다른 창으로 갔다·퀵 터미널이 숨었다) — 자리를 내놓는다(답이 아니다 — 기억하지 않는다). 그 저장소를 기다리는
    // key 창이 다음 pump 에 묻고, 이 창으로 돌아오면 이 창이 다시 묻는다.
    if (self.editor_lsp.asking_key != null and !self.window_focused) dropTrustPrompt(self);
    syncDocuments(self, now_ms);
    var i: usize = 0;
    while (i < self.editor_lsp.clients.items.len) : (i += 1) {
        const c = &self.editor_lsp.clients.items[i];
        pumpClient(self, c, now_ms);
    }
}

/// 스위치 `lsp.shell-environment` — 사용자의 명시 행동(세팅 토글·행 되돌리기·Reload Config(파일 감시 자동 reload 포함)·전체 리셋)만 부른다(앱 전역 — `tool_env.setEnabled`).
pub fn setShellEnvironmentEnabled(value: bool) void {
    tool_env.setEnabled(value);
}

/// 앱 전역 스위치의 지금 값 — 아직 아무도 정하지 않았으면 `null`. 세팅 화면이 창의 설정 미러를 되맞춘다(다른 창에서 바꾼 값).
pub fn shellEnvironmentOverride() ?bool {
    return tool_env.enabledOverride();
}

/// 앱 전역 환경 제외 목록(설정 `lsp.environment-exclude` — 계획 WT5b-1). 세팅 화면·설정 다시 읽기가 부른다(스위치와 같은 자리).
pub fn setEnvironmentExclude(text: []const u8) void {
    tool_env.setExcluded(text);
}

/// 앱 전역 제외 목록의 지금 값 — 아직 아무도 정하지 않았으면 `null`(세팅 화면의 미러 되맞춤).
pub fn environmentExcludeOverride() ?[]const u8 {
    return tool_env.excludedOverride();
}

/// 이 창의 설정 `lsp.repository-environment`(계획 workspace-trust WT5b-2 — 기본 켜짐). 셸 환경 스위치가 꺼져 있으면 `tool_env` 가 홈
/// 환경(대체)을 준다.
fn repoEnvironmentEnabled(self: *AppSession) bool {
    return self.loaded_config.config.lsp.repository_environment;
}

/// 팔레트 「Language Server: Reload Shell Environment」 — 사용자 셸 환경을 다시 읽는다(셸 설정을 고친 뒤 — 저장소의 셸 환경도 함께, 계획
/// WT5b-2). 떠 있는 서버는 다시 띄울 때 새 환경을 쓴다.
pub fn reloadShellEnvironment(self: *AppSession) void {
    if (!self.loaded_config.config.lsp.enabled) return self.showNoticeKey(.lsp_reload_env_disabled);
    tool_env.reload(self.loaded_config.config.lsp.shell_environment);
    self.metal_dirty = true;
}

fn pumpClient(self: *AppSession, c: *Client, now_ms: u64) void {
    switch (c.phase) {
        .restarting => if (!c.trust_pending and now_ms >= c.retry_at_ms) spawnClient(self, c, now_ms),
        // 이 저장소의 셸 환경을 기다린다(계획 WT5b-2) — 다 되면 띄운다(`spawnClient` 가 다시 미루거나 띄운다).
        .preparing => if (c.root_env_wait and !c.trust_pending) spawnClient(self, c, now_ms) else return,
        .starting, .ready => {},
        .missing, .asking, .denied, .failed, .home_root, .outside_repo, .unasked => return,
    }
    const p = &(c.proc orelse return);
    // 밀린 쓰기가 상한을 넘었다 — 서버가 stdin 을 안 읽는다. 죽은 것으로 보고 재시작 경로로(§8.2a).
    if (p.stalled) {
        onDied(self, c, now_ms);
        return;
    }
    // 유휴 종료(§8.2a): 마지막 문서가 닫힌 지 30 초면 shutdown → exit. 응답이 없으면 5 초 뒤 SIGKILL.
    if (c.docs.items.len == 0 and c.idle_since_ms != 0 and c.shutdown_at_ms == 0 and now_ms - c.idle_since_ms >= idle_shutdown_ms) {
        const msg = lsp.rpc.shutdownRequest(self.allocator) catch return;
        defer self.allocator.free(msg);
        _ = send(self, c, msg);
        c.shutdown_at_ms = now_ms;
    }
    if (c.shutdown_at_ms != 0 and now_ms - c.shutdown_at_ms >= kill_grace_ms) {
        dropProcess(self, c);
        c.phase = .restarting;
        c.retry_at_ms = std.math.maxInt(u64); // 문서가 열리면 다시 띄운다(`syncDocuments` 가 0 으로 되돌린다)
        c.restarts = 0;
        return;
    }
    if (!(lsp_process.flush(p, self.allocator) catch false)) {
        onDied(self, c, now_ms);
        return;
    }
    const r = lsp_process.readInto(p, self.allocator, &c.inbuf, read_budget_per_tick) catch return;
    if (r == .eof or lsp_process.reapIfExited(p)) {
        onDied(self, c, now_ms);
        return;
    }
    drainFrames(self, c, now_ms);
    if (c.proc != null and c.phase == .ready) for (c.docs.items) |*d| {
        if (d.pull_retry.takeDue(now_ms)) requestPull(self, c, d);
    };
    // `initialize` 에 답이 없다 — 멈춘 서버로 보고 재시작 경로로(`initialize_timeout_ms`). 이 tick 에 읽은 것을 **다 처리한 뒤**
    // 판정한다 — 메인 스레드가 오래 멈췄다 깨어난 tick 에 이미 와 있는 응답을 버리고 죽이지 않게.
    if (c.proc != null and c.phase == .starting and now_ms -| c.started_at_ms >= initialize_timeout_ms) {
        dropProcess(self, c);
        scheduleRestart(self, c, now_ms);
        self.metal_dirty = true;
    }
}

fn onDied(self: *AppSession, c: *Client, now_ms: u64) void {
    const was_shutting_down = c.shutdown_at_ms != 0;
    dropProcess(self, c);
    if (was_shutting_down) {
        // 우리가 끝낸 것 — 재시작 예약 없이 잠든다. 문서가 열리면 `syncDocuments` 가 깨운다.
        c.phase = .restarting;
        c.retry_at_ms = std.math.maxInt(u64);
        c.restarts = 0;
        c.shutdown_at_ms = 0;
        return;
    }
    scheduleRestart(self, c, now_ms);
    self.metal_dirty = true;
}

fn drainFrames(self: *AppSession, c: *Client, now_ms: u64) void {
    _ = now_ms;
    while (true) {
        const frame = lsp.framing.next(c.inbuf.items) catch {
            // 못 믿는 스트림 — 죽이고 재시작 경로로.
            dropProcess(self, c);
            scheduleRestart(self, c, self.awakeMs());
            return;
        } orelse break;
        handleFrame(self, c, frame.body);
        // handleFrame 이 죽였을 수 있다(initialize 거절 등) — 그러면 `inbuf` 도 비었으니 프레임을 당기기 **전에** 나간다.
        if (c.proc == null) return;
        const rest = c.inbuf.items.len - frame.consumed;
        std.mem.copyForwards(u8, c.inbuf.items[0..rest], c.inbuf.items[frame.consumed..]);
        c.inbuf.shrinkRetainingCapacity(rest);
    }
}

fn handleFrame(self: *AppSession, c: *Client, body: []const u8) void {
    var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, body, .{}) catch return;
    defer parsed.deinit();
    const kind = lsp.rpc.classify(parsed.value);
    // 보조 서버(§8.2u)에는 진단·code action 만 묻는다 — 그 밖의 응답은 **청하지 않은 것**이다. seq 는 클라이언트마다 따로 세므로 그대로
    // 넘기면 주 서버의 hover·완성 대기를 번호가 같은 보조 서버의 응답이 채운다.
    if (c.role == .auxiliary and kind == .response) {
        switch (kind.response.id) {
            .initialize, .shutdown, .code_action, .code_action_resolve, .diagnostic => {},
            else => {
                self.editor_lsp.aux_dropped_responses += 1;
                return;
            },
        }
    }
    switch (kind) {
        .response => |r| switch (r.id) {
            .initialize => {
                if (r.is_error) {
                    // 서버가 initialize 를 **거절**했다 — 다시 띄워도 같은 답이라 재시작하지 않고 「실패 — 다시」로 선다(클릭으로 재시도).
                    // 그대로 두면 살아 있는 서버가 「시작 중」에 영원히 남는다.
                    dropProcess(self, c);
                    c.phase = .failed;
                    self.metal_dirty = true;
                    return;
                }
                c.encoding = lsp.rpc.positionEncodingFromResult(r.result);
                recordServerInfo(self, c, r.result); // 계획 WT5a — 이름·버전(선택 필드)
                c.signature_triggers = lsp.rpc.signatureTriggersFromResult(r.result); // §8.2d — 트리거 글자는 서버가 준다
                c.formatting_supported = lsp.rpc.formattingSupported(r.result); // §8.2e
                c.rename_supported = lsp.rpc.renameSupported(r.result); // §8.2f
                c.completion_triggers = lsp.rpc.completionTriggersFromResult(r.result); // §8.2g
                c.code_action_caps = lsp.rpc.codeActionCapsFromResult(r.result); // §8.2h
                c.semantic_caps.deinit(self.allocator); // 재시작이면 옛 표를 놓는다
                c.semantic_caps = lsp.semantic.capsFromResult(self.allocator, r.result) catch .{}; // §8.2i
                c.fold_supported = lsp.fold_range.supportedFromResult(r.result); // §8.2j
                c.implementation_supported = lsp.rpc.locationProviderSupported(r.result, .implementation); // §8.2m
                c.type_definition_supported = lsp.rpc.locationProviderSupported(r.result, .type_definition);
                c.declaration_supported = lsp.rpc.locationProviderSupported(r.result, .declaration);
                c.save_caps = lsp.rpc.saveCapsFromResult(r.result); // §8.2k
                c.inlay_supported = lsp.inlay.supportedFromResult(r.result); // §8.2n
                c.symbols_supported = lsp.symbols.supportedFromResult(r.result); // §8.2o
                c.highlight_supported = lsp.highlight.supportedFromResult(r.result); // §8.2p
                c.selection_range_supported = lsp.selection_range.supportedFromResult(r.result); // §8.2q
                c.diagnostic_provider = lsp.rpc.diagnosticProviderFromResult(r.result); // §8.2u — pull 진단
                c.diagnostic_inter_file = lsp.rpc.diagnosticInterFileFromResult(r.result);
                c.phase = .ready;
                c.restarts = 0;
                const msg = lsp.rpc.initializedNotification(self.allocator) catch return;
                defer self.allocator.free(msg);
                _ = send(self, c, msg);
                // 서버별 설정 블롭(§8.2n 「서버 설정」) — TS 계열은 힌트를 켜야 낸다. `initialized` 뒤 한 번.
                // 보조 서버(§8.2u)에는 보내지 않는다 — 그 블롭은 언어(`language_id`)의 주 서버 것이다. ruff(AS1)의 `python` 엔 블롭이 없어
                // 등가지만, ESLint(계획 editor-auxiliary-servers AS3)의 `javascript` 엔 TS 의 힌트 설정이 간다.
                if (c.role == .primary) {
                    if (lsp.rpc.didChangeConfigurationFor(self.allocator, c.server.language_id) catch null) |cfg| {
                        defer self.allocator.free(cfg);
                        if (send(self, c, cfg)) self.editor_lsp.sent_configs += 1;
                    }
                }
                self.metal_dirty = true;
            },
            .shutdown => {
                const msg = lsp.rpc.exitNotification(self.allocator) catch return;
                defer self.allocator.free(msg);
                _ = send(self, c, msg);
            },
            .code_action => |seq| {
                self.editor_lsp.received_code_actions += 1;
                // 저장 시 code action(§8.2s)이 기다리는 응답이면 그쪽이 받는다 — seq 는 메뉴(§8.2h)와 같은 카운터라 겹치지 않는다.
                if (!editor_save_actions.onClientResponse(self, c, seq, if (r.is_error) null else r.result))
                    editor_code_action.onResponse(self, c, seq, if (r.is_error) null else r.result, r.is_error, r.error_message);
            },
            .code_action_resolve => |seq| {
                if (!editor_save_actions.onClientResolveResponse(self, c, seq, if (r.is_error) null else r.result))
                    editor_code_action.onResolveResponse(self, c, seq, if (r.is_error) null else r.result, r.is_error, r.error_message);
            },
            .completion => |seq| {
                self.editor_lsp.received_completions += 1;
                editor_completion.onResponse(self, c, seq, if (r.is_error) null else r.result);
            },
            // error 응답은 result 가 없다(JSON-RPC) — `is_error` 가드는 둘을 함께 실은 서버에 대한 방어(적대적 3회차 C2: 등가).
            .completion_resolve => |seq| editor_completion.onResolveResponse(self, c, seq, if (r.is_error) null else r.result),
            .semantic_tokens => |seq| {
                self.editor_lsp.received_semantic += 1;
                // 어느 문서의 것인지는 seq 로 — 문서마다 대기 seq 하나(§8.2i).
                // `is_error` 는 방어 — 오류 응답은 `result` 가 없어 `null` 만으로도 버려진다(적대적 3회차 C2: 등가).
                if (termWaitingSemantic(self, c, seq)) |t| editor_semantic.onResponse(self, t, seq, r.result, r.is_error, c.encoding);
            },
            .inlay_hint => |seq| {
                self.editor_lsp.received_inlay += 1;
                if (termWaitingInlay(self, c, seq)) |t| editor_inlay.onResponse(self, t, seq, r.result, r.is_error, c.encoding);
            },
            .document_highlight => |seq| {
                self.editor_lsp.received_highlight += 1;
                if (termWaitingHighlight(self, c, seq)) |t| editor_highlight.onResponse(self, t, seq, r.result, r.is_error, c.encoding);
            },
            .selection_range => |seq| {
                self.editor_lsp.received_selection_range += 1;
                if (termWaitingSelectionRange(self, c, seq)) |t| editor_smart_select.onResponse(self, t, seq, r.result, r.is_error, c.encoding);
            },
            .document_symbol => |seq| {
                self.editor_lsp.received_symbols += 1;
                if (termWaitingSymbols(self, c, seq)) |t| editor_symbols.onResponse(self, t, seq, r.result, r.is_error, c.encoding);
            },
            .folding_range => |seq| {
                self.editor_lsp.received_folding += 1;
                if (termWaitingFolding(self, c, seq)) |t| editor_fold_lsp.onResponse(self, t, seq, r.result, r.is_error);
            },
            .rename => |seq| {
                self.editor_lsp.received_renames += 1;
                editor_rename.onResponse(self, c, seq, if (r.is_error) null else r.result, r.is_error, r.error_message);
            },
            .formatting => |seq| {
                self.editor_lsp.received_formattings += 1;
                // 오류 응답은 결과 없음과 같다. JSON-RPC 2.0 은 `error` 가 있으면 `result` 가 **없어야** 한다고 하므로 이 가드를 지워도
                // 동작이 같다(적대적 2회차 B17 등가) — 명세를 어기는 서버에 대한 방어로 남긴다.
                editor_format.onClientResponse(self, c, seq, if (r.is_error) null else r.result, c.encoding);
            },
            .signature => |seq| {
                self.editor_lsp.received_signatures += 1;
                const view: ?lsp.rpc.SignatureView = if (r.is_error) null else lsp.rpc.signatureView(r.result, c.encoding);
                editor_signature.onClientResponse(self, c, seq, view);
            },
            .references => |seq| {
                self.editor_lsp.received_references += 1;
                editor_references.onClientResponse(self, c, .references, seq, if (r.is_error) null else r.result, r.is_error and lsp.rpc.isRetryableError(r.error_code));
            },
            .implementation => |seq| {
                self.editor_lsp.received_references += 1;
                editor_references.onClientResponse(self, c, .implementation, seq, if (r.is_error) null else r.result, r.is_error and lsp.rpc.isRetryableError(r.error_code));
            },
            .type_definition => |seq| {
                self.editor_lsp.received_references += 1;
                editor_references.onClientResponse(self, c, .type_definition, seq, if (r.is_error) null else r.result, r.is_error and lsp.rpc.isRetryableError(r.error_code));
            },
            .declaration => |seq| {
                self.editor_lsp.received_references += 1;
                editor_references.onClientResponse(self, c, .declaration, seq, if (r.is_error) null else r.result, r.is_error and lsp.rpc.isRetryableError(r.error_code));
            },
            .definition => |seq| {
                self.editor_lsp.received_definitions += 1;
                const target: ?lsp.rpc.Target = if (r.is_error) null else lsp.rpc.definitionTarget(r.result);
                editor_definition.onClientResponse(self, c, seq, target);
            },
            .diagnostic => |seq| onPullDiagnosticsWithRetry(self, c, seq, if (r.is_error) null else r.result, r.diagnostic_retrigger),
            .hover => |seq| {
                // 낡은 응답(다른 seq)·에러·빈 내용은 전부 「내용 없음」으로 호버 층에 넘긴다 — 판정은 그쪽이 한다(§8.2b 「요청」).
                const md: ?[]u8 = if (r.is_error) null else lsp.rpc.hoverMarkdown(self.allocator, r.result) catch null;
                defer if (md) |m| self.allocator.free(m);
                self.editor_lsp.received_hovers += 1;
                editor_hover.onClientResponse(self, c, seq, md, lsp.rpc.hoverRange(r.result));
            },
        },
        .notification => |n| {
            if (std.mem.eql(u8, n.method, "textDocument/publishDiagnostics")) onPublishDiagnostics(self, c, n.params);
        },
        .request => |q| {
            // LSP의 null은 선택 없음이다. 빌드 실행을 자동 승인하지 않으면서
            // Metals 초기화가 MethodNotFound 때문에 중단되는 것을 막는다.
            if (lsp.rpc.passiveRequest(q.method)) |passive| {
                const ok = lsp.rpc.nullResult(self.allocator, q.id) catch return;
                defer self.allocator.free(ok);
                _ = send(self, c, ok);
                if (passive == .semantic_refresh) forEachDocTerm(self, c, editor_semantic.onRefresh);
                self.metal_dirty = true;
                return;
            }
            // §8.2n — `workspace/inlayHint/refresh` 는 받는다: `null` 로 답하고 이 클라이언트의 모든 편집기 힌트를 다시 묻게 한다.
            if (std.mem.eql(u8, q.method, lsp.rpc.inlay_refresh_method)) {
                self.editor_lsp.inlay_refreshes += 1;
                const ok = lsp.rpc.nullResult(self.allocator, q.id) catch return;
                defer self.allocator.free(ok);
                _ = send(self, c, ok);
                forEachDocTerm(self, c, editor_inlay.onRefresh);
                self.metal_dirty = true;
                return;
            }
            // §8.2u — 고정 설정이 있는 서버(ESLint)의 `workspace/configuration` 에는 그 설정으로 답한다(읽기 요청 — 답은 우리 상수다).
            if (c.answers_configuration and std.mem.eql(u8, q.method, lsp.rpc.configuration_method)) {
                if (answerConfiguration(self, c, q.id, q.params)) return;
            }
            // §8.2u — pull 서버가 다시 물어 달라고 한다(설정·의존 파일이 바뀌었다): `null` 로 답하고 그 서버의 문서를 다시 묻는다.
            if (c.server.pull_diagnostics and std.mem.eql(u8, q.method, lsp.rpc.diagnostic_refresh_method)) {
                const ok = lsp.rpc.nullResult(self.allocator, q.id) catch return;
                defer self.allocator.free(ok);
                _ = send(self, c, ok);
                self.editor_lsp.diag_refreshes += 1;
                for (c.docs.items) |*d| {
                    d.pull_retry.reset();
                    requestPull(self, c, d);
                }
                return;
            }
            // §8.2a 「하지 않는 것」 — 나머지는 전부 거부.
            self.editor_lsp.rejected_requests += 1;
            const msg = lsp.rpc.methodNotFound(self.allocator, q.id) catch return;
            defer self.allocator.free(msg);
            _ = send(self, c, msg);
        },
        .ignore => {},
    }
}

/// 그 서버의 고정 설정으로 `workspace/configuration` 에 답한다(§8.2u). 설정이 없는 도구면 false(호출자가 거부한다).
fn answerConfiguration(self: *AppSession, c: *Client, id: std.json.Value, params: ?std.json.Value) bool {
    const aux = lsp.auxiliary.byExe(c.server.exe) orelse return false;
    var uri_buf: [std.fs.max_path_bytes * 3]u8 = undefined;
    const root_uri = fileUriBuf(c.root, &uri_buf) orelse return false;
    const blob = (lsp.auxiliary.settingsJson(self.allocator, aux.tool, root_uri, std.fs.path.basename(c.root)) catch return false) orelse return false;
    defer self.allocator.free(blob);
    const msg = lsp.rpc.configurationResult(self.allocator, id, blob, lsp.rpc.configurationItemCount(params)) catch return false;
    defer self.allocator.free(msg);
    if (send(self, c, msg)) self.editor_lsp.answered_configurations += 1;
    return true;
}

/// 문서를 보낸 뒤의 pull(§8.2u) — 그 문서를 묻고, 서버가 파일 간 의존을 알렸으면(`diagnostic_inter_file`) 그 클라이언트의 다른 열린 문서도 다시
/// 묻는다(한 파일의 타입이 다른 파일의 오류를 바꾼다 — push 서버라면 서버가 스스로 다시 게시하던 일이다). 문서를 보내는 두 자리(처음 붙이기·동기화)가
/// 이것 하나를 부른다.
fn pullAfterSend(self: *AppSession, c: *Client, d: *OpenDoc) void {
    d.pull_retry.reset();
    requestPull(self, c, d);
    if (!c.diagnostic_inter_file) return;
    for (c.docs.items) |*o| if (o != d) {
        o.pull_retry.reset();
        requestPull(self, c, o);
    };
}

/// pull 진단을 묻는다(§8.2u) — pull 서버에 그 문서를 보낸 뒤마다·서버의 refresh 마다. 이미 기다리는 것이 있으면 다시 물을 표시만(답이 오면
/// 버리고 묻는다). 장벽을 쳐야 하는 서버(`Server.pull_barrier` — ruby-lsp)는 pull 대신 장벽 요청을 먼저 보내고 그 답이 온 뒤에 묻는다
/// (`onPullDiagnostics`) — 그 서버는 요청이 오면 읽기 스레드가 **그때 적용돼 있는 본문**을 곧 파싱하고 didChange 는 작업 스레드가 순서대로
/// 나중에 적용해, 앞의 요청(완성·이전 pull 의 RuboCop 등)이 작업 스레드를 붙잡고 있으면 pull 이 옛 본문의 진단을 계산해 다음 편집까지
/// 캐시한다(계획 editor-lsp-servers-expand LS4 실측 — 시간을 띄우는 것으로는 못 막는다: 30 ms 를 띄워도 타이핑 중 났다). 작업 스레드는
/// 받은 순서대로 처리하므로 didChange 뒤에 보낸 요청의 답이 왔으면 그 didChange 는 적용됐다.
fn requestPull(self: *AppSession, c: *Client, d: *OpenDoc) void {
    if (!c.server.pull_diagnostics or !c.diagnostic_provider or c.phase != .ready or d.sent_version == 0) return;
    if (d.pull_seq != 0) {
        d.pull_dirty = true;
        return;
    }
    if (!c.server.pull_barrier) return sendPull(self, c, d);
    if (d.barrier_seq != 0) {
        d.barrier_dirty = true;
        return;
    }
    c.diagnostic_seq = lsp.rpc.nextSeq(c.diagnostic_seq);
    const msg = lsp.rpc.pullBarrierRequest(self.allocator, c.diagnostic_seq, d.uri) catch {
        d.pull_retry.schedule(self.awakeMs());
        return;
    };
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) {
        d.pull_retry.schedule(self.awakeMs());
        return;
    }
    d.barrier_seq = c.diagnostic_seq;
    d.barrier_dirty = false;
    self.editor_lsp.sent_pull_barriers += 1;
}

fn sendPull(self: *AppSession, c: *Client, d: *OpenDoc) void {
    c.diagnostic_seq = lsp.rpc.nextSeq(c.diagnostic_seq);
    const msg = lsp.rpc.diagnosticRequest(self.allocator, c.diagnostic_seq, d.uri) catch {
        d.pull_retry.schedule(self.awakeMs());
        return;
    };
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) {
        d.pull_retry.schedule(self.awakeMs());
        return;
    }
    d.pull_seq = c.diagnostic_seq;
    d.pull_version = d.sent_version;
    d.pull_dirty = false;
    self.editor_lsp.sent_pulls += 1;
}

/// pull 진단 응답(§8.2u) — `full` 이면 그 서버의 칸을 갈아 끼우고(`publishDiagnostics` 와 같은 길), `unchanged` 면 둔다. 기다리는 사이 문서를
/// 다시 보냈으면 버리고 다시 묻는다. 본문이 서버가 본 version 이 아니면(아직 보내지 않은 편집) 버리기만 한다 — 그 편집을 보낼 때 묻는다(여기서
/// 다시 물으면 옛 version 으로 묻고 버리기를 보낼 때까지 되풀이한다).
pub fn onPullDiagnostics(self: *AppSession, c: *Client, seq: u32, result: ?std.json.Value) void {
    onPullDiagnosticsWithRetry(self, c, seq, result, false);
}

fn onPullDiagnosticsWithRetry(self: *AppSession, c: *Client, seq: u32, result: ?std.json.Value, retrigger: bool) void {
    // 장벽의 답(`requestPull`) — 결과는 보지 않는다(오류여도 서버가 그 앞의 didChange 를 지났다). 기다리는 사이 다시 보냈으면 장벽을 다시 친다.
    for (c.docs.items) |*b| if (b.barrier_seq != 0 and b.barrier_seq == seq) {
        b.barrier_seq = 0;
        if (b.barrier_dirty) requestPull(self, c, b) else sendPull(self, c, b);
        return;
    };
    const d = for (c.docs.items) |*d| {
        if (d.pull_seq != 0 and d.pull_seq == seq) break d;
    } else return;
    d.pull_seq = 0;
    const again = d.pull_dirty;
    const report = lsp.rpc.pullReportFromResult(result);
    var publication_oom = false;
    if (!again) if (report) |rep| switch (rep) {
        .unchanged => {},
        .full => |items| {
            var wrapper: std.json.ObjectMap = .empty;
            defer wrapper.deinit(self.allocator);
            wrapper.put(self.allocator, "diagnostics", items) catch {
                d.pull_retry.schedule(self.awakeMs());
                return;
            };
            const params: std.json.Value = .{ .object = wrapper };
            var accepted = false;
            for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
                if (!d.matches(term)) continue;
                const opened = term.rt.editorDocument().opened orelse continue;
                if (term.rt.editorDocument().notifications.lsp_version != d.pull_version) continue; // 서버가 본 본문이 아니다 — 보낼 때 다시 묻는다
                const st = &term.rt.editor_diagnostics;
                const set = serverDiagnostics(st, c) orelse continue;
                var staged = lsp.position.prepareDiagnostics(self.allocator, params, opened.file.content, opened.file.lines, c.encoding) catch {
                    publication_oom = true;
                    continue;
                };
                defer staged.deinit(self.allocator);
                st.list.clearRetainingCapacity(); // Borrowed messages must go before the old storage.
                staged.install(self.allocator, set.list, set.messages);
                accepted = true;
                for (set.list.items) |*dg| dg.server = c.server.exe;
                st.lsp_dirty = true;
                _ = editor_ops.diagnostics.refresh(st, self.allocator);
            };
            if (accepted) {
                self.editor_lsp.received_diagnostics += 1;
                self.metal_dirty = true;
            }
        },
    };
    if (report != null and !publication_oom) d.pull_retry.reset();
    if (again) {
        d.pull_retry.reset();
        requestPull(self, c, d);
    } else if (retrigger or publication_oom) {
        d.pull_retry.schedule(self.awakeMs());
    }
}

fn onPublishDiagnostics(self: *AppSession, c: *Client, params: ?std.json.Value) void {
    if (!c.server.acceptsPush(c.diagnostic_provider)) return;
    const p = params orelse return;
    const obj = switch (p) {
        .object => |o| o,
        else => return,
    };
    const uri = switch (obj.get("uri") orelse return) {
        .string => |s| s,
        else => return,
    };
    const doc = for (c.docs.items) |*d| {
        if (std.mem.eql(u8, d.uri, uri)) break d;
    } else return; // 모르는 문서(root 밖·닫힌 것) — 무시(§8.2a)
    var accepted = false;
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (!doc.matches(term)) continue;
        const opened = term.rt.editorDocument().opened orelse continue;
        if (obj.get("version")) |v| switch (v) {
            .integer => |n| if (n != @as(i64, @intCast(term.rt.editorDocument().notifications.lsp_version))) continue,
            else => {},
        };
        const st = &term.rt.editor_diagnostics;
        // 그 서버의 칸만 갈아 끼운다(§8.2u — 한 문서에 서버가 여럿이면 다른 서버의 진단을 지우지 않는다).
        const set = serverDiagnostics(st, c) orelse continue;
        var staged = lsp.position.prepareDiagnostics(self.allocator, p, opened.file.content, opened.file.lines, c.encoding) catch continue;
        defer staged.deinit(self.allocator);
        st.list.clearRetainingCapacity();
        staged.install(self.allocator, set.list, set.messages);
        accepted = true;
        for (set.list.items) |*d| d.server = c.server.exe; // 호버의 `출처(코드)` — 그 진단을 낸 서버(표의 정적 이름)
        st.lsp_dirty = true;
        _ = editor_ops.diagnostics.refresh(st, self.allocator);
    };
    if (accepted) {
        self.editor_lsp.received_diagnostics += 1;
        self.metal_dirty = true;
    }
}

// ── 문서 동기화 ───────────────────────────────────────────────────────────────

fn syncDocuments(self: *AppSession, now_ms: u64) void {
    // 열린 편집기 Term 을 전부 훑는다 — 서버가 필요한 것에 클라이언트를 붙이고(신뢰 거쳐), 문서를 연다/바뀐 것을 보낸다.
    var seen = std.AutoHashMapUnmanaged(u64, void){};
    defer seen.deinit(self.allocator);
    for (self.tabs.items) |tab| {
        for (tab.panes.items) |pane| {
            for (pane.terms.items) |term| {
                if (term.kind != .editor or term.rt.editorDocument().opened == null or term.rt.editor_diff != null) continue;
                // 주 서버 — 설치되지 않았어도 `serverFor` 는 첫 후보를 낸다(「없음」으로 선다). 주 서버가 없는 문서엔 보조 서버도 없다
                // (`auxiliary` 의 `AUX6` — LS1 부터).
                const server = serverForTerm(self, term) orelse continue;
                const root = rootFor(self, term) orelse continue;
                if (ensureClient(self, root, server, term.rt.editor_grammar)) |c| {
                    seen.put(self.allocator, term.surfaceId(), {}) catch return;
                    attachDocument(self, c, term);
                }
                // 보조 서버(§8.2u) — 저장소 설정을 찾은 것마다 같은 길. 주 서버가 설치되지 않아도(「없음」) 뜬다.
                const aux_set = auxiliariesFor(self, term, root);
                for (lsp.auxiliary.forGrammar(term.rt.editor_grammar)) |aux| {
                    if (!aux_set.contains(aux.tool)) continue;
                    var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const c = clientFor(self, root, aux.server) orelse
                        ensureAuxClient(self, root, aux, term, auxConfigFor(self, term, root, aux.tool, &cfg_buf) orelse "") orelse continue;
                    seen.put(self.allocator, term.surfaceId(), {}) catch return;
                    attachDocument(self, c, term);
                }
            }
        }
    }
    // 닫힌 문서 → didClose. 마지막 문서가 닫히면 유휴 시계를 켠다.
    for (self.editor_lsp.clients.items) |*c| {
        var i: usize = 0;
        while (i < c.docs.items.len) {
            const d = c.docs.items[i];
            if (!d.retiring and seen.contains(d.surface_id)) {
                i += 1;
                continue;
            }
            if (c.phase == .ready) {
                const msg = lsp.rpc.didClose(self.allocator, d.uri) catch null;
                if (msg) |m| {
                    defer self.allocator.free(m);
                    _ = send(self, c, m);
                }
            }
            d.release(self.allocator);
            _ = c.docs.swapRemove(i);
        }
        if (c.docs.items.len == 0 and c.idle_since_ms == 0) c.idle_since_ms = now_ms;
    }
}

/// 그 문서를 그 클라이언트에 붙인다 — 신뢰 게이트를 거쳐, 준비됐으면 열거나 바뀐 것을 보낸다(tick 의 동기화).
fn attachDocument(self: *AppSession, c: *Client, term: *Term) void {
    // 시작/재연결·크기 제한 중에도 살아 있는 뷰가 연결의 수명을 유지한다.
    if (c.findDoc(term)) |doc| doc.surface_id = term.surfaceId();
    if (c.docs.items.len == 0 and c.idle_since_ms != 0) c.idle_since_ms = 0;
    if (c.retry_at_ms == std.math.maxInt(u64)) c.retry_at_ms = 0; // 잠들어 있던 서버를 깨운다
    gateTrust(self, c, termPath(term));
    if (c.phase != .ready) return;
    syncOne(self, c, term, .coalesce);
}

/// 신뢰 게이트(§8.2a): 결정이 없으면 묻고(모달 하나만 — 다른 root 는 기다린다), 거부면 `denied`, 허용이면 띄울 수 있게 둔다.
/// `doc_path` 는 이 gate 를 부른 문서 — 신뢰 시트의 설정 파일 줄이 「가장 가까운」 설정을 그 문서에서 찾는다(계획 WT5b-3).
fn gateTrust(self: *AppSession, c: *Client, doc_path: ?[]const u8) void {
    switch (c.phase) {
        .restarting, .missing, .preparing => {},
        else => return,
    }
    if (c.proc != null) return;
    const key = trustKey(self, c) orelse {
        // 실제 경로를 못 구했다(root 가 사라졌다·못 연다) — 무엇을 신뢰하는지 모르므로 띄우지 않는다. 「실패 — 다시」로 세워 tick 마다
        // 다시 풀지 않고, 누르면 다시 시도한다.
        c.trust_pending = true;
        c.phase = .failed;
        return;
    };
    // 묻지 않는 root(계획 WT2b) — 「설치」보다 먼저 이유를 보인다(서버가 있어도 어차피 안 띄운다).
    if (!c.scope_checked) {
        if (refusalFor(c.root, key.path)) |why| {
            // 여기 닿는 클라이언트는 문서가 없다 — 판정 전 클라이언트는 아직 안 떴고, 판정을 다시 하게 된 클라이언트(`rekeyRoot`)는 그때
            // 옛 진단·문서를 걷었다.
            c.trust_pending = false;
            c.reask = false;
            c.phase = why;
            return;
        }
        c.scope_checked = true;
    }
    // 사용자 셸 환경을 담는 중이면 「없음」을 판정하지 않는다(계획 WT3b) — 담으면 다음 gate 가 그 환경으로 찾는다. 처음이면 여기서 시작한다
    // (서버가 필요한 문서가 처음 생긴 순간 — 셸을 안 띄우는 경우는 그 자리에서 정해져 같은 gate 가 바로 이어 간다).
    // 제외 목록은 띄우기 전에 정한다 — 아직 아무도 정하지 않았으면 이 창의 설정으로(다시 읽기 명령이 먼저 담았어도; 계획 WT5b-1).
    if (!ensureToolEnvironment(self)) {
        c.phase = .preparing;
        return;
    }
    // 실행 파일이 없으면 신뢰를 묻지 않는다 — 「설치」가 먼저다. 없는 채면 다른 후보가 생겼는지 다시 고른다(TS 계열 — §8.2a 「서버 찾기」).
    // 사용자 셸 환경의 PATH 로 찾는다. 찾기는 실행이 아니므로 저장소 아래 PATH 항목도 거르지 않는다 — 거르면 저장소 안에 설치한 서버가
    // 늘 「없음」이라 신뢰를 묻지도 못한다(LSPB9 가 드러냈다). 찾은 경로는 신뢰 시트의 실행 파일 줄이 보인다(계획 WT5a).
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const located = locateFor(c, tool_env.path(), &pbuf) orelse blk: {
        // 이미 신뢰한 저장소면 그 저장소의 셸 환경으로도 찾는다(계획 WT5b-2 — nix·devbox 처럼 저장소 셸에서만 생기는 서버). 신뢰 전에는
        // 그 저장소의 훅을 돌리지 않는다 — 결정이 허용일 때만(「다시 묻기」 중도 아니다). 읽는 중이면 그 환경을 기다린다.
        if (repoEnvironmentEnabled(self) and !c.reask and trustOf(self, key) == .allow) {
            const view = tool_env.rootView(c.root, true) orelse {
                c.phase = .preparing;
                c.root_env_wait = true;
                return;
            };
            if (locateFor(c, view.path, &pbuf)) |p| break :blk p;
        }
        if (!repickIfMissing(self, c)) {
            c.phase = .missing;
            return;
        }
        break :blk locateFor(c, tool_env.path(), &pbuf) orelse {
            c.phase = .missing;
            return;
        };
    };
    // 설치된 것을 이제 봤다. 저장소 셸 환경을 기다리는 중이었어도 같다 — 같은 tick 의 `pumpClient` 가 띄우기를 다시 걸어 그 환경을 기다리면
    // 다시 「읽는 중」이 된다(화면엔 오가지 않는다 — LSPE20).
    if (c.phase == .missing or c.phase == .preparing) c.phase = .restarting;
    const stored = if (c.reask) null else trustOf(self, key);
    const decision = stored orelse {
        if (builtin.is_test) if (self.editor_lsp.auto_trust_answer) |ans| {
            _ = recordTrust(self.io, self.configPath(), .{ .source = .sheet }, key, ans);
            c.trust_pending = false;
            c.reask = false;
            if (ans == .deny) c.phase = .denied;
            return;
        };
        c.trust_pending = true; // 답이 올 때까지 **띄우지 않는다** — 다른 root 의 모달이 먼저라도 같다
        if (self.editor_lsp.asking_key) |asking| {
            if (asking.key().eql(key)) c.phase = .asking; // 같은 저장소의 다른 서버 — 그 모달이 답이다
            return; // 한 번에 하나
        }
        // 묻는 것은 **지금 보고 있는 창(key 창)** 뿐이다 — 뒤쪽 창·숨은 퀵 터미널이 물으면 사용자는 모달을 못 찾고 모든 창이 「허락 대기」로
        // 멈춘다. 다른 창은 그 답을 기다리고, 포커스가 오면 묻는다(묻던 창이 포커스를 잃으면 자리를 내놓는다 — `pump`).
        if (!self.window_focused) return;
        // 다른 창이 같은 저장소를 묻고 있으면 그 답을 기다린다(두 창이 같은 저장소를 동시에 묻지 않게 — 계획 WT2). 할당 전에 본다 —
        // 기다리는 창이 tick 마다 복사했다 버리지 않게.
        if (trust_store.claimant(key)) |o| if (o != trustOwner(self)) return;
        // 다른 오버레이(알림 토스트·팔레트·설정)가 떠 있으면 **기다린다** — 지금 띄우면 그쪽이 우리 모달을 닫고(`showNotice` →
        // `cancelPendingClose`) 다음 tick 에 또 띄워 깜빡인다(캡처 하니스에서 실측: 작업 공간 복원 알림과 겹쳤다).
        if (self.anyOverlayOpen()) return;
        // 묻기 직전에 키를 다시 푼다 — 처음 구한 뒤 심링크 대상이 바뀌었으면 옛 대상을 묻게 되고, 답이 옛 대상에 기록된다(「다시 묻기」가
        // 그렇게 사용자가 거부했던 저장소를 허용으로 뒤집었다).
        if (!trustKeyHolds(self, c)) return;
        const owned_root = self.allocator.dupe(u8, c.root) catch return;
        const owned_key = OwnedKey.dupe(self.allocator, key) catch {
            self.allocator.free(owned_root);
            return;
        };
        // 답이 오면 표에 결정이 서고, 답 없이 닫히면 자리가 비어 다음 gate 가 여기서 묻는다.
        if (!trust_store.claim(key, trustOwner(self))) {
            self.allocator.free(owned_root);
            owned_key.deinit(self.allocator);
            return;
        }
        self.editor_lsp.asking_root = owned_root;
        self.editor_lsp.asking_key = owned_key;
        c.phase = .asking;
        var msg_buf: [512]u8 = undefined;
        const text = maru.i18n.format(&msg_buf, maru.i18n.t(.lsp_trust_prompt), &.{.{ .s = c.server.exe }});
        self.showConfirmText(.lsp_trust, text, .{ .confirm = .lsp_trust_allow, .cancel = .lsp_trust_deny });
        // 이 시트는 **비동기로 뜬다**(문서를 열고 서버를 찾은 뒤) — 사용자가 편집기에 치던 Enter·`y`·화살표가 그대로 「허용」이 되면
        // 안 된다(`guardAsync` — 거부 포커스·글자 단축키 없음·키보드 허용은 한 번 더 묻는다). 잘못 들어간 Enter 는 거부로 기억되고
        // 상태바에서 다시 물을 수 있다(보수적인 쪽 — tooling §8.2a).
        self.chrome_host.confirm.guardAsync(maru.i18n.t(.lsp_trust_recheck));
        var config_buf: [std.fs.max_path_bytes]u8 = undefined;
        setTrustSheetNotes(self, c.root, located, key.path, configFilesText(c.server.exe, c.root, doc_path, &config_buf)); // `show` 가 안내를 비우므로 그 뒤에 채운다
        return;
    };
    c.trust_pending = false;
    if (decision == .deny) c.phase = .denied;
}

/// 밀린 쓰기가 있을 때 전문 didChange 를 어떻게 하나. `.coalesce` 는 tick 의 동기화 — 밀린 것이 빠질 때까지 **새로 쌓지 않는다**
/// (전문이라 나중의 전문 하나가 앞의 것들을 대신한다 — range 의 끝은 서버가 마지막으로 받은 본문의 것이다; §8.2a 「프레임당 한 번 최신 본문」). `.now` 는 위치 요청 직전 — 서버가
/// 지금 본문을 알아야 그 요청의 위치가 맞으므로 밀려 있어도 보낸다.
const SyncMode = enum { coalesce, now };

fn syncOne(self: *AppSession, c: *Client, term: *Term, mode: SyncMode) void {
    const opened = term.rt.editorDocument().opened orelse return;
    if (opened.file.content.len > max_sync_bytes) return; // §8.2a: 상한 넘는 문서는 안 보낸다
    const version: u64 = term.rt.editorDocument().notifications.lsp_version;
    if (c.findDoc(term)) |d| {
        d.surface_id = term.surfaceId(); // 한 뷰 종료 뒤에도 살아 있는 대표를 갱신한다.
        if (d.sent_version == version) return;
        if (mode == .coalesce and d.sent_version != 0) if (c.proc) |p| if (p.pending_out.items.len > 0) return; // 밀린 것이 빠진 뒤의 tick 에 최신 본문으로
        if (d.sent_version == 0) {
            const msg = lsp.rpc.didOpen(self.allocator, d.uri, lsp.servers.languageIdForPath(term.rt.editor_grammar, termPath(term) orelse "") orelse c.server.language_id, @intCast(version), opened.file.content) catch return;
            defer self.allocator.free(msg);
            if (!send(self, c, msg)) return;
        } else {
            const msg = lsp.rpc.didChange(self.allocator, d.uri, @intCast(version), d.sent_end, opened.file.content) catch return;
            defer self.allocator.free(msg);
            if (!send(self, c, msg)) return;
            self.editor_lsp.sent_changes += 1;
        }
        d.markSent(version, opened.file.content, opened.file.lines, c.encoding);
        pullAfterSend(self, c, d); // §8.2u — pull 서버는 보낸 뒤에 물어야 검사한다
        return;
    }
    const path = termPath(term) orelse return;
    const uri = lsp.rpc.fileUri(self.allocator, path) catch return;
    if (term.rt.editorDocument().notifications.lsp_version == 0) term.rt.editorDocument().notifications.lsp_version = 1; // version 0 은 「안 보냈다」의 자리
    const v: u64 = term.rt.editorDocument().notifications.lsp_version;
    c.docs.ensureUnusedCapacity(self.allocator, 1) catch {
        self.allocator.free(uri);
        return;
    };
    const pin = if (term.rt.editor_document_lease) |lease|
        @constCast(lease.owner).retain(lease, .read) catch {
            self.allocator.free(uri);
            return;
        }
    else
        null;
    var committed = false;
    defer if (!committed) {
        if (pin) |held| _ = @constCast(held.owner).release(held) catch false;
    };
    const msg = lsp.rpc.didOpen(self.allocator, uri, lsp.servers.languageIdForPath(term.rt.editor_grammar, termPath(term) orelse "") orelse c.server.language_id, @intCast(v), opened.file.content) catch {
        self.allocator.free(uri);
        return;
    };
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) {
        self.allocator.free(uri);
        return;
    }
    c.docs.appendAssumeCapacity(.{ .surface_id = term.surfaceId(), .document = pin, .uri = uri, .sent_version = 0 });
    c.docs.items[c.docs.items.len - 1].markSent(v, opened.file.content, opened.file.lines, c.encoding);
    committed = true;
    pullAfterSend(self, c, &c.docs.items[c.docs.items.len - 1]); // §8.2u
}

/// 문서 크기 상한(§3.0 의 상한과 같은 자리 — 전문 동기화라 전문이 프레임마다 갈 수 있다).
pub const max_sync_bytes: usize = 4 * 1024 * 1024;

/// 문서 편집 통지 — `notifyDocumentEdit`가 revision마다 한 번 부른다. version 을 올려 다음 pump 가 didChange 를 보내게.
pub fn noteEdited(term: *Term) void {
    if (term.rt.editorDocument().notifications.lsp_version == 0) term.rt.editorDocument().notifications.lsp_version = 1;
    term.rt.editorDocument().notifications.lsp_version += 1;
}

/// 상태바 문구(§8.2a) — phase 마다 하나. 보간은 i18n §6.3 진입점 `i18n.format` 하나다. 넘치면 `format` 이 「…」로 자른다(서버
/// 이름은 고정 표 `session/lsp/servers.zig` 의 짧은 이름이다). 버퍼는 `status_text_cap` 로 **타입에 박는다** — 부르는 쪽이 다른 크기를
/// 쓰면 컴파일되지 않아, 판정자(LSPB10)가 잰 크기가 곧 제품 크기다.
pub fn statusText(view: StatusView, buf: *[status_text_cap]u8) []const u8 {
    const key: maru.i18n.Key = switch (view.phase) {
        .missing => if (!view.env_failed) .lsp_status_missing else if (view.env_retried) .lsp_status_missing_env_install else .lsp_status_missing_env,
        .preparing => .lsp_status_preparing,
        .asking => .lsp_status_asking,
        .starting => .lsp_status_starting,
        .restarting => .lsp_status_restarting,
        .failed => .lsp_status_failed,
        .denied => .lsp_status_denied,
        .home_root => .lsp_status_home_root,
        .outside_repo => .lsp_status_outside_repo,
        .unasked => .lsp_status_unasked,
        .ready => return maru.i18n.format(buf, "{0}", &.{.{ .s = view.exe }}),
    };
    return maru.i18n.format(buf, maru.i18n.t(key), &.{.{ .s = view.exe }});
}

// ── 상태바·클릭 ───────────────────────────────────────────────────────────────

pub const StatusView = struct {
    phase: Phase,
    exe: []const u8,
    /// 사용자 셸 환경을 못 읽어 앱 환경으로 대신했다(`tool_env.usingAppFallback` — 앞서 담은 셸 환경을 지킨 실패는 아니다). 「없음」이
    /// 그 탓일 수 있어 문구가 그렇게 말하고 클릭이 다시 읽는다.
    env_failed: bool = false,
    /// 사용자가 다시 읽었는데도 못 읽었다 — 클릭은 다시 읽기 대신 설치로(문구는 셸 환경 실패를 그대로 말한다).
    env_retried: bool = false,
};

/// 상태바 문구 버퍼 크기 — `statusText` 의 인자 타입이다(상태바·판정자가 같은 크기를 쓸 수밖에 없다).
pub const status_text_cap = 128;

/// 활성 편집기 Term 의 서버 상태(상태바 항목 — §8.2a). 서버 이름표가 없거나 root 밖이면 `null`(항목 없음).
pub fn statusFor(self: *AppSession, term: *Term) ?StatusView {
    if (!self.loaded_config.config.lsp.enabled) return null;
    if (term.kind != .editor or term.rt.editorDocument().opened == null or term.rt.editor_diff != null) return null;
    const server = serverForTerm(self, term) orelse return null;
    const root = rootFor(self, term) orelse return null;
    // 다시 읽었는데도 못 읽었으면 다시 읽기를 더 권하지 않는다 — 클릭은 설치로 가되 문구는 셸 환경 실패를 그대로 말한다(설치 위치가
    // 셸 설정에만 있으면 설치해도 못 찾는다 — 원인을 지우면 사용자가 짐작할 길이 없다, 9회차).
    const env_failed = tool_env.usingAppFallback();
    const env_retried = tool_env.failedAfterReload();
    const c = clientFor(self, root, server) orelse return .{ .phase = if (tool_env.settled()) .missing else .preparing, .exe = server.exe, .env_failed = env_failed, .env_retried = env_retried };
    // 답을 기다리는 동안(모달이 다른 오버레이 뒤에서 순서를 기다리거나 떠 있는 동안)은 「허락 대기」다 — 「다시 시작 중」이 아니다.
    if (c.trust_pending and c.phase == .restarting) return .{ .phase = .asking, .exe = server.exe };
    return .{ .phase = c.phase, .exe = server.exe, .env_failed = env_failed, .env_retried = env_retried };
}

/// **요청 전에 문서를 먼저 맞춘다** — 위치를 싣는 요청(hover·definition·signatureHelp)이 그 프레임의 편집보다 먼저 서버에 닿으면
/// 서버는 옛 본문의 자리를 본다(SIG1 실측: `add(` 를 친 직후의 요청이 didChange 보다 먼저 가서 `null` 이 왔다). 동기화는 프레임 끝에 한
/// 번이지만(§8.2a), 요청이 나가는 순간에는 밀린 didChange 를 그 자리에서 보낸다.
fn flushDocument(self: *AppSession, c: *Client, term: *Term) void {
    if (c.phase != .ready) return;
    syncOne(self, c, term, .now);
}

/// 그 Term 의 문서를 연 **ready** 클라이언트(있으면). 호버(§8.2b)가 「서버가 있는가」를 이것으로 묻는다.
pub fn readyClientFor(self: *AppSession, term: *Term) ?*Client {
    if (!self.loaded_config.config.lsp.enabled) return null;
    const c = boundClientFor(self, term) orelse return null;
    if (c.phase != .ready or c.proc == null) return null;
    return c;
}

/// Document binding survives proc detachment until releaseWaiting finishes.
/// This is a lookup for shutdown ownership, not permission to send a request.
pub fn boundClientFor(self: *AppSession, term: *Term) ?*Client {
    if (term.kind != .editor or term.rt.editorDocument().opened == null or term.rt.editor_diff != null) return null;
    const server = serverForTerm(self, term) orelse return null;
    const root = rootFor(self, term) orelse return null;
    const c = clientFor(self, root, server) orelse return null;
    if (c.findDoc(term) == null) return null;
    return c;
}

/// 그 Term 의 서버가 준 시그니처 트리거 글자(서버가 없거나 ready 아니면 `null`).
pub fn signatureTriggersFor(self: *AppSession, term: *Term) ?lsp.rpc.SignatureTriggers {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.signature_triggers.supported) return null;
    return c.signature_triggers;
}

/// 그 문서의 언어 서버가 **지금** 문서 포맷을 할 수 있나(요청은 보내지 않는다) — `requestFormatting` 과 같은 조건(준비된 클라이언트·
/// `documentFormattingProvider`). 외부 포매터(§8.2t)가 Rust·Zig 의 `auto` 에서 rustfmt·zig fmt 를 직접 부를지 가른다.
pub fn canFormat(self: *AppSession, term: *Term) bool {
    const c = readyClientFor(self, term) orelse return false;
    return c.formatting_supported;
}

/// `textDocument/formatting` 을 보낸다(§8.2e). 서버가 없거나 지원하지 않으면 `null`. 요청 전에 밀린 didChange 를 먼저 보낸다.
pub fn requestFormatting(self: *AppSession, term: *Term) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.formatting_supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    c.formatting_seq = lsp.rpc.nextSeq(c.formatting_seq); // i32 칸 안에서 돈다(§8.2a id)
    // 들여쓰기는 그 문서의 단위(§8.2e ③ — 계획 editor-typing-rules TR1): 공백 파일이면 `insertSpaces` 참·그 폭, 탭 파일이면 거짓·탭 폭.
    // VS Code 도 감지한 모델 옵션을 보낸다 — 거짓으로 고정하면 공백 파일을 서버가 탭으로 바꿔 포맷한다.
    const unit = editor_ops.guides_client.editUnit(term);
    const msg = lsp.rpc.formattingRequest(self.allocator, c.formatting_seq, d.uri, if (unit.tabs) @max(1, term.rt.editor_tab_width) else unit.width, !unit.tabs) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_formattings += 1;
    return c.formatting_seq;
}

/// `textDocument/signatureHelp` 를 보낸다(§8.2d). 보냈으면 그 seq.
pub fn requestSignatureHelp(self: *AppSession, term: *Term, offset: usize, kind: lsp.rpc.SignatureTriggerKind, trigger_char: ?u8, is_retrigger: bool) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    flushDocument(self, c, term); // 위치 요청은 지금 본문 기준이어야 한다
    if (!c.signature_triggers.supported) return null;
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const content = opened.file.content;
    const off = @min(offset, content.len);
    const line_idx = opened.file.lines.lineAt(off);
    const line = opened.file.lines.line(line_idx) orelse return null;
    const text = content[line.start..line.contentEnd()];
    const character = lsp.position.characterOf(text, @intCast(off -| line.start), c.encoding);
    c.signature_seq = lsp.rpc.nextSeq(c.signature_seq); // i32 칸 안에서 돈다(§8.2a id)
    const msg = lsp.rpc.signatureHelpRequest(self.allocator, c.signature_seq, d.uri, @intCast(line_idx), character, kind, trigger_char, is_retrigger) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_signatures += 1;
    return c.signature_seq;
}

/// `textDocument/definition` 을 보낸다(§8.2c). 위치 변환은 hover 와 같다. 보냈으면 그 seq.
pub fn requestDefinition(self: *AppSession, term: *Term, offset: usize) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    flushDocument(self, c, term); // 위치 요청은 지금 본문 기준이어야 한다
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const content = opened.file.content;
    const off = @min(offset, content.len);
    const line_idx = opened.file.lines.lineAt(off);
    const line = opened.file.lines.line(line_idx) orelse return null;
    const text = content[line.start..line.contentEnd()];
    const character = lsp.position.characterOf(text, @intCast(off -| line.start), c.encoding);
    c.definition_seq = lsp.rpc.nextSeq(c.definition_seq); // i32 칸 안에서 돈다(§8.2a id)
    const msg = lsp.rpc.definitionRequest(self.allocator, c.definition_seq, d.uri, @intCast(line_idx), character) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_definitions += 1;
    return c.definition_seq;
}

/// `textDocument/references` 를 보낸다(§8.2l) — 정의 요청과 같은 자리 계산. 서버가 없거나 ready 아니면 `null`.
pub fn requestReferences(self: *AppSession, term: *Term, offset: usize) ?u32 {
    return requestLocations(self, term, .references, offset);
}

/// 그 종류의 provider 가 있는가(ready 클라이언트 기준). 없으면 요청하지 않는다(§8.2m ② — tsgo 는 없는 것을 물으면 `-32600`).
pub fn locationKindSupported(self: *AppSession, term: *Term, kind: lsp.rpc.LocationKind) bool {
    const c = readyClientFor(self, term) orelse return false;
    return switch (kind) {
        .references => true, // §8.2l — referencesProvider 는 따로 읽지 않는다(셋 다 낸다)
        .implementation => c.implementation_supported,
        .type_definition => c.type_definition_supported,
        .declaration => c.declaration_supported,
    };
}

/// 위치 요청(§8.2m) — 종류만 다르고 자리 계산·flush·seq 규율은 같다. 서버가 없거나 ready 아니면 `null`.
pub fn requestLocations(self: *AppSession, term: *Term, kind: lsp.rpc.LocationKind, offset: usize) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const content = opened.file.content;
    const off = @min(offset, content.len);
    const line_idx = opened.file.lines.lineAt(off);
    const line = opened.file.lines.line(line_idx) orelse return null;
    const text = content[line.start..line.contentEnd()];
    const character = lsp.position.characterOf(text, @intCast(off -| line.start), c.encoding);
    // 종류마다 seq 를 따로 든다 — 응답 대조는 `(칸, seq)` 로 하고 `waiting_kind` 가 종류를 가르므로 하나를 나눠 써도 관측은 같다(적대적 C1: 등가).
    // 그래도 가르는 이유는 id 표의 뜻이다: 칸마다 자기 seq 가 돈다(§8.2a).
    const seq_slot: *u32 = switch (kind) {
        .references => &c.references_seq,
        .implementation => &c.implementation_seq,
        .type_definition => &c.type_definition_seq,
        .declaration => &c.declaration_seq,
    };
    seq_slot.* = lsp.rpc.nextSeq(seq_slot.*);
    const msg = lsp.rpc.locationRequest(self.allocator, kind, seq_slot.*, d.uri, @intCast(line_idx), character) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_references += 1;
    return seq_slot.*;
}

/// `textDocument/rename` 을 보낸다(§8.2f). 서버가 없거나 `renameProvider` 가 없으면 `null`. 요청 전에 밀린 didChange 를 먼저 보낸다.
pub fn requestRename(self: *AppSession, term: *Term, offset: usize, new_name: []const u8) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.rename_supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const content = opened.file.content;
    const off = @min(offset, content.len);
    const line_idx = opened.file.lines.lineAt(off);
    const line = opened.file.lines.line(line_idx) orelse return null;
    const text = content[line.start..line.contentEnd()];
    const character = lsp.position.characterOf(text, @intCast(off -| line.start), c.encoding);
    c.rename_seq = lsp.rpc.nextSeq(c.rename_seq); // i32 칸 안에서 돈다(§8.2a id)
    const msg = lsp.rpc.renameRequest(self.allocator, c.rename_seq, d.uri, @intCast(line_idx), character, new_name) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_renames += 1;
    return c.rename_seq;
}

/// `textDocument/completion` 을 보낸다(§8.2g). 서버가 없거나 `completionProvider` 가 없으면 `null`. 요청 전에 밀린 didChange 를 먼저 보낸다.
pub fn requestCompletion(self: *AppSession, term: *Term, offset: usize, trigger_char: ?u8) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.completion_triggers.supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const content = opened.file.content;
    const off = @min(offset, content.len);
    const line_idx = opened.file.lines.lineAt(off);
    const line = opened.file.lines.line(line_idx) orelse return null;
    const text = content[line.start..line.contentEnd()];
    const character = lsp.position.characterOf(text, @intCast(off -| line.start), c.encoding);
    c.completion_seq = lsp.rpc.nextSeq(c.completion_seq); // i32 칸 안에서 돈다(§8.2a id)
    const msg = lsp.rpc.completionRequest(self.allocator, c.completion_seq, d.uri, @intCast(line_idx), character, trigger_char) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_completions += 1;
    return c.completion_seq;
}

/// 그 클라이언트에 `textDocument/codeAction` 을 보낸다(§8.2h). `range` 는 byte 반열림 — 서버 인코딩의 줄·글자로 옮기고, 그 범위와 겹치는
/// **그 서버의** 진단을 문맥으로 싣는다(range·message·severity·code·data — §8.2u). `codeActionProvider` 가 없으면 `null`.
pub fn requestCodeAction(self: *AppSession, c: *Client, term: *Term, start: usize, end: usize) ?u32 {
    return requestCodeActionImpl(self, c, term, start, end, null);
}

/// 저장 시 code action(§8.2s) — 문서 전체에 그 kind 하나만(`only`, `triggerKind: 2`). 문맥 진단은 **그 서버의** 진단 전부(fixAll 류가 쓴다).
pub fn requestCodeActionOnSave(self: *AppSession, c: *Client, term: *Term, kind: []const u8) ?u32 {
    const len = (term.rt.editorDocument().opened orelse return null).file.content.len;
    return requestCodeActionImpl(self, c, term, 0, len, kind);
}

/// 그 문서의 code action 을 하는 클라이언트들(§8.2h·§8.2u) — 준비됐고 그 문서를 열었으며 `codeActionProvider` 가 있는 것, **주 서버 먼저**.
pub const max_doc_clients: usize = 1 + editor_ops.diagnostics.max_aux;
pub fn codeActionClients(self: *AppSession, term: *Term, buf: *[max_doc_clients]*Client) []*Client {
    var n: usize = 0;
    for ([_]Role{ .primary, .auxiliary }) |role| for (self.editor_lsp.clients.items) |*c| {
        if (n == buf.len) break;
        if (c.role != role or c.phase != .ready or c.proc == null or !c.code_action_caps.supported) continue;
        if (c.findDoc(term) == null) continue;
        buf[n] = c;
        n += 1;
    };
    return buf[0..n];
}

/// 그 문서를 연 준비된 클라이언트 중 그 실행 파일의 것(메뉴 항목·저장 단계가 기억한 서버를 되찾는다 — 클라이언트 표는 자라며 옮겨지므로
/// 포인터 대신 이름으로 든다).
pub fn docClientByExe(self: *AppSession, term: *Term, exe: []const u8) ?*Client {
    for (self.editor_lsp.clients.items) |*c| {
        if (!std.mem.eql(u8, c.server.exe, exe) or c.phase != .ready or c.proc == null) continue;
        if (c.findDoc(term) != null) return c;
    }
    return null;
}

fn requestCodeActionImpl(self: *AppSession, c: *Client, term: *Term, start: usize, end: usize, only: ?[]const u8) ?u32 {
    if (!c.code_action_caps.supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const content = opened.file.content;
    const s = @min(start, content.len);
    const e = @min(@max(end, s), content.len);
    const range: lsp.rpc.LspRange = .{ .start = lspPos(opened, s, c.encoding), .end = lspPos(opened, e, c.encoding) };
    var diags: std.ArrayList(lsp.rpc.ContextDiagnostic) = .empty;
    defer diags.deinit(self.allocator);
    // **그 서버의** 진단만(§8.2u) — 서버는 자기가 낸 진단(과 그 `data`)으로 fix 를 만든다.
    const own = serverDiagnostics(&term.rt.editor_diagnostics, c) orelse return null;
    for (own.list.items) |dg| {
        // 겹침(반열림) — caret 하나(s == e)는 그 자리를 덮는 진단.
        const overlaps = if (s == e) (dg.start <= s and s < @max(dg.end, dg.start + 1)) else (dg.start < e and s < dg.end);
        if (!overlaps) continue;
        diags.append(self.allocator, .{
            .range = .{ .start = lspPos(opened, dg.start, c.encoding), .end = lspPos(opened, dg.end, c.encoding) },
            .message = dg.message,
            .severity = switch (dg.severity) {
                .@"error" => 1,
                .warning => 2,
                .info => 3,
                .hint => 4,
            },
            .code = if (dg.code.len > 0) dg.code else null,
            .data = dg.data,
            .source = dg.source_text,
        }) catch return null;
    }
    c.code_action_seq = lsp.rpc.nextSeq(c.code_action_seq); // i32 칸 안에서 돈다(§8.2a id)
    const msg = (if (only) |k| lsp.rpc.codeActionOnSaveRequest(self.allocator, c.code_action_seq, d.uri, range, diags.items, k) else lsp.rpc.codeActionRequest(self.allocator, c.code_action_seq, d.uri, range, diags.items)) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_code_actions += 1;
    return c.code_action_seq;
}

/// `semanticTokens/range`(보이는 원본 줄 `[lo, hi]`) 또는 `full`(§8.2i). 보내기 전 `flushDocument`. 서버가 없거나 provider 가 없으면 `null`.
pub fn requestSemanticTokens(self: *AppSession, term: *Term, full: bool, lo: usize, hi: usize) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.semantic_caps.supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    c.semantic_seq = lsp.rpc.nextSeq(c.semantic_seq); // 한 번에 하나라 응답 대조에는 안 올려도 같다(적대적 3회차 C5: 등가) — 낡은 응답을 가르는 규율은 다른 요청들과 같이 둔다
    const opened = term.rt.editorDocument().opened orelse return null;
    const msg = if (full)
        lsp.rpc.semanticTokensFullRequest(self.allocator, c.semantic_seq, d.uri) catch return null
    else
        lsp.rpc.semanticTokensRangeRequest(self.allocator, c.semantic_seq, d.uri, lsp.position.lineRange(opened.file.content, opened.file.lines, c.encoding, lo, hi)) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_semantic += 1;
    return c.semantic_seq;
}

/// `textDocument/inlayHint`(보이는 원본 줄 `[lo, hi]` — 끝은 줄 수를 안 넘긴다)(§8.2n). 보내기 전 `flushDocument`. 서버가 없거나 provider 가 없으면 `null`.
pub fn requestInlayHints(self: *AppSession, term: *Term, lo: usize, hi: usize) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.inlay_supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    c.inlay_seq = lsp.rpc.nextSeq(c.inlay_seq);
    const msg = lsp.rpc.inlayHintRequest(self.allocator, c.inlay_seq, d.uri, lsp.position.lineRange(opened.file.content, opened.file.lines, c.encoding, lo, hi)) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_inlay += 1;
    return c.inlay_seq;
}

/// 이 클라이언트의 문서마다 편집기 Term 을 찾아 `f` 를 부른다.
fn forEachDocTerm(self: *AppSession, c: *Client, f: *const fn (*Term) void) void {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |term| {
        if (c.findDoc(term) != null) f(term);
    };
}

/// `textDocument/documentSymbol`(§8.2o) — 문서 단위. 서버가 없거나 provider 가 없으면 `null`(묻지 않는다).
pub fn requestDocumentSymbols(self: *AppSession, term: *Term) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.symbols_supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    c.symbols_seq = lsp.rpc.nextSeq(c.symbols_seq);
    const msg = lsp.rpc.documentSymbolRequest(self.allocator, c.symbols_seq, d.uri) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_symbols += 1;
    return c.symbols_seq;
}

/// `textDocument/documentHighlight`(§8.2p) — caret 자리. 서버가 없거나 provider 가 없으면 `null`(묻지 않는다).
pub fn requestDocumentHighlight(self: *AppSession, term: *Term, line: u32, character_byte: u32) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.highlight_supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const ln = opened.file.lines.line(line) orelse return null;
    const text = opened.file.content[ln.start..ln.contentEnd()];
    const character = lsp.position.characterOf(text, character_byte, c.encoding);
    c.highlight_seq = lsp.rpc.nextSeq(c.highlight_seq);
    const msg = lsp.rpc.documentHighlightRequest(self.allocator, c.highlight_seq, d.uri, line, character) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_highlight += 1;
    return c.highlight_seq;
}

fn termWaitingHighlight(self: *AppSession, c: *Client, seq: u32) ?*Term {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |t| {
        if (c.findDoc(t) == null) continue;
        if (t.rt.editor_highlight.waiting and t.rt.editor_highlight.waiting_seq == seq) return t;
    };
    return null;
}

/// 구조 기반 선택 확장(§8.2q) — 커서 전부의 **물을 자리**(문서 byte)를 한 요청에. 준비된 서버가 없거나 provider 가 없으면 `null`.
pub fn requestSelectionRange(self: *AppSession, term: *Term, queries: []const u32) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.selection_range_supported) return null;
    if (queries.len == 0) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const positions = self.allocator.alloc(lsp.rpc.Position, queries.len) catch return null;
    defer self.allocator.free(positions);
    for (queries, positions) |q, *p| {
        const off = @min(@as(usize, q), opened.file.content.len);
        const line = opened.file.lines.lineAt(off);
        const ln = opened.file.lines.line(line) orelse return null;
        const text = opened.file.content[ln.start..ln.contentEnd()];
        p.* = .{ .line = @intCast(line), .character = lsp.position.characterOf(text, @intCast(@min(off - ln.start, text.len)), c.encoding) };
    }
    c.selection_range_seq = lsp.rpc.nextSeq(c.selection_range_seq);
    const msg = lsp.rpc.selectionRangeRequest(self.allocator, c.selection_range_seq, d.uri, positions) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_selection_range += 1;
    return c.selection_range_seq;
}

fn termWaitingSelectionRange(self: *AppSession, c: *Client, seq: u32) ?*Term {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |t| {
        if (c.findDoc(t) == null) continue;
        if (t.rt.editor_smart_select.waiting and t.rt.editor_smart_select.waiting_seq == seq) return t;
    };
    return null;
}

fn termWaitingSymbols(self: *AppSession, c: *Client, seq: u32) ?*Term {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |t| {
        if (c.findDoc(t) == null) continue;
        if (t.rt.editor_symbols.waiting and t.rt.editor_symbols.waiting_seq == seq) return t;
    };
    return null;
}

fn termWaitingInlay(self: *AppSession, c: *Client, seq: u32) ?*Term {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |t| {
        if (c.findDoc(t) == null) continue;
        if (t.rt.editor_inlay.waiting and t.rt.editor_inlay.waiting_seq == seq) return t;
    };
    return null;
}

/// 이 클라이언트의 문서 중 `seq` 를 기다리는 편집기 Term.
fn termWaitingSemantic(self: *AppSession, c: *Client, seq: u32) ?*Term {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |t| {
        if (c.findDoc(t) == null) continue;
        if (t.rt.editor_semantic.waiting and t.rt.editor_semantic.waiting_seq == seq) return t;
    };
    return null;
}

/// 저장 통지(§8.2k) — `saveDocument` 가 디스크 쓰기에 **성공한 뒤** 부른다. 밀린 didChange 를 먼저 보내고(서버가 저장된 본문을 든 채 통지를
/// 받아야 한다) `didSave` 한 통(`includeText` 면 `saved_text` 를 싣는다). 서버가 없거나 ready 가 아니거나 문서를 안 열었거나(크기 상한) 미지원이면
/// 아무것도 안 한다 — **줄 서지 않는다**(저장은 사실이지 요청이 아니다; 서버가 뜨면 didOpen 이 지금 내용을 통째로 보낸다). 보냈으면 true.
pub fn noteSaved(self: *AppSession, term: *Term, saved_text: []const u8) bool {
    const c = readyClientFor(self, term) orelse return false;
    if (!c.save_caps.supported) return false;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return false;
    const msg = lsp.rpc.didSave(self.allocator, d.uri, if (c.save_caps.include_text) saved_text else null) catch return false;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return false;
    self.editor_lsp.sent_saves += 1;
    return true;
}

/// `textDocument/foldingRange`(§8.2j) — 문서 전체. 보내기 전 `flushDocument`. 서버가 없거나 provider 가 없으면 `null`.
pub fn requestFoldingRange(self: *AppSession, term: *Term) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.fold_supported) return null;
    flushDocument(self, c, term);
    const d = c.findDoc(term) orelse return null;
    c.fold_seq = lsp.rpc.nextSeq(c.fold_seq);
    const msg = lsp.rpc.foldingRangeRequest(self.allocator, c.fold_seq, d.uri) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_folding += 1;
    return c.fold_seq;
}

/// 이 클라이언트의 문서 중 접힘 `seq` 를 기다리는 편집기 Term.
fn termWaitingFolding(self: *AppSession, c: *Client, seq: u32) ?*Term {
    for (self.tabs.items) |tab| for (tab.panes.items) |pane| for (pane.terms.items) |t| {
        if (c.findDoc(t) == null) continue;
        if (t.rt.editor_fold_lsp.waiting and t.rt.editor_fold_lsp.waiting_seq == seq) return t;
    };
    return null;
}

/// `codeAction/resolve`(§8.2h) — 고른 항목의 JSON 그대로. 보냈으면 seq.
pub fn requestCodeActionResolve(self: *AppSession, c: *Client, item_json: []const u8) ?u32 {
    // 등가다(적대적 2회차 B13) — `code_action.parse` 가 resolve 불가 서버의 data-only 항목을 이미 숨겨 이 길로 못 온다. 방어로 남긴다.
    if (!c.code_action_caps.resolve) return null;
    c.code_action_resolve_seq = lsp.rpc.nextSeq(c.code_action_resolve_seq); // i32 칸 안에서 돈다(§8.2a id)
    const msg = lsp.rpc.codeActionResolveRequest(self.allocator, c.code_action_resolve_seq, item_json) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_code_action_resolves += 1;
    return c.code_action_resolve_seq;
}

fn lspPos(opened: editor_ops.Opened, off: usize, enc: lsp.rpc.PositionEncoding) lsp.rpc.Pos {
    const content = opened.file.content;
    const o = @min(off, content.len);
    const line_idx = opened.file.lines.lineAt(o);
    const line = opened.file.lines.line(line_idx) orelse return .{ .line = 0, .character = 0 };
    const text = content[line.start..line.contentEnd()];
    return .{ .line = @intCast(line_idx), .character = lsp.position.characterOf(text, @intCast(o -| line.start), enc) };
}

/// `completionItem/resolve`(§8.2g-b) — 항목 JSON 그대로. 보냈으면 seq.
pub fn requestCompletionResolve(self: *AppSession, term: *Term, item_json: []const u8) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    if (!c.completion_triggers.resolve) return null;
    c.completion_resolve_seq = lsp.rpc.nextSeq(c.completion_resolve_seq); // i32 칸 안에서 돈다(§8.2a id)
    const msg = lsp.rpc.completionResolveRequest(self.allocator, c.completion_resolve_seq, item_json) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_completion_resolves += 1;
    return c.completion_resolve_seq;
}

/// 서버의 완성 트리거 글자(없으면 `supported = false`).
pub fn completionTriggersFor(self: *AppSession, term: *Term) ?lsp.rpc.CompletionTriggers {
    const c = readyClientFor(self, term) orelse return null;
    return c.completion_triggers;
}

/// 서버가 `renameProvider` 를 냈는가 — 상자를 열기 전에 본다(§8.2f: 없으면 무동작).
pub fn renameSupportedFor(self: *AppSession, term: *Term) bool {
    const c = readyClientFor(self, term) orelse return false;
    return c.rename_supported;
}

/// `textDocument/hover` 를 보낸다(§8.2b). 문서 byte `offset` 을 서버 인코딩의 `{line, character}` 로 옮긴다. 보냈으면 그 seq.
pub fn requestHover(self: *AppSession, term: *Term, offset: usize) ?u32 {
    const c = readyClientFor(self, term) orelse return null;
    flushDocument(self, c, term); // 위치 요청은 지금 본문 기준이어야 한다
    const d = c.findDoc(term) orelse return null;
    const opened = term.rt.editorDocument().opened orelse return null;
    const content = opened.file.content;
    const off = @min(offset, content.len);
    const line_idx = opened.file.lines.lineAt(off);
    const line = opened.file.lines.line(line_idx) orelse return null;
    const text = content[line.start..line.contentEnd()];
    const character = lsp.position.characterOf(text, @intCast(off -| line.start), c.encoding);
    c.hover_seq = lsp.rpc.nextSeq(c.hover_seq); // i32 칸 안에서 돈다(§8.2a id)
    const msg = lsp.rpc.hoverRequest(self.allocator, c.hover_seq, d.uri, @intCast(line_idx), character) catch return null;
    defer self.allocator.free(msg);
    if (!send(self, c, msg)) return null;
    self.editor_lsp.sent_hovers += 1;
    return c.hover_seq;
}

/// 상태바 항목 클릭(§8.2a): 없음 → 새 탭에 설치 명령 입력 · 거부됨 → 다시 묻기 · 실패 → 재시작 · 꺼짐(홈·저장소 밖) → root 부터 다시 본다.
/// 나머지는 무동작.
pub fn activateStatus(self: *AppSession) void {
    const pane = pane_ops.activePane(self);
    if (pane.terms.items.len == 0) return;
    const term = pane.activeTerm();
    const view = statusFor(self, term) orelse return;
    const server = serverForTerm(self, term) orelse return;
    switch (view.phase) {
        .missing => {
            // 셸 환경을 못 읽어 대신한 환경에서 못 찾았다 — 설치를 권하기 전에 다시 읽는다(셸 설정을 고쳤을 수 있다).
            if (view.env_failed and !view.env_retried) return reloadShellEnvironment(self);
            // §8.1a 흐름 4: **새 탭**에 입력만 — Enter 는 사용자.
            _ = tab_ops.newTab(self) catch return;
            input_ops.sendTextAsKeys(self, server.install);
        },
        .denied => {
            const root = rootFor(self, term) orelse return;
            const c = clientFor(self, root, server) orelse return;
            // 기억된 거부는 그대로 두고 **이 창에서** 다시 묻는다 — 답하면 표가 바뀌어 다른 창도 따르고, 모달이 답 없이 닫히면(다른
            // 오버레이가 덮었다) 다음 gate 가 또 묻는다. 같은 저장소의 이 창 클라이언트가 함께 기다린다(한 모달이 답이다). **띄우지
            // 않는다**(`trust_pending`) — 문서가 닫힌 클라이언트는 gate 를 안 지나 그대로면 묻지도 않고 뜬다.
            const key = (c.trust_key orelse return).key();
            const gen = trust_store.generation();
            for (self.editor_lsp.clients.items) |*o| {
                if (!sameKey(o, key) or o.phase != .denied) continue;
                o.reask = true;
                o.reask_gen = gen;
                o.trust_pending = true;
                o.phase = .restarting;
                o.retry_at_ms = 0;
            }
        },
        .failed => {
            const root = rootFor(self, term) orelse return;
            const c = clientFor(self, root, server) orelse return;
            c.restarts = 0;
            c.phase = .restarting;
            c.retry_at_ms = 0;
        },
        .unasked => {
            // 잊은 저장소를 이제 묻는다 — 같은 저장소의 이 창 클라이언트가 함께 기다린다(띄우지 않는다 — 문서 닫힌 것까지).
            const root = rootFor(self, term) orelse return;
            const c = clientFor(self, root, server) orelse return;
            const key = (c.trust_key orelse return).key();
            for (self.editor_lsp.clients.items) |*o| {
                if (!sameKey(o, key) or o.phase != .unasked) continue;
                o.trust_pending = true;
                // 묻지 않는 root 판정부터 다시(`rekeyRoot` 와 같다) — 잊은 뒤 `.git` 을 지웠으면 이제 저장소가 아니다. 문서가 닫힌
                // 것은 gate 를 안 지나 판정 전으로 남고, 다시 열 때 판정·표를 처음부터 본다.
                o.scope_checked = false;
                o.phase = .restarting;
                o.retry_at_ms = 0;
            }
        },
        .home_root, .outside_repo => {
            // 다시 본다 — **root 부터** 다시 푼다: 그 사이 상위 폴더에서 `git init` 했으면 root 가 바뀐다(굳힌 root 의 `.git` 만 보면 영영
            // 안 풀린다). 문서마다 굳힌 root 를 비우면 다음 pump 가 `projectRootForFile` 로 다시 정하고, 그 root 의 클라이언트가 판정·신뢰를
            // 처음부터 거친다. 거부돼 있던 이 root 의 클라이언트는 **띄우지 않고**(`trust_pending`) 다시 판정을 기다린다 — 문서가 닫힌
            // 것은 gate 를 안 지나 그대로면 다음 pump 가 신뢰 없이 띄운다(「다시 묻기」와 같은 함정).
            const root = self.allocator.dupe(u8, rootFor(self, term) orelse return) catch return;
            defer self.allocator.free(root);
            for (self.tabs.items) |tab| for (tab.panes.items) |p| for (p.terms.items) |t| {
                const r = t.rt.editor_lsp_root orelse continue;
                if (!std.mem.eql(u8, r, root)) continue;
                self.allocator.free(r);
                t.rt.editor_lsp_root = null;
                t.rt.editor_lsp_aux = null; // root 가 바뀌면 설정을 찾는 범위도 바뀐다(§8.2u)
            };
            for (self.editor_lsp.clients.items) |*o| {
                if (!std.mem.eql(u8, o.root, root) or (o.phase != .home_root and o.phase != .outside_repo)) continue;
                // 굳힌 키도 버린다 — root 가 심링크면 그 대상이 바뀌었을 수 있다(홈이던 대상이 이제 저장소). 다음 gate 가 다시 푼다.
                if (o.trust_key) |k| k.deinit(self.allocator);
                o.trust_key = null;
                o.trust_pending = true;
                o.phase = .restarting;
                o.retry_at_ms = 0;
            }
        },
        .asking, .starting, .ready, .restarting, .preparing => {},
    }
    self.metal_dirty = true;
}

/// Term 이 닫힐 때 — 그 문서를 서버에서 닫는다(다음 pump 가 `seen` 에 없어 didClose 를 보낸다). 여기서는 진단 저장소만.
pub fn noteTermClosing(self: *AppSession, term: *Term) void {
    _ = self;
    _ = term;
}

/// 세션 종료(창 닫기·앱 종료) — 서버들을 내린다(§8.2a). stdin 을 닫아 스스로 내려가게 하고(서버가 제 자식을 정리할 기회) **합쳐**
/// `quit_grace_ms` 뒤 남은 것을 그룹째 죽인다 — 거두기 스레드가(`lowerOffMain`), 앱 종료가 확정됐으면 이 자리에서. `shutdown` 요청은
/// 보내지 않는다 — 응답을 기다리는 왕복이 종료 경로를 늘린다.
pub fn deinit(self: *AppSession) void {
    lowerServers(self);
    trust_store.release(null, trustOwner(self)); // 이 창이 잡은 묻는 자리 — 기다리던 다른 창이 묻게
    self.editor_lsp.deinit(self.allocator);
}

fn lowerServers(self: *AppSession) void {
    var items: std.ArrayList(lsp_process.Lowering) = .empty;
    defer items.deinit(self.allocator);
    for (self.editor_lsp.clients.items) |*c| if (c.proc) |*p| {
        const l = lsp_process.handOff(p, self.allocator); // stdin 을 닫는다 — 스스로 내려갈 기회
        c.proc = null;
        c.inbuf.clearRetainingCapacity();
        releaseWaiting(self, c);
        items.append(self.allocator, l) catch {
            var one = l;
            lowerOffMain(self, (&one)[0..1], 0); // 목록을 못 늘리면 이것만 곧바로 내린다
            continue;
        };
    };
    lowerOffMain(self, items.items, quit_grace_ms);
}

/// `lsp.enabled` 가 꺼졌다 — 서버를 전부 내리고(세션 종료와 같이 EOF 먼저, 합쳐 `quit_grace_ms` 까지) 클라이언트를 버린다. 그 서버가 낸 진단도 걷는다(낡은 밑줄이 남지 않게). 신뢰
/// 결정·서버 선택은 남긴다(다시 켜면 묻지 않고 같은 서버로 뜬다).
fn stopAll(self: *AppSession) void {
    const st = &self.editor_lsp;
    lowerServers(self); // 세션 종료와 같은 길 — stdin 을 닫아 스스로 내려가게 하고 남은 것을 그룹째, 기다림을 놓는다
    for (st.clients.items) |*c| {
        clearClientDiagnostics(self, c);
        c.deinit(self.allocator);
    }
    st.clients.clearRetainingCapacity();
    // 묻던 모달도 내린다 — 답할 서버가 없다. 기억하지 않는다(다시 켜면 다시 묻는다). **SCM 이 연 시트는 남긴다** — 그 답은 언어 서버가
    // 아니라 git 읽기의 것이다(언어 서버를 끈다고 그 질문이 없어지지 않는다 — 적대적 검증 2회차).
    if (!st.asking_scm) dropTrustPrompt(self);
}

/// 경로가 바뀌는 문서만 옛 URI에서 퇴역시킨다. 공유 뷰의 대표 surface만으로 판정하지 않는다.
pub fn notePathChanging(self: *AppSession, source: maru.session.editor.document_registry.Lease) void {
    for (self.editor_lsp.clients.items) |*client| for (client.docs.items) |*doc| {
        const pin = doc.document orelse continue;
        if (pin.owner == source.owner and std.meta.eql(pin.document, source.document)) {
            doc.retiring = true;
            doc.pull_seq = 0;
            doc.pull_retry.reset();
        }
    };
}
