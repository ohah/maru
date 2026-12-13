//! control_browser — 컨트롤 플레인 **`browser.*` wire 스키마 + 디스패치 + authz**(L2 순수, OS-중립).
//! Track C slice 5a(Phase 5 첫 슬라이스). 단일 출처: docs/control-plane-browser.md §9.1(5a browser core)·§9(browser.*
//! 매핑)·§8.3(균일 unauthorized)·§6 line 111(method↔scope)·§11(slice 5a·코드 배치 gate)·§16(코어 L2 = src/session/).
//!
//! **1a/1c/1e/1d와의 관계**: 1a(control_plane.zig)=wire 프리미티브(JSON-RPC parse/serialize/framer/error-model·
//! `parseMethod`의 `CoreNamespace.browser`), 1c(control_surface.zig)=Surface 엔티티 DTO(`web` surface=`detail==.web`)
//! + `CollectorSnapshot`, 1e(control_capability.zig)=`Capability`·`authorize`·`ScopeClass.browser`. 5a는 그 위에
//! `browser.*`의 **메서드 스키마 + 요청 바이트→응답 바이트 디스패치 + browser capability authz**를 얹는다.
//! 1d(control_dispatch.zig)의 read-only 라우터와 대칭 구조(parse→라우팅→errorResponse)이나, `browser.*`는
//! **write-class**(WKWebView 상태 변경, §9.1 ②)라 read-only 라우터가 아니라 별도 write/lifecycle 경로다.
//!
//! **범위(5a, 헤드리스·순수 — 실 WKWebView 실행은 5d):**
//!   ① `browser.*` wire 스키마: `BrowserMethod`(5a 핵심 3개 navigate/getUrl/executeScript) + `parseBrowserMethod`
//!      + 각 params 파서(navigate `{id,url}`·getUrl `{id}`·executeScript `{id,script}`) + result 직렬화
//!      (navigate `{ok}`·getUrl `{url}`·executeScript `{result}`). W3C WebDriver 병렬 명령을 **자체 enum + DTO**로
//!      정의해 내부 상태와 격리(§3 정신 — 내부 rename이 wire를 안 흔들게). `args`(executeScript)는 5d.
//!   ② `dispatchBrowser`: 요청 한 줄 + 주입 snapshot + 주입 `caller_caps`(세션 누적 cap **집합** — 라이브 서버가 각
//!      nonce→Capability lookup해 넘김, 1e·5f-4a) → `BrowserDispatch`(게이트 실패=`err` 응답 바이트 / 통과=`op` 실행 op).
//!      집합 중 **하나라도** target+method 인가하면 통과(§9.5.6 ③). **정확한 보안 순서**(아래).
//!      **5e**: 옛 skeleton(`internal_error "not implemented (5d)"`)을 **`BrowserOp` 반환**으로 교체 — 모든 게이트를
//!      통과한 인가·유효 요청을 L4가 §5-async marshal → Swift `BrowserControl`이 WKWebView API 호출.
//!   ③ authz(§8.3): `browser.*`→`ScopeClass.browser`(1e `methodRequiredScope`가 단일 출처). browser cap 없거나
//!      deny면 **존재검사 이전에 균일 unauthorized**(oracle 방지). browser cap의 anchor는 target web surface(dispatchAuthenticated가 위임).
//!
//! **범위 밖(구현 금지 — 이 파일 밖)**: isolated `WKContentWorld` 브리지(5b)·`maru-app://` 스킴+CSP(5c)·실 WKWebView
//! API 호출(navigate=`load`/executeScript=`evaluateJavaScript`, 5d, Swift `BrowserControl`)·**dispatchAuthenticated
//! 라우팅 + L4 marshal + ABI(5e-2)**·나머지 메서드(screenshot/back/forward/…) 스키마·실행(5f). 이 파일은 `BrowserOp`
//! 산출까지(순수 L2). op의 실 실행·응답 직렬화 배선은 L4(app_host_abi)가 소유한다.
//!
//! **보안 불변식(§8.3·§9.1 ②③ — 구현·주석 둘 다):**
//!   - **authz(순서 4)는 존재검사(순서 7)보다 먼저**. `surface_id`가 monotonic u64라(§3) "존재하나 unauthorized"
//!     vs "없음"의 에러가 다르면 live surface 열거 oracle이 된다(§8.3). session.get(control_surface)의 균일
//!     unauthorized 패턴과 동형.
//!   - **모든 deny는 하나의 `unauthorized`**. cap 부재·revoked·expired·surface_mismatch·generation_mismatch·
//!     scope_insufficient·surface 부재·surface가 terminal(web 아님)이 **전부** 균일 `unauthorized`(-32002)로 접힌다.
//!     deny 이유는 절대 wire로 안 나간다(`authorize`의 `.deny` reason을 버리고 message는 균일 "Unauthorized").
//!   - id 형식 오류(순서 3)만 `invalid_params`다 — surface 존재 oracle이 아니라 요청 형식 오류라 session.get과 동일.
//!   - **2026-11-16 이후의 읽는 법(docs/control-plane-security.md §8.9 「전권」)**: 이 파일의 `needs_grant`·「확인 모달」·「사이트마다
//!     묻는다」 는 그 결정 전의 흐름이다. 지금은 앱(L4 `grantFullAccess`)이 디스패치 **전에** 신원 판정을 지난 pane 에 전권 grant 를
//!     넣으므로 그 pane 의 디스패치는 대개 인가되고, 그래도 남은 `needs_grant` 는 모달 없이 `grants_full`·균일 unauthorized 로 끝난다
//!     (`answerNeedsGrant`). 거절의 차례는 그대로다 — 엔진·로케이터 키 거절과 emulate 의 인자 거절은 인가 판정 앞, 나머지 인자 형식
//!     거절(`invalid_params`)은 인가 뒤(§8.3 oracle 불변식).
//!
//! **L2 순수:** std + control_plane(1a) + control_capability(1e) + control_surface(1c) + control_events(5f-0a: browser.subscribe
//! 이벤트 필터 vocabulary)만 import한다(app/pty/platform/chrome import 0 — tests/boundary/imports.zig가 강제). OS 타입 0.

const array_repeat = @import("array_repeat");

const std = @import("std");
const cp = @import("control_plane.zig");
const capmod = @import("control_capability.zig");
const cs = @import("control_surface.zig");
const cev = @import("control_events.zig"); // 5f-0b-3b: browser.subscribe params의 events 필터(EventKind/EventFilter)
const cpg = @import("control_pane_grant.zig");
const external_token = @import("control_external_token.zig"); // XC2: 외부 호출자의 예약 번호
const new_tab = @import("web_sidecar/new_tab.zig");
const ws_wire = @import("web_sidecar/wire.zig");
const ws_net_policy = @import("web_sidecar/net_policy.zig"); // W9d①: browser.network 의 종류 이름
const ws_net_error = @import("web_sidecar/net_error.zig"); // 2026-11-20: 오류 페이지 표시의 net 오류 이름
/// W9d①: 목록 한 쪽의 최대 줄 수 — 보관(`web_osr_network.max_page_size`)과 같다(L2 순수끼리라 직접 import 하지 않고 시험이 같은지 본다).
pub const net_ring_max_page_size: u32 = 200; // W9c②: 대화상자 답 글 상한(sidecar 가 받는 것과 같다) // W9b③: browser.open 의 주소 규칙(페이지가 여는 새 탭과 같다) // 1e-confirm-1b: pane-bound confirm-grant 조회(§9.2 Model B — 세션 cap OR pane grant 가법)

// ── ① browser.* wire 스키마(§9.1 ①) ──────────────────────────────────────────────────────────────────────

/// 구현된 `browser.*` 메서드(§9 표). async op의 enum tag는 Swift `drainBrowserOps` op_kind wire이므로 끝에만 추가하고
/// `app_host_abi.zig` 숫자 assert를 같이 갱신한다. 아직 없는 back/forward/refresh/findElement/sendKeys 등은
/// `parseBrowserMethod`가 null을 반환해 `method_not_found`로 접는다.
pub const BrowserMethod = enum {
    /// `browser.navigate {id, url}` → 5d `load(URLRequest)`.
    navigate,
    /// `browser.getUrl {id}` → 5d `.url`.
    get_url,
    /// `browser.executeScript {id, script, args?, max_result_bytes?}` → 5f-5c `callAsyncJavaScript` expression/await.
    execute_script,
    /// `browser.subscribe {id, events?}`(5f-0b-3b) → **동기 registry 구독**(async op 아님). L4가 SubscriberRegistry에
    /// 등록하고 `{subscriber_id}` 응답. events 없으면 전체, 있으면 그 종류만(§9.5.2).
    subscribe,
    /// `browser.getCookies {id}`(5f-4c) → 5d/5f Swift `WKHTTPCookieStore.getAllCookies`(async). result=`{cookies:[...]}`.
    /// **`browser`가 아니라 `browser_storage` scope 요구**(§9.4 D5 — 쿠키=인증 토큰, `methodRequiredScope`가 단일 출처).
    /// **op_kind=4 고정**(app_host_abi 컴파일 assert — enum 재배치 금지, 새 async 메서드는 뒤에 추가).
    get_cookies,
    /// `browser.screenshot {id, format?}`(5f-1) → 5f Swift `WKWebView.takeSnapshot`(async)→PNG. 결과는 단일 응답이
    /// 아니라 **소켓 chunk-streaming**: `browser.screenshotChunk` notification×N + 최종 응답(complete+metadata)
    /// (§9.5.3·§9.5.7 — PNG는 프레임 상한 1MiB를 넘을 수 있어 단일 `{png_base64}` 폐기). completeBrowserOp이 이
    /// method를 감지해 serializeBrowserResponse(단일) 대신 chunk 경로로 분기한다. scope=`browser`(base).
    /// **op_kind=5 고정**(app_host_abi 컴파일 assert — enum 재배치 금지, 끝에 추가).
    screenshot,
    /// `browser.setCookie {id, name, value, domain?, path?, secure?, httpOnly?}`(cookie write) → Swift `WKHTTPCookieStore.setCookie`.
    /// **`browser_storage` scope**(getCookies와 동일 — §9.4 D4 사용자 결정 read+write 동일 scope). op.arg=쿠키 필드 compact JSON.
    /// **op_kind=6 고정**(app_host_abi 컴파일 assert — 끝에 추가).
    set_cookie,
    /// `browser.deleteCookie {id, name, domain?, path?}`(cookie write) → Swift `WKHTTPCookieStore.delete`. `browser_storage` scope.
    /// op.arg=`{name, domain?, path?}` compact JSON. **op_kind=7 고정**.
    delete_cookie,
    /// `browser.getLocalStorage {id, key}` → `{value}`. Swift `evaluateJavaScript("localStorage.getItem(...)")`(WKWebView에
    /// 네이티브 localStorage API 없음 — eval 백엔드). **base `browser` scope**(exec와 같은 도달이라 D5 laundering-hole 불변).
    /// op.arg=key. **op_kind=8 고정**.
    get_local_storage,
    /// `browser.setLocalStorage {id, key, value}` → `{ok}`. eval `localStorage.setItem`. base `browser`. op.arg=`{key,value}` JSON. **op_kind=9**.
    set_local_storage,
    /// `browser.removeLocalStorage {id, key}` → `{ok}`. eval `localStorage.removeItem`. base `browser`. op.arg=key. **op_kind=10**.
    remove_local_storage,
    /// `browser.clearStorage {id}` → `{ok}`. Swift `WKWebsiteDataStore`로 대상 origin 쿠키+스토리지 comprehensive 삭제.
    /// **`browser_storage` scope**(쿠키=토큰 건드림). op.arg=빈. **op_kind=11 고정**.
    clear_storage,
    /// `browser.click {id, selector|ref}` → `{ok}`(ok=요소 발견+클릭). eval `querySelector(...).click()`. base `browser`.
    /// op.arg=`{selector}` 또는 `{ref}` JSON(§9.5.4 — ref=snapshot이 부여한 data-maru-ref, 배타). **op_kind=12 고정**.
    click,
    /// `browser.type {id, selector|ref, text}` → `{ok}`. eval로 input/textarea .value 설정 + input/change 이벤트. base `browser`.
    /// op.arg=`{selector|ref, text}` JSON. **op_kind=13**.
    type_text,
    /// `browser.scroll {id, selector|ref}` → `{ok}`. eval `querySelector(...).scrollIntoView()`. base `browser`. op.arg=`{selector|ref}`. **op_kind=14**.
    scroll,
    /// `browser.wait {id, condition, selector?, timeout_ms?}`(5f-2) → `{ok}`. selector=visible DOM 조건, load=현재
    /// `WKWebView.isLoading == false`. base `browser`. **op_kind=15 고정**.
    wait,
    /// `browser.snapshot {id, interactive_only?, max_depth?, selector?}`(§9.5.4) → `{snapshot:{tree:[...]}}`. eval read-only
    /// DOM walk + W3C accname로 ARIA 트리(role/name/ref) 계산, 상호작용 요소에 임시 `data-maru-ref` 부여(ref act가 해소).
    /// base `browser` scope(executeScript/act와 같은 eval 도달). op.arg=`{interactive_only?,max_depth?,selector?}` JSON.
    /// **op_kind=16 고정**(app_host_abi 컴파일 assert — enum 재배치 금지, 끝에 추가).
    snapshot,
    /// `browser.console {id, clear?}`(§9.5.9) → `{console:[{level,text}]}`. page-world 주입 override가 쌓은 콘솔을 Swift
    /// 서버 버퍼(네비 넘어 보존)에서 회수. `clear`=반환 후 버퍼 비움. base `browser` scope(콘솔 텍스트=executeScript 결과
    /// 등급). op.arg=`{clear?}` JSON. **op_kind=17 고정**(app_host_abi 컴파일 assert — enum 재배치 금지, 끝에 추가).
    console,
    /// `browser.back {id}`·`browser.forward {id}` → `{ok:<bool>}`(갈 곳이 없으면 false), `browser.reload {id}` → `{ok:true}`(W9b① —
    /// Chromium 전용: DevTools 방문 기록·`Page.reload`. WebKit 은 걷어낼 예정이라 새로 두지 않는다 — `-32008`). op.arg 빈 것.
    /// **op_kind=18·19·20 고정**.
    back,
    forward,
    reload,
    /// `browser.hover {id, selector|ref}` → `{ok}`(W9b①b-2 — Chromium 전용: 진짜 포인터 이동 `Input.dispatchMouseEvent mouseMoved`,
    /// 페이지는 isTrusted mouseover·`:hover`). op.arg=`{selector|ref}`. **op_kind=21 고정**.
    hover,
    /// `browser.press {id, key, selector?|ref?}` → `{ok}`(W9b①b-2 — Chromium 전용: 진짜 키 누름·뗌 `Input.dispatchKeyEvent`).
    /// key=`수식키+…+키`(예 `Enter`·`Shift+Tab`·`Meta+a`). 대상이 있으면 그 요소에 초점을 주고 누르고, 없으면 지금 초점에.
    /// op.arg=`{key, selector?|ref?}`. **op_kind=22 고정**.
    press,
    /// `browser.open {url?, timeout_ms?}`(W9b③ — Chromium 전용) → `{id, url, loaded}`. 대상 탭이 아직 없어 `id` 를 받지 않는다 —
    /// op 의 `surface_id` 는 부른 pane(1g 가 찾은 pane). 확인 모달 없음(사용자 결정 2026-10-10 — pane 신원만). 앱이 그 pane 의 탭 줄
    /// 끝에 뒤쪽 탭으로 열고(포커스 그대로) 그 pane 이 곧 제어하게 grant 를 넣은 뒤, 요청한 주소의 첫 불러오기까지 기다려 답한다.
    /// op.arg=`{url?, timeout_ms}`. **op_kind=23 고정**.
    open,
    /// `browser.close {id}`(W9b③ — Chromium 전용) → `{closed:true}` 또는 `{closed:false, reason}`. 어느 탭이든(사용자 결정 2026-11-17 —
    /// 사람의 탭·다른 pane 이 연 탭도). grant 를 쓰지 않는다 — 신원 판정을 지난 pane 이면 인가(cap 만 든 연결은 `unauthorized`). 페이지에 묻는
    /// 닫기 — 떠나기 확인으로 물으면 기다리지 않고 `closed:false`(그 대화상자는 `handleDialog` 로 답한다). op.arg 빈 것. **op_kind=24 고정**.
    close,
    /// `browser.dialog {id}`(W9c② — Chromium 전용) → `{dialogs:[…]}` — 그 탭의 팝업 가족에 떠 있는 JS 대화상자·파일 선택(권한 요청은
    /// 싣지 않는다). grant 가 있는 탭의 것만 전부(`token`·글·`cause`), 나머지는 `{tab, kind}`. DevTools 를 부르지 않아 앱이
    /// 곧 답한다(대화상자로 멈춘 탭의 op 줄 뒤에 서지 않는다). op.arg 빈 것. **op_kind=25 고정**.
    dialog,
    /// `browser.handleDialog {id, accept, text?, dialog?}`(W9c② — Chromium 전용) → `{ok:true, kind, continues?}`. `dialog`(번호)가 없으면
    /// 그 탭 자신의 대화상자, 있으면 grant 가 있는 가족 탭의 그 대화상자. 누가 띄웠든 답한다(2026-11-17). 파일 선택은 닫기만(파일은 `upload`).
    /// op.arg=`{accept, text?, dialog?}`. **op_kind=26 고정**.
    handle_dialog,
    /// `browser.upload {id, selector|ref|locator, files:[절대 경로]}`(W9c③ — Chromium 전용) → `{origin, files:[{name,size}], kept, navigated, dialog}`. 로케이터가 가리킨
    /// `<input type=file>` 에 파일을 넣는다. 묻지 않는다(사용자 결정 2026-11-16 — 그 전에는 부를 때마다 확인 모달이 파일을 모두 보였다). 앱이 파일을
    /// 열고 넣기 전 확인을 마치면 곧 사본을 만들어 그 사본을 넣는다(docs/plans/web-osr-backend.md 「W9c③ 결정」). op.arg=`{선택자 필드, files:[…]}`. **op_kind=27 고정**.
    upload,
    /// `browser.network {id, page?, page_size?, types?, method?, status?, url_contains?, before_req?, clear?}`(W9d① — Chromium 전용) →
    /// `{requests:[…], hidden_before_grant, hidden_other_site_pages?, dropped, full_details, cross_site_iframe_hidden?,
    /// service_worker_shared_hidden?, next_page?, next_before_req?}`. sidecar 가 CEF 의 자원 요청
    /// 처리기로 적은 요청 목록(새것부터) — DevTools 를 부르지 않아 앱이 곧 답한다. **`browser_network` scope**(사이트에 묶인 grant — 요청
    /// 헤더에 로그인 쿠키가 있다). op.arg=거르기 JSON. **op_kind=28 고정**.
    network,
    /// `browser.networkRequest {id, req}`(W9d① — Chromium 전용) → 그 요청의 자세한 것(헤더·리다이렉트 홉·`body_state:"not_recorded"`).
    /// 모르는·버려진 번호는 handleDialog 의 모르는 번호와 같은 코드(-32603)에 `data.reason`. `browser_network` scope. op.arg=`{req}`.
    /// **op_kind=29 고정**. W9d②: `body:true` 면 본문 한 조각(`body_offset`·`body_max_bytes` — 64 KiB 까지)도 싣는다 — 본문은 그 pane 의
    /// `browser_network_body` grant 가 있어야 보인다(없으면 `body_state:"needs_body_permission"` — 그 grant 는 `networkRecord` 가 묻는다).
    network_request,
    /// `browser.networkRecord {id, on}`(W9d② — Chromium 전용) → `{recording, state}`. 그 탭의 응답 본문 기록을 켜거나 끈다(기록하는 동안만
    /// sidecar 가 그 탭에 CDP Network 를 건다 — 탭 제목 앞에 ◉). **`browser_network_body` scope**(사이트에 묶인 grant — 사용자 탭은 사이트마다
    /// 확인 모달, 에이전트가 연 탭은 묻지 않는다 — 사용자 결정 UB2). 그 탭의 `browser_network` grant 가 먼저 있어야 한다(없으면 모달 없이
    /// `-32002` 에 `data.reason:"needs_network_permission"`). op.arg=`{on}`. **op_kind=30 고정**.
    network_record,
    /// `browser.networkBlock {id, action:"add"|"remove"|"clear"|"list"|"strict", patterns?, types?, rules?, on?}`(W9d③ — Chromium 전용) →
    /// `{rules:[…], other_rules, total, max, added?, already?, removed?, state, strict:{…}, page_site, unrecorded, skipped_unknown_page,
    /// service_worker:{…}, warnings?}`. 그 탭의 요청을 막는 규칙(match-pattern + 경로 glob — `net_block`)과 엄격 모드(그 탭·그 사이트의 서비스
    /// 워커 우회). **`browser_network_block` scope**(사이트에 묶인 grant — 사용자 탭은 사이트마다 확인 모달, 에이전트가 연 탭은 묻지 않는다 —
    /// 사용자 결정 D1). 그 탭의 `browser_network` grant 가 지금 문서를 덮어야 한다(없으면 `add`·`strict on` 은 모달 없이 `-32002`
    /// `needs_network_permission`). block grant 가 없으면 `remove`·`clear`·`list`·`strict off` 는 모달 없이 `-32002`. 곧 답한다(op 줄 없음).
    /// op.arg=정규형 인자 JSON. **op_kind=31 고정**(W9d④ 32, W9e 33–36).
    network_block,
    /// `browser.networkMock {id, action:"add"|"remove"|"clear"|"list"|"strict", pattern?, types?, methods?, response?, rules?, on?}`(W9d④ —
    /// Chromium 전용) → `{rules:[…], other_rules, total, max, bytes:{…}, added?, replaced?, removed?, state, strict:{…}, page_site, unrecorded,
    /// busy, skipped_unknown_page, service_worker:{…}, warnings?}`. 그 탭의 응답을 에이전트가 만든 것으로 바꾸는 규칙(패턴은 막기와 같은 문법 —
    /// `net_block`, 응답은 `net_mock_rules` 의 허용 목록)과 가짜 엄격 모드. **`browser_network_mock` scope**(사이트에 묶인 grant — 사용자 탭은
    /// 사이트마다 확인 모달, 에이전트가 연 탭은 묻지 않는다 — D1). 세 겹 위에 선다: 그 탭의 `browser_network` grant 가 지금 문서를 덮어야 하고
    /// (없으면 모달 없이 `-32002 needs_network_permission`), 그 탭의 `browser` grant 가 있어야 한다(`add`·`strict on` — 없으면 모달 없이 `-32002
    /// needs_browser_permission`: 가짜 문서·스크립트는 그 사이트로서 코드를 돌린다). mock grant 가 없으면 `remove`·`clear`·`list`·`strict off`
    /// 는 모달 없이 `-32002`. 곧 답한다(op 줄 없음). op.arg=정규형 인자 JSON(본문은 base64). **op_kind=32 고정**(W9e 33–36).
    network_mock,
    /// `browser.emulate {id, action:"set"|"clear"|"get", reload?, viewport?, user_agent?, locale?, timezone?, geolocation?, media?, vision?}`(W9e① —
    /// Chromium 전용) → `{emulation:{…}, site, active, state, failed?, applies, headers_from, reloaded?, not_covered, process_shared?, warnings?}`. 그 탭이
    /// 페이지·서버에 보이는 기기(화면·UA·client hints·언어·시간대·위치·미디어·색각)를 바꾼다 — `set` 은 덧쓰기(준 무리만, `null` 은 그 무리를
    /// 지운다), `clear` 는 모두, `get` 은 지금 상태. **`browser_emulation` scope**(사이트에 묶인 grant — 사용자 탭은 사이트마다 확인 모달이고 그
    /// 사이트를 보일 때만 걸린다, 에이전트가 연 탭은 묻지 않는다 — 사용자 결정 Q1). `browser` grant 는 요구하지 않는다. 인자는 모달 **전에** 본다
    /// (`-32602` + `data.reason` — 계획 §4 의 차례). grant 가 없으면 `set` 은 모달, `clear`·`get` 은 모달 없이 `-32002`. 어느 pane 이든 바꾸고
    /// 지운다 — 실제로 바꾼 pane 이 주인(2026-11-17 A2, 결과 `other_pane`). 곧 답한다(op 줄 없음). op.arg=정규형 인자 JSON. **op_kind=33 고정**(W9e② 34–36).
    /// W9e②: `cpu`(1–20)·`network`(프리셋·수치·offline)·`holder` 를 더 받는다 — 그 둘은 주인 프로세스의 수명을 따른다(사용자 결정 7).
    emulate,
    /// `browser.trace {id, action:"start"|"stop"|"status"|"abort"|"read", reload?, duration_ms?, screenshots?, offset?}`(W9e② — Chromium 전용).
    /// 그 탭의 `browser_network` grant 와 `browser` grant 가 있어야 한다 — **사용자 탭도**(사용자 결정 2026-11-17 「사용자 탭 trace 열기」: 전권이
    /// 그 둘을 넣는다. 그 전에는 에이전트가 연 탭만이었다 — 사용자 결정 4 의 `-32008 trace_user_tab_unsupported`). `start` 는 기록이 시작되면,
    /// `stop` 은 거른 결과(요약)가 나오면 답한다(op 줄 없음 — 앱이 나중에 끝낸다), `read` 는 거른 gzip 의 한 조각(256 KiB — 파일은 CLI·MCP 가 준 경로에 쓴다, 사용자 결정 1). 다른 trace 중이면 `-32603
    /// trace_busy`(이유와 `retry_after_ms`). op.arg=정규형 인자 JSON. **op_kind=34 고정**(W9e③ 은 show 뒤로).
    trace,
    /// `browser.show {id}`(Chromium 전용 — 사용자 결정 2026-11-17·18) → `{shown:true, visible, changed, key_held}`. 사람이 그 pane 의 탭 머리를
    /// 누르듯 그 탭을 **그 pane 의 앞 탭**으로 — pane 포커스·워크스페이스·창 순서는 건드리지 않는다. 그 pane 이 사람의 키를 받는 pane 이면
    /// 페이지는 보이되 사람이 그 페이지를 누를 때까지 키·포커스를 주지 않는다(`key_held`). `visible` = maru 가 그 탭을 숨기지 않는가(화면 밖
    /// 워크스페이스면 거짓). 모달·sheet·그 pane 에서 끌기·탭 줄 숨김·사람이 그 pane 에서 편집 중이면 실패. base `browser` scope. op.arg 빈 것. **op_kind=35**.
    show,
    /// `browser.downloads {}`(Chromium 다운로드 — 사용자 결정 2026-11-17) → `{downloads:[…], ask}` — 앱 전체의 다운로드 목록(사람의 목록 창과 같은 행).
    /// 대상 탭이 없어 `id` 를 받지 않는다 — **부른 pane**(1g)이 있어야 한다(`open` 과 같다 — pane 이 없는 연결은 균일 unauthorized). 엄격 키.
    /// op.arg 빈 것. **op_kind=36**.
    downloads,
    /// `browser.download {key, action, path?}`(사용자 결정 2026-11-17) → `{ok:true, key, state}`. `action` 은 `save`(보류·묻는 행을 받는다 — `path` 가
    /// 있으면 그 자리·이름, 없으면 `~/Downloads`; 있는 파일은 덮어쓰지 않는다 — 번호), `discard`·`cancel`·`resume`. `path` 는 `save` 에만, 절대 경로
    /// (`agentSavePathOk`). 부른 pane(1g)이 있어야 한다. op.arg=`{key, action, path?}` 정규형. **op_kind=37**.
    download,
    /// `browser.permissions {id}`(Chromium 전용 — 사용자 결정 2026-11-18) → `{permissions:[{request, tab, origin, permissions:[…], shown, answering}]}` —
    /// 그 탭의 팝업 가족에 떠 있는 권한 요청(알림·위치·카메라·마이크·화면 …). `dialog` 와 같은 자리·같은 볼 수 있음(grant 있는 탭은 전부, 나머지 가족 탭은
    /// `{tab}`). JS 대화상자와 가른 까닭: 사람의 단추가 셋(허용·차단·닫기)이고 차단·닫기의 결과가 다르다, 번호 없는 `handleDialog --accept` 가 권한을
    /// 허용하면 놀란다. 곧 답한다. op.arg 빈 것. **op_kind=38**.
    permissions,
    /// `browser.permission {id, answer:"allow"|"block"|"dismiss", request?}`(Chromium 전용 — 사용자 결정 2026-11-18) → `{ok:true, answer, outcome, request,
    /// tab}`. 사람의 sheet 단추와 같다 — 허용·차단은 Chromium 이 그 사이트에 기억한다(미디어는 기억하지 않는다), 닫기는 기억하지 않는다. 모든 종류. `request`
    /// 가 없으면 그 탭 자신의 첫 요청. 허용은 사람의 허용과 같은 길(macOS 권한·위치 좌표)로 가 끝을 기다린다(`outcome`). op.arg=`{answer, request?}`.
    /// **op_kind=39**.
    permission,
};

/// `parseMethod("browser.navigate").rest`(= "navigate")를 `BrowserMethod`로 매핑한다(순수, 할당 없음). wire 이름은
/// camelCase(§9 표 그대로): navigate/getUrl/executeScript. 5a 미구현 메서드(screenshot 등)·미지 문자열 → null
/// (dispatch가 `method_not_found`). enum 자체가 wire↔내부 격리라 내부 이름 리팩터가 wire를 안 흔든다(§3 정신).
pub fn parseBrowserMethod(rest: []const u8) ?BrowserMethod {
    if (eq(rest, "navigate")) return .navigate;
    if (eq(rest, "getUrl")) return .get_url;
    if (eq(rest, "executeScript")) return .execute_script;
    if (eq(rest, "subscribe")) return .subscribe;
    if (eq(rest, "getCookies")) return .get_cookies;
    if (eq(rest, "screenshot")) return .screenshot;
    if (eq(rest, "setCookie")) return .set_cookie;
    if (eq(rest, "deleteCookie")) return .delete_cookie;
    if (eq(rest, "getLocalStorage")) return .get_local_storage;
    if (eq(rest, "setLocalStorage")) return .set_local_storage;
    if (eq(rest, "removeLocalStorage")) return .remove_local_storage;
    if (eq(rest, "clearStorage")) return .clear_storage;
    if (eq(rest, "click")) return .click;
    if (eq(rest, "type")) return .type_text;
    if (eq(rest, "scroll")) return .scroll;
    if (eq(rest, "wait")) return .wait;
    if (eq(rest, "snapshot")) return .snapshot;
    if (eq(rest, "console")) return .console;
    if (eq(rest, "back")) return .back;
    if (eq(rest, "forward")) return .forward;
    if (eq(rest, "reload")) return .reload;
    if (eq(rest, "hover")) return .hover;
    if (eq(rest, "press")) return .press;
    if (eq(rest, "open")) return .open;
    if (eq(rest, "close")) return .close;
    if (eq(rest, "dialog")) return .dialog;
    if (eq(rest, "handleDialog")) return .handle_dialog;
    if (eq(rest, "upload")) return .upload;
    if (eq(rest, "network")) return .network;
    if (eq(rest, "networkRequest")) return .network_request;
    if (eq(rest, "networkRecord")) return .network_record;
    if (eq(rest, "networkBlock")) return .network_block;
    if (eq(rest, "networkMock")) return .network_mock;
    if (eq(rest, "emulate")) return .emulate; // W9e①
    if (eq(rest, "trace")) return .trace; // W9e②
    if (eq(rest, "show")) return .show;
    if (eq(rest, "downloads")) return .downloads;
    if (eq(rest, "download")) return .download;
    if (eq(rest, "permissions")) return .permissions;
    if (eq(rest, "permission")) return .permission;
    return null;
}

/// wire 메서드 이름(`browser.` 뒤) — `parseBrowserMethod` 의 역. `browser.list` 의 지원 목록이 쓴다.
pub fn browserMethodWireName(m: BrowserMethod) []const u8 {
    return switch (m) {
        .navigate => "navigate",
        .get_url => "getUrl",
        .execute_script => "executeScript",
        .subscribe => "subscribe",
        .get_cookies => "getCookies",
        .screenshot => "screenshot",
        .set_cookie => "setCookie",
        .delete_cookie => "deleteCookie",
        .get_local_storage => "getLocalStorage",
        .set_local_storage => "setLocalStorage",
        .remove_local_storage => "removeLocalStorage",
        .clear_storage => "clearStorage",
        .click => "click",
        .type_text => "type",
        .scroll => "scroll",
        .wait => "wait",
        .snapshot => "snapshot",
        .console => "console",
        .back => "back",
        .forward => "forward",
        .reload => "reload",
        .hover => "hover",
        .press => "press",
        .open => "open",
        .close => "close",
        .dialog => "dialog",
        .handle_dialog => "handleDialog",
        .upload => "upload",
        .network => "network",
        .network_request => "networkRequest",
        .network_record => "networkRecord",
        .network_block => "networkBlock",
        .network_mock => "networkMock",
        .emulate => "emulate",
        .trace => "trace",
        .show => "show",
        .downloads => "downloads",
        .download => "download",
        .permissions => "permissions",
        .permission => "permission",
    };
}

/// 그 엔진이 이 메서드를 지원하는가(W9-0 — 단일 출처). WebKit 은 W9 전의 것만(걷어낼 예정 — 새 메서드를 두지 않는다, 사용자 결정
/// 2026-10-10), Chromium 은 W9 단계마다 늘어난다(docs/plans/web-osr-backend.md W9). 지원하지 않으면 인가 판정 **전에**
/// `unsupported_by_engine` 으로 답한다.
/// 탭 하나가 지원하는지는 `surfaceSupports`(브라우저 탭이 아니면 엔진과 무관하게 아무것도 없다).
pub fn engineSupports(engine: cs.WebEngine, m: BrowserMethod) bool {
    return switch (engine) {
        .webkit => switch (m) {
            .back, .forward, .reload, .hover, .press, .open, .close, .dialog, .handle_dialog, .upload, .network, .network_request, .network_record, .network_block, .network_mock, .emulate, .trace, .show, .downloads, .download, .permissions, .permission => false,
            else => true,
        },
        // W9 단계마다 여기에 메서드를 더한다 — W9b①a: 진짜 클릭(DevTools 입력)·방문 기록, W9b①b: snapshot·type·scroll·wait·
        // hover·press.
        // W9a①: navigate·getUrl·screenshot, W9a②: executeScript, W9a③: localStorage·쿠키·clearStorage, W9c②: 대화상자 보기·답하기,
        // W9c①: console(CEF `on_console_message` — DevTools 를 부르지 않는다). W9c③: 업로드(`DOM.setFileInputFiles` — 묻지 않는다, 2026-11-16 전에는 매번 확인 모달).
        // W9d①: 네트워크 목록·자세히(CEF 자원 요청 처리기 — DevTools 를 부르지 않는다).
        .chromium => switch (m) {
            .click, .back, .forward, .reload, .snapshot, .console, .type_text, .scroll, .wait, .hover, .press, .open, .close, .navigate, .get_url, .screenshot, .execute_script, .get_cookies, .set_cookie, .delete_cookie, .get_local_storage, .set_local_storage, .remove_local_storage, .clear_storage, .dialog, .handle_dialog, .upload, .network, .network_request, .network_record, .network_block, .network_mock, .emulate, .trace, .show, .downloads, .download, .permissions, .permission => true,
            else => false,
        },
    };
}

/// 그 web 탭에서 이 메서드를 실행할 수 있는가 — 목록의 `methods` 와 인가 판정 전 거절이 함께 쓴다.
pub fn surfaceSupports(w: cs.WebMeta, m: BrowserMethod) bool {
    // `open` 은 탭에 쓰는 메서드가 아니다(대상이 부른 pane) — 탭마다의 목록에 싣지 않는다(W9b③).
    if (m == .open or m == .downloads or m == .download) return false; // 탭에 쓰지 않는다 — 부른 pane 이 대상
    return w.controllable and engineSupports(w.engine, m);
}

inline fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ── params DTO + 파서(§9.1 ①, control_dispatch `readIdParam` 스타일) ───────────────────────────────────────
// DTO의 슬라이스(url/script)는 파싱된 params `std.json.Value`(arena)를 빌린다 — 소유 안 함. dispatch는 pm(arena)
// 수명 안에서 즉시 파싱·판정하므로 안전하다(1c SurfaceDto가 collector 버퍼를 빌리는 것과 동일 규약).

/// params 오류(shape/타입/범위)를 하나로 접는 sentinel — 호출자가 `invalid_params`로 매핑한다(control_dispatch 동일).
const ParamError = error{InvalidParams};

/// `browser.navigate` params(§9 표 `{id, url}`). 둘 다 필수.
pub const NavigateParams = struct {
    /// 대상 web surface_id(§9.1 ① "id는 대상 web surface_id(u64)").
    id: u64,
    /// 이동할 URL(5d `load(URLRequest)`). 5a는 형식만 확정하고 검증(스킴 allowlist 등)은 5d.
    url: []const u8,
};

/// `browser.getUrl` params(§9 표 `{id}`).
pub const GetUrlParams = struct {
    id: u64,
};

/// `browser.executeScript` params. `script`는 callAsyncJavaScript가 CSP-safe하게 실행할 JavaScript 표현식이고,
/// `args`는 그 표현식에 동일 이름으로 주입하는 strict-JSON 배열이다.
pub const ExecuteScriptParams = struct {
    id: u64,
    script: []const u8,
    args: []const std.json.Value,
    max_result_bytes: usize,
};

/// Zig→Swift backend 전용 arg. 표현식·JSON args·page-process serializer byte cap을 한 object로 묶어 ABI 필드
/// 추가 없이 전달한다. args는 파싱 arena를 빌리므로 이 함수 안에서 즉시 owned JSON으로 복사한다.
pub fn serializeExecuteScriptBackendArg(gpa: std.mem.Allocator, script: []const u8, args: []const std.json.Value, max_result_bytes: usize) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    s.beginObject() catch return error.OutOfMemory;
    s.objectField("script") catch return error.OutOfMemory;
    s.write(script) catch return error.OutOfMemory;
    s.objectField("args") catch return error.OutOfMemory;
    s.beginArray() catch return error.OutOfMemory;
    for (args) |arg| s.write(arg) catch return error.OutOfMemory;
    s.endArray() catch return error.OutOfMemory;
    s.objectField("max_result_bytes") catch return error.OutOfMemory;
    s.write(max_result_bytes) catch return error.OutOfMemory;
    s.endObject() catch return error.OutOfMemory;
    return aw.toOwnedSlice() catch return error.OutOfMemory;
}

pub const execute_script_default_max_result_bytes: usize = 16 * 1024 * 1024;
/// 5f-5b: 이 크기까지는 한 tick의 단일 pull로 inline 응답을 만들고, 초과는 progressive chunk로 전환한다.
pub const execute_script_inline_max_result_bytes: usize = 512 * 1024;
pub const execute_script_protocol_max_result_bytes: usize = 256 * 1024 * 1024;
pub const execute_script_error_payload_max_bytes: usize = 24 * 1024;
pub const execute_script_error_frame_max_bytes: usize = 32 * 1024;
pub const execute_script_request_id_max_bytes: usize = 1024;
pub const execute_script_args_max_depth: usize = 128;
const javascript_max_safe_integer: i64 = 9_007_199_254_740_991;
const javascript_max_safe_number: f64 = 9_007_199_254_740_991.0;

/// callAsyncJavaScript가 NSNumber를 JavaScript Number로 옮길 때 의미가 바뀌지 않는 strict-JSON input만 허용한다.
/// request frame 자체가 node/byte 총량을 제한하고, 여기서는 중첩 폭발과 i64→double silent rounding을 막는다.
fn validExecuteScriptArg(value: std.json.Value, depth: usize) bool {
    if (depth > execute_script_args_max_depth) return false;
    return switch (value) {
        .null, .bool, .string => true,
        .integer => |n| n >= -javascript_max_safe_integer and n <= javascript_max_safe_integer,
        .float => |n| std.math.isFinite(n) and @abs(n) <= javascript_max_safe_number and !(n == 0 and std.math.signbit(n)),
        // Public request validation reparses the original wire with parse_numbers=false, so a number_string reaching
        // this typed path is never trusted by itself.
        .number_string => false,
        .array => |a| for (a.items) |child| {
            if (!validExecuteScriptArg(child, depth + 1)) break false;
        } else true,
        .object => |o| for (o.values()) |child| {
            if (!validExecuteScriptArg(child, depth + 1)) break false;
        } else true,
    };
}

/// Dynamic JSON parsing normally canonicalizes `-0` to integer 0 and can round a float-form integer before params
/// validation. Reparse the original request with number lexemes preserved so JSON→NSNumber→JavaScript does not silently
/// change argument meaning. This is called only after browser method routing/authz, preserving the existing oracle order.
fn validExecuteScriptArgLexeme(value: std.json.Value, depth: usize) bool {
    if (depth > execute_script_args_max_depth) return false;
    return switch (value) {
        .null, .bool, .string => true,
        .number_string => |raw| blk: {
            const n = std.fmt.parseFloat(f64, raw) catch break :blk false;
            if (!std.math.isFinite(n) or @abs(n) > javascript_max_safe_number) break :blk false;
            if (n == 0) {
                // parseFloat가 `1e-400`을 +0으로 underflow시키거나 JSON parser가 `-0`을 integer 0으로
                // canonicalize하기 전에, 원 significand가 실제 0인지와 음수 부호를 lexeme에서 판정한다.
                if (std.mem.startsWith(u8, raw, "-") or !numberLexemeHasZeroSignificand(raw)) break :blk false;
            }
            break :blk true;
        },
        .array => |a| for (a.items) |child| {
            if (!validExecuteScriptArgLexeme(child, depth + 1)) break false;
        } else true,
        .object => |o| for (o.values()) |child| {
            if (!validExecuteScriptArgLexeme(child, depth + 1)) break false;
        } else true,
        .integer, .float => false,
    };
}

fn numberLexemeHasZeroSignificand(raw: []const u8) bool {
    var i: usize = if (std.mem.startsWith(u8, raw, "-")) 1 else 0;
    while (i < raw.len and raw[i] != 'e' and raw[i] != 'E') : (i += 1) {
        if (raw[i] >= '1' and raw[i] <= '9') return false;
    }
    return true;
}

fn validExecuteScriptArgsWire(gpa: std.mem.Allocator, request_bytes: []const u8) std.mem.Allocator.Error!bool {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, request_bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    const params = switch (root.get("params") orelse return false) {
        .object => |o| o,
        else => return false,
    };
    const args = switch (params.get("args") orelse return true) {
        .array => |a| a,
        else => return false,
    };
    for (args.items) |arg| if (!validExecuteScriptArgLexeme(arg, 0)) return false;
    return true;
}

/// `browser.setCookie` params(§9.4 D4). name/value 필수, 나머지 선택(domain 생략=대상 문서 host·path 생략=`/`·secure
/// 생략=false는 Swift가 적용). **httpOnly는 미지원**: `HTTPCookie(properties:)`가 HttpOnly를 설정 못 함(Set-Cookie 헤더
/// 전용)이라 WKWebView 주입 쿠키는 항상 non-HttpOnly(문서화된 한계). expires/sameSite는 후속. 슬라이스는 파싱 arena를 빌린다.
pub const SetCookieParams = struct {
    id: u64,
    name: []const u8,
    value: []const u8,
    domain: ?[]const u8,
    path: ?[]const u8,
    secure: bool,
};

/// `browser.deleteCookie` params(§9.4 D4). name 필수, domain/path 선택(대상 문서 host·`/` 기본).
pub const DeleteCookieParams = struct {
    id: u64,
    name: []const u8,
    domain: ?[]const u8,
    path: ?[]const u8,
};

/// `browser.getLocalStorage`/`removeLocalStorage` params `{id, key}`. key 필수.
pub const KeyParams = struct { id: u64, key: []const u8 };

/// `browser.setLocalStorage` params `{id, key, value}`. 둘 다 필수.
pub const SetLocalStorageParams = struct { id: u64, key: []const u8, value: []const u8 };

/// act(click/type/scroll) 대상 지시자 — CSS selector 또는 snapshot ref(§9.5.4) 중 **정확히 하나**.
/// ref는 wire에서 **불투명 토큰**이다: `[data-maru-ref]` 바인딩 해소는 L4(엔진) 소관이라(현 WKWebView=주입 data 속성,
/// 미래 CDP 엔진=backendNodeId) L2는 selector/ref를 구분만 해 arg에 실어 넘기고 의미는 부여하지 않는다.
pub const Locator = union(enum) {
    selector: []const u8,
    ref: []const u8,
    /// W9b② — 역할·이름(`{"locator":{"role","name"?,"level"?,"exact"?,"nth"?}}`). Chromium 만(WebKit 은 모달 전 `-32008`). 역할 이름의
    /// 해석(허용 목록·별칭)은 엔진이 한다 — L2 는 모양·상한만 본다.
    role: RoleLocator,
    /// W9b②-2 — 보이는 글(`{"locator":{"text","exact"?,"nth"?}}`)·라벨(`{"label",…}`)로. Chromium 만.
    text: TextLocator,
    label: TextLocator,
};

pub const TextLocator = struct {
    value: []const u8,
    exact: bool = false,
    nth: ?i64 = null,
};

pub const RoleLocator = struct {
    role: []const u8,
    name: ?[]const u8 = null,
    level: ?i64 = null,
    exact: bool = false,
    nth: ?i64 = null,
};

/// 로케이터 글(역할 이름·name)의 상한 — 엔진(`web_cdp_locate.max_text_bytes`)과 같다.
pub const max_locator_text_bytes = 1024;
pub const max_locator_role_bytes = 64;

/// `browser.click`/`scroll` params `{id, selector | ref}`. locator=selector 또는 ref 정확히 하나.
pub const ActParams = struct { id: u64, locator: Locator };

/// `browser.type` params `{id, selector | ref, text}`. locator + text 필수.
pub const TypeParams = struct { id: u64, locator: Locator, text: []const u8 };

/// `browser.press` params `{id, key, selector? | ref?}`. key 필수(비지 않고 `max_press_key_bytes` 이하 — 키 이름의 해석은 실행하는
/// 엔진이 한다), 대상은 없어도 된다(지금 초점에 누른다).
pub const PressParams = struct { id: u64, key: []const u8, locator: ?Locator };
/// `browser.open` params(W9b③) — url 은 없거나 http·https(`new_tab.urlAllowed` — 페이지가 여는 새 탭과 같은 규칙).
pub const OpenParams = struct { url: ?[]const u8, timeout_ms: u32 };
pub const open_default_timeout_ms: u32 = 25_000;
pub const open_max_timeout_ms: u32 = 25_000;
pub const max_press_key_bytes = 64;
/// `browser.handleDialog` params(W9c②). `dialog` 은 `browser.dialog` 가 준 번호(0 은 없다).
pub const HandleDialogParams = struct { accept: bool, text: ?[]const u8, dialog: ?u64 };
/// 답 글의 상한 — sidecar 가 대화상자 답에 받는 글 상한(`wire.max_text_bytes`)과 같다(넘는 글을 조용히 자르지 않고 거절한다).
pub const handle_dialog_max_text_bytes = ws_wire.max_text_bytes;

/// `browser.wait` 조건. 첫 슬라이스는 명시적 selector visible·현재 load 완료만 지원한다. URL/text/fn/network-idle과
/// click/type auto-wait는 후속(§9.4 D3·§9.5).
pub const WaitCondition = enum {
    selector,
    load,
    /// W9b②-3 — `selector` 나 `locator`(act 와 같은 세 모양)가 보일 때까지. selector 면 엔진에는 `selector` 조건으로 넘긴다(같은 뜻 —
    /// WebKit 도 안다), locator 는 Chromium 만(WebKit 은 모달 전 `-32008`).
    visible,

    pub fn wire(self: WaitCondition) []const u8 {
        return switch (self) {
            .selector => "selector",
            .load => "load",
            .visible => "visible",
        };
    }
};

pub const wait_default_timeout_ms: u32 = 25_000;
pub const wait_max_timeout_ms: u32 = 25_000;
pub const wait_poll_interval_ms: u32 = 100;

pub const WaitParams = struct {
    id: u64,
    condition: WaitCondition,
    selector: ?[]const u8,
    timeout_ms: u32,
    /// `visible` 의 로케이터(role·text·label — selector 는 `selector` 에).
    locator: ?Locator = null,
};

/// `browser.screenshot` 선택 params — rect(캡처 영역, CSS 포인트)·scale(출력 배율). 둘 다 부재 가능(=전체 뷰·기기 배율).
/// id는 dispatch가 먼저 읽으므로(readIdParam) 여기선 rect/scale만 추출. 형식 오류는 invalid_params(surface oracle 아님).
pub const ScreenshotRect = struct { x: f64, y: f64, width: f64, height: f64 };
pub const ScreenshotOptParams = struct { rect: ?ScreenshotRect = null, scale: ?f64 = null };

/// `browser.snapshot` 선택 params(§9.5.4). interactive_only=상호작용 role만·max_depth=트리 깊이 제한·selector=하위트리 scope.
/// 전부 부재 가능(=전체 트리·전 요소·루트=body). id는 dispatch가 먼저 읽음. 형식 오류는 invalid_params(surface oracle 아님).
pub const SnapshotParams = struct { interactive_only: bool = false, max_depth: ?u32 = null, selector: ?[]const u8 = null };

/// W9d①: `browser.network` 의 거르기 — 모두 선택. `types` 는 `net_policy.resourceTypeName` 의 이름(넷까지가 아니라 종류 수만큼), `status` 는
/// 정수(100..599) 또는 `"4xx"` 꼴의 범주, `page` 는 0 부터(새것부터 센 쪽), `page_size` 는 1..200(기본 50), `before_req` 는 그보다 오래된 요청만
/// (앞 쪽의 `next_before_req` — 적대 리뷰 1 회차 F7: 새 요청이 와도 다음 쪽이 밀리지 않는다).
pub const max_network_types: usize = 20;
pub const max_network_url_filter_bytes: usize = 2048;
pub const max_network_page: u32 = 10_000;
pub const NetworkParams = struct {
    page: u32 = 0,
    page_size: u32 = 50,
    types: [max_network_types][]const u8 = undefined,
    type_count: usize = 0,
    method: ?[]const u8 = null,
    status: ?u16 = null,
    status_class: ?u8 = null,
    url_contains: ?[]const u8 = null,
    before_req: ?u64 = null,
    clear: bool = false,
    /// W9d③: 막힌 요청만.
    blocked: bool = false,
    /// W9d④: 가짜 규칙이 답했거나 리다이렉트 홉을 준 요청만.
    mocked: bool = false,

    pub fn typeNames(self: *const NetworkParams) []const []const u8 {
        return self.types[0..self.type_count];
    }
};

/// `browser.console` 선택 params(§9.5.9). clear=반환 후 서버 버퍼 비움(read-and-clear 소비). 부재=false(비파괴 읽기).
/// id는 dispatch가 먼저 읽음(readIdParam). 형식 오류는 invalid_params.
pub const ConsoleParams = struct { clear: bool = false };

fn paramsObject(params: ?std.json.Value) ParamError!std.json.ObjectMap {
    return switch (params orelse return error.InvalidParams) {
        .object => |o| o,
        else => error.InvalidParams,
    };
}

/// 필수 `id`(surface_id, u64). 부재/비정수/음수 → InvalidParams. 모든 browser.* 메서드가 공유(§9 표 전부 `{id,...}`).
fn idFromObj(obj: std.json.ObjectMap) ParamError!u64 {
    return switch (obj.get("id") orelse return error.InvalidParams) {
        .integer => |i| if (i < 0) error.InvalidParams else @intCast(i),
        else => error.InvalidParams,
    };
}

/// 필수 문자열 필드(url/script). 부재/비문자열 → InvalidParams.
fn strFromObj(obj: std.json.ObjectMap, name: []const u8) ParamError![]const u8 {
    return switch (obj.get(name) orelse return error.InvalidParams) {
        .string => |s| s,
        else => error.InvalidParams,
    };
}

/// 선택 문자열 필드(domain/path). 부재/null → null, 문자열 → 값, 비문자열 → InvalidParams(형식 오류는 surface oracle 아님).
fn optStrFromObj(obj: std.json.ObjectMap, name: []const u8) ParamError!?[]const u8 {
    return switch (obj.get(name) orelse return null) {
        .string => |s| s,
        .null => null,
        else => error.InvalidParams,
    };
}

/// 선택 bool 필드(secure/httpOnly). 부재/null → default, bool → 값, 비-bool → InvalidParams.
fn optBoolFromObj(obj: std.json.ObjectMap, name: []const u8, default: bool) ParamError!bool {
    return switch (obj.get(name) orelse return default) {
        .bool => |b| b,
        .null => default,
        else => error.InvalidParams,
    };
}

/// authz(순서 4)가 target surface를 알아야 하므로 dispatch가 메서드 확정 전에 `id`만 먼저 읽는 공유 파서. 모든
/// browser.* 메서드의 params가 `{id, ...}` 모양이라 메서드 무관하게 id를 뽑는다(형식 오류는 surface oracle이 아님).
fn readIdParam(params: ?std.json.Value) ParamError!u64 {
    return idFromObj(try paramsObject(params));
}

pub fn parseNavigateParams(params: ?std.json.Value) ParamError!NavigateParams {
    const obj = try paramsObject(params);
    return .{ .id = try idFromObj(obj), .url = try strFromObj(obj, "url") };
}

pub fn parseGetUrlParams(params: ?std.json.Value) ParamError!GetUrlParams {
    return .{ .id = try idFromObj(try paramsObject(params)) };
}

pub fn parseExecuteScriptParams(params: ?std.json.Value) ParamError!ExecuteScriptParams {
    const obj = try paramsObject(params);
    const max = if (obj.get("max_result_bytes")) |v| switch (v) {
        // 5f-5a effective capability is the conservative 16 MiB tier. The 256 MiB
        // protocol ceiling is reserved for the later bounded/chunked gate.
        .integer => |n| if (n > 0 and n <= execute_script_default_max_result_bytes) @as(usize, @intCast(n)) else return error.InvalidParams,
        else => return error.InvalidParams,
    } else execute_script_default_max_result_bytes;
    const args = if (obj.get("args")) |v| switch (v) {
        .array => |a| blk: {
            for (a.items) |arg| if (!validExecuteScriptArg(arg, 0)) return error.InvalidParams;
            break :blk a.items;
        },
        else => return error.InvalidParams,
    } else &.{};
    return .{ .id = try idFromObj(obj), .script = try strFromObj(obj, "script"), .args = args, .max_result_bytes = max };
}

pub fn parseSetCookieParams(params: ?std.json.Value) ParamError!SetCookieParams {
    const obj = try paramsObject(params);
    return .{
        .id = try idFromObj(obj),
        .name = try strFromObj(obj, "name"),
        .value = try strFromObj(obj, "value"),
        .domain = try optStrFromObj(obj, "domain"),
        .path = try optStrFromObj(obj, "path"),
        .secure = try optBoolFromObj(obj, "secure", false),
    };
}

pub fn parseDeleteCookieParams(params: ?std.json.Value) ParamError!DeleteCookieParams {
    const obj = try paramsObject(params);
    return .{
        .id = try idFromObj(obj),
        .name = try strFromObj(obj, "name"),
        .domain = try optStrFromObj(obj, "domain"),
        .path = try optStrFromObj(obj, "path"),
    };
}

pub fn parseKeyParams(params: ?std.json.Value) ParamError!KeyParams {
    const obj = try paramsObject(params);
    return .{ .id = try idFromObj(obj), .key = try strFromObj(obj, "key") };
}

pub fn parseSetLocalStorageParams(params: ?std.json.Value) ParamError!SetLocalStorageParams {
    const obj = try paramsObject(params);
    return .{ .id = try idFromObj(obj), .key = try strFromObj(obj, "key"), .value = try strFromObj(obj, "value") };
}

/// act locator 파싱 — `selector`와 `ref` 중 **정확히 하나**여야 한다(둘 다=배타 위반, 둘 다 없음=대상 미지정, 모두
/// `invalid_params`). ref는 여기서 형식 검증 없이 그대로 통과(불투명 토큰 — L4가 해소, 미발견은 정직하게 `ok:false`).
fn parseLocator(obj: std.json.ObjectMap) ParamError!Locator {
    const selector = try optStrFromObj(obj, "selector");
    const ref = try optStrFromObj(obj, "ref");
    const locator = obj.get("locator");
    const given = @as(u8, @intFromBool(selector != null)) + @intFromBool(ref != null) + @intFromBool(locator != null);
    if (given != 1) return error.InvalidParams;
    if (selector) |s| return .{ .selector = s };
    if (ref) |r| return .{ .ref = r };
    const lv = locator.?;
    if (lv == .object and lv.object.get("role") == null) {
        if (lv.object.get("text") != null) return .{ .text = try parseTextLocator(lv, "text") };
        if (lv.object.get("label") != null) return .{ .label = try parseTextLocator(lv, "label") };
    }
    return .{ .role = try parseRoleLocator(lv) };
}

/// `{text|label, exact?, nth?}` — 키 집합을 엄격히(role 의 name·level 은 받지 않는다). 빈 글·상한 초과·틀린 타입은 invalid_params.
fn parseTextLocator(v: std.json.Value, field: []const u8) ParamError!TextLocator {
    const o = v.object;
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (!(eq(k, field) or eq(k, "exact") or eq(k, "nth"))) return error.InvalidParams;
    }
    const value = try strFromObj(o, field);
    if (value.len == 0 or value.len > max_locator_text_bytes) return error.InvalidParams;
    var r: TextLocator = .{ .value = value };
    if (o.get("exact")) |x| {
        if (x != .bool) return error.InvalidParams;
        r.exact = x.bool;
    }
    if (o.get("nth")) |n| {
        if (n != .integer or n.integer < 0 or n.integer > 1_000_000) return error.InvalidParams;
        r.nth = n.integer;
    }
    return r;
}

/// `locator` 객체의 role 갈래. 모르는 키·틀린 타입·빈 글·상한 초과·이름 없는 exact 는 invalid_params.
fn parseRoleLocator(v: std.json.Value) ParamError!RoleLocator {
    if (v != .object) return error.InvalidParams;
    const o = v.object;
    var it = o.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (!(eq(k, "role") or eq(k, "name") or eq(k, "level") or eq(k, "exact") or eq(k, "nth"))) return error.InvalidParams;
    }
    const role = try strFromObj(o, "role");
    if (role.len == 0 or role.len > max_locator_role_bytes) return error.InvalidParams;
    var r: RoleLocator = .{ .role = role };
    if (o.get("name")) |n| {
        if (n != .string or n.string.len == 0 or n.string.len > max_locator_text_bytes) return error.InvalidParams;
        r.name = n.string;
    }
    if (o.get("level")) |l| {
        if (l != .integer or l.integer < 1 or l.integer > 100) return error.InvalidParams;
        r.level = l.integer;
    }
    if (o.get("exact")) |x| {
        if (x != .bool) return error.InvalidParams;
        if (x.bool and r.name == null) return error.InvalidParams; // 이름 없이 exact 는 뜻이 없다
        r.exact = x.bool;
    }
    if (o.get("nth")) |n| {
        if (n != .integer or n.integer < 0 or n.integer > 1_000_000) return error.InvalidParams;
        r.nth = n.integer;
    }
    return r;
}

pub fn parseActParams(params: ?std.json.Value) ParamError!ActParams {
    const obj = try paramsObject(params);
    return .{ .id = try idFromObj(obj), .locator = try parseLocator(obj) };
}

pub fn parseTypeParams(params: ?std.json.Value) ParamError!TypeParams {
    const obj = try paramsObject(params);
    return .{ .id = try idFromObj(obj), .locator = try parseLocator(obj), .text = try strFromObj(obj, "text") };
}

/// 새 메서드라 키를 엄격히 본다 — 모르는 키·`id` 는 거절(대상 탭이 없다 — 있으면 잘못 쓴 것이다).
pub fn parseOpenParams(params: ?std.json.Value) ParamError!OpenParams {
    const obj = if (params) |p| switch (p) {
        .object => |o| o,
        else => return error.InvalidParams,
    } else return .{ .url = null, .timeout_ms = open_default_timeout_ms };
    var it = obj.iterator();
    while (it.next()) |e| if (!(eq(e.key_ptr.*, "url") or eq(e.key_ptr.*, "timeout_ms"))) return error.InvalidParams;
    const url = try optStrFromObj(obj, "url");
    if (url) |u| if (!new_tab.urlAllowed(u)) return error.InvalidParams;
    const timeout_ms: u32 = if (obj.get("timeout_ms")) |v| switch (v) {
        .integer => |i| if (i < 1 or i > @as(i64, open_max_timeout_ms)) return error.InvalidParams else @intCast(i),
        else => return error.InvalidParams,
    } else open_default_timeout_ms;
    return .{ .url = url, .timeout_ms = timeout_ms };
}

/// `browser.download` 의 동작(사람의 다운로드 목록 창 단추와 저장 창 — 사용자 결정 2026-11-17).
pub const DownloadAction = enum {
    /// 보류·묻는 행을 받는다(목록 창 「받기」·저장 창 「저장」).
    save,
    /// 보류·묻는 행을 받지 않는다(목록 창 「버리기」·저장 창 「취소」).
    discard,
    /// 받는 중·끊김·준비·묻는 행을 그만둔다(목록 창 「취소」).
    cancel,
    /// 끊긴 행을 다시 받는다(목록 창 「다시 받기」).
    @"resume",
};
pub const DownloadParams = struct { key: u64, action: DownloadAction, path: ?[]const u8 = null };
/// 저장 경로의 상한 — 앱의 다운로드 경로 버퍼(`web_downloads.max_path_bytes`)와 같다.
pub const download_max_path_bytes = 1024;

/// 에이전트가 고른 저장 자리의 꼴(순수 — 파일 시스템은 보지 않는다): 절대 경로, 상한 안, UTF-8, 제어 문자 없음, 마지막 이름이 비지 않고 `.`·`..` 가
/// 아니다. 폴더가 있는지·쓸 수 있는지는 앱이 작업 스레드에서 본다(보호 폴더면 TCC 가 그 호출을 막아 메인 스레드가 멈춘다). 덮어쓰기는 앱이 막는다(번호).
pub fn agentSavePathOk(path: []const u8) bool {
    if (path.len < 2 or path.len > download_max_path_bytes or path[0] != '/') return false;
    if (!std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |c| if (c < 0x20 or c == 0x7f) return false;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/').?;
    const name = path[slash + 1 ..];
    return name.len > 0 and !eq(name, ".") and !eq(name, "..");
}

pub fn parseDownloadsParams(params: ?std.json.Value) ParamError!void {
    const p = params orelse return;
    const obj = switch (p) {
        .object => |o| o,
        else => return error.InvalidParams,
    };
    if (obj.count() != 0) return error.InvalidParams;
}

pub fn parseDownloadParams(params: ?std.json.Value) ParamError!DownloadParams {
    const obj = try paramsObject(params);
    var it = obj.iterator();
    while (it.next()) |e| if (!(eq(e.key_ptr.*, "key") or eq(e.key_ptr.*, "action") or eq(e.key_ptr.*, "path"))) return error.InvalidParams;
    const key: u64 = switch (obj.get("key") orelse return error.InvalidParams) {
        .integer => |i| if (i <= 0) return error.InvalidParams else @intCast(i),
        else => return error.InvalidParams,
    };
    const action_name = try strFromObj(obj, "action");
    const action = std.meta.stringToEnum(DownloadAction, action_name) orelse return error.InvalidParams;
    const path = try optStrFromObj(obj, "path");
    if (path) |pth| {
        if (action != .save) return error.InvalidParams; // 자리는 받기에만
        if (!agentSavePathOk(pth)) return error.InvalidParams;
    }
    return .{ .key = key, .action = action, .path = path };
}

pub fn serializeDownloadArg(gpa: std.mem.Allocator, p: DownloadParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        s.beginObject() catch |e| break :blk e;
        s.objectField("key") catch |e| break :blk e;
        s.write(p.key) catch |e| break :blk e;
        s.objectField("action") catch |e| break :blk e;
        s.write(@tagName(p.action)) catch |e| break :blk e;
        if (p.path) |pth| {
            s.objectField("path") catch |e| break :blk e;
            s.write(pth) catch |e| break :blk e;
        }
        s.endObject() catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

pub fn serializeOpenArg(gpa: std.mem.Allocator, p: OpenParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        s.beginObject() catch |e| break :blk e;
        if (p.url) |u| {
            s.objectField("url") catch |e| break :blk e;
            s.write(u) catch |e| break :blk e;
        }
        s.objectField("timeout_ms") catch |e| break :blk e;
        s.write(p.timeout_ms) catch |e| break :blk e;
        s.endObject() catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// W9c②: 새 메서드라 키를 엄격히 본다(`open` 과 같다) — 모르는 키는 거절.
fn onlyKeys(obj: std.json.ObjectMap, allowed: []const []const u8) ParamError!void {
    var it = obj.iterator();
    while (it.next()) |e| {
        for (allowed) |k| {
            if (eq(e.key_ptr.*, k)) break;
        } else return error.InvalidParams;
    }
}

/// W9d①: `browser.network` params — 새 메서드라 키를 엄격히 본다.
pub fn parseNetworkParams(params: ?std.json.Value) ParamError!NetworkParams {
    const obj = try paramsObject(params);
    try onlyKeys(obj, &.{ "id", "page", "page_size", "types", "method", "status", "url_contains", "before_req", "clear", "blocked", "mocked" });
    var p: NetworkParams = .{};
    if (try optU32FromObj(obj, "page")) |v| {
        if (v > max_network_page) return error.InvalidParams;
        p.page = v;
    }
    if (try optU32FromObj(obj, "page_size")) |v| {
        if (v == 0 or v > net_ring_max_page_size) return error.InvalidParams;
        p.page_size = v;
    }
    if (obj.get("types")) |v| switch (v) {
        .null => {},
        .array => |a| {
            if (a.items.len > max_network_types) return error.InvalidParams;
            for (a.items) |t| switch (t) {
                .string => |name| {
                    if (!ws_net_policy.knownTypeName(name)) return error.InvalidParams;
                    p.types[p.type_count] = name;
                    p.type_count += 1;
                },
                else => return error.InvalidParams,
            };
        },
        else => return error.InvalidParams,
    };
    if (try optStrFromObj(obj, "method")) |m| {
        if (m.len == 0 or m.len > 32) return error.InvalidParams;
        for (m) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidParams;
        p.method = m;
    }
    if (obj.get("status")) |v| switch (v) {
        .null => {},
        .integer => |i| {
            if (i < 100 or i > 599) return error.InvalidParams;
            p.status = @intCast(i);
        },
        .string => |c| {
            if (c.len != 3 or c[0] < '1' or c[0] > '5' or std.ascii.toLower(c[1]) != 'x' or std.ascii.toLower(c[2]) != 'x') return error.InvalidParams;
            p.status_class = c[0] - '0';
        },
        else => return error.InvalidParams,
    };
    if (try optStrFromObj(obj, "url_contains")) |u| {
        if (u.len == 0 or u.len > max_network_url_filter_bytes) return error.InvalidParams;
        p.url_contains = u;
    }
    if (obj.get("before_req")) |v| switch (v) {
        .null => {},
        .integer => |i| {
            if (i < 1 or i > 9_007_199_254_740_991) return error.InvalidParams;
            p.before_req = @intCast(i);
        },
        else => return error.InvalidParams,
    };
    p.clear = try optBoolFromObj(obj, "clear", false);
    p.blocked = try optBoolFromObj(obj, "blocked", false); // W9d③
    p.mocked = try optBoolFromObj(obj, "mocked", false); // W9d④
    return p;
}

/// W9d①: `browser.network` op.arg — 앱이 같은 이름으로 다시 푼다(범주는 `"4xx"` 꼴로).
pub fn serializeNetworkArg(gpa: std.mem.Allocator, p: NetworkParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        s.beginObject() catch |e| break :blk e;
        s.objectField("page") catch |e| break :blk e;
        s.write(p.page) catch |e| break :blk e;
        s.objectField("page_size") catch |e| break :blk e;
        s.write(p.page_size) catch |e| break :blk e;
        s.objectField("types") catch |e| break :blk e;
        s.write(p.typeNames()) catch |e| break :blk e;
        if (p.method) |m| {
            s.objectField("method") catch |e| break :blk e;
            s.write(m) catch |e| break :blk e;
        }
        if (p.status) |v| {
            s.objectField("status") catch |e| break :blk e;
            s.write(v) catch |e| break :blk e;
        }
        if (p.status_class) |c| {
            s.objectField("status_class") catch |e| break :blk e;
            s.write(c) catch |e| break :blk e;
        }
        if (p.url_contains) |u| {
            s.objectField("url_contains") catch |e| break :blk e;
            s.write(u) catch |e| break :blk e;
        }
        if (p.before_req) |b| {
            s.objectField("before_req") catch |e| break :blk e;
            s.write(b) catch |e| break :blk e;
        }
        s.objectField("clear") catch |e| break :blk e;
        s.write(p.clear) catch |e| break :blk e;
        if (p.blocked) {
            s.objectField("blocked") catch |e| break :blk e;
            s.write(true) catch |e| break :blk e;
        }
        if (p.mocked) {
            s.objectField("mocked") catch |e| break :blk e;
            s.write(true) catch |e| break :blk e;
        }
        s.endObject() catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// W9d①: `browser.networkRequest` params — `req` 는 `browser.network` 가 준 번호(1..2^53-1). W9d②: `body`(본문 한 조각을 싣는다),
/// `body_offset`(바이트, 0..1 MiB), `body_max_bytes`(1..64 KiB, 기본 64 KiB).
pub const max_network_body_read_bytes: u32 = 64 * 1024;
pub const NetworkRequestParams = struct { req: u64, body: bool = false, body_offset: u32 = 0, body_max_bytes: u32 = max_network_body_read_bytes };

pub fn parseNetworkRequestParams(params: ?std.json.Value) ParamError!NetworkRequestParams {
    const obj = try paramsObject(params);
    try onlyKeys(obj, &.{ "id", "req", "body", "body_offset", "body_max_bytes" });
    var p: NetworkRequestParams = .{ .req = switch (obj.get("req") orelse return error.InvalidParams) {
        .integer => |i| if (i < 1 or i > 9_007_199_254_740_991) return error.InvalidParams else @intCast(i),
        else => return error.InvalidParams,
    } };
    p.body = try optBoolFromObj(obj, "body", false);
    if (try optU32FromObj(obj, "body_offset")) |v| {
        if (v > ws_wire_body_cap) return error.InvalidParams;
        p.body_offset = v;
    }
    if (try optU32FromObj(obj, "body_max_bytes")) |v| {
        if (v == 0 or v > max_network_body_read_bytes) return error.InvalidParams;
        p.body_max_bytes = v;
    }
    // 본문 칸은 `body` 와 함께만(빠뜨린 `body:true` 를 조용히 무시하지 않게).
    if (!p.body and (obj.get("body_offset") != null or obj.get("body_max_bytes") != null)) return error.InvalidParams;
    return p;
}

/// 본문 하나의 상한(sidecar·maru 와 같다 — `body_offset` 이 넘을 수 없다).
const ws_wire_body_cap: u32 = @import("web_sidecar/message.zig").max_net_body_bytes;

pub fn serializeNetworkRequestArg(gpa: std.mem.Allocator, p: NetworkRequestParams) std.mem.Allocator.Error![]u8 {
    if (!p.body) return std.fmt.allocPrint(gpa, "{{\"req\":{d}}}", .{p.req});
    return std.fmt.allocPrint(gpa, "{{\"req\":{d},\"body\":true,\"body_offset\":{d},\"body_max_bytes\":{d}}}", .{ p.req, p.body_offset, p.body_max_bytes });
}

/// W9d②: `browser.networkRecord` params — `on`(필수 bool).
pub fn parseNetworkRecordParams(params: ?std.json.Value) ParamError!bool {
    const obj = try paramsObject(params);
    try onlyKeys(obj, &.{ "id", "on" });
    return switch (obj.get("on") orelse return error.InvalidParams) {
        .bool => |b| b,
        else => error.InvalidParams,
    };
}

// ── W9d③: browser.networkBlock ─────────────────────────────────────────────────────────────────────────────

pub const NetworkBlockAction = enum { add, remove, clear, list, strict };

/// 인자의 거절 까닭 — `-32602` 의 `data.reason`(와 `data.index` — 몇 번째 패턴·종류인가). 패턴은 `pattern_invalid:<net_block.Why>`(ASCII 밖은
/// 따로 `not_ascii` — punycode·퍼센트 꼴을 쓰라고 말한다).
pub const BlockParamWhy = struct {
    reason: []const u8 = "",
    index: ?usize = null,
    buf: [64]u8 = undefined,
};

pub const NetworkBlockParams = struct {
    action: NetworkBlockAction,
    /// `add`·`remove` 의 패턴 — 정규형(`net_block.parse(..).norm()`)으로 바꿔 둔다(op.arg 가 들고 간다).
    patterns: [ws_net_block.max_rules][]const u8 = undefined,
    pattern_count: usize = 0,
    /// 종류 마스크(0 = 모든 종류).
    types: u32 = 0,
    rules: [ws_net_block.max_rules]u32 = undefined,
    rule_count: usize = 0,
    on: ?bool = null,
};

const ws_net_block = @import("web_sidecar/net_block.zig");

/// `browser.networkBlock` params — 새 메서드라 키를 엄격히 본다(action 마다 받는 키도). 패턴은 여기서 풀어 정규형으로 바꾼다 — 거절이면 `why`
/// 에 까닭(op 이 아니라 `-32602` + `data.reason`). `norm_buf` 는 정규형 글을 담는다(op.arg 를 만들 때까지 살아 있어야 한다).
pub fn parseNetworkBlockParams(params: ?std.json.Value, why: *BlockParamWhy, norm_buf: *[ws_net_block.max_rules][ws_net_block.max_pattern_bytes]u8) ParamError!NetworkBlockParams {
    const obj = try paramsObject(params);
    const action_text = strFromObj(obj, "action") catch return error.InvalidParams;
    const action = std.meta.stringToEnum(NetworkBlockAction, action_text) orelse return error.InvalidParams;
    var p: NetworkBlockParams = .{ .action = action };
    switch (action) {
        .add => try onlyKeys(obj, &.{ "id", "action", "patterns", "types" }),
        .remove => try onlyKeys(obj, &.{ "id", "action", "patterns", "rules" }),
        .clear, .list => try onlyKeys(obj, &.{ "id", "action" }),
        .strict => try onlyKeys(obj, &.{ "id", "action", "on" }),
    }
    if (obj.get("patterns")) |v| switch (v) {
        .array => |a| {
            if (a.items.len == 0) return error.InvalidParams;
            if (a.items.len > ws_net_block.max_rules) {
                why.reason = "too_many_rules";
                return error.InvalidParams;
            }
            for (a.items, 0..) |item, i| {
                const text = switch (item) {
                    .string => |t| t,
                    else => return error.InvalidParams,
                };
                switch (ws_net_block.parse(text)) {
                    .ok => |pp| {
                        const n = pp.norm();
                        @memcpy(norm_buf[i][0..n.len], n);
                        p.patterns[p.pattern_count] = norm_buf[i][0..n.len];
                        p.pattern_count += 1;
                    },
                    .err => |w| {
                        why.index = i;
                        why.reason = if (w == .not_ascii) "not_ascii" else std.fmt.bufPrint(&why.buf, "pattern_invalid:{s}", .{w.name()}) catch "pattern_invalid";
                        return error.InvalidParams;
                    },
                }
            }
        },
        else => return error.InvalidParams,
    };
    if (obj.get("types")) |v| switch (v) {
        .array => |a| {
            if (a.items.len == 0 or a.items.len > max_network_types) return error.InvalidParams;
            for (a.items, 0..) |item, i| {
                const name = switch (item) {
                    .string => |t| t,
                    else => return error.InvalidParams,
                };
                p.types |= ws_net_block.typeBits(name) orelse {
                    why.reason = "types_invalid";
                    why.index = i;
                    return error.InvalidParams;
                };
            }
        },
        else => return error.InvalidParams,
    };
    if (obj.get("rules")) |v| switch (v) {
        .array => |a| {
            if (a.items.len == 0 or a.items.len > ws_net_block.max_rules) return error.InvalidParams;
            for (a.items) |item| switch (item) {
                .integer => |n| {
                    if (n < 1 or n > std.math.maxInt(u32)) return error.InvalidParams;
                    p.rules[p.rule_count] = @intCast(n);
                    p.rule_count += 1;
                },
                else => return error.InvalidParams,
            };
        },
        else => return error.InvalidParams,
    };
    switch (action) {
        .add => if (p.pattern_count == 0) return error.InvalidParams,
        .remove => if (p.pattern_count == 0 and p.rule_count == 0) return error.InvalidParams,
        .strict => p.on = switch (obj.get("on") orelse {
            why.reason = "strict_needs_on";
            return error.InvalidParams;
        }) {
            .bool => |b| b,
            else => {
                why.reason = "strict_needs_on";
                return error.InvalidParams;
            },
        },
        .clear, .list => {},
    }
    return p;
}

/// 모달 전에 action 만 엿본다(W9d② 의 `on` 처럼 — 그 탭의 네트워크 grant 를 쥔 caller 에게만): 바꾸기를 더하는(모달로 물을 만한) 꼴인가 —
/// `add`·`strict on`. 형식이 틀리면 참(모달 뒤의 파싱이 invalid_params 로 답한다 — 묻지 않고 거절하면 형식 오류를 「권한 없음」 으로 숨긴다).
pub fn networkBlockWantsGrant(params: ?std.json.Value) bool {
    const obj = paramsObject(params) catch return true;
    const action = std.meta.stringToEnum(NetworkBlockAction, strFromObj(obj, "action") catch return true) orelse return true;
    return switch (action) {
        .add => true,
        .strict => switch (obj.get("on") orelse return true) {
            .bool => |b| b,
            else => true,
        },
        else => false,
    };
}

/// op.arg — 앱이 다시 푼다(`{action, patterns?:[정규형], types?, rules?, on?}`).
pub fn serializeNetworkBlockArg(gpa: std.mem.Allocator, p: *const NetworkBlockParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        s.beginObject() catch |e| break :blk e;
        s.objectField("action") catch |e| break :blk e;
        s.write(@tagName(p.action)) catch |e| break :blk e;
        if (p.pattern_count > 0) {
            s.objectField("patterns") catch |e| break :blk e;
            s.write(p.patterns[0..p.pattern_count]) catch |e| break :blk e;
        }
        if (p.types != 0) {
            s.objectField("types") catch |e| break :blk e;
            s.write(p.types) catch |e| break :blk e;
        }
        if (p.rule_count > 0) {
            s.objectField("rules") catch |e| break :blk e;
            s.write(p.rules[0..p.rule_count]) catch |e| break :blk e;
        }
        if (p.on) |v| {
            s.objectField("on") catch |e| break :blk e;
            s.write(v) catch |e| break :blk e;
        }
        s.endObject() catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// `-32602` 에 `data.reason`(와 `data.index`). 까닭이 없는 형식 오류는 균일 invalid_params.
fn blockParamError(gpa: std.mem.Allocator, id: cp.Id, why: *const BlockParamWhy) std.mem.Allocator.Error![]u8 {
    if (why.reason.len == 0) return errorResponse(gpa, id, .invalid_params);
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = why.reason });
    if (why.index) |i| try data.put(gpa, "index", .{ .integer = @intCast(i) });
    return cp.serializeError(gpa, id, .invalid_params, blockReasonMessage(why.reason), .{ .object = data });
}

fn blockReasonMessage(reason: []const u8) []const u8 {
    if (std.mem.startsWith(u8, reason, "pattern_invalid")) return "invalid pattern — use scheme://host[:port]/path with * wildcards (http, https or *), no #fragment or user@";
    if (eq(reason, "not_ascii")) return "patterns are ASCII only — write the host in punycode and the path percent-encoded";
    if (eq(reason, "types_invalid")) return "unknown resource type (service_worker cannot be chosen — service worker requests are matched by type-less rules)";
    if (eq(reason, "too_many_rules")) return "a tab holds at most 32 blocking rules";
    if (eq(reason, "strict_needs_on")) return "strict needs on:true or on:false";
    return cp.ErrorCode.invalid_params.defaultMessage();
}

/// W9d③·④: 앱이 실행 단계에서 거절한 까닭(`{"reason","message","index"?,"resource"?}`) — 이유마다 코드: 권한(`needs_network_permission`·
/// `needs_browser_permission`·`needs_grant`)은 -32002, 바꾸기·본문 상한(`resource_busy` — 앱 본문 32 MiB 면 `resource:"browser-mock-bytes"`)은
/// -32603, 그 밖(`too_many_rules`·`no_site`·`unknown_rule`·`tab_bytes_exceeded`)은 -32602.
fn serializeBlockFailure(gpa: std.mem.Allocator, id: cp.Id, payload: []const u8) std.mem.Allocator.Error![]u8 {
    const parsed = std.json.parseFromSlice(struct { reason: []const u8, message: []const u8, index: ?u32 = null, resource: ?[]const u8 = null, retry_after_ms: ?u32 = null }, gpa, payload, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return cp.serializeError(gpa, id, .internal_error, "browser op failed", null),
    };
    defer parsed.deinit();
    const r = parsed.value.reason;
    // W9e②: 다른 trace 중(`trace_busy` — `retry_after_ms`)도 바꾸기 상한과 같은 -32603. (옛 `emulated_by_other_pane` 은 2026-11-17 A2 로 걷었다.)
    const code: cp.ErrorCode = if (eq(r, "needs_network_permission") or eq(r, "needs_browser_permission") or eq(r, "needs_grant")) .unauthorized else if (eq(r, "resource_busy") or eq(r, "trace_busy") or traceRuntimeFailure(r)) .internal_error else .invalid_params;
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = r });
    if (parsed.value.index) |i| try data.put(gpa, "index", .{ .integer = i });
    if (parsed.value.resource) |res| try data.put(gpa, "resource", .{ .string = res }); // W9d④: 앱 본문 상한(`browser-mock-bytes`)
    if (parsed.value.retry_after_ms) |ms| try data.put(gpa, "retry_after_ms", .{ .integer = ms }); // W9e②
    return cp.serializeError(gpa, id, code, parsed.value.message, .{ .object = data });
}

/// W9e②: 기록이 시작되지 못한 까닭 가운데 엔진·탭 쪽의 것(인자가 아니다 — 구현 적대 리뷰 2 회차: 전에는 -32602 로 나갔다).
fn traceRuntimeFailure(r: []const u8) bool {
    for ([_][]const u8{ "start_timeout", "cdp_error", "tab_closed", "not_found", "read_timeout", "too_large", "sidecar_restarted", "malformed_trace", "renderer_unresponsive", "left_agent_control", "aborted", "human_input", "frames_overflow", "engine_not_running", "not_ready" }) |x| if (eq(r, x)) return true;
    return false;
}

// ── W9e①: browser.emulate ──────────────────────────────────────────────────────────────────────────────────

const web_osr_emulate = @import("web_osr_emulate.zig");

/// `-32602` + `data.reason`(계획 §4 의 까닭 이름). 까닭 없는 형식 오류(params 가 객체가 아니다)는 균일 invalid_params.
fn emulateParamError(gpa: std.mem.Allocator, id: cp.Id, why: ?web_osr_emulate.Why) std.mem.Allocator.Error![]u8 {
    const w = why orelse return errorResponse(gpa, id, .invalid_params);
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = @tagName(w) });
    return cp.serializeError(gpa, id, .invalid_params, web_osr_emulate.whyMessage(w), .{ .object = data });
}

// ── W9e②: browser.trace ────────────────────────────────────────────────────────────────────────────────────

const web_osr_trace = @import("web_osr_trace.zig");

fn traceParamError(gpa: std.mem.Allocator, id: cp.Id, why: ?web_osr_trace.Why) std.mem.Allocator.Error![]u8 {
    const w = why orelse return errorResponse(gpa, id, .invalid_params);
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = @tagName(w) });
    return cp.serializeError(gpa, id, .invalid_params, web_osr_trace.whyMessage(w), .{ .object = data });
}

fn needsBrowserPermissionForTrace(gpa: std.mem.Allocator, id: cp.Id) std.mem.Allocator.Error![]u8 {
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = "needs_browser_permission" });
    return cp.serializeError(gpa, id, .unauthorized, "a trace records this page's scripts and timing — it needs this tab's control permission (it was taken back — call again)", .{ .object = data });
}

// ── W9d④: browser.networkMock ──────────────────────────────────────────────────────────────────────────────

pub const NetworkMockAction = enum { add, remove, clear, list, strict };

const ws_mock_rules = @import("web_sidecar/net_mock_rules.zig");

/// 인자의 거절 까닭 — `-32602` 의 `data.reason`(와 `data.index` — 몇 번째 종류·메서드, `data.header` — 어느 머리).
pub const MockParamWhy = struct {
    reason: []const u8 = "",
    index: ?usize = null,
    header: []const u8 = "",
    buf: [64]u8 = undefined,
    header_buf: [256]u8 = undefined,
};

pub const NetworkMockParams = struct {
    action: NetworkMockAction,
    /// `add`·`remove` 의 패턴 — 정규형(op.arg 가 들고 간다).
    pattern: []const u8 = "",
    types: u32 = 0,
    methods: u8 = 0,
    /// `add` 의 응답 — 검사를 지났다(본문은 디코드한 바이트 — 이 값이 쥔다).
    status: u16 = 200,
    content_type: []const u8 = ws_mock_rules.default_text_type,
    headers: std.ArrayList(ws_mock_rules.Header) = .empty,
    body: []u8 = &.{},
    rules: [ws_mock_rules.max_rules]u32 = undefined,
    rule_count: usize = 0,
    on: ?bool = null,

    pub fn deinit(self: *NetworkMockParams, gpa: std.mem.Allocator) void {
        self.headers.deinit(gpa);
        gpa.free(self.body);
        self.body = &.{};
    }
};

/// `browser.networkMock` params — 새 메서드라 키를 엄격히 본다(action 마다 받는 키도). 패턴은 정규형으로, 응답은 `net_mock_rules` 로 검사한다 —
/// 거절이면 `why` 에 까닭(op 이 아니라 `-32602` + `data.reason`). `norm_buf` 는 정규형 패턴을 담는다(op.arg 를 만들 때까지 살아 있어야 한다).
pub fn parseNetworkMockParams(gpa: std.mem.Allocator, params: ?std.json.Value, why: *MockParamWhy, norm_buf: *[ws_net_block.max_pattern_bytes]u8) (ParamError || std.mem.Allocator.Error)!NetworkMockParams {
    const obj = try paramsObject(params);
    const action_text = strFromObj(obj, "action") catch return error.InvalidParams;
    const action = std.meta.stringToEnum(NetworkMockAction, action_text) orelse return error.InvalidParams;
    var p: NetworkMockParams = .{ .action = action };
    errdefer p.deinit(gpa);
    switch (action) {
        .add => try onlyKeys(obj, &.{ "id", "action", "pattern", "types", "methods", "response" }),
        .remove => try onlyKeys(obj, &.{ "id", "action", "pattern", "rules" }),
        .clear, .list => try onlyKeys(obj, &.{ "id", "action" }),
        .strict => try onlyKeys(obj, &.{ "id", "action", "on" }),
    }
    if (obj.get("pattern")) |v| switch (v) {
        .string => |text| switch (ws_net_block.parse(text)) {
            .ok => |pp| {
                const n = pp.norm();
                @memcpy(norm_buf[0..n.len], n);
                p.pattern = norm_buf[0..n.len];
            },
            .err => |w| {
                why.reason = if (w == .not_ascii) "not_ascii" else std.fmt.bufPrint(&why.buf, "pattern_invalid:{s}", .{w.name()}) catch "pattern_invalid";
                return error.InvalidParams;
            },
        },
        else => return error.InvalidParams,
    };
    if (obj.get("types")) |v| switch (v) {
        .array => |a| {
            if (a.items.len == 0 or a.items.len > max_network_types) return error.InvalidParams;
            for (a.items, 0..) |item, i| {
                const name = switch (item) {
                    .string => |t| t,
                    else => return error.InvalidParams,
                };
                p.types |= ws_mock_rules.typeBits(name) orelse {
                    why.reason = "types_invalid";
                    why.index = i;
                    return error.InvalidParams;
                };
            }
        },
        else => return error.InvalidParams,
    };
    if (obj.get("methods")) |v| switch (v) {
        .array => |a| {
            if (a.items.len == 0 or a.items.len > ws_mock_rules.method_names.len) return error.InvalidParams;
            for (a.items, 0..) |item, i| {
                const name = switch (item) {
                    .string => |t| t,
                    else => return error.InvalidParams,
                };
                p.methods |= ws_mock_rules.methodBit(name) orelse {
                    why.reason = "methods_invalid";
                    why.index = i;
                    return error.InvalidParams;
                };
            }
        },
        else => return error.InvalidParams,
    };
    if (obj.get("rules")) |v| switch (v) {
        .array => |a| {
            if (a.items.len == 0 or a.items.len > ws_mock_rules.max_rules) return error.InvalidParams;
            for (a.items) |item| switch (item) {
                .integer => |n| {
                    if (n < 1 or n > std.math.maxInt(u32)) return error.InvalidParams;
                    p.rules[p.rule_count] = @intCast(n);
                    p.rule_count += 1;
                },
                else => return error.InvalidParams,
            };
        },
        else => return error.InvalidParams,
    };
    switch (action) {
        .add => {
            if (p.pattern.len == 0) return error.InvalidParams;
            try parseMockResponse(gpa, obj.get("response"), &p, why);
        },
        .remove => if (p.pattern.len == 0 and p.rule_count == 0) return error.InvalidParams,
        .strict => p.on = switch (obj.get("on") orelse {
            why.reason = "strict_needs_on";
            return error.InvalidParams;
        }) {
            .bool => |b| b,
            else => {
                why.reason = "strict_needs_on";
                return error.InvalidParams;
            },
        },
        .clear, .list => {},
    }
    return p;
}

/// `response:{status?, content_type?, headers?:{이름:값}, body? | body_base64?}` — 없으면 빈 200(글). 검사는 sidecar 와 같은 함수
/// (`net_mock_rules.checkResponse`).
fn parseMockResponse(gpa: std.mem.Allocator, value: ?std.json.Value, p: *NetworkMockParams, why: *MockParamWhy) (ParamError || std.mem.Allocator.Error)!void {
    const resp = switch (value orelse std.json.Value{ .object = .empty }) {
        .object => |o| o,
        else => return error.InvalidParams,
    };
    try onlyKeys(resp, &.{ "status", "content_type", "headers", "body", "body_base64" });
    if (resp.get("status")) |v| switch (v) {
        .integer => |n| {
            if (n < 0 or n > 999) {
                why.reason = "status_invalid";
                return error.InvalidParams;
            }
            p.status = @intCast(n);
        },
        else => return error.InvalidParams,
    };
    const text_body = try optStrFromObj(resp, "body");
    const b64_body = try optStrFromObj(resp, "body_base64");
    if (text_body != null and b64_body != null) {
        why.reason = "body_both";
        return error.InvalidParams;
    }
    if (text_body) |t| {
        if (t.len > ws_mock_rules.max_body_bytes) {
            why.reason = "body_too_large";
            return error.InvalidParams;
        }
        p.body = try gpa.dupe(u8, t);
    }
    if (b64_body) |t| {
        const n = ws_mock_rules.base64Len(t) orelse {
            why.reason = "base64_invalid";
            return error.InvalidParams;
        };
        if (n > ws_mock_rules.max_body_bytes) {
            why.reason = "body_too_large";
            return error.InvalidParams;
        }
        const out = try gpa.alloc(u8, n);
        if (!ws_mock_rules.base64Decode(out, t)) {
            gpa.free(out);
            why.reason = "base64_invalid";
            return error.InvalidParams;
        }
        p.body = out;
    }
    p.content_type = (try optStrFromObj(resp, "content_type")) orelse if (b64_body != null) ws_mock_rules.default_binary_type else ws_mock_rules.default_text_type;
    if (resp.get("headers")) |v| switch (v) {
        .object => |h| {
            var it = h.iterator();
            while (it.next()) |kv| {
                const val = switch (kv.value_ptr.*) {
                    .string => |s| s,
                    else => return error.InvalidParams,
                };
                try p.headers.append(gpa, .{ .name = kv.key_ptr.*, .value = val });
            }
        },
        else => return error.InvalidParams,
    };
    if (ws_mock_rules.checkResponse(.{ .status = p.status, .content_type = p.content_type, .headers = p.headers.items, .body_len = p.body.len }, p.types)) |f| {
        why.reason = f.why.name();
        if (f.header.len != 0) {
            const n = @min(f.header.len, why.header_buf.len);
            @memcpy(why.header_buf[0..n], f.header[0..n]);
            why.header = why.header_buf[0..n];
        }
        return error.InvalidParams;
    }
}

/// 모달 전에 action 만 엿본다 — 바꾸기를 더하는(모달로 물을 만한) 꼴인가(`add`·`strict on`). 형식이 틀리면 참(모달 뒤의 파싱이 답한다).
pub fn networkMockWantsGrant(params: ?std.json.Value) bool {
    const obj = paramsObject(params) catch return true;
    const action = std.meta.stringToEnum(NetworkMockAction, strFromObj(obj, "action") catch return true) orelse return true;
    return switch (action) {
        .add => true,
        .strict => switch (obj.get("on") orelse return true) {
            .bool => |b| b,
            else => true,
        },
        else => false,
    };
}

/// op.arg — 앱이 다시 푼다(`{action, pattern?, types?, methods?, response?:{status, content_type, headers:[[이름,값]…], body_base64}, rules?, on?}`).
pub fn serializeNetworkMockArg(gpa: std.mem.Allocator, p: *const NetworkMockParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        s.beginObject() catch |e| break :blk e;
        s.objectField("action") catch |e| break :blk e;
        s.write(@tagName(p.action)) catch |e| break :blk e;
        if (p.pattern.len > 0) {
            s.objectField("pattern") catch |e| break :blk e;
            s.write(p.pattern) catch |e| break :blk e;
        }
        if (p.types != 0) {
            s.objectField("types") catch |e| break :blk e;
            s.write(p.types) catch |e| break :blk e;
        }
        if (p.methods != 0) {
            s.objectField("methods") catch |e| break :blk e;
            s.write(p.methods) catch |e| break :blk e;
        }
        if (p.action == .add) {
            s.objectField("response") catch |e| break :blk e;
            s.beginObject() catch |e| break :blk e;
            s.objectField("status") catch |e| break :blk e;
            s.write(p.status) catch |e| break :blk e;
            s.objectField("content_type") catch |e| break :blk e;
            s.write(p.content_type) catch |e| break :blk e;
            s.objectField("headers") catch |e| break :blk e;
            s.beginArray() catch |e| break :blk e;
            for (p.headers.items) |h| s.write([2][]const u8{ h.name, h.value }) catch |e| break :blk e;
            s.endArray() catch |e| break :blk e;
            s.objectField("body_base64") catch |e| break :blk e;
            s.beginWriteRaw() catch |e| break :blk e;
            aw.writer.writeByte('"') catch |e| break :blk e;
            std.base64.standard.Encoder.encodeWriter(&aw.writer, p.body) catch |e| break :blk e;
            aw.writer.writeByte('"') catch |e| break :blk e;
            s.endWriteRaw();
            s.endObject() catch |e| break :blk e;
        }
        if (p.rule_count > 0) {
            s.objectField("rules") catch |e| break :blk e;
            s.write(p.rules[0..p.rule_count]) catch |e| break :blk e;
        }
        if (p.on) |v| {
            s.objectField("on") catch |e| break :blk e;
            s.write(v) catch |e| break :blk e;
        }
        s.endObject() catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// `-32602` 에 `data.reason`(와 `data.index`·`data.header`). 까닭이 없는 형식 오류는 균일 invalid_params.
fn mockParamError(gpa: std.mem.Allocator, id: cp.Id, why: *const MockParamWhy) std.mem.Allocator.Error![]u8 {
    if (why.reason.len == 0) return errorResponse(gpa, id, .invalid_params);
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = why.reason });
    if (why.index) |i| try data.put(gpa, "index", .{ .integer = @intCast(i) });
    if (why.header.len != 0) try data.put(gpa, "header", .{ .string = why.header });
    return cp.serializeError(gpa, id, .invalid_params, mockReasonMessage(why.reason), .{ .object = data });
}

fn mockReasonMessage(reason: []const u8) []const u8 {
    if (std.mem.startsWith(u8, reason, "pattern_invalid")) return "invalid pattern — use scheme://host[:port]/path with * wildcards (http, https or *), no #fragment or user@";
    if (eq(reason, "not_ascii")) return "patterns are ASCII only — write the host in punycode and the path percent-encoded";
    if (eq(reason, "types_invalid")) return "unknown resource type (service_worker, shared_worker and preload cannot be chosen — service workers and shared workers never see mocks: other tabs of the site share them)";
    if (eq(reason, "methods_invalid")) return "methods are GET, HEAD, POST, PUT, PATCH, DELETE or OPTIONS";
    if (eq(reason, "status_invalid")) return "status must be 200 to 599";
    if (eq(reason, "location_required")) return "a redirect status needs a Location header";
    if (eq(reason, "location_invalid")) return "Location must be an http(s) URL or a path starting with / (ASCII, no spaces, at most 2 KiB)";
    if (eq(reason, "body_not_allowed")) return "204, 205 and 304 responses have no body";
    if (eq(reason, "header_invalid")) return "invalid header — names are tokens, values printable ASCII; at most 32 headers and 8 KiB";
    if (eq(reason, "header_forbidden")) return "this header cannot be mocked (cookies, browser state headers, downloads and framing headers are refused; Content-Type goes in content_type)";
    if (eq(reason, "content_type_invalid")) return "content_type must look like type/subtype; params (ASCII, at most 256 bytes)";
    if (eq(reason, "content_type_downloads")) return "this content type would download when it answers a document — pick a type pages render, or set types without document, iframe and object";
    if (eq(reason, "body_both")) return "give body or body_base64, not both";
    if (eq(reason, "base64_invalid")) return "body_base64 is not standard padded base64";
    if (eq(reason, "body_too_large")) return "a mock body is at most 512 KiB";
    if (eq(reason, "strict_needs_on")) return "strict needs on:true or on:false";
    return cp.ErrorCode.invalid_params.defaultMessage();
}

pub fn parseDialogParams(params: ?std.json.Value) ParamError!void {
    const obj = try paramsObject(params);
    try onlyKeys(obj, &.{"id"});
}

pub fn parseHandleDialogParams(params: ?std.json.Value) ParamError!HandleDialogParams {
    const obj = try paramsObject(params);
    try onlyKeys(obj, &.{ "id", "accept", "text", "dialog" });
    const accept = switch (obj.get("accept") orelse return error.InvalidParams) {
        .bool => |b| b,
        else => return error.InvalidParams,
    };
    const text = try optStrFromObj(obj, "text");
    if (text) |t| if (t.len > handle_dialog_max_text_bytes) return error.InvalidParams;
    const dialog: ?u64 = if (obj.get("dialog")) |v| switch (v) {
        .integer => |i| if (i < 1) return error.InvalidParams else @intCast(i),
        .null => null,
        else => return error.InvalidParams,
    } else null;
    return .{ .accept = accept, .text = text, .dialog = dialog };
}

pub fn serializeHandleDialogArg(gpa: std.mem.Allocator, p: HandleDialogParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        s.beginObject() catch |e| break :blk e;
        s.objectField("accept") catch |e| break :blk e;
        s.write(p.accept) catch |e| break :blk e;
        if (p.text) |t| {
            s.objectField("text") catch |e| break :blk e;
            s.write(t) catch |e| break :blk e;
        }
        if (p.dialog) |d| {
            s.objectField("dialog") catch |e| break :blk e;
            s.write(d) catch |e| break :blk e;
        }
        s.endObject() catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// `browser.permission` 의 답(사용자 결정 2026-11-18) — 사람의 sheet 단추 셋과 같다.
pub const PermissionAnswer = enum { allow, block, dismiss };
/// `browser.permission` params. `request` 는 `browser.permissions` 가 준 번호(0 은 없다).
pub const PermissionParams = struct { answer: PermissionAnswer, request: ?u64 };

pub fn parsePermissionsParams(params: ?std.json.Value) ParamError!void {
    const obj = try paramsObject(params);
    try onlyKeys(obj, &.{"id"});
}

pub fn parsePermissionParams(params: ?std.json.Value) ParamError!PermissionParams {
    const obj = try paramsObject(params);
    try onlyKeys(obj, &.{ "id", "answer", "request" });
    const answer = switch (obj.get("answer") orelse return error.InvalidParams) {
        .string => |a| std.meta.stringToEnum(PermissionAnswer, a) orelse return error.InvalidParams,
        else => return error.InvalidParams,
    };
    const request: ?u64 = if (obj.get("request")) |v| switch (v) {
        .integer => |i| if (i < 1 or i > max_safe_integer) return error.InvalidParams else @intCast(i),
        .null => null,
        else => return error.InvalidParams,
    } else null;
    return .{ .answer = answer, .request = request };
}

/// JSON 수로 잃지 않고 오가는 가장 큰 정수(번호는 maru 가 1 부터 매긴다).
const max_safe_integer: i64 = 9_007_199_254_740_991;

pub fn serializePermissionArg(gpa: std.mem.Allocator, p: PermissionParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        s.beginObject() catch |e| break :blk e;
        s.objectField("answer") catch |e| break :blk e;
        s.write(@tagName(p.answer)) catch |e| break :blk e;
        if (p.request) |r| {
            s.objectField("request") catch |e| break :blk e;
            s.write(r) catch |e| break :blk e;
        }
        s.endObject() catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// W9c③: 한 번에 넣는 파일 수 상한(작성자 선택 — 확인 모달이 파일을 모두 보여야 하고, 다 보이지 않으면 허용을 막는다).
pub const max_upload_files = 10;
/// 경로 하나의 바이트 상한 — macOS 의 PATH_MAX(1024). 앱이 `realpath` 에 넘길 수 있는 길이다.
pub const max_upload_path_bytes = 1024;
/// 폴더 올리기(사용자 결정 2026-11-20 「iframe·폴더 둘 다」)의 보통 파일 수 상한 — 앱(`web_upload_stage.max_folder_files`)과 같다(앱이 컴파일 때 맞춘다).
/// 답의 `files` 는 폴더면 이만큼까지.
pub const max_upload_folder_files = 1000;
/// iframe 안의 칸(사용자 결정 2026-11-20): `frame` 의 단계 수 상한(바깥 → 안)과 selector 하나의 바이트 상한 — 엔진(`web_cdp_upload.max_frames`)과 같다.
pub const max_upload_frames = 4;
pub const max_upload_frame_selector_bytes = 1024;

/// `browser.upload` params(W9c③) — 대상(`selector`·`ref`·`locator` 가운데 하나)과 파일 경로들. 경로는 요청 arena 를 빌린다.
pub const UploadParams = struct {
    id: u64,
    /// 대상. `frame` 이 있으면 selector 이거나 없다(null — 그 frame 의 유일한 파일 칸).
    locator: ?Locator,
    /// iframe 안의 칸(사용자 결정 2026-11-20) — 바깥 → 안의 iframe CSS selector 들(요청 arena 를 빌린다).
    frames: [max_upload_frames][]const u8 = undefined,
    frame_count: usize = 0,
    files: [max_upload_files][]const u8 = undefined,
    count: usize = 0,
    /// 폴더 하나(`files` 대신 — 둘 중 하나만). 칸이 `webkitdirectory` 여야 하고, 앱이 사람의 폴더 고르기처럼 펼친다.
    folder: ?[]const u8 = null,

    pub fn paths(self: *const UploadParams) []const []const u8 {
        return self.files[0..self.count];
    }
};

/// 앱에 넘겨도 되는 경로인가 — 절대 경로(`/` 로 시작 — 상대 경로는 Chromium 이 다음 이동에서 렌더러를 죽였다, 계획 실측 k3), PATH_MAX 안,
/// 올바른 UTF-8, 제어 문자(C0·DEL·C1) 없음(앱 로그·오류 글에 줄바꿈 같은 글자로 다른 파일처럼 보이게 하지 못하게 — `file_dialog_path` 와 같은 규칙).
pub fn uploadPathOk(path: []const u8) bool {
    return uploadPathProblem(path) == null;
}

/// `uploadPathOk` 가 거절한 까닭 — -32602 의 글이 어느 파일·왜를 말하게(적대 리뷰 2 회차 nit-F: 맨 「Invalid params」 라 CLI 가 사용자에게
/// 알려 줄 수 없었다). 글자만 본 것이라 파일 시스템의 사실(있나·폴더인가)은 아니다 — 그것은 모달 전 한 글로 감춘다.
const UploadPathProblem = enum { not_absolute, too_long, bad_chars };

fn uploadPathProblem(path: []const u8) ?UploadPathProblem {
    if (path.len == 0 or path[0] != '/') return .not_absolute;
    if (path.len > max_upload_path_bytes) return .too_long;
    const view = std.unicode.Utf8View.init(path) catch return .bad_chars;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (c < 0x20 or (c >= 0x7f and c <= 0x9f)) return .bad_chars;
    return null;
}

/// 파일 목록이 틀린 까닭(-32602 의 글, 영어 — 몇 번째 파일·왜). 경로 자체는 싣지 않는다(제어 문자를 그대로 되돌리지 않게 — 부른 쪽이 안다).
pub const UploadParamsWhy = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const UploadParamsWhy) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }

    fn set(self: *UploadParamsWhy, comptime fmt: []const u8, args: anytype) ParamError {
        const written: []const u8 = std.fmt.bufPrint(&self.buf, fmt, args) catch self.buf[0..0];
        self.len = written.len;
        return error.InvalidParams;
    }
};

/// 글자만 보고 정규화한 경로(`//`·`.` 를 지우고 `..` 를 앞 이름과 지운다) — 같은 파일을 두 번 적은 것을 L2 에서 거른다(심볼릭 링크로 같은 파일이
/// 되는 것은 앱이 연 파일의 장치·inode 로 다시 본다). `out` 은 `max_upload_path_bytes` 이상.
fn lexicalPath(path: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (eq(part, ".")) continue;
        if (eq(part, "..")) {
            while (n > 0 and out[n - 1] != '/') n -= 1;
            if (n > 0) n -= 1;
            continue;
        }
        out[n] = '/';
        @memcpy(out[n + 1 .. n + 1 + part.len], part);
        n += 1 + part.len;
    }
    if (n == 0) {
        out[0] = '/';
        n = 1;
    }
    return out[0..n];
}

/// 새 메서드라 키를 엄격히 본다(`open`·`handleDialog` 와 같다). `files` 는 1..10 개의 절대 경로(`uploadPathOk`), 글자로 같은 경로가 둘이면
/// 거절한다. 대상은 click 과 같은 셋 가운데 하나. 파일 목록이 틀리면 `why` 에 몇 번째 파일·왜를 적는다(그 밖은 기본 글).
pub fn parseUploadParams(params: ?std.json.Value, why: *UploadParamsWhy) ParamError!UploadParams {
    const obj = try paramsObject(params);
    try onlyKeys(obj, &.{ "id", "selector", "ref", "locator", "files", "folder", "frame" });
    var r: UploadParams = .{ .id = try idFromObj(obj), .locator = null };
    if (obj.get("frame")) |fv| {
        // iframe 안의 칸 — 대상은 그 frame 문서의 CSS selector 이거나 없다(snapshot·접근성 질의는 frame 안을 싣지 않는다).
        const list = switch (fv) {
            .array => |a| a.items,
            else => return why.set("frame must be an array of 1 to {d} CSS selectors (outermost iframe first)", .{max_upload_frames}),
        };
        if (list.len == 0 or list.len > max_upload_frames) return why.set("frame must list 1 to {d} iframe selectors (got {d})", .{ max_upload_frames, list.len });
        for (list, 0..) |x, i| {
            const sel = switch (x) {
                .string => |t| t,
                else => return why.set("frame {d} is not a string", .{i + 1}),
            };
            if (sel.len == 0 or sel.len > max_upload_frame_selector_bytes) return why.set("frame {d} must be a CSS selector of 1 to {d} bytes", .{ i + 1, max_upload_frame_selector_bytes });
            r.frames[i] = sel;
        }
        r.frame_count = list.len;
        if (obj.get("ref") != null or obj.get("locator") != null) return why.set("inside a frame give the file input with selector, or no locator for the frame's only file input", .{});
        if (try optStrFromObj(obj, "selector")) |sel| {
            if (sel.len == 0) return error.InvalidParams;
            r.locator = .{ .selector = sel };
        }
    } else r.locator = try parseLocator(obj);
    // 폴더 — `files` 와 함께는 안 된다(파일과 폴더를 섞어 고르는 사람의 고르개는 없다).
    if (obj.get("folder")) |fv| {
        if (obj.get("files") != null) return why.set("give either files or folder, not both", .{});
        const folder = switch (fv) {
            .string => |x| x,
            else => return why.set("folder must be an absolute path", .{}),
        };
        if (uploadPathProblem(folder)) |problem| return switch (problem) {
            .not_absolute => why.set("the folder is not an absolute path (it must start with /)", .{}),
            .too_long => why.set("the folder path is longer than {d} bytes (a relative path is counted after it is joined to the current folder)", .{max_upload_path_bytes}),
            .bad_chars => why.set("the folder path is not valid UTF-8 or contains control characters (a relative path is checked after it is joined to the current folder)", .{}),
        };
        r.folder = folder;
        return r;
    }
    const list = switch (obj.get("files") orelse return why.set("files is missing — give 1 to {d} absolute paths", .{max_upload_files})) {
        .array => |a| a.items,
        else => return why.set("files must be an array of 1 to {d} absolute paths", .{max_upload_files}),
    };
    if (list.len == 0 or list.len > max_upload_files) return why.set("files must list 1 to {d} paths (got {d})", .{ max_upload_files, list.len });
    var norm: [max_upload_files][max_upload_path_bytes]u8 = undefined;
    var norms: [max_upload_files][]const u8 = undefined;
    for (list, 0..) |v, i| {
        const path = switch (v) {
            .string => |s| s,
            else => return why.set("file {d} is not a string", .{i + 1}),
        };
        // 상대 경로는 CLI 가 자기 현재 폴더에 붙여 보낸다 — 길이·글자가 틀린 것이 그 폴더 때문일 수 있다고 함께 말한다.
        if (uploadPathProblem(path)) |problem| return switch (problem) {
            .not_absolute => why.set("file {d} is not an absolute path (it must start with /)", .{i + 1}),
            .too_long => why.set("file {d} is longer than {d} bytes (a relative path is counted after it is joined to the current folder)", .{ i + 1, max_upload_path_bytes }),
            .bad_chars => why.set("file {d} is not valid UTF-8 or contains control characters (a relative path is checked after it is joined to the current folder)", .{i + 1}),
        };
        norms[i] = lexicalPath(path, &norm[i]);
        for (norms[0..i], 0..) |prev, j| if (eq(prev, norms[i])) return why.set("file {d} is the same path as file {d} (after removing . and ..) — list each file once", .{ i + 1, j + 1 });
        r.files[i] = path;
    }
    r.count = list.len;
    return r;
}

/// upload op.arg — `{선택자 필드, files:[…]}`(id 는 실행 계층이 op 의 surface_id 로 안다).
pub fn serializeUploadArg(gpa: std.mem.Allocator, p: UploadParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        s.beginObject() catch |e| break :blk e;
        if (p.locator) |l| writeLocatorFields(&s, l) catch |e| break :blk e;
        if (p.frame_count > 0) {
            s.objectField("frame") catch |e| break :blk e;
            s.beginArray() catch |e| break :blk e;
            for (p.frames[0..p.frame_count]) |f| s.write(f) catch |e| break :blk e;
            s.endArray() catch |e| break :blk e;
        }
        if (p.folder) |f| {
            s.objectField("folder") catch |e| break :blk e;
            s.write(f) catch |e| break :blk e;
        } else {
            s.objectField("files") catch |e| break :blk e;
            s.beginArray() catch |e| break :blk e;
            for (p.paths()) |f| s.write(f) catch |e| break :blk e;
            s.endArray() catch |e| break :blk e;
        }
        s.endObject() catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

pub fn parsePressParams(params: ?std.json.Value) ParamError!PressParams {
    const obj = try paramsObject(params);
    const key = try strFromObj(obj, "key");
    if (key.len == 0 or key.len > max_press_key_bytes) return error.InvalidParams;
    const has_locator = (try optStrFromObj(obj, "selector")) != null or (try optStrFromObj(obj, "ref")) != null or obj.get("locator") != null;
    return .{ .id = try idFromObj(obj), .key = key, .locator = if (has_locator) try parseLocator(obj) else null };
}

/// `browser.wait` params. condition은 tagged string이라 후속 URL/text 조건을 기존 필드 의미 변경 없이 확장할 수 있다.
/// selector 조건은 non-empty selector가 필수, load 조건은 selector를 금지한다. timeout은 1..25_000ms bounded.
pub fn parseWaitParams(params: ?std.json.Value) ParamError!WaitParams {
    const obj = try paramsObject(params);
    const condition_wire = try strFromObj(obj, "condition");
    const condition: WaitCondition = if (eq(condition_wire, "selector"))
        .selector
    else if (eq(condition_wire, "load"))
        .load
    else if (eq(condition_wire, "visible"))
        .visible
    else
        return error.InvalidParams;
    var selector = try optStrFromObj(obj, "selector");
    var locator: ?Locator = null;
    switch (condition) {
        .selector => if (selector == null or selector.?.len == 0) return error.InvalidParams,
        .load => if (selector != null) return error.InvalidParams,
        .visible => {
            // 새 조건이라 키를 엄격히 본다(옛 조건은 뒤 호환으로 모르는 키를 그대로 둔다 — `locator` 만 거절).
            var it = obj.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if (!(eq(k, "id") or eq(k, "condition") or eq(k, "selector") or eq(k, "locator") or eq(k, "timeout_ms"))) return error.InvalidParams;
            }
            const loc = try parseLocator(obj); // selector·locator 가운데 정확히 하나(ref 는 위에서 거절)
            switch (loc) {
                .selector => |sel| if (sel.len == 0) return error.InvalidParams,
                .ref => return error.InvalidParams,
                else => {
                    locator = loc;
                    selector = null;
                },
            }
        },
    }
    if (condition != .visible and obj.get("locator") != null) return error.InvalidParams; // 조용히 버리지 않는다(계획 공격 3 회차)
    const timeout_ms: u32 = if (obj.get("timeout_ms")) |v| switch (v) {
        .integer => |i| if (i < 1 or i > @as(i64, wait_max_timeout_ms)) return error.InvalidParams else @intCast(i),
        else => return error.InvalidParams,
    } else wait_default_timeout_ms;
    return .{ .id = try idFromObj(obj), .condition = condition, .selector = selector, .timeout_ms = timeout_ms, .locator = locator };
}

/// JSON 수(integer 또는 float) → f64. 비수치 → InvalidParams. rect/scale 파싱 공용.
fn numF64FromObj(obj: std.json.ObjectMap, name: []const u8) ParamError!f64 {
    return switch (obj.get(name) orelse return error.InvalidParams) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => error.InvalidParams,
    };
}

/// screenshot rect/scale 추출. rect 있으면 x/y/width/height 전부 필수(부분 rect=형식 오류). scale/width/height는 양수·유한.
/// 둘 다 부재(=`{id}`만)면 빈 옵션(전체 뷰·기기 배율). **rect 치수·scale 상한(렌더 자원 한계)은 Swift takeSnapshot가
/// 클램프**(L2는 형식[유한·양수]만 검증 — 픽셀 버퍼 자원 한계는 WKWebView가 렌더하는 지점 소유).
pub fn parseScreenshotOptParams(params: ?std.json.Value) ParamError!ScreenshotOptParams {
    const obj = try paramsObject(params);
    var out: ScreenshotOptParams = .{};
    if (obj.get("scale")) |v| {
        if (v != .null) {
            const s = try numF64FromObj(obj, "scale");
            if (!std.math.isFinite(s) or !(s > 0)) return error.InvalidParams;
            out.scale = s;
        }
    }
    if (obj.get("rect")) |v| {
        if (v != .null) {
            const ro = switch (v) {
                .object => |o| o,
                else => return error.InvalidParams,
            };
            const x = try numF64FromObj(ro, "x");
            const y = try numF64FromObj(ro, "y");
            const w = try numF64FromObj(ro, "width");
            const h = try numF64FromObj(ro, "height");
            if (!std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(w) or !std.math.isFinite(h)) return error.InvalidParams;
            if (!(w > 0) or !(h > 0)) return error.InvalidParams;
            out.rect = .{ .x = x, .y = y, .width = w, .height = h };
        }
    }
    return out;
}

/// 선택 비음수 u32 필드(snapshot max_depth). 부재/null→null, 음수/범위밖/비정수→InvalidParams.
fn optU32FromObj(obj: std.json.ObjectMap, name: []const u8) ParamError!?u32 {
    return switch (obj.get(name) orelse return null) {
        .integer => |i| if (i < 0 or i > std.math.maxInt(u32)) error.InvalidParams else @intCast(i),
        .null => null,
        else => error.InvalidParams,
    };
}

/// `browser.snapshot` params 파싱(§9.5.4). 전부 선택 — 부재면 기본(전 요소·무제한 깊이·루트=body).
pub fn parseSnapshotParams(params: ?std.json.Value) ParamError!SnapshotParams {
    const obj = try paramsObject(params);
    return .{
        .interactive_only = try optBoolFromObj(obj, "interactive_only", false),
        .max_depth = try optU32FromObj(obj, "max_depth"),
        .selector = try optStrFromObj(obj, "selector"),
    };
}

/// `browser.console` params 파싱(§9.5.9). clear만 선택(부재=false, 비파괴 읽기).
pub fn parseConsoleParams(params: ?std.json.Value) ParamError!ConsoleParams {
    const obj = try paramsObject(params);
    return .{ .clear = try optBoolFromObj(obj, "clear", false) };
}

/// act op.arg — Swift가 eval로 쓸 compact JSON. locator에 따라 `{selector}` 또는 `{ref}`(type은 +`text`). ref는
/// 불투명 토큰 그대로 실어 넘기고 `[data-maru-ref]` 해소는 Swift actScript가 한다(§9.5.4 — 엔진별 바인딩이 L4 소관).
pub fn serializeActArg(gpa: std.mem.Allocator, locator: Locator, text: ?[]const u8) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeActArg(&s, locator, text) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// press op.arg — `{key, selector?|ref?}`.
pub fn serializePressArg(gpa: std.mem.Allocator, p: PressParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writePressArg(&s, p) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writePressArg(s: *std.json.Stringify, p: PressParams) !void {
    try s.beginObject();
    try s.objectField("key");
    try s.write(p.key);
    if (p.locator) |l| try writeLocatorFields(s, l);
    try s.endObject();
}

fn writeLocatorFields(s: *std.json.Stringify, locator: Locator) !void {
    switch (locator) {
        .selector => |sel| {
            try s.objectField("selector");
            try s.write(sel);
        },
        .ref => |ref| {
            try s.objectField("ref");
            try s.write(ref);
        },
        .role => |r| {
            try s.objectField("locator");
            try s.beginObject();
            try s.objectField("role");
            try s.write(r.role);
            if (r.name) |n| {
                try s.objectField("name");
                try s.write(n);
            }
            if (r.level) |l| {
                try s.objectField("level");
                try s.write(l);
            }
            if (r.exact) {
                try s.objectField("exact");
                try s.write(true);
            }
            if (r.nth) |n| {
                try s.objectField("nth");
                try s.write(n);
            }
            try s.endObject();
        },
        .text, .label => |t| {
            try s.objectField("locator");
            try s.beginObject();
            try s.objectField(if (locator == .text) "text" else "label");
            try s.write(t.value);
            if (t.exact) {
                try s.objectField("exact");
                try s.write(true);
            }
            if (t.nth) |n| {
                try s.objectField("nth");
                try s.write(n);
            }
            try s.endObject();
        },
    }
}

fn writeActArg(s: *std.json.Stringify, locator: Locator, text: ?[]const u8) !void {
    try s.beginObject();
    try writeLocatorFields(s, locator);
    if (text) |t| {
        try s.objectField("text");
        try s.write(t);
    }
    try s.endObject();
}

/// wait op.arg — Swift wait coordinator가 소비할 compact JSON. id는 L4 routing 필드라 제외한다.
pub fn serializeWaitArg(gpa: std.mem.Allocator, p: WaitParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    s.beginObject() catch return error.OutOfMemory;
    s.objectField("condition") catch return error.OutOfMemory;
    // visible + selector 는 엔진에 selector 조건으로(같은 뜻 — Swift·Chromium 의 selector 확인), 로케이터만 visible 로(W9b②-3).
    s.write(if (p.condition == .visible and p.locator == null) WaitCondition.selector.wire() else p.condition.wire()) catch return error.OutOfMemory;
    if (p.selector) |selector| {
        s.objectField("selector") catch return error.OutOfMemory;
        s.write(selector) catch return error.OutOfMemory;
    }
    if (p.locator) |loc| writeLocatorFields(&s, loc) catch return error.OutOfMemory;
    s.objectField("timeout_ms") catch return error.OutOfMemory;
    s.write(p.timeout_ms) catch return error.OutOfMemory;
    s.endObject() catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// screenshot op.arg — Swift가 WKSnapshotConfiguration로 쓸 `{rect?, scale?}` compact JSON. 둘 다 부재면 `{}`(전체 뷰·기기 배율).
/// rect={x,y,width,height}(CSS 포인트, config.rect)·scale(config.snapshotWidth 배율). caller free(op.arg 소유).
pub fn serializeScreenshotArg(gpa: std.mem.Allocator, p: ScreenshotOptParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeScreenshotArg(&s, p) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeScreenshotArg(s: *std.json.Stringify, p: ScreenshotOptParams) !void {
    try s.beginObject();
    if (p.rect) |r| {
        try s.objectField("rect");
        try s.beginObject();
        try s.objectField("x");
        try s.write(r.x);
        try s.objectField("y");
        try s.write(r.y);
        try s.objectField("width");
        try s.write(r.width);
        try s.objectField("height");
        try s.write(r.height);
        try s.endObject();
    }
    if (p.scale) |sc| {
        try s.objectField("scale");
        try s.write(sc);
    }
    try s.endObject();
}

/// snapshot op.arg — Swift가 accname DOM walk JS에 넘길 `{interactive_only, max_depth?, selector?}` compact JSON(§9.5.4).
/// selector/max_depth 부재면 생략(Swift 기본=body 루트·무제한 깊이). caller free.
pub fn serializeSnapshotArg(gpa: std.mem.Allocator, p: SnapshotParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeSnapshotArg(&s, p) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeSnapshotArg(s: *std.json.Stringify, p: SnapshotParams) !void {
    try s.beginObject();
    try s.objectField("interactive_only");
    try s.write(p.interactive_only);
    if (p.max_depth) |d| {
        try s.objectField("max_depth");
        try s.write(d);
    }
    if (p.selector) |sel| {
        try s.objectField("selector");
        try s.write(sel);
    }
    try s.endObject();
}

/// console op.arg — Swift가 pull 시 소비할 `{clear}` compact JSON(§9.5.9). clear=true면 반환 후 서버 버퍼 비움. caller free.
pub fn serializeConsoleArg(gpa: std.mem.Allocator, p: ConsoleParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeConsoleArg(&s, p)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeConsoleArg(s: *std.json.Stringify, p: ConsoleParams) !void {
    try s.beginObject();
    try s.objectField("clear");
    try s.write(p.clear);
    try s.endObject();
}

/// localStorage op.arg — Swift가 파싱할 `{key}` 또는 `{key, value}` compact JSON(get/remove=key만, set=key+value).
pub fn serializeKeyArg(gpa: std.mem.Allocator, key: []const u8, value: ?[]const u8) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeKeyArg(&s, key, value) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeKeyArg(s: *std.json.Stringify, key: []const u8, value: ?[]const u8) !void {
    try s.beginObject();
    try s.objectField("key");
    try s.write(key);
    if (value) |v| {
        try s.objectField("value");
        try s.write(v);
    }
    try s.endObject();
}

/// setCookie op.arg — Swift가 `JSONSerialization`으로 파싱할 쿠키 필드 compact JSON(§9.4 D4). domain/path 부재면 생략
/// (Swift가 대상 문서 host·`/` 기본 적용). caller free(op.arg 소유). 파싱 슬라이스를 읽어 owned JSON을 만든다(arena 분리).
pub fn serializeSetCookieArg(gpa: std.mem.Allocator, p: SetCookieParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeSetCookieArg(&s, p) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeSetCookieArg(s: *std.json.Stringify, p: SetCookieParams) !void {
    try s.beginObject();
    try s.objectField("name");
    try s.write(p.name);
    try s.objectField("value");
    try s.write(p.value);
    if (p.domain) |d| {
        try s.objectField("domain");
        try s.write(d);
    }
    if (p.path) |pa| {
        try s.objectField("path");
        try s.write(pa);
    }
    try s.objectField("secure");
    try s.write(p.secure);
    try s.endObject();
}

/// deleteCookie op.arg — `{name, domain?, path?}` compact JSON(§9.4 D4). caller free.
pub fn serializeDeleteCookieArg(gpa: std.mem.Allocator, p: DeleteCookieParams) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeDeleteCookieArg(&s, p) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeDeleteCookieArg(s: *std.json.Stringify, p: DeleteCookieParams) !void {
    try s.beginObject();
    try s.objectField("name");
    try s.write(p.name);
    if (p.domain) |d| {
        try s.objectField("domain");
        try s.write(d);
    }
    if (p.path) |pa| {
        try s.objectField("path");
        try s.write(pa);
    }
    try s.endObject();
}

/// `browser.subscribe {id, events?}`의 **필터**(id는 readIdParam로 별도). `events` 부재/null → 전체(`EventFilter.all`).
/// 배열이면 각 원소가 이벤트 이름 문자열이어야 하고(`EventKind.fromWire`), 마스크로 **누적**한다(idempotent라 중복 이름을
/// 자연히 dedup — 고정 버퍼/길이 제한 없이 임의 길이 허용, 20차 [1]). 미지 이름·비-문자열·비-배열 → InvalidParams. **빈 배열
/// `events:[]` → InvalidParams**(구독할 이벤트 0 = 무의미. 성공시키면 client가 아무 이벤트도 못 받고 영영 대기하는 silent 트랩
/// — 20차 [0]; 전체 구독은 events를 생략하거나 null). 형식 오류는 surface oracle 아님. §9.5.2 vocabulary는 control_events가 단일 출처.
pub fn parseSubscribeFilter(params: ?std.json.Value) ParamError!cev.EventFilter {
    const obj = try paramsObject(params);
    const ev = obj.get("events") orelse return cev.EventFilter.all; // 부재 = 전체
    const arr = switch (ev) {
        .null => return cev.EventFilter.all, // 명시 null도 전체
        .array => |a| a,
        else => return error.InvalidParams,
    };
    var filter = cev.EventFilter.none;
    for (arr.items) |item| {
        const name = switch (item) {
            .string => |s| s,
            else => return error.InvalidParams,
        };
        filter = filter.with(cev.EventKind.fromWire(name) orelse return error.InvalidParams);
    }
    if (filter.mask == 0) return error.InvalidParams; // 빈 배열 = 구독 이벤트 0 → silent 무한대기 트랩 방지(20차 [0])
    return filter;
}

// ── result 직렬화(§9.1 ① — 5e-2 L4 completion이 값 채울 때 쓸 헬퍼, 여기선 단위 test) ─────────────────────────
// serializeError처럼 gpa로 **완결 JSON-RPC 응답 한 줄**(`{jsonrpc, id, result:{...}}`)을 빌드한다. 5e-2에서 L4가
// Swift BrowserControl 결과(url/script-result/ok)를 이 헬퍼로 실어 completeInFlight 응답한다(dispatchBrowser는 op만
// 산출해 아직 호출하지 않지만 스키마를 확정·test). caller free.
// 모든 직렬화는 minified 한 줄(1a·1c와 동일 — ndjson frame 경계 안전). 종단 `\n`은 프레이밍(1b/L4)이 붙인다.

/// `browser.navigate` 성공 result: `{"jsonrpc":"2.0","id":<id>,"result":{"ok":true}}`.
pub fn serializeNavigateResult(gpa: std.mem.Allocator, id: cp.Id) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeNavigateResult(&s, id)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeNavigateResult(s: *std.json.Stringify, id: cp.Id) !void {
    try writeNavigateLoadedResult(s, id, null, null, null, 0);
}

/// `browser.navigate` 성공 — Chromium 탭은 첫 불러오기를 기다려 `loaded` 를 싣는다(W9a — 엔진이 결과 `"true"`/`"false"` 로 준다).
/// WebKit 은 불러오기 시작에 답하고 빈 결과를 준다 — `{ok:true}` 그대로.
pub fn serializeNavigateLoadedResult(gpa: std.mem.Allocator, id: cp.Id, result: []const u8) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    var loaded: ?bool = if (std.mem.eql(u8, result, "true")) true else if (std.mem.eql(u8, result, "false")) false else null;
    // W9d③: 막기 규칙이 그 이동을 막았다 — 엔진이 `{"loaded":false,"blocked":true,"block_rule":N}` 를 준다(그 칸만 싣는다).
    // W9d④: 주 프레임 문서가 가짜였다 — `{"loaded":…,"mocked":true,"mock_rule":N}`.
    var block_rule: ?u32 = null;
    var mock_rule: ?u32 = null;
    var net_error: i32 = 0;
    if (result.len > 0 and result[0] == '{') {
        // 2026-11-20 「붙이기」: `net_error` — 그 이동이 오류 페이지로 끝났다(엔진이 불러오지 않은 끝에만 싣는다). 모르는 칸은 거절하는 풀기라 이 칸이
        // 빠지면 `loaded` 까지 잃는다(계획 공격 3 — 시험이 정확한 글로 지킨다).
        const parsed = std.json.parseFromSlice(struct { loaded: bool = false, blocked: bool = false, block_rule: u32 = 0, mocked: bool = false, mock_rule: u32 = 0, net_error: i32 = 0 }, gpa, result, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (parsed) |p| {
            defer p.deinit();
            loaded = p.value.loaded;
            if (p.value.blocked and p.value.block_rule != 0) block_rule = p.value.block_rule;
            if (p.value.mocked and p.value.mock_rule != 0) mock_rule = p.value.mock_rule;
            if (!p.value.loaded and p.value.net_error < 0) net_error = p.value.net_error; // 불러온 끝에는 싣지 않는다
        }
    }
    (writeNavigateLoadedResult(&s, id, loaded, block_rule, mock_rule, net_error)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeNavigateLoadedResult(s: *std.json.Stringify, id: cp.Id, loaded: ?bool, block_rule: ?u32, mock_rule: ?u32, net_error: i32) !void {
    try beginResult(s, id);
    try s.objectField("ok");
    try s.write(true);
    if (loaded) |l| {
        try s.objectField("loaded");
        try s.write(l);
    }
    if (block_rule) |r| {
        try s.objectField("blocked");
        try s.write(true);
        try s.objectField("block_rule");
        try s.write(r);
    }
    if (mock_rule) |r| {
        try s.objectField("mocked");
        try s.write(true);
        try s.objectField("mock_rule");
        try s.write(r);
    }
    // 2026-11-20 「붙이기」: list·getUrl 과 같은 칸(막힘이면 `blocked_rule` 은 `block_rule` 과 같은 값).
    if (net_error < 0) try writeErrorPageFields(s, net_error, block_rule orelse 0);
    try endResult(s);
}

/// 오류 페이지 표시의 칸(2026-11-20 「더하기」 — `browser.list`·`getUrl` 같은 꼴): `error_page:true`, `net_error`(Chromium 번호), 표에 있으면
/// `net_error_name`, 막기 규칙이 세웠으면 `blocked_rule`.
fn writeErrorPageFields(s: *std.json.Stringify, net_error: i32, blocked_rule: u32) !void {
    try s.objectField("error_page");
    try s.write(true);
    try s.objectField("net_error");
    try s.write(net_error);
    if (ws_net_error.name(net_error)) |n| {
        try s.objectField("net_error_name");
        try s.write(n);
    }
    if (blocked_rule != 0) {
        try s.objectField("blocked_rule");
        try s.write(blocked_rule);
    }
}

/// app 이 getUrl 의 결과로 주는 오류 페이지 꼴(`getUrlErrorPageResult`) — 주소는 늘 스킴으로 시작해 `{` 로 시작하는 결과는 이것뿐이다.
const GetUrlErrorPage = struct { url: []const u8, net_error: i32, blocked_rule: u32 = 0 };

/// app 쪽: 오류 페이지를 보이는 탭의 getUrl 결과 글 — `serializeGetUrlResult` 가 풀어 칸을 싣는다. caller free.
pub fn getUrlErrorPageResult(gpa: std.mem.Allocator, url: []const u8, net_error: i32, blocked_rule: u32) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, GetUrlErrorPage{ .url = url, .net_error = net_error, .blocked_rule = blocked_rule }, .{});
}

/// `browser.getUrl` 성공 result: `{"jsonrpc":"2.0","id":<id>,"result":{"url":<url>}}`. 2026-11-20 「더하기」: app 이 오류 페이지 꼴
/// (`getUrlErrorPageResult` — `{` 로 시작)을 주면 `error_page`·`net_error`·`net_error_name`·`blocked_rule` 도 싣는다. 그 꼴을 풀지 못하면
/// internal_error — JSON 덩이를 주소로 내지 않는다(계획 공격 6).
pub fn serializeGetUrlResult(gpa: std.mem.Allocator, id: cp.Id, url: []const u8) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    if (url.len > 0 and url[0] == '{') {
        const parsed = std.json.parseFromSlice(GetUrlErrorPage, gpa, url, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cp.serializeError(gpa, id, .internal_error, "browser getUrl result was malformed", null),
        };
        defer parsed.deinit();
        if (parsed.value.net_error >= 0) return cp.serializeError(gpa, id, .internal_error, "browser getUrl result was malformed", null);
        (writeGetUrlResult(&s, id, parsed.value.url, parsed.value.net_error, parsed.value.blocked_rule)) catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }
    (writeGetUrlResult(&s, id, url, 0, 0)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeGetUrlResult(s: *std.json.Stringify, id: cp.Id, url: []const u8, net_error: i32, blocked_rule: u32) !void {
    try beginResult(s, id);
    try s.objectField("url");
    try s.write(url);
    if (net_error != 0) try writeErrorPageFields(s, net_error, blocked_rule);
    try endResult(s);
}

/// `browser.getLocalStorage` 성공 result: `{"jsonrpc":"2.0","id":<id>,"result":{"value":<value>}}`. `value`는 eval
/// `localStorage.getItem`의 반환값(문자열; JS null=키 부재=빈 문자열, Swift scriptResultString). caller free.
pub fn serializeValueResult(gpa: std.mem.Allocator, id: cp.Id, value: []const u8) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeValueResult(&s, id, value)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeValueResult(s: *std.json.Stringify, id: cp.Id, value: []const u8) !void {
    try beginResult(s, id);
    try s.objectField("value");
    try s.write(value);
    try endResult(s);
}

/// `browser.executeScript` 성공 result: `{"jsonrpc":"2.0","id":<id>,"result":{"result":<value>}}`. `value`는 스크립트
/// 반환값(불투명 JSON — 5d가 `evaluateJavaScript` 결과를 채운다). 5a는 스키마만.
pub fn serializeExecuteScriptResult(gpa: std.mem.Allocator, id: cp.Id, value: std.json.Value) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeExecuteScriptResult(&s, id, value)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

const ExecuteScriptResultError = error{ InvalidJson, ResultTooLarge };

fn serializeExecuteScriptResponse(gpa: std.mem.Allocator, id: cp.Id, raw: []const u8) std.mem.Allocator.Error![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, raw, .{}) catch {
        return cp.serializeError(gpa, id, .internal_error, "invalid executeScript result", null);
    };
    defer parsed.deinit();
    const wire = try serializeExecuteScriptResult(gpa, id, parsed.value);
    if (wire.len > cp.default_max_frame) {
        gpa.free(wire);
        return cp.serializeError(gpa, id, .payload_too_large, "executeScript result exceeds inline frame", null);
    }
    return wire;
}

fn parseExecuteScriptRequestForCompletion(gpa: std.mem.Allocator, request_bytes: []const u8) !cp.ParsedMessage {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidRequestState,
    };
    const req = switch (pm.message) {
        .request => |r| r,
        else => {
            pm.deinit();
            return error.InvalidRequestState;
        },
    };
    const method = parseBrowserMethod(cp.parseMethod(req.method).rest) orelse {
        pm.deinit();
        return error.InvalidRequestState;
    };
    if (method != .execute_script) {
        pm.deinit();
        return error.InvalidRequestState;
    }
    if (req.id == .string and req.id.string.len > execute_script_request_id_max_bytes) {
        pm.deinit();
        return error.InvalidRequestState;
    }
    _ = parseExecuteScriptParams(req.params) catch {
        pm.deinit();
        return error.InvalidRequestState;
    };
    return pm;
}

/// Swift registry가 알려 준 실제 JSON byte 길이만으로 request limit 오류를 만든다. 결과 bytes를 Zig로 복사하지 않는다.
pub fn serializeExecuteScriptObservedTooLarge(gpa: std.mem.Allocator, request_bytes: []const u8, observed_bytes: usize) std.mem.Allocator.Error![]u8 {
    var pm = parseExecuteScriptRequestForCompletion(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return cp.serializeError(gpa, .null, .internal_error, "invalid executeScript request state", null),
    };
    defer pm.deinit();
    const req = pm.message.request;
    const params = parseExecuteScriptParams(req.params) catch unreachable;
    return serializeResultTooLarge(gpa, req.id, params.max_result_bytes, observed_bytes);
}

/// §9.5.10: method-generic result-too-large. executeScript는 자기 max_result_bytes를 쓰는 위 함수를 유지하고, snapshot/console은
/// 결과가 예약 상한(=`browserMethodReservedBytes`)을 넘을 때 이걸 쓴다(limit=상한). error envelope는 필드 없어 method-중립. request id만 파싱.
pub fn serializeBrowserResultTooLarge(gpa: std.mem.Allocator, request_bytes: []const u8, limit_bytes: usize, observed_bytes: usize) std.mem.Allocator.Error![]u8 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return cp.serializeError(gpa, .null, .internal_error, "invalid browser request state", null),
    };
    defer pm.deinit();
    const req_id: cp.Id = switch (pm.message) {
        .request => |r| r.id,
        else => return cp.serializeError(gpa, .null, .internal_error, "invalid browser request state", null),
    };
    return serializeResultTooLarge(gpa, req_id, limit_bytes, observed_bytes);
}

/// 현재 live transport가 inline frame만 지원할 때 registry의 큰 결과를 복사하지 않고 물리-frame 오류로 끝낸다.
pub fn serializeExecuteScriptInlineTooLarge(gpa: std.mem.Allocator, request_bytes: []const u8) std.mem.Allocator.Error![]u8 {
    var pm = parseExecuteScriptRequestForCompletion(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return cp.serializeError(gpa, .null, .internal_error, "invalid executeScript request state", null),
    };
    defer pm.deinit();
    return cp.serializeError(gpa, pm.message.request.id, .payload_too_large, "executeScript result exceeds inline frame", null);
}

/// page wrapper/Swift가 이미 bounded한 executeScript 진단을 stable `script-error`로 옮긴다. 입력은 신뢰하지 않고
/// 24 KiB·필수 kind를 재검증하며, 최종 JSON-RPC frame이 32 KiB를 넘으면 작은 고정 fallback으로 교체한다.
pub fn serializeExecuteScriptScriptError(gpa: std.mem.Allocator, request_bytes: []const u8, error_json: []const u8) std.mem.Allocator.Error![]u8 {
    var pm = parseExecuteScriptRequestForCompletion(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return cp.serializeError(gpa, .null, .internal_error, "invalid executeScript request state", null),
    };
    defer pm.deinit();
    const id = pm.message.request.id;

    if (error_json.len <= execute_script_error_payload_max_bytes) {
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, error_json, .{}) catch null;
        if (parsed) |*payload| {
            defer payload.deinit();
            if (payload.value == .object) {
                const object = payload.value.object;
                const kind = object.get("kind") orelse .null;
                const name = object.get("name") orelse .null;
                const message = object.get("message") orelse .null;
                const stack = object.get("stack") orelse .null;
                const truncated = object.get("diagnostics_truncated") orelse .null;
                if (object.count() == 5 and kind == .string and name == .string and message == .string and stack == .string and truncated == .bool and
                    (std.mem.eql(u8, kind.string, "execution") or std.mem.eql(u8, kind.string, "serialization") or std.mem.eql(u8, kind.string, "navigation")) and
                    escapedJsonStringBytes(name.string) <= 258 and escapedJsonStringBytes(message.string) <= 16 * 1024 + 2)
                {
                    const wire = try cp.serializeError(gpa, id, .script_error, cp.ErrorCode.script_error.defaultMessage(), payload.value);
                    if (wire.len <= execute_script_error_frame_max_bytes) return wire;
                    gpa.free(wire);
                }
            }
        }
    }

    var fallback: std.json.ObjectMap = .empty;
    defer fallback.deinit(gpa);
    try fallback.put(gpa, "kind", .{ .string = "execution" });
    try fallback.put(gpa, "name", .{ .string = "Error" });
    try fallback.put(gpa, "message", .{ .string = "executeScript failed" });
    try fallback.put(gpa, "stack", .{ .string = "" });
    try fallback.put(gpa, "diagnostics_truncated", .{ .bool = true });
    return cp.serializeError(gpa, id, .script_error, cp.ErrorCode.script_error.defaultMessage(), .{ .object = fallback });
}

fn escapedJsonStringBytes(value: []const u8) usize {
    var total: usize = 2; // surrounding quotes
    // \b \t \n \f \r 는 2 바이트(WebKit `escapedDiagnostic`·Zig 쓰개와 같다 — 6 으로 세면 상한까지 자른 여러 줄 메시지가 폴백으로 바뀌었다, W9a 적대 리뷰 2 회차).
    for (value) |byte| total += switch (byte) {
        '"', '\\', 0x08, 0x09, 0x0a, 0x0c, 0x0d => 2,
        else => if (byte < 0x20) 6 else 1,
    };
    return total;
}

fn writeExecuteScriptResult(s: *std.json.Stringify, id: cp.Id, value: std.json.Value) !void {
    try beginResult(s, id);
    try s.objectField("transfer");
    try s.write("inline");
    try s.objectField("result");
    try s.write(value);
    try endResult(s);
}

/// `browser.getCookies` 성공 result: `{"jsonrpc":"2.0","id":<id>,"result":{"cookies":[...]}}`(5f-4c). `cookies_json`은
/// Swift `BrowserControl.getCookies`가 직렬화한 **JSON 배열**(각 원소 `{name,value,domain,path,secure,httpOnly,
/// expires?,sameSite?}` — `WKHTTPCookie` 프로퍼티 매핑, Swift가 단일 출처). L2는 이걸 **파싱해 구조화 embed**한다
/// (executeScript의 문자열 wrap과 달리 진짜 JSON 배열로 실어 에이전트가 이중 파싱 불요). 파싱 실패(비-배열·malformed)면
/// `InvalidCookiesJson` — L4가 `internal_error`로 접는다(Swift 직렬화 버그 방어, wire로 균일 에러). caller free.
pub fn serializeGetCookiesResult(gpa: std.mem.Allocator, id: cp.Id, cookies_json: []const u8) (std.mem.Allocator.Error || error{InvalidCookiesJson})![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, cookies_json, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCookiesJson, // malformed JSON = Swift 직렬화 버그(방어)
    };
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidCookiesJson; // 반드시 배열(빈 배열 [] 정상)
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeGetCookiesResult(&s, id, parsed.value)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeGetCookiesResult(s: *std.json.Stringify, id: cp.Id, cookies: std.json.Value) !void {
    try beginResult(s, id);
    try s.objectField("cookies");
    try s.write(cookies);
    try endResult(s);
}

/// snapshot 트리 노드 깊이 상한 — Chromium 의 `web_cdp_snapshot.max_emit_depth` 와 같다(W9f 적대 리뷰 5 회차).
pub const max_snapshot_node_depth: usize = 100;

/// Swift `BrowserControl.snapshot`가 직렬화한 **JSON**(`{tree:[...]}` 또는 selector 미발견/루트 없음 시 `null`)을 파싱해
/// `{result:{snapshot:<value>}}`로 구조화 embed(§9.5.4 — getCookies와 동형, 에이전트 이중 파싱 불요). 파싱 실패(malformed)=
/// `InvalidSnapshotJson`(L4가 internal_error로 접음 — Swift 직렬화 버그 방어). caller free.
pub fn serializeSnapshotResult(gpa: std.mem.Allocator, id: cp.Id, snapshot_json: []const u8) (std.mem.Allocator.Error || error{InvalidSnapshotJson})![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, snapshot_json, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSnapshotJson,
    };
    defer parsed.deinit();
    // 깊은 트리를 그대로 다시 쓰면 `std.json.Stringify` 의 중첩 스택(256)을 넘어 앱이 죽었다(W9f 적대 리뷰 5 회차 — WebKit 의 snapshot 은
    // 깊이 상한이 없다). Chromium 과 같은 깊이에서 자식을 끊는다.
    if (parsed.value == .object) if (parsed.value.object.getPtr("tree")) |tree| pruneSnapshotDepth(tree, 0);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeSnapshotResult(&s, id, parsed.value)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// `nodes`(snapshot 노드 배열)에서 깊이 `max_snapshot_node_depth` 를 넘는 자식을 뗀다 — 재귀는 그 깊이로 묶인다.
fn pruneSnapshotDepth(nodes: *std.json.Value, depth: usize) void {
    if (nodes.* != .array) return;
    for (nodes.array.items) |*node| {
        if (node.* != .object) continue;
        if (depth + 1 >= max_snapshot_node_depth) {
            _ = node.object.orderedRemove("children");
        } else if (node.object.getPtr("children")) |kids| pruneSnapshotDepth(kids, depth + 1);
    }
}

fn writeSnapshotResult(s: *std.json.Stringify, id: cp.Id, snap: std.json.Value) !void {
    try beginResult(s, id);
    try s.objectField("snapshot");
    try s.write(snap);
    try endResult(s);
}

/// Swift `BrowserControl.console`가 직렬화한 **JSON**(`[{level,text},...]` 배열)을 파싱해 `{result:{console:<value>}}`로
/// 구조화 embed(§9.5.9 — snapshot과 동형, 에이전트 이중 파싱 불요). 파싱 실패(malformed)=`InvalidConsoleJson`(L4가
/// internal_error로 접음 — Swift 직렬화 버그 방어). caller free.
pub fn serializeConsoleResult(gpa: std.mem.Allocator, id: cp.Id, console_json: []const u8) (std.mem.Allocator.Error || error{InvalidConsoleJson})![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, console_json, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidConsoleJson,
    };
    defer parsed.deinit();
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeConsoleResult(&s, id, parsed.value)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeConsoleResult(s: *std.json.Stringify, id: cp.Id, console: std.json.Value) !void {
    try beginResult(s, id);
    try s.objectField("console");
    try s.write(console);
    try endResult(s);
}

/// `browser.subscribe` 성공 result: `{"jsonrpc":"2.0","id":<id>,"result":{"subscriber_id":<N>}}`(5f-0b-3b). client가
/// 이 subscriber_id로 향후 unsubscribe한다(§9.5.2).
pub fn serializeSubscribeResult(gpa: std.mem.Allocator, id: cp.Id, subscriber_id: u64) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeSubscribeResult(&s, id, subscriber_id)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeSubscribeResult(s: *std.json.Stringify, id: cp.Id, subscriber_id: u64) !void {
    try beginResult(s, id);
    try s.objectField("subscriber_id");
    try s.write(subscriber_id);
    try endResult(s);
}

/// **5f-0b-3b: L4가 동기 구독 등록 후 응답 직렬화.** subscribe는 async op이 아니므로(op 응답 경로 무관) L4가 원
/// `request_bytes`(pending 소유, resolve 전 유효)를 재파싱해 id를 얻고 `subscriber_id`를 실는다(serializeBrowserResponse의
/// subscribe 대응 — id 재파싱 규약 동일). 재파싱 실패/비-request/비-subscribe는 방어적 내부오류(dispatch가 이미 검증 → 도달 안 함).
pub fn serializeSubscribeResponse(gpa: std.mem.Allocator, request_bytes: []const u8, subscriber_id: u64) std.mem.Allocator.Error![]u8 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    return serializeSubscribeResult(gpa, req.id, subscriber_id);
}

// ── screenshot(5f-1) chunk-streaming 직렬화(§9.5.3·§9.5.7) ────────────────────────────────────────────────
// browser.screenshot 결과 PNG는 소켓 프레임 상한(default_max_frame 1MiB)을 넘을 수 있어 **단일 응답이 아니라**
// chunk notification 여러 개 + 최종 응답(complete+metadata)으로 전달한다(파일-경로 폐기 — same-uid 유출, §9.5.3).
// L4(completeBrowserOp)가 Swift가 넘긴 PNG 바이트를 이 헬퍼들로 프레임화해 요청 연결 pending.outbound에 seq
// 순서로 push한 뒤 completeInFlight로 최종 응답을 resolve한다(FIFO로 chunk 0..N-1 → 최종 응답, §9.5.7).

/// 한 screenshot chunk의 raw PNG 바이트 상한(§9.5.7). base64는 이 raw 경계 위에서 이뤄진다(512KiB→~683KiB base64 <
/// default_max_frame 1MiB, JSON 오버헤드 포함해도 여유). control_capture의 64KiB보다 큰 값=동기 push 첫 컷의 chunk 수 억제.
pub const screenshot_chunk_bytes: usize = 512 * 1024;
pub const screenshot_max_result_bytes: usize = 12 * 1024 * 1024;
/// 동기 push 첫 컷(§9.5.7)의 chunk 수 상한 — outbound_capacity(64 프레임)를 안 넘게(24 chunk + 최종 응답 = 25 ≤ 64).
/// 초과 PNG는 `screenshot_too_large`로 접는다(에이전트가 rect/scale로 축소 재시도 — 후속). progressive pump(무제한)는 후속.
pub const screenshot_max_chunks: usize = 24;

/// §9.5.10 통일: snapshot·console 결과 예약 상한(executeScript 16 MiB 선례). transfer가 초과 시 chunk-stream하고 이 상한
/// 초과면 result-too-large. 예약은 op 시작 시 aggregate budget서 잡고 beginTransfer가 실제 크기로 낮춘다(executeScript 동형).
/// console(통일-2): 서버 버퍼(cap 500 entries)를 **전량** 반환 — bounded ring은 메모리 상한이지 더는 wire 절단이 아니다.
pub const snapshot_max_result_bytes: usize = 16 * 1024 * 1024;
pub const console_max_result_bytes: usize = 16 * 1024 * 1024;
/// executeScript chunk은 base64 팽창과 JSON envelope를 포함해 1MiB frame 아래에 머물도록 raw 512KiB로 나눈다.
pub const execute_script_chunk_bytes: usize = 512 * 1024;
/// final/error가 일반 chunk에 막히지 않도록 예약한 연결별 terminal wire 상한(개행 포함).
pub const execute_script_terminal_wire_bytes: usize = 64 * 1024;
const execute_script_chunk_method = cp.browser_execute_script_chunk_method;
pub const ExecuteScriptChunkError = error{ InvalidResultId, ChunkTooLarge, FrameTooLarge };
pub const ExecuteScriptCompleteError = error{ InvalidResultId, TerminalFrameTooLarge };

/// §9.5.10 통일: base64-json chunk notification을 **method-generic**하게 직렬화한다. executeScript/snapshot/console이 같은
/// transfer 기계를 쓰되 `chunk_method`(`browser.<m>Chunk` SSOT 상수)만 다르다. chunk body 구조·frame 상한은 동일.
pub fn serializeResultChunk(gpa: std.mem.Allocator, chunk_method: []const u8, request_id: cp.Id, result_id: i64, seq: usize, data: []const u8) (std.mem.Allocator.Error || ExecuteScriptChunkError)![]u8 {
    if (result_id < 0) return error.InvalidResultId;
    if (data.len > execute_script_chunk_bytes) return error.ChunkTooLarge;
    const encoder = std.base64.standard.Encoder;
    const b64 = try gpa.alloc(u8, encoder.calcSize(data.len));
    defer gpa.free(b64);
    _ = encoder.encode(b64, data);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    // method 이름은 SSOT 상수(cp.browser_*_chunk_method) — CLI 소비자와 같은 출처라 wire drift 방지.
    aw.writer.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"") catch return error.OutOfMemory;
    aw.writer.writeAll(chunk_method) catch return error.OutOfMemory;
    aw.writer.writeAll("\",\"params\":{\"request_id\":") catch return error.OutOfMemory;
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    cp.writeId(&s, request_id) catch return error.OutOfMemory;
    aw.writer.print(",\"result_id\":{d},\"seq\":{d},\"encoding\":\"base64-json\",\"data\":\"", .{ result_id, seq }) catch return error.OutOfMemory;
    // 표준 base64 alphabet에는 JSON escape 대상이 없으므로 Stringify로 byte마다 재검증하지 않고 그대로 쓴다.
    aw.writer.writeAll(b64) catch return error.OutOfMemory;
    aw.writer.writeAll("\"}}") catch return error.OutOfMemory;
    const wire = aw.toOwnedSlice() catch return error.OutOfMemory;
    if (wire.len > cp.default_max_frame) {
        gpa.free(wire);
        return error.FrameTooLarge;
    }
    return wire;
}

/// executeScript chunk — generic core에 executeScript 메서드명을 넘긴 delegate(byte-identical, 기존 호출처·테스트 계약 유지).
pub fn serializeExecuteScriptChunk(gpa: std.mem.Allocator, request_id: cp.Id, result_id: i64, seq: usize, data: []const u8) (std.mem.Allocator.Error || ExecuteScriptChunkError)![]u8 {
    return serializeResultChunk(gpa, execute_script_chunk_method, request_id, result_id, seq, data);
}

/// §9.5.10: op은 id/method를 안 실으므로 원 request_bytes 재파싱해 request id를 얻고 chunk를 만든다(method-generic — pump가
/// kind별 chunk 메서드를 넘긴다). executeScript/snapshot/console 공용.
pub fn serializeResultChunkForRequest(gpa: std.mem.Allocator, chunk_method: []const u8, request_bytes: []const u8, result_id: i64, seq: usize, data: []const u8) (std.mem.Allocator.Error || ExecuteScriptChunkError)![]u8 {
    // method-generic: 원 request의 id만 필요하다(executeScript/snapshot/console 공용). 비-request는 방어(dispatch가 이미
    // request 검증 — 도달 안 함), 파싱 실패와 함께 실패 취급(pump가 cancelBrowserTransfer). id는 pm 소유라 deinit 전에 쓴다.
    var pm = cp.parseMessage(gpa, request_bytes) catch return error.OutOfMemory;
    defer pm.deinit();
    const req_id: cp.Id = switch (pm.message) {
        .request => |r| r.id,
        else => return error.InvalidResultId,
    };
    return serializeResultChunk(gpa, chunk_method, req_id, result_id, seq, data);
}

pub fn serializeExecuteScriptChunkForRequest(gpa: std.mem.Allocator, request_bytes: []const u8, result_id: i64, seq: usize, data: []const u8) (std.mem.Allocator.Error || ExecuteScriptChunkError)![]u8 {
    return serializeResultChunkForRequest(gpa, execute_script_chunk_method, request_bytes, result_id, seq, data);
}

/// progressive chunk를 모두 enqueue한 뒤 같은 FIFO에 놓는 작은 terminal 응답. request id는 원 요청에서 다시 읽어
/// notification의 request_id와 최종 응답 id가 갈라지지 않게 한다. 실제 16 MiB 경로는 pump+CLI sink와 함께 후속에서 연다.
pub fn serializeExecuteScriptChunkedComplete(
    gpa: std.mem.Allocator,
    request_bytes: []const u8,
    result_id: i64,
    seq_total: usize,
    bytes: usize,
) (std.mem.Allocator.Error || ExecuteScriptCompleteError)![]u8 {
    if (result_id < 0) return error.InvalidResultId;
    var pm = cp.parseMessage(gpa, request_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    s.beginObject() catch return error.OutOfMemory;
    s.objectField("jsonrpc") catch return error.OutOfMemory;
    s.write(cp.jsonrpc_version) catch return error.OutOfMemory;
    s.objectField("id") catch return error.OutOfMemory;
    cp.writeId(&s, req.id) catch return error.OutOfMemory;
    s.objectField("result") catch return error.OutOfMemory;
    s.beginObject() catch return error.OutOfMemory;
    s.objectField("transfer") catch return error.OutOfMemory;
    s.write("chunked") catch return error.OutOfMemory;
    s.objectField("result_id") catch return error.OutOfMemory;
    s.write(result_id) catch return error.OutOfMemory;
    s.objectField("seq_total") catch return error.OutOfMemory;
    s.write(seq_total) catch return error.OutOfMemory;
    s.objectField("bytes") catch return error.OutOfMemory;
    s.write(bytes) catch return error.OutOfMemory;
    s.endObject() catch return error.OutOfMemory;
    s.endObject() catch return error.OutOfMemory;
    const wire = aw.toOwnedSlice() catch return error.OutOfMemory;
    if (wire.len + 1 > execute_script_terminal_wire_bytes) {
        gpa.free(wire);
        return error.TerminalFrameTooLarge;
    }
    return wire;
}

const screenshot_chunk_method = cp.browser_screenshot_chunk_method; // 22차 [8]: 단일 출처(control_plane)

/// PNG IHDR의 width/height(§9.5.7 metadata). **단일 출처=control_plane**(서버·CLI 클라이언트가 같은 파서 공유 — cli는
/// cp만 import). 여기선 alias만 재노출(app_host_abi·serializeScreenshotComplete가 control_browser.PngDims/pngDimensions로 참조).
pub const PngDims = cp.PngDims;
pub const pngDimensions = cp.pngDimensions;

/// screenshot chunk notification(§9.5.7): `{"jsonrpc":"2.0","method":"browser.screenshotChunk","params":
/// {"capture_id":N,"seq":K,"encoding":"base64","data":"<base64>"}}`. `data`=PNG 조각 base64(임의 바이트 안전 —
/// §4.3 규율). generation 없음(스크린샷=pinned 스냅샷이라 torn-read 방어 불요, control_capture와 다른 점). caller free.
pub fn serializeScreenshotChunk(gpa: std.mem.Allocator, capture_id: u64, seq: usize, data: []const u8) std.mem.Allocator.Error![]u8 {
    const encoder = std.base64.standard.Encoder;
    const b64 = try gpa.alloc(u8, encoder.calcSize(data.len));
    defer gpa.free(b64);
    _ = encoder.encode(b64, data);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    aw.writer.print("{{\"jsonrpc\":\"2.0\",\"method\":\"browser.screenshotChunk\",\"params\":{{\"capture_id\":{d},\"seq\":{d},\"encoding\":\"base64\",\"data\":\"", .{ capture_id, seq }) catch return error.OutOfMemory;
    aw.writer.writeAll(b64) catch return error.OutOfMemory;
    aw.writer.writeAll("\"}}") catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// screenshot 최종 응답(§9.5.7 — chunk 스트림의 complete 마커 + metadata를 겸함): `{"jsonrpc":"2.0","id":<id>,"result":
/// {"capture_id":N,"seq_total":M,"bytes":B,"width":W,"height":H,"format":"png"}}`. op은 id/method를 안 실으므로(§9.3 ⑥) 원
/// `request_bytes`(in-flight pending 소유·resolve 전 유효) 재파싱해 id를 얻는다. 재파싱 실패/비-request는 방어적 내부오류. caller free.
pub fn serializeScreenshotComplete(gpa: std.mem.Allocator, request_bytes: []const u8, capture_id: u64, seq_total: usize, total_bytes: usize, dims: PngDims) std.mem.Allocator.Error![]u8 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeScreenshotComplete(&s, req.id, capture_id, seq_total, total_bytes, dims) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeScreenshotComplete(s: *std.json.Stringify, id: cp.Id, capture_id: u64, seq_total: usize, total_bytes: usize, dims: PngDims) !void {
    try beginResult(s, id);
    try s.objectField("capture_id");
    try s.write(capture_id);
    try s.objectField("seq_total");
    try s.write(seq_total);
    try s.objectField("bytes");
    try s.write(total_bytes);
    try s.objectField("width");
    try s.write(dims.width);
    try s.objectField("height");
    try s.write(dims.height);
    try s.objectField("format");
    try s.write("png");
    try endResult(s);
}

/// PNG 시그니처(8B) + IHDR chunk(len 4·"IHDR" 4·width 4 BE[off 16]·height 4 BE[off 20])에서 width/height를 읽는다
/// (§9.5.7). 시그니처 불일치·길이 부족·IHDR 부재면 null(비-PNG 스냅샷 → completeBrowserOp이 internal_error로 접음). 순수.
/// op 완료가 screenshot인지(chunk 경로 분기, §9.5.7). request_bytes 재파싱해 method 확인. 비-request/미지 method는 false.
pub fn isScreenshotRequest(gpa: std.mem.Allocator, request_bytes: []const u8) bool {
    var pm = cp.parseMessage(gpa, request_bytes) catch return false;
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return false,
    };
    const bm = parseBrowserMethod(cp.parseMethod(req.method).rest) orelse return false;
    return bm == .screenshot;
}

/// screenshot 요청의 대상 web surface_id(params.id) — chunk 프레임 tag(surface-close/revoke purge)용(§9.5.7). 재파싱
/// 실패면 null(호출자가 tag=0 폴백). u64 값 복사라 pm.deinit 뒤에도 유효.
pub fn parseScreenshotTargetId(gpa: std.mem.Allocator, request_bytes: []const u8) ?u64 {
    var pm = cp.parseMessage(gpa, request_bytes) catch return null;
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return null,
    };
    const obj = paramsObject(req.params) catch return null;
    return idFromObj(obj) catch null;
}

// ── browser.list(발견, §9.6) 직렬화 — ungated web surface 나열 ──────────────────────────────────────────────

/// `browser.list` 성공 result(§9.6 발견): `{"jsonrpc":"2.0","id":<id>,"result":{"surfaces":[{"id":N,"url":"...",
/// "title":"...","panel_kind":"browser|markdown"},...]}}`. snapshot에서 **web surface만** 필터(터미널 제외 — 제어 대상만).
/// **ungated**(cap/grant/모달 무관 — 사용자 결정: 같은 uid=자신의 브라우저라 URL 노출 수용; 제어[navigate·screenshot 등]는
/// 별도 §9.2 Model B 모달 게이트 유지). 에이전트가 이 id로 제어를 건다. dispatchAuthenticated이 browser.list를 이 경로로
/// 라우팅(cap 로직 우회). caller free.
pub fn serializeBrowserListResult(gpa: std.mem.Allocator, id: cp.Id, snapshot: cs.CollectorSnapshot) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeBrowserListResult(&s, id, snapshot) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// 대상 web 탭에서 이 메서드를 실행할 수 없으면 그 탭의 메타를, 할 수 있으면(또는 web 이 아니면) null.
fn unsupportedOnSurface(dto: cs.SurfaceDto, m: BrowserMethod) ?cs.WebMeta {
    const w = switch (dto.detail) {
        .web => |w| w,
        else => return null,
    };
    return if (surfaceSupports(w, m)) null else w;
}

/// 대상 메서드에 `locator` 키가 있고 그 탭의 엔진이 로케이터를 못 하면(WebKit) 그 탭의 메타.
fn locatorUnsupported(dto: cs.SurfaceDto, m: BrowserMethod, params: ?std.json.Value) ?cs.WebMeta {
    switch (m) {
        .click, .type_text, .scroll, .hover, .press, .wait => {},
        else => return null,
    }
    const w = switch (dto.detail) {
        .web => |w| w,
        else => return null,
    };
    if (w.engine == .chromium) return null;
    const p = params orelse return null;
    if (p != .object or p.object.get("locator") == null) return null;
    return w;
}

/// `-32008` — data `{engine}`, 브라우저 탭이 아니면(markdown·파일 뷰) `controllable:false` 도.
fn unsupportedByEngineResponse(gpa: std.mem.Allocator, id: cp.Id, engine: cs.WebEngine, controllable: bool) std.mem.Allocator.Error![]u8 {
    return unsupportedByEngineParamResponse(gpa, id, engine, controllable, null);
}

/// 메서드는 되지만 그 인자를 그 엔진이 못 할 때(W9b② — WebKit 의 `locator`) data 에 `param` 도.
fn unsupportedByEngineParamResponse(gpa: std.mem.Allocator, id: cp.Id, engine: cs.WebEngine, controllable: bool, param: ?[]const u8) std.mem.Allocator.Error![]u8 {
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "engine", .{ .string = engine.wireName() });
    if (!controllable) try data.put(gpa, "controllable", .{ .bool = false });
    if (param) |p| try data.put(gpa, "param", .{ .string = p });
    return cp.serializeError(gpa, id, .unsupported_by_engine, cp.ErrorCode.unsupported_by_engine.defaultMessage(), .{ .object = data });
}

/// 실행 단계(L4)에서 같은 `-32008` 로 답한다 — L2 와 같은 모양(원 `request_bytes` 를 재파싱해 id 를 얻는다).
pub fn serializeUnsupportedByEngine(gpa: std.mem.Allocator, request_bytes: []const u8, engine: cs.WebEngine) std.mem.Allocator.Error![]u8 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    return unsupportedByEngineResponse(gpa, req.id, engine, true);
}

fn writeBrowserListResult(s: *std.json.Stringify, id: cp.Id, snapshot: cs.CollectorSnapshot) !void {
    try beginResult(s, id);
    try s.objectField("surfaces");
    try s.beginArray();
    for (snapshot.surfaces) |dto| {
        switch (dto.detail) {
            .web => |w| {
                try s.beginObject();
                try s.objectField("id");
                try s.write(dto.surface_id);
                try s.objectField("url");
                try s.write(w.url orelse "");
                try s.objectField("title");
                try s.write(dto.title);
                try s.objectField("panel_kind");
                try s.write(switch (w.panel_kind) {
                    .markdown => "markdown",
                    .browser => "browser",
                });
                // 2026-11-20 「더하기」: 오류 페이지를 보이는 탭만(다른 표시처럼 있을 때만 — 옛 클라이언트·대본 그대로).
                if (w.net_error != 0) try writeErrorPageFields(s, w.net_error, w.blocked_rule);
                // W9-0: 엔진과 그 탭에서 실행할 수 있는 메서드(에이전트가 「이 탭은 못 한다」를 미리 안다 — Aside 의 탭 목록처럼).
                try s.objectField("engine");
                try s.write(w.engine.wireName());
                try s.objectField("controllable");
                try s.write(w.controllable);
                // W9d②: 응답 본문 기록 중일 때만(탭 제목의 ◉ 와 같은 신호).
                if (w.recording) {
                    try s.objectField("recording");
                    try s.write(true);
                }
                // W9d③: 막기 규칙·엄격이 있을 때만(탭 제목의 ⊘ 와 같은 신호).
                if (w.blocking) |b| {
                    try s.objectField("blocking");
                    try s.beginObject();
                    try s.objectField("rules");
                    try s.write(b.rules);
                    try s.objectField("strict");
                    try s.write(b.strict);
                    try s.endObject();
                }
                // W9d④: 가짜 규칙·엄격이 있을 때만(탭 제목의 ▣ 와 같은 신호).
                if (w.mocking) |m| {
                    try s.objectField("mocking");
                    try s.beginObject();
                    try s.objectField("rules");
                    try s.write(m.rules);
                    try s.objectField("strict");
                    try s.write(m.strict);
                    try s.endObject();
                }
                // W9e①: 흉내가 설정됐을 때만(탭 제목의 ◫ 와 같은 신호) — 요약과 지금 걸려 있는가(사용자 탭이 사이트 밖이면 거짓).
                if (w.emulation) |e| {
                    try s.objectField("emulation");
                    try s.beginObject();
                    try s.objectField("summary");
                    try s.write(e.summary());
                    try s.objectField("active");
                    try s.write(e.active);
                    try s.endObject();
                }
                try s.objectField("methods");
                try s.beginArray();
                inline for (@import("type_info_fields").fields(BrowserMethod)) |f| {
                    const m: BrowserMethod = @fromBackingInt(@intCast(f.value));
                    if (surfaceSupports(w, m)) try s.write(browserMethodWireName(m));
                }
                try s.endArray();
                try s.endObject();
            },
            else => {}, // terminal surface 제외 — browser.list는 제어 가능한 web만
        }
    }
    try s.endArray();
    try endResult(s);
}

// result envelope open/close는 cp.beginResult/endResult 단일 출처 재사용(리뷰12 [4] — 브리지와 공유, 로컬 복제 제거).
const beginResult = cp.beginResult;
const endResult = cp.endResult;

/// **1e-confirm-1c: needs_grant를 균일 unauthorized 응답으로 접는다.** L4가 (1c-1) needs_grant를 held 흐름 없이
/// 처리하거나 (1c-2) 확인 **거부**·timeout 시 부른다. op 완료 경로처럼 `request_bytes`(pending 소유·resolve 전 유효)를
/// 재파싱해 id를 얻는다(§9.3 ⑥ — needs_grant는 id를 안 실음). 재파싱 실패/비-request는 방어적 내부오류(dispatch가 이미 검증).
pub fn serializeUnauthorized(gpa: std.mem.Allocator, request_bytes: []const u8) std.mem.Allocator.Error![]u8 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    return errorResponse(gpa, req.id, .unauthorized);
}

/// **5e-2b: L4 completion이 Swift `BrowserControl` 결과를 browser.* 응답으로 직렬화한다.** op은 응답 id/method를 안
/// 싣으므로(§9.3 ⑥) 원 `request_bytes`(in-flight pending이 아직 소유 — resolve 전이라 유효)를 재파싱해 id·method를
/// 얻고, method별 result 헬퍼로 실는다. `ok=false`(webView 부재·evaluateJavaScript 에러 등)면 `internal_error`(+`result`
/// 를 message로). `result`는 method별: navigate=무시·getUrl=url·executeScript=스크립트 반환값을 **문자열로** 싣는다
/// (JS 값 → 문자열; 진짜 JSON 값 embed는 후속). 재파싱 실패·비-browser는 방어적 내부오류(dispatch가 이미 검증했으므로 도달 안 함).
/// Swift→Zig browser op 완료 status. ABI는 u32지만 L2가 숫자 의미의 단일 출처를 소유한다.
pub const BrowserCompletionStatus = enum(u32) {
    success = 0,
    failed = 1,
    timeout = 2,
    invalid_params = 3,
    process_exited = 4,
    unauthorized = 5,
};

pub fn serializeBrowserResponse(gpa: std.mem.Allocator, request_bytes: []const u8, ok: bool, result: []const u8) std.mem.Allocator.Error![]u8 {
    return serializeBrowserResponseStatus(gpa, request_bytes, if (ok) .success else .failed, result);
}

pub fn serializeBrowserResponseStatus(gpa: std.mem.Allocator, request_bytes: []const u8, status: BrowserCompletionStatus, result: []const u8) std.mem.Allocator.Error![]u8 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    const bmethod = parseBrowserMethod(cp.parseMethod(req.method).rest) orelse return errorResponse(gpa, req.id, .internal_error);
    if (status != .success) {
        return switch (status) {
            .timeout => if (bmethod == .wait)
                serializeWaitTimeoutError(gpa, req, result)
            else
                cp.serializeError(gpa, req.id, .timeout, cp.ErrorCode.timeout.defaultMessage(), null),
            .invalid_params => cp.serializeError(gpa, req.id, .invalid_params, if (result.len > 0) result else "Invalid selector", null),
            .process_exited => cp.serializeError(gpa, req.id, .process_exited, cp.ErrorCode.process_exited.defaultMessage(), null),
            // W9c③: 업로드의 「부른 프로그램이 그 pane 의 foreground 를 떠났다」(사본 전 — 2026-11-16 전에는 확인 모달의 「거부」 도)는 인가 판정이
            // 아니다 — 그 글을 그대로 싣는다(인가의 균일 글은 존재·이유를 숨기려는 것이라 여기에는 숨길 것이 없다). 철회·닫힘의 unauthorized 는 글 없이 오므로 균일 글 그대로다.
            .unauthorized => cp.serializeError(gpa, req.id, .unauthorized, if (bmethod == .upload and result.len > 0) result else cp.ErrorCode.unauthorized.defaultMessage(), null),
            .success => unreachable,
            // W9d①: 모르는·버려진 요청 번호 — handleDialog 의 모르는 번호와 같은 코드에 `data.reason`(앱이 `{"reason","message"}` 를 준다).
            .failed => if (bmethod == .network_request and result.len > 0 and result[0] == '{')
                serializeNetworkRequestFailure(gpa, req.id, result)
            else if (bmethod == .network_record and result.len > 0 and result[0] == '{')
                // W9d② 적대 리뷰 3 회차 D6: 실행 단계에서 지켜보기가 없다(네트워크 grant 만 철회됐다) — 모달 전 검사와 같은 -32002·`needs_network_permission`.
                serializeReasonError(gpa, req.id, .unauthorized, result)
            else if ((bmethod == .network_block or bmethod == .network_mock or bmethod == .emulate or bmethod == .trace) and result.len > 0 and result[0] == '{')
                serializeBlockFailure(gpa, req.id, result) // W9d③·④·W9e①: 까닭마다 코드
            else
                cp.serializeError(gpa, req.id, .internal_error, if (result.len > 0) result else if (bmethod == .wait) "browser wait failed" else "browser op failed", null),
        };
    }
    return switch (bmethod) {
        .navigate => serializeNavigateLoadedResult(gpa, req.id, result),
        .get_url => serializeGetUrlResult(gpa, req.id, result),
        .execute_script => blk: {
            const params = parseExecuteScriptParams(req.params) catch return cp.serializeError(gpa, req.id, .internal_error, "invalid executeScript request state", null);
            if (result.len > params.max_result_bytes) {
                break :blk serializeResultTooLarge(gpa, req.id, params.max_result_bytes, params.max_result_bytes + 1);
            }
            break :blk serializeExecuteScriptResponse(gpa, req.id, result);
        },
        .get_cookies => serializeGetCookiesResult(gpa, req.id, result) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Swift가 준 cookies_json이 malformed(배열 아님·손상) = 직렬화 버그 → 균일 internal_error(oracle 아님).
            error.InvalidCookiesJson => return cp.serializeError(gpa, req.id, .internal_error, "invalid cookies payload", null),
        },
        .subscribe => unreachable, // subscribe는 async op이 아니라 이 함수(op 완료 응답)로 안 온다 — serializeSubscribeResponse 사용
        // screenshot(ok=true)은 통상 completeBrowserOp이 chunk 경로로 가로채 이 단일-응답 함수에 안 온다(§9.5.7). 단
        // **isScreenshotRequest가 일시적 OOM으로 false**를 반환하면(app_host_abi) 여기로 falling through할 수 있다 — 그 사이
        // OOM이 풀려 이 재파싱은 성공하면 bmethod=.screenshot, ok=true로 이 arm에 닿는다(22차 리뷰 [0]). `unreachable`이면
        // 저확률이지만 앱이 크래시하므로 **균일 internal_error**로 접는다(ok=false 경로와 동형 — client는 에러 응답 수신).
        .screenshot => cp.serializeError(gpa, req.id, .internal_error, "screenshot delivered out of band", null),
        // setCookie/deleteCookie 성공 = {ok:true}(navigate와 동형 — write 성공 여부만). Swift가 status로 실패 전달(위 !ok 경로).
        .set_cookie, .delete_cookie => serializeNavigateResult(gpa, req.id),
        // getLocalStorage → {value:<result>}(eval getItem 반환, JS null=빈 문자열). set/remove/clear → {ok:true}.
        .get_local_storage => serializeValueResult(gpa, req.id, result),
        .set_local_storage, .remove_local_storage, .clear_storage => serializeNavigateResult(gpa, req.id),
        // act(5f-2): click/type/scroll → {ok:<bool>} — Swift eval이 "true"(요소 발견+동작)/"false"(셀렉터 미매치)를 result로.
        // 로케이터로 찾았으면 엔진이 `{"ok":true,"matched":{"ref","name"}}` 를 준다(W9b② — 무엇을 눌렀는지).
        .click, .type_text, .scroll, .hover, .press => if (result.len > 0 and result[0] == '{')
            serializeActMatchedResult(gpa, req.id, result) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return cp.serializeError(gpa, req.id, .internal_error, "invalid act payload", null),
            }
        else
            serializeOkBoolResult(gpa, req.id, std.mem.eql(u8, result, "true")),
        // W9b①: back/forward → 갈 곳이 있었는가, reload → true.
        .back, .forward, .reload => serializeOkBoolResult(gpa, req.id, std.mem.eql(u8, result, "true")),
        // W9b③: 엔진이 준 `{"id","url","loaded"}`·`{"closed","reason"?}` 을 검사해 그 필드만 싣는다. show 는 `{"shown","visible","changed","key_held"}`.
        .open, .close, .show, .download => serializeTabResult(gpa, req.id, bmethod, result) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cp.serializeError(gpa, req.id, .internal_error, "invalid tab payload", null),
        },
        // W9c②: 앱이 준 `{"dialogs":[…]}`·`{"ok","kind","continues"?}` 을 검사해 알려진 필드만 싣는다.
        .dialog, .handle_dialog, .permissions, .permission => serializeDialogResult(gpa, req.id, bmethod, result) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cp.serializeError(gpa, req.id, .internal_error, "invalid dialog payload", null),
        },
        // W9d①: 앱이 준 결과 객체(링이 만든 JSON)를 그대로 싣는다 — 객체가 아니면 내부 오류.
        .network, .network_request, .network_record, .network_block, .network_mock, .emulate, .trace, .downloads => serializeNetworkResult(gpa, req.id, result) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cp.serializeError(gpa, req.id, .internal_error, "invalid network payload", null),
        },
        // W9c③: 앱이 준 `{"origin","files":[{"name","size"}]}` 을 검사해 그 필드만 싣는다.
        .upload => serializeUploadResult(gpa, req.id, result) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cp.serializeError(gpa, req.id, .internal_error, "invalid upload payload", null),
        },
        // 로케이터로 기다렸으면 엔진이 `{"ok":true,"matched":{…},"ambiguous"?:true}` 를 준다(W9b②-3).
        .wait => if (result.len > 0 and result[0] == '{')
            serializeActMatchedResult(gpa, req.id, result) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return cp.serializeError(gpa, req.id, .internal_error, "invalid wait payload", null),
            }
        else
            serializeNavigateResult(gpa, req.id),
        // snapshot(§9.5.4) → {snapshot:<tree JSON>}. Swift가 준 JSON을 구조화 embed(malformed=internal_error 방어).
        .snapshot => serializeSnapshotResult(gpa, req.id, result) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidSnapshotJson => return cp.serializeError(gpa, req.id, .internal_error, "invalid snapshot payload", null),
        },
        // console(§9.5.9) → {console:<[{level,text}] JSON>}. Swift 서버 버퍼 JSON을 구조화 embed(malformed=internal_error 방어).
        .console => serializeConsoleResult(gpa, req.id, result) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidConsoleJson => return cp.serializeError(gpa, req.id, .internal_error, "invalid console payload", null),
        },
    };
}

/// W9d①: `browser.network`·`browser.networkRequest` 결과 — 앱(L2 링)이 만든 JSON 객체를 `result` 로.
fn serializeNetworkResult(gpa: std.mem.Allocator, id: cp.Id, payload: []const u8) (std.mem.Allocator.Error || error{InvalidNetworkPayload})![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, payload, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidNetworkPayload,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidNetworkPayload;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        beginResult(&s, id) catch |e| break :blk e;
        var it = parsed.value.object.iterator();
        while (it.next()) |kv| {
            s.objectField(kv.key_ptr.*) catch |e| break :blk e;
            s.write(kv.value_ptr.*) catch |e| break :blk e;
        }
        endResult(&s) catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// W9d①: 모르는·버려진 요청 번호의 오류 — `{"reason","message"}` 를 받아 -32603 에 `data.reason`.
fn serializeNetworkRequestFailure(gpa: std.mem.Allocator, id: cp.Id, payload: []const u8) std.mem.Allocator.Error![]u8 {
    return serializeReasonError(gpa, id, .internal_error, payload);
}

/// 앱이 준 `{"reason","message"}` 를 `code` 의 오류에 `data.reason` 으로 싣는다(모양이 틀리면 균일 internal_error).
fn serializeReasonError(gpa: std.mem.Allocator, id: cp.Id, code: cp.ErrorCode, payload: []const u8) std.mem.Allocator.Error![]u8 {
    const parsed = std.json.parseFromSlice(struct { reason: []const u8, message: []const u8 }, gpa, payload, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return cp.serializeError(gpa, id, .internal_error, "browser op failed", null),
    };
    defer parsed.deinit();
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = parsed.value.reason });
    return cp.serializeError(gpa, id, code, parsed.value.message, .{ .object = data });
}

/// W9b③ 결과 — open `{"id":<u64>,"url":<str>,"loaded":<bool>}`, close `{"closed":<bool>,"reason"?:<str>}`, show `{"shown":true,"visible":<bool>,
/// "changed":<bool>,"key_held":<bool>}`(넷 다 꼭). 다른 키·모양은 거절.
fn serializeTabResult(gpa: std.mem.Allocator, id: cp.Id, method: BrowserMethod, payload: []const u8) (std.mem.Allocator.Error || error{InvalidTabPayload})![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, payload, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidTabPayload,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTabPayload;
    const o = parsed.value.object;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    switch (method) {
        .open => {
            const tab = o.get("id") orelse return error.InvalidTabPayload;
            const url = o.get("url") orelse return error.InvalidTabPayload;
            const loaded = o.get("loaded") orelse return error.InvalidTabPayload;
            if (tab != .integer or tab.integer <= 0 or url != .string or loaded != .bool) return error.InvalidTabPayload;
            // 2026-11-20 「붙이기」: 첫 불러오기가 오류 페이지로 끝났다(app 은 그때 `loaded:false`). 꼴이 틀리면 칸만 버린다 — 탭은 이미 열렸다(계획 공격 8).
            const net_error: i32 = if (o.get("net_error")) |v| (if (v == .integer and v.integer < 0 and v.integer >= std.math.minInt(i32) and !loaded.bool) @intCast(v.integer) else 0) else 0;
            const open_rule: u32 = if (o.get("blocked_rule")) |v| (if (v == .integer and v.integer >= 0 and v.integer <= std.math.maxInt(u32)) @intCast(v.integer) else 0) else 0;
            (blk: {
                beginResult(&s, id) catch |e| break :blk e;
                s.objectField("id") catch |e| break :blk e;
                s.write(tab.integer) catch |e| break :blk e;
                s.objectField("url") catch |e| break :blk e;
                s.write(url.string) catch |e| break :blk e;
                s.objectField("loaded") catch |e| break :blk e;
                s.write(loaded.bool) catch |e| break :blk e;
                if (net_error < 0) writeErrorPageFields(&s, net_error, open_rule) catch |e| break :blk e;
                endResult(&s) catch |e| break :blk e;
            }) catch return error.OutOfMemory;
        },
        .close => {
            const closed = o.get("closed") orelse return error.InvalidTabPayload;
            if (closed != .bool) return error.InvalidTabPayload;
            const reason = o.get("reason");
            if (reason) |r| if (r != .string) return error.InvalidTabPayload;
            (blk: {
                beginResult(&s, id) catch |e| break :blk e;
                s.objectField("closed") catch |e| break :blk e;
                s.write(closed.bool) catch |e| break :blk e;
                if (reason) |r| {
                    s.objectField("reason") catch |e| break :blk e;
                    s.write(r.string) catch |e| break :blk e;
                }
                endResult(&s) catch |e| break :blk e;
            }) catch return error.OutOfMemory;
        },
        .show => {
            const shown = o.get("shown") orelse return error.InvalidTabPayload;
            const visible = o.get("visible") orelse return error.InvalidTabPayload;
            const changed = o.get("changed") orelse return error.InvalidTabPayload;
            const key_held = o.get("key_held") orelse return error.InvalidTabPayload;
            // 보이지 못했으면 실패로 끝난다(이유와 함께) — 성공 답의 `shown` 은 늘 참이다.
            if (shown != .bool or !shown.bool or visible != .bool or changed != .bool or key_held != .bool) return error.InvalidTabPayload;
            (blk: {
                beginResult(&s, id) catch |e| break :blk e;
                s.objectField("shown") catch |e| break :blk e;
                s.write(true) catch |e| break :blk e;
                s.objectField("visible") catch |e| break :blk e;
                s.write(visible.bool) catch |e| break :blk e;
                s.objectField("changed") catch |e| break :blk e;
                s.write(changed.bool) catch |e| break :blk e;
                s.objectField("key_held") catch |e| break :blk e;
                s.write(key_held.bool) catch |e| break :blk e;
                endResult(&s) catch |e| break :blk e;
            }) catch return error.OutOfMemory;
        },
        .download => {
            const ok = o.get("ok") orelse return error.InvalidTabPayload;
            const key = o.get("key") orelse return error.InvalidTabPayload;
            const state = o.get("state") orelse return error.InvalidTabPayload;
            if (ok != .bool or !ok.bool or key != .integer or key.integer <= 0 or state != .string) return error.InvalidTabPayload;
            (blk: {
                beginResult(&s, id) catch |e| break :blk e;
                s.objectField("ok") catch |e| break :blk e;
                s.write(true) catch |e| break :blk e;
                s.objectField("key") catch |e| break :blk e;
                s.write(key.integer) catch |e| break :blk e;
                s.objectField("state") catch |e| break :blk e;
                s.write(state.string) catch |e| break :blk e;
                endResult(&s) catch |e| break :blk e;
            }) catch return error.OutOfMemory;
        },
        else => return error.InvalidTabPayload,
    }
    return aw.toOwnedSlice();
}

/// W9c② 결과 — dialog `{"dialogs":[{tab,kind, token?,message?,origin?,default_text?,cause?}]}`(`tab`·`kind` 는 꼭,
/// 나머지는 grant 가 있는 탭에만 — 앱이 정한다), handleDialog `{"ok":true,"kind":<str>,"continues"?:<bool>}`. 모르는 키는 버리고 타입이
/// 틀리면 거절(앱이 낸 것이라도 wire 로 나가는 모양은 여기서 고정한다).
fn serializeDialogResult(gpa: std.mem.Allocator, id: cp.Id, method: BrowserMethod, payload: []const u8) (std.mem.Allocator.Error || error{InvalidDialogPayload})![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, payload, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidDialogPayload,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDialogPayload;
    const o = parsed.value.object;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    switch (method) {
        .dialog => {
            const list = o.get("dialogs") orelse return error.InvalidDialogPayload;
            if (list != .array) return error.InvalidDialogPayload;
            const int_keys = [_][]const u8{ "token", "tab" };
            const str_keys = [_][]const u8{ "kind", "message", "origin", "default_text", "cause" };
            for (list.array.items) |item| {
                if (item != .object) return error.InvalidDialogPayload;
                const tab = item.object.get("tab") orelse return error.InvalidDialogPayload;
                const kind = item.object.get("kind") orelse return error.InvalidDialogPayload;
                if (tab != .integer or tab.integer <= 0 or kind != .string) return error.InvalidDialogPayload;
                for (int_keys) |k| if (item.object.get(k)) |v| if (v != .integer or v.integer <= 0) return error.InvalidDialogPayload;
                for (str_keys) |k| if (item.object.get(k)) |v| if (v != .string) return error.InvalidDialogPayload;
            }
            // 같은 가족에 떠 있는 권한 요청의 수(2026-11-18) — 대화상자만 본 에이전트도 `browser.permissions` 를 알게. 없으면 싣지 않는다.
            const perms = o.get("permission_requests");
            if (perms) |v| if (v != .integer or v.integer <= 0) return error.InvalidDialogPayload;
            (blk: {
                beginResult(&s, id) catch |e| break :blk e;
                s.objectField("dialogs") catch |e| break :blk e;
                s.beginArray() catch |e| break :blk e;
                for (list.array.items) |item| {
                    s.beginObject() catch |e| break :blk e;
                    // 순서를 고정한다(번호·탭·종류·글·출처·기본 글·원인). 옛 `may_answer`·`may_leave` 는 걷었다(2026-11-17 — 에이전트는 어느 대화상자든 답한다).
                    for ([_][]const u8{ "token", "tab", "kind", "message", "origin", "default_text", "cause" }) |k| if (item.object.get(k)) |v| {
                        s.objectField(k) catch |e| break :blk e;
                        s.write(v) catch |e| break :blk e;
                    };
                    s.endObject() catch |e| break :blk e;
                }
                s.endArray() catch |e| break :blk e;
                if (perms) |v| {
                    s.objectField("permission_requests") catch |e| break :blk e;
                    s.write(v.integer) catch |e| break :blk e;
                }
                endResult(&s) catch |e| break :blk e;
            }) catch return error.OutOfMemory;
        },
        .permissions => {
            const list = o.get("permissions") orelse return error.InvalidDialogPayload;
            if (list != .array) return error.InvalidDialogPayload;
            for (list.array.items) |item| {
                if (item != .object) return error.InvalidDialogPayload;
                const tab = item.object.get("tab") orelse return error.InvalidDialogPayload;
                if (tab != .integer or tab.integer <= 0) return error.InvalidDialogPayload;
                if (item.object.get("request")) |v| if (v != .integer or v.integer <= 0) return error.InvalidDialogPayload;
                if (item.object.get("origin")) |v| if (v != .string) return error.InvalidDialogPayload;
                for ([_][]const u8{ "shown", "answering" }) |k| if (item.object.get(k)) |v| if (v != .bool) return error.InvalidDialogPayload;
                if (item.object.get("permissions")) |v| {
                    if (v != .array) return error.InvalidDialogPayload;
                    for (v.array.items) |name| if (name != .string) return error.InvalidDialogPayload;
                }
            }
            (blk: {
                beginResult(&s, id) catch |e| break :blk e;
                s.objectField("permissions") catch |e| break :blk e;
                s.beginArray() catch |e| break :blk e;
                for (list.array.items) |item| {
                    s.beginObject() catch |e| break :blk e;
                    for ([_][]const u8{ "request", "tab", "origin", "permissions", "shown", "answering" }) |k| if (item.object.get(k)) |v| {
                        s.objectField(k) catch |e| break :blk e;
                        s.write(v) catch |e| break :blk e;
                    };
                    s.endObject() catch |e| break :blk e;
                }
                s.endArray() catch |e| break :blk e;
                endResult(&s) catch |e| break :blk e;
            }) catch return error.OutOfMemory;
        },
        .permission => {
            const ok = o.get("ok") orelse return error.InvalidDialogPayload;
            const answer = o.get("answer") orelse return error.InvalidDialogPayload;
            const outcome = o.get("outcome") orelse return error.InvalidDialogPayload;
            if (ok != .bool or answer != .string or outcome != .string) return error.InvalidDialogPayload;
            for ([_][]const u8{ "request", "tab" }) |k| if (o.get(k)) |v| if (v != .integer or v.integer <= 0) return error.InvalidDialogPayload;
            (blk: {
                beginResult(&s, id) catch |e| break :blk e;
                for ([_][]const u8{ "ok", "answer", "outcome", "request", "tab" }) |k| if (o.get(k)) |v| {
                    s.objectField(k) catch |e| break :blk e;
                    s.write(v) catch |e| break :blk e;
                };
                endResult(&s) catch |e| break :blk e;
            }) catch return error.OutOfMemory;
        },
        .handle_dialog => {
            const ok = o.get("ok") orelse return error.InvalidDialogPayload;
            const kind = o.get("kind") orelse return error.InvalidDialogPayload;
            if (ok != .bool or kind != .string) return error.InvalidDialogPayload;
            const continues = o.get("continues");
            if (continues) |c| if (c != .bool) return error.InvalidDialogPayload;
            (blk: {
                beginResult(&s, id) catch |e| break :blk e;
                s.objectField("ok") catch |e| break :blk e;
                s.write(ok.bool) catch |e| break :blk e;
                s.objectField("kind") catch |e| break :blk e;
                s.write(kind.string) catch |e| break :blk e;
                if (continues) |c| {
                    s.objectField("continues") catch |e| break :blk e;
                    s.write(c.bool) catch |e| break :blk e;
                }
                endResult(&s) catch |e| break :blk e;
            }) catch return error.OutOfMemory;
        },
        else => return error.InvalidDialogPayload,
    }
    return aw.toOwnedSlice();
}

/// W9c③ 결과 — `{"origin":<str>,"files":[{"name":<str>,"size":<u64>}, …],"kept":<bool>,"navigated":<bool>,"dialog":<bool>}`(파일 1..10 개 — 폴더면
/// `"folder":{"files":<수>,"bytes":<u64>,"skipped":{"hidden","links","packages","other"}}` 가 붙고 파일 1..1000 개). 다른 키는
/// 버리고, 모양이 틀리면 거절.
/// `kept`(적대 리뷰 1 회차): 넣을 때 페이지가 그 목록을 받았고(성공의 조건), 그 뒤에도 칸이 그 목록을 쥐고 있나 — 거짓이면 페이지 스스로 비우거나
/// 다시 그렸다(다시 올리면 두 번 올라간다).
/// `navigated`(적대 리뷰 2 회차): 넣은 뒤 읽기 전에 페이지가 새 문서로 옮겨 갔다(change 처리기의 `location.href=` 등) — 처리기는 파일을 받고
/// 돌았지만 받은 목록은 읽을 수 없다. 이때 `kept` 는 거짓이다. 다시 올리면 모달이 또 뜨고 두 번 올라간다. 넣은 뒤 읽기가 시한 안에 답하지 않은
/// 것도 이것이다(3 회차 — 옮겨 가는 중이라 붙잡혔다).
/// `dialog`(적대 리뷰 3 회차): 넣기를 보낸 뒤 페이지(또는 그 팝업 가족)가 대화상자를 띄웠다(change 처리기의 alert 등) — 넣기는 갔고 받은 목록은
/// 읽을 수 없다(`kept` 거짓). 에이전트는 대화상자에 답하고(`handle-dialog`) 페이지를 본다 — 다시 올리지 않는다. 셋 다 늘 싣는다(빠지면 거절).
fn serializeUploadResult(gpa: std.mem.Allocator, id: cp.Id, payload: []const u8) (std.mem.Allocator.Error || error{InvalidUploadPayload})![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, payload, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidUploadPayload,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidUploadPayload;
    const origin = parsed.value.object.get("origin") orelse return error.InvalidUploadPayload;
    const files = parsed.value.object.get("files") orelse return error.InvalidUploadPayload;
    const kept = parsed.value.object.get("kept") orelse return error.InvalidUploadPayload;
    const navigated = parsed.value.object.get("navigated") orelse return error.InvalidUploadPayload;
    const dialog = parsed.value.object.get("dialog") orelse return error.InvalidUploadPayload;
    if (origin != .string or files != .array or kept != .bool or navigated != .bool or dialog != .bool) return error.InvalidUploadPayload;
    // 폴더(사용자 결정 2026-11-20): `folder` 칸이 있으면 파일 수가 그 칸의 수와 같고 1..1000, 아니면 1..10(공격 A3-2 — 10 에 묶인 검사가 폴더의 성공을
    // 내부 오류로 바꿨다).
    const folder = parsed.value.object.get("folder");
    const max_files: usize = if (folder != null) max_upload_folder_files else max_upload_files;
    if (files.array.items.len == 0 or files.array.items.len > max_files) return error.InvalidUploadPayload;
    var folder_bytes: i64 = 0;
    var folder_skipped: [4]i64 = .{ 0, 0, 0, 0 };
    const skipped_keys = [_][]const u8{ "hidden", "links", "packages", "other" };
    if (folder) |fv| {
        if (fv != .object) return error.InvalidUploadPayload;
        const n = fv.object.get("files") orelse return error.InvalidUploadPayload;
        const b = fv.object.get("bytes") orelse return error.InvalidUploadPayload;
        const sk = fv.object.get("skipped") orelse return error.InvalidUploadPayload;
        if (n != .integer or n.integer != @as(i64, @intCast(files.array.items.len)) or b != .integer or b.integer < 0 or sk != .object) return error.InvalidUploadPayload;
        folder_bytes = b.integer;
        for (skipped_keys, 0..) |k, i| {
            const x = sk.object.get(k) orelse return error.InvalidUploadPayload;
            if (x != .integer or x.integer < 0) return error.InvalidUploadPayload;
            folder_skipped[i] = x.integer;
        }
    }
    for (files.array.items) |f| {
        if (f != .object) return error.InvalidUploadPayload;
        const name = f.object.get("name") orelse return error.InvalidUploadPayload;
        const size = f.object.get("size") orelse return error.InvalidUploadPayload;
        if (name != .string or size != .integer or size.integer < 0) return error.InvalidUploadPayload;
    }
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (blk: {
        beginResult(&s, id) catch |e| break :blk e;
        s.objectField("origin") catch |e| break :blk e;
        s.write(origin.string) catch |e| break :blk e;
        s.objectField("files") catch |e| break :blk e;
        s.beginArray() catch |e| break :blk e;
        for (files.array.items) |f| {
            s.beginObject() catch |e| break :blk e;
            s.objectField("name") catch |e| break :blk e;
            s.write(f.object.get("name").?.string) catch |e| break :blk e;
            s.objectField("size") catch |e| break :blk e;
            s.write(f.object.get("size").?.integer) catch |e| break :blk e;
            s.endObject() catch |e| break :blk e;
        }
        s.endArray() catch |e| break :blk e;
        s.objectField("kept") catch |e| break :blk e;
        s.write(kept.bool) catch |e| break :blk e;
        s.objectField("navigated") catch |e| break :blk e;
        s.write(navigated.bool) catch |e| break :blk e;
        s.objectField("dialog") catch |e| break :blk e;
        s.write(dialog.bool) catch |e| break :blk e;
        if (folder != null) {
            s.objectField("folder") catch |e| break :blk e;
            s.beginObject() catch |e| break :blk e;
            s.objectField("files") catch |e| break :blk e;
            s.write(files.array.items.len) catch |e| break :blk e;
            s.objectField("bytes") catch |e| break :blk e;
            s.write(folder_bytes) catch |e| break :blk e;
            s.objectField("skipped") catch |e| break :blk e;
            s.beginObject() catch |e| break :blk e;
            for (skipped_keys, 0..) |k, i| {
                s.objectField(k) catch |e| break :blk e;
                s.write(folder_skipped[i]) catch |e| break :blk e;
            }
            s.endObject() catch |e| break :blk e;
            s.endObject() catch |e| break :blk e;
        }
        endResult(&s) catch |e| break :blk e;
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn serializeResultTooLarge(gpa: std.mem.Allocator, id: cp.Id, limit_bytes: usize, observed_at_least: usize) std.mem.Allocator.Error![]u8 {
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "limit_bytes", .{ .integer = @intCast(limit_bytes) });
    try data.put(gpa, "observed_bytes_at_least", .{ .integer = @intCast(observed_at_least) });
    return cp.serializeError(gpa, id, .result_too_large, cp.ErrorCode.result_too_large.defaultMessage(), .{ .object = data });
}

fn serializeWaitTimeoutError(gpa: std.mem.Allocator, req: cp.Request, result: []const u8) std.mem.Allocator.Error![]u8 {
    const p = parseWaitParams(req.params) catch return cp.serializeError(gpa, req.id, .internal_error, "invalid wait request state", null);
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "condition", .{ .string = p.condition.wire() });
    try data.put(gpa, "timeout_ms", .{ .integer = p.timeout_ms });
    // 로케이터 wait — 마지막 확인의 숨은 일치 수(엔진이 `{"hidden":N}` 으로 준다, W9b②-3). 모양이 틀리면 싣지 않는다.
    if (result.len > 0) if (std.json.parseFromSlice(std.json.Value, gpa, result, .{})) |parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) if (parsed.value.object.get("hidden")) |h| if (h == .integer and h.integer >= 0) {
            try data.put(gpa, "hidden", .{ .integer = h.integer });
        };
    } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    return cp.serializeError(gpa, req.id, .timeout, cp.ErrorCode.timeout.defaultMessage(), .{ .object = data });
}

/// 로케이터 act 결과 `{"ok":true,"matched":{"ref","name"}}` — 엔진이 준 JSON 을 검사해 그 두 필드만 싣는다.
fn serializeActMatchedResult(gpa: std.mem.Allocator, id: cp.Id, payload: []const u8) (std.mem.Allocator.Error || error{InvalidActPayload})![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, payload, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidActPayload,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidActPayload;
    const ok = parsed.value.object.get("ok") orelse return error.InvalidActPayload;
    if (ok != .bool) return error.InvalidActPayload;
    // 못 찾았지만 숨은 일치가 있었다(W9b②-2) — `{ok:false, hint}`.
    if (!ok.bool) {
        const hint = parsed.value.object.get("hint") orelse return error.InvalidActPayload;
        if (hint != .string) return error.InvalidActPayload;
        var haw: std.Io.Writer.Allocating = .init(gpa);
        defer haw.deinit();
        var hs: std.json.Stringify = .{ .writer = &haw.writer, .options = .{} };
        writeActHint(&hs, id, hint.string) catch return error.OutOfMemory;
        return haw.toOwnedSlice();
    }
    // 입력 뒤 페이지가 JS 대화상자를 띄웠다(W9b③ 적대 리뷰 3 회차) — true 일 때만 싣는다. 그때는 matched 없이도(selector·ref 로 누른 것).
    const dialog = if (parsed.value.object.get("dialog")) |d| d == .bool and d.bool else false;
    // 2026-11-20 「상한 두고 알리기」: 탭 상한 알림(앱이 입력 op 의 성공에 싣는다 — `app_host_abi.withTabLimit`). 모양을 본 뒤 그대로 싣는다.
    const tab_limit = parsed.value.object.get("tab_limit");
    if (tab_limit) |t| if (!validTabLimit(t)) return error.InvalidActPayload;
    const matched_value = parsed.value.object.get("matched");
    if (matched_value == null and !dialog and tab_limit == null) return error.InvalidActPayload;
    var ref: ?[]const u8 = null;
    var name: []const u8 = "";
    if (matched_value) |matched| {
        if (matched != .object) return error.InvalidActPayload;
        const r = matched.object.get("ref") orelse return error.InvalidActPayload;
        const n = matched.object.get("name") orelse return error.InvalidActPayload;
        if (r != .string or n != .string) return error.InvalidActPayload;
        ref = r.string;
        name = n.string;
    }
    // wait 의 「같은 로케이터로 act 하면 여럿」(W9b②-3) — true 일 때만 싣는다.
    const ambiguous = if (parsed.value.object.get("ambiguous")) |a| a == .bool and a.bool else false;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    writeActMatched(&s, id, ok.bool, ref, name, ambiguous, dialog, tab_limit) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// 탭 상한 알림 한 덩어리의 모양 — `{reason:"pane"|"app", max?:N≥1, tabs?:[u64…](64 개까지), input?:true, dropped?:N≥1, other_pane?:true}`, 모르는 칸은 거절.
/// `input`·`dropped` 가운데 하나는 있어야 한다(알릴 것이 없으면 싣지 않는다).
fn validTabLimit(v: std.json.Value) bool {
    if (v != .object) return false;
    var it = v.object.iterator();
    var reason = false;
    var news = false;
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const x = kv.value_ptr.*;
        if (eq(k, "reason")) {
            if (x != .string or !(eq(x.string, "pane") or eq(x.string, "app"))) return false;
            reason = true;
        } else if (eq(k, "max") or eq(k, "dropped")) {
            if (x != .integer or x.integer < 1) return false;
            news = news or eq(k, "dropped");
        } else if (eq(k, "input") or eq(k, "other_pane")) {
            if (x != .bool or !x.bool) return false;
            news = news or eq(k, "input");
        } else if (eq(k, "tabs")) {
            if (x != .array or x.array.items.len > 64) return false;
            for (x.array.items) |t| if (t != .integer or t.integer < 0) return false;
        } else return false;
    }
    return reason and news;
}

fn writeActHint(s: *std.json.Stringify, id: cp.Id, hint: []const u8) !void {
    try beginResult(s, id);
    try s.objectField("ok");
    try s.write(false);
    try s.objectField("hint");
    try s.write(hint);
    try endResult(s);
}

fn writeActMatched(s: *std.json.Stringify, id: cp.Id, ok: bool, ref: ?[]const u8, name: []const u8, ambiguous: bool, dialog: bool, tab_limit: ?std.json.Value) !void {
    try beginResult(s, id);
    try s.objectField("ok");
    try s.write(ok);
    if (ref) |r| {
        try s.objectField("matched");
        try s.beginObject();
        try s.objectField("ref");
        try s.write(r);
        try s.objectField("name");
        try s.write(name);
        try s.endObject();
    }
    if (ambiguous) {
        try s.objectField("ambiguous");
        try s.write(true);
    }
    if (dialog) {
        try s.objectField("dialog");
        try s.write(true);
    }
    if (tab_limit) |t| { // 모양은 `validTabLimit` 이 봤다
        try s.objectField("tab_limit");
        try s.write(t);
    }
    try endResult(s);
}

/// act 결과 `{"ok":<bool>}`(click/type/scroll — ok=요소 발견+동작). Swift eval의 boolean 반환을 실는다. caller free.
pub fn serializeOkBoolResult(gpa: std.mem.Allocator, id: cp.Id, ok: bool) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    (writeOkBoolResult(&s, id, ok)) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn writeOkBoolResult(s: *std.json.Stringify, id: cp.Id, ok: bool) !void {
    try beginResult(s, id);
    try s.objectField("ok");
    try s.write(ok);
    try endResult(s);
}

// ── ② dispatchBrowser(§9.1 ②③ — 정확한 보안 순서) ─────────────────────────────────────────────────────────

/// **5e: 모든 게이트(authz·params·surface)를 통과한 인가된 browser 요청의 실행 op.** L4가 main-loop marshal
/// (§5-async deferRequest) → Swift `BrowserControl`이 `webPanels[surface_id]`의 WKWebView API를 호출한다. `arg`는
/// method별 인자(navigate=url·executeScript=`{script,args,max_result_bytes}` JSON·getUrl=빈) — `gpa` 소유 슬라이스라(파싱 arena와
/// 수명 분리) caller가 op를 소비할 때 free한다(§9.3 "arg는 cross_gpa 복사"). 응답 id/method는 L4가 완료 시
/// pending.request_bytes를 재파싱해 얻으므로(§9.3 ⑥) op엔 실행에 필요한 surface_id·method·arg만 싣는다.
pub const BrowserOp = struct {
    surface_id: u64,
    method: BrowserMethod,
    /// gpa-owned(caller가 free). navigate=url·executeScript=backend JSON·getUrl=빈("").
    arg: []const u8,
    /// null=capability가 직접 인가. non-null=pane-bound confirm grant가 인가한 op. 장기 wait revoke가 capability-origin
    /// 요청을 잘못 취소하지 않도록 provenance를 보존한다(짧은 기존 op의 실행 의미는 바꾸지 않음).
    pane_grant: ?GrantProvenance = null,
    /// capability-origin이면 실제 인가에 사용된 raw nonce의 값 복사. 장기 실행 callback에서 현재 revoke/TTL을
    /// 재검사한다. pane grant origin이면 null이다.
    capability_nonce: ?capmod.Nonce = null,
    capability_generation: ?u64 = null,
    /// executeScript가 실행 전에 예약할 선언 결과 바이트. 다른 method는 0.
    max_result_bytes: usize = 0,
};

pub const GrantProvenance = struct {
    pane: u64,
    target: u64,
    scope: capmod.ScopeClass,
    /// 인가한 grant 의 번호(`PaneGrant.id` — W9c①: Chromium 콘솔이 같은 허락으로 읽는 쪽을 알아본다). 0 은 모름.
    id: u64 = 0,
    /// `browser_storage` grant 가 인가한 호스트. 실행 직전(L4)과 Swift 가 쿠키 저장소를 만지기 직전에 대상 문서가 아직 이
    /// 호스트(또는 하위 도메인)인지 다시 본다 — dispatch 와 실행 사이에 탭이 다른 사이트로 가는 경쟁을 막는다.
    host: cpg.GrantHost = .{},
};

/// 대상 web surface 문서의 지금 호스트(collector snapshot 의 **확정 문서** 주소 — `doc_url_set` 이면 `doc_url`, 아니면 `url`; http(s) 가 아니면
/// null). 주소창의 실패 주소(오류 페이지 — 2026-11-18)는 쓰지 않는다.
pub fn targetHost(snapshot: cs.CollectorSnapshot, target_id: u64) ?[]const u8 {
    const dto = snapshot.find(target_id) orelse return null;
    return switch (dto.detail) {
        .web => |w| cpg.hostOfUrl((if (w.doc_url_set) w.doc_url else w.url) orelse return null),
        else => null,
    };
}

/// `browser.subscribe`의 인가·검증 통과 결과(5f-0b-3b): 대상 web surface + 이벤트 필터. async op이 아니라 L4가
/// SubscriberRegistry에 **동기 등록**할 지시(연결 outbound는 L4가 pending에서 가져와 주입).
pub const BrowserSubscribe = struct {
    surface_id: u64,
    filter: cev.EventFilter,
};

/// 1e-confirm-1c: 세션 cap도 pane grant도 인가 못 했으나 **valid한**(존재하는 web surface + 유효 메서드) 요청이라,
/// pane이 확인 모달로 grant받으면 통과 가능(§9.2 Model B). L4가 §5-async로 붙잡고 모달을 띄운다(1c-2) — 승인 시
/// `grants.grant(이 셋)` 후 요청 재구동, 거부 시 unauthorized. **`pane_selector`가 있을 때만** 방출(grant는 pane
/// 신원에 묶임 — self-origin 없는 caller는 prompt 대상 아님=균일 unauthorized로 접힘, prompt 스팸·§8.3 oracle 방지).
pub const GrantRequest = struct {
    pane: u64, // 요청 pane의 selector surface_id(grant 귀속)
    target: u64, // 제어 대상 web surface_id
    scope: capmod.ScopeClass, // browser | browser_storage(methodRequiredScope 판정)
};

/// dispatchBrowser 결과: 게이트 실패면 응답 바이트(`err`, gpa-owned), async op은 `op`, 동기 구독은 `subscribe`(5f-0b-3b),
/// 미grant valid 요청은 `needs_grant`(1e-confirm-1c). **정확히 하나**만 유효.
pub const BrowserDispatch = union(enum) {
    err: []u8,
    op: BrowserOp,
    subscribe: BrowserSubscribe,
    needs_grant: GrantRequest,
};

/// `browser.*` 요청 한 줄(ndjson frame, 개행 제외)을 주입 snapshot + 주입 `caller_caps`(세션 누적 cap **집합**)로 처리한다.
/// 게이트 실패면 `.err`(응답 바이트, gpa-owned), 통과면 `.op`(인가·유효한 실행 op — L4가 marshal). OOM만 error로 전파.
/// caller가 `.err` 또는 `.op.arg`를 free한다.
///
/// `caller_caps`는 라이브 서버(L4)가 소켓 세션의 각 nonce(auth.self + auth.grant 누적)를 1e `lookupByNonce`해 넘긴
/// `Capability` **집합**(빈=cap 없음, 5f-4a §9.5.6 ③ — **하나라도** 인가하면 통과, 각 cap은 single-scope 유지).
/// authz는 `requested_surface_id=target id`(cap이 이 web surface에 묶였는지), `requested_generation=cap.generation`.
/// **browser cap의 anchor는 selector(에이전트 자기 surface)가 아니라 target(제어 대상 web surface)** — dispatchAuthenticated가
/// browser.*를 이 함수로 위임하며 selector 앵커를 안 쓴다(§9.3). `now`는 TTL 판정 시각.
///
/// **보안 순서(§8.3·§9.1 ②③ — 각 단계 정확히, 모듈 헤더 §보안 불변식):**
///   1. parseMessage → request 아니면 `invalid_request`(id=null). parse 실패 → `parseFailureCode`.
///   2. parseMethod. `core != .browser`면 `method_not_found`(방어 — 라우팅상 안 옴).
///   3. `id` 파싱(params `id`=u64). 형식 오류 → `invalid_params`(authz가 target을 알아야 먼저; 형식 오류는 oracle 아님).
///   4. **authz** — 세션 cap 중 하나라도 `authorize(cap, id, cap.generation, method, now)` granted면 통과. 아니면
///      **4b. pane confirm-grant 조회**(§9.2 Model B, 1e-confirm — `grants.hasGrant(pane_selector, id, scope)`, 가법).
///      둘 다 아니면 authorized=false로 두고 **최종 판정은 순서 6**으로 미룬다(valid web surface면 needs_grant, 아니면
///      균일 `unauthorized`). deny 이유 노출 금지.
///   5. `parseBrowserMethod(method.rest)`. null(screenshot 등 5a 미구현) → `method_not_found`(authz 뒤 — 미인가
///      caller가 메서드 탐침 못 하게). subscribe는 여기서 분기(surface·authz 뒤 필터 파싱).
///   6. **surface 검증 + authz 최종 판정 — params 파싱 앞**(§8.3 oracle 방지, subscribe 분기와 동일 불변식). snapshot에서
///      `id`로 SurfaceDto 찾기: 없거나 `detail != .web`이면 `unauthorized`(존재 누설 금지·browser cap은 web 전용).
///      미grant valid(존재 web surface)면 needs_grant(확인 대기), 미인가면 균일 `unauthorized`. **미인가 caller는 여기서
///      접혀 params를 파싱당하지 않는다**(malformed params로 스키마를 탐침하는 oracle 차단).
///   7. method별 params 파싱(url/script). 오류 → `invalid_params`(인가된 caller만 도달 — oracle 아님). url/script는 gpa로 dupe(op.arg).
///   8. **op 반환(5e)** — 여기까지 통과 = 인가·유효. `BrowserOp{surface_id, method, arg(dupe)}`. L4가 실행.
pub fn dispatchBrowser(
    gpa: std.mem.Allocator,
    request_bytes: []const u8,
    snapshot: cs.CollectorSnapshot,
    caller_caps: []const capmod.Capability,
    pane_selector: ?u64,
    grants: *const cpg.PaneGrantStore,
    now: u64,
) std.mem.Allocator.Error!BrowserDispatch {
    // ── 1. parse. 실패는 JSON-RPC 관례대로 id=null 에러 응답으로 접는다(OOM만 전파). ──
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try errorResponse(gpa, .null, cp.parseFailureCode(e)) },
    };
    defer pm.deinit();

    // browser.*는 응답에 request id가 필요하므로 request만 디스패치한다(비-request → invalid_request, 1d와 동일).
    const req = switch (pm.message) {
        .request => |r| r,
        else => return .{ .err = try errorResponse(gpa, .null, .invalid_request) },
    };
    return browserOpFromRequest(gpa, req, request_bytes, snapshot, caller_caps, pane_selector, grants, now);
}

/// dispatchBrowser의 **파싱된 req** 버전(steps 2~8). `dispatchAuthenticated`(1e)가 이미 파싱한 req로 직접 호출해
/// 이중 파싱을 피한다(리뷰 [10] 정신). dispatchBrowser는 parse 후 이걸 부른다. `req.params`/`req.method` 슬라이스는
/// 호출자 parseMessage arena를 빌리므로 이 함수는 그 수명 안에서 즉시 처리하고 op.arg만 gpa-dupe로 분리한다.
pub fn browserOpFromRequest(
    gpa: std.mem.Allocator,
    req: cp.Request,
    request_bytes: []const u8,
    snapshot: cs.CollectorSnapshot,
    caller_caps: []const capmod.Capability,
    /// 요청 pane의 surface_id — 1g(§8.4)가 붙은 프로세스의 출처에서 찾은 pane(셀렉터가 아니다). pane confirm-grant 조회 키. null=pane 을 못 찾음=grant 조회 불가.
    pane_selector: ?u64,
    /// pane-bound confirm-grant 저장소(§9.2 Model B). 세션 cap이 인가 못 할 때 가법 조회(1e-confirm-1b).
    grants: *const cpg.PaneGrantStore,
    now: u64,
) std.mem.Allocator.Error!BrowserDispatch {
    // ── 2. parseMethod 라우팅(§4.1). 방어: 라우터가 browser.* 만 이 함수로 보내지만, core != browser면 거부. ──
    const method = cp.parseMethod(req.method);
    if (method.core != .browser) return .{ .err = try errorResponse(gpa, req.id, .method_not_found) };

    // ── W9b③: browser.open 은 대상 탭이 없다 — 부른 pane(1g)이 대상이다. pane 을 못 찾았으면(cap 만 든 연결 포함) 균일
    //    unauthorized, 확인 모달 없음(사용자 결정 — pane 신원만). params 는 pane 이 확인된 뒤에만 푼다(§8.3 oracle 불변식). ──
    if (eq(method.rest, "open")) {
        const caller = pane_selector orelse return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
        var target = (try tablessTarget(gpa, caller, req.params, snapshot)) orelse return .{ .err = try externalPaneMissing(gpa, req.id) };
        defer target.deinit(gpa);
        const p = parseOpenParams(target.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
        // 사용자 결정 2026-11-16(「AI 가 모든 접근」): pane 이 확인되면 묻지 않고 연다 — 같은 날의 pane 동의(#4731)를 걷었다.
        return .{ .op = .{ .surface_id = target.pane, .method = .open, .arg = try serializeOpenArg(gpa, p) } };
    }
    // ── 다운로드(사용자 결정 2026-11-17): 대상 탭이 없다 — open 과 같이 부른 pane(1g)이 있어야 한다(목록은 사용자의 파일 이름·주소다). ──
    if (eq(method.rest, "downloads") or eq(method.rest, "download")) {
        const caller = pane_selector orelse return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
        var target = (try tablessTarget(gpa, caller, req.params, snapshot)) orelse return .{ .err = try externalPaneMissing(gpa, req.id) };
        defer target.deinit(gpa);
        if (eq(method.rest, "downloads")) {
            parseDownloadsParams(target.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
            return .{ .op = .{ .surface_id = target.pane, .method = .downloads, .arg = try gpa.dupe(u8, "") } };
        }
        const p = parseDownloadParams(target.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
        return .{ .op = .{ .surface_id = target.pane, .method = .download, .arg = try serializeDownloadArg(gpa, p) } };
    }

    // ── 3. id 파싱(target web surface_id). authz(4)가 target을 알아야 하므로 먼저. 형식 오류는 surface 존재
    //       oracle이 아니라 요청 형식 오류다(session.get과 동일) → invalid_params. ──
    const target_id = readIdParam(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };

    // ── 4. authz(§8.3 균일 unauthorized — 존재검사 이전, deny 이유 절대 노출 금지). **5f-4a cap 누적**(§9.5.6 ③):
    //       세션 보유 cap 중 **하나라도** target+method를 인가하면 통과(각 cap은 single-scope이나 세션은 다중 cap 보유 —
    //       navigate=browser·getCookies=browser_storage가 각기 다른 cap으로 인가). 아무 cap도 없으면 균일 unauthorized. ──
    var authorized = false;
    var pane_grant: ?GrantProvenance = null;
    for (caller_caps) |cap| {
        switch (capmod.authorize(cap, target_id, cap.generation, req.method, now)) {
            .granted => {
                authorized = true;
                break;
            },
            .deny => {}, // 이 cap은 인가 못 함 → 다음 cap 시도(oracle 방지=이유 안 노출)
        }
    }
    // ── 4b. 1e-confirm(§9.2 Model B): 세션 cap이 인가 못 하면 **pane confirm-grant** 조회(가법 — 22차 [1] 정합).
    //       grant는 서버가 찾은 pane 신원(pane_selector — 1g)에 묶인 (pane, target, scope). scope는 methodRequiredScope로
    //       판정(browser.getCookies=browser_storage·나머지 browser.*=browser). **behavior-preserving**: grant 없으면
    //       (빈 store 포함) 기존과 동일 균일 unauthorized. needs_grant/held-request 흐름(미grant면 확인 대기)은 1e-confirm-1c. ──
    const req_scope = capmod.methodRequiredScope(req.method); // cap authz·grant 조회·needs_grant 공용(browser.*=browser|browser_storage)
    if (!authorized) {
        if (req_scope) |sc| {
            if (pane_selector) |pane| {
                // browser_storage 는 grant 호스트가 대상 문서의 지금 호스트를 덮어야 한다(사이트에 묶인 쿠키 권한). 안 덮으면
                // 아래에서 needs_grant — 모달이 새 사이트를 묻는다.
                if (grants.authorizes(pane, target_id, sc, targetHost(snapshot, target_id))) {
                    authorized = true;
                    pane_grant = .{ .pane = pane, .target = target_id, .scope = sc, .id = grants.idOf(pane, target_id, sc).?, .host = grants.hostOf(pane, target_id, sc).? };
                }
            }
        }
    }
    // **1e-confirm-1c**: 여기서 !authorized여도 **즉시 unauthorized로 접지 않는다** — 유효 메서드·존재하는 web surface면
    // needs_grant(확인 대기)를 방출해야 하므로, method 파싱(5)·surface 검증(7)까지 진행 후 최종 판정한다. authz 실패의
    // 최종 처리는 각 분기 말미(subscribe·step 8)의 `ungrantedResult`(pane 있으면 needs_grant·없으면 균일 unauthorized).
    // invalid 메서드→method_not_found·invalid surface→unauthorized는 authorized 무관하게 그대로 접힌다(oracle: 미grant도
    // 존재하는 web surface에 대해서만 prompt·나머지는 균일 err — self-authenticated pane 한정, §9.2·§8.3 트레이드오프).

    // ── 5. BrowserMethod 파싱. 5a 미구현(screenshot 등) → method_not_found(authorized 무관 — 메서드명은 공개 API라 oracle 아님). ──
    // execute_script params 사전 검증(id 길이·args wire)은 surface·authz 게이트 **뒤**(step 7)로 미룬다 — 미인가 caller가
    // malformed params로 invalid_params를 유도해 파라미터 스키마를 탐침하지 못하게(§8.3 oracle, subscribe와 같은 규율).
    const bmethod = parseBrowserMethod(method.rest) orelse return .{ .err = try errorResponse(gpa, req.id, .method_not_found) };

    // ── 5f-0b-3b: subscribe는 async op이 아니라 동기 registry 구독. 필터 파싱(6) + surface 검증(7) 후 `.subscribe` 반환
    //    (arg dupe 없음 — 필터는 값 타입). 나머지(navigate/getUrl/executeScript)는 아래 async-op 경로. ──
    if (bmethod == .subscribe) {
        // surface 검증·authz-fail을 **필터 파싱 앞**으로(1e-confirm-1c): 미인가 caller가 events 값으로 invalid_params를
        // 유도해 필터 vocabulary를 탐침 못 하게(§8.3 oracle — 20차 [0] "authz 뒤 필터 파싱" 불변식 유지). 존재 검증
        // 먼저 → 없음/비-web=unauthorized, 미grant valid=needs_grant(확인 대기), 인가됨만 필터 파싱.
        const sub_dto = snapshot.find(target_id);
        if (sub_dto == null or sub_dto.?.kind() != .web) return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
        if (unsupportedOnSurface(sub_dto.?, bmethod)) |w| return .{ .err = try unsupportedByEngineResponse(gpa, req.id, w.engine, w.controllable) };
        if (!authorized) return ungrantedResult(gpa, req.id, pane_selector, target_id, req_scope); // 미grant valid subscribe → 확인 대기(필터 미파싱)
        const filter = parseSubscribeFilter(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
        return .{ .subscribe = .{ .surface_id = target_id, .filter = filter } };
    }

    // ── 6. surface 검증 + authz 최종 판정을 **params 파싱 앞**으로(subscribe 분기와 동일 불변식 — §8.3 oracle 방지).
    //       없음/비-web → 균일 unauthorized(존재 누설 금지). 미grant valid(존재하는 web surface)면 needs_grant(확인 대기,
    //       params 미파싱 — 1e-confirm-1c). 인가된 caller만 아래 params 파싱에 도달하므로 그 형식 오류(invalid_params)는
    //       인가된 자에게만 보여 oracle이 아니다. 예전엔 이 게이트가 params 파싱 **뒤**라, 미인가 caller의 malformed params가
    //       invalid_params로 답해 파라미터 스키마를 탐침당했다(리뷰 — subscribe는 막았으나 일반 경로가 규율을 놓침). ──
    const dto = snapshot.find(target_id);
    if (dto == null or dto.?.kind() != .web) return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
    // W9-0: 엔진이 지원하지 않는 메서드는 인가 판정(`needs_grant`) **전에** 답한다(예전엔 확인 모달의 승인 뒤 실행 단계에서 실패해, 사용자가
    // 허용을 눌러도 에이전트는 실패를 받았다).
    if (unsupportedOnSurface(dto.?, bmethod)) |w| return .{ .err = try unsupportedByEngineResponse(gpa, req.id, w.engine, w.controllable) };
    // W9b②: 로케이터(`locator`)는 Chromium 만 — 키가 있는지만 본다(인가 전에는 params 값을 풀지 않는다 — §8.3 oracle 불변식).
    if (locatorUnsupported(dto.?, bmethod, req.params)) |w| return .{ .err = try unsupportedByEngineParamResponse(gpa, req.id, w.engine, w.controllable, "locator") };
    // 사용자 결정 2026-11-17(「에이전트는 사용자와 같은 힘」 A1): close 는 어느 Chromium 탭이든 — 사람의 ⌘W 처럼(떠나기 확인은 페이지가 묻는다).
    // grant 를 쓰지 않는다: 신원 판정을 지난 pane(`pane_selector` — 1g)이면 인가하고, 전권도 close 에는 grant 를 넣지 않는다(`fullAccessTarget`) — 닫지
    // 못한 close(창의 마지막 탭·떠나기 확인 대기)가 그 탭의 일곱 scope 와 네트워크 지켜보기를 켜 두던 곁 효과를 없앤다. cap 만 든 연결은 pane 이
    // 없다 — 균일 unauthorized(앱도 pane 없이는 닫지 않는다).
    if (bmethod == .close) {
        if (pane_selector) |pane| {
            // cap 으로 이미 인가됐어도 pane 을 싣는다 — 앱은 pane 이 없는 close 를 거절한다(적대 검증 R-A4).
            authorized = true;
            if (pane_grant == null) pane_grant = .{ .pane = pane, .target = target_id, .scope = .browser };
        } else if (!authorized) return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
    }
    // W9d②: 본문 기록은 네트워크 기록 위에 선다 — 그 탭의 `browser_network` grant 가 지금 문서를 덮지 않으면 본문 모달을 띄우지 않고 먼저
    // 네트워크 권한을 받으라고 답한다(본문을 허락해도 그 요청을 볼 수 없다). 끄기는 본문 권한이 없으면 모달 없이 거절한다(끌 것이 없다).
    if (!authorized and bmethod == .network_record) {
        if (pane_selector) |pane| {
            if (!grants.authorizes(pane, target_id, .browser_network, targetHost(snapshot, target_id))) return .{ .err = try needsNetworkPermission(gpa, req.id) };
            // 네트워크 grant 를 쥔 caller 다 — `on` 만 본다(끄기면 모달 없이 거절).
            if (!(parseNetworkRecordParams(req.params) catch true)) return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
        }
    }
    // W9d② 적대 리뷰 3 회차 D6: 본문 grant 로 인가됐어도 켜기는 네트워크 grant 가 지금 문서를 덮어야 한다 — 사용자가 메뉴에서 네트워크 grant 만
    // 철회하면 본문 grant 는 남는다(전에는 이 검사가 인가되지 않은 때만이라 앱까지 가서 이유 없는 실패로 답했다). 끄기는 그대로 받는다.
    if (authorized and bmethod == .network_record) {
        if (pane_selector) |pane| {
            const on = parseNetworkRecordParams(req.params) catch false; // 형식 오류는 아래 파싱이 invalid_params 로 답한다(인가된 caller)
            if (on and !grants.authorizes(pane, target_id, .browser_network, targetHost(snapshot, target_id))) return .{ .err = try needsNetworkPermission(gpa, req.id) };
        }
    }
    // W9d③: 막기도 네트워크 기록 위에 선다 — 그 탭의 `browser_network` grant 가 지금 문서를 덮지 않으면 막기 모달을 띄우지 않고 먼저 네트워크
    // 권한을 받으라고 답한다. block grant 가 없는 caller 의 `remove`·`clear`·`list`·`strict off` 는 모달 없이 거절한다(바꿀 규칙이 없다 — 묻지 않는다).
    if (bmethod == .network_block) {
        if (pane_selector) |pane| {
            const net_ok = grants.authorizes(pane, target_id, .browser_network, targetHost(snapshot, target_id));
            if (!authorized) {
                if (!net_ok) return .{ .err = try needsNetworkPermissionFor(gpa, req.id, .block) };
                if (!networkBlockWantsGrant(req.params)) return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
            } else if (!net_ok and networkBlockWantsGrant(req.params)) return .{ .err = try needsNetworkPermissionFor(gpa, req.id, .block) };
        }
    }
    // W9d④: 가짜는 세 겹 위에 선다 — 네트워크 grant 가 지금 문서를 덮어야 하고(막기와 같다), 바꾸기를 더하는 꼴(`add`·`strict on`)은 그 탭의
    // `browser` grant 도 있어야 한다(가짜 문서·스크립트는 그 사이트로서 코드를 돌린다 — `executeScript` 보다 큰 힘이 되지 않게, 계획 §13 P1-4).
    // 둘 다 모달 없이 `-32002` + 까닭. mock grant 가 없는 caller 의 `remove`·`clear`·`list`·`strict off` 는 모달 없이 거절한다.
    if (bmethod == .network_mock) {
        if (pane_selector) |pane| {
            const host = targetHost(snapshot, target_id);
            const net_ok = grants.authorizes(pane, target_id, .browser_network, host);
            const adds = networkMockWantsGrant(req.params);
            const browser_ok = grants.authorizes(pane, target_id, .browser, host);
            if (!authorized) {
                if (!net_ok) return .{ .err = try needsNetworkPermissionFor(gpa, req.id, .mock) };
                if (!adds) return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
                if (!browser_ok) return .{ .err = try needsBrowserPermission(gpa, req.id) };
            } else if (adds) {
                if (!net_ok) return .{ .err = try needsNetworkPermissionFor(gpa, req.id, .mock) };
                if (!browser_ok) return .{ .err = try needsBrowserPermission(gpa, req.id) };
            }
        }
    }
    // W9e①: 흉내는 인자를 모달 **전에** 본다(계획 §4 — 틀린 인자로 사용자에게 묻지 않는다). 대상이 있는 Chromium 탭이고 부른 pane 을 찾은
    // 뒤라(존재·엔진은 위에서 답했다) 스키마를 엿보는 길이 아니다. grant 가 없는 caller 의 `clear`·`get` 은 모달 없이 거절한다(바꿀 흉내가 없다
    // — 묻지 않는다).
    if (bmethod == .emulate) {
        if (pane_selector != null) {
            var why: ?web_osr_emulate.Why = null;
            const p = web_osr_emulate.parseParams(req.params, &why) catch return .{ .err = try emulateParamError(gpa, req.id, why) };
            if (!authorized and p.action != .set) return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
        }
    }
    // W9e②: trace 는 그 탭의 `browser_network` grant(아래 `authorized` — 이 메서드의 scope)로 인가되고, 그 탭의 `browser` grant 도 있어야 한다
    // (trace 에 그 페이지의 스크립트 표본·입력 시각이 든다 — 그 탭을 다루는 권한 위에 선다). 사용자 결정 2026-11-17 「사용자 탭 trace 열기」:
    // 그 grant 가 탭과 함께 생긴 것(에이전트가 연 탭)인지는 더 보지 않는다 — 전권이 사용자 탭·다른 pane 이 연 탭에도 둘을 넣는다. 인가되지 않았으면
    // 다른 메서드처럼 아래 `ungrantedResult`(전권이 넣지 못한 것 — 표가 꽉 찼다). 인자는 인가된 뒤 아래에서 본다.
    if (bmethod == .trace) {
        const pane = pane_selector orelse return .{ .err = try errorResponse(gpa, req.id, .unauthorized) };
        if (authorized and !grants.authorizes(pane, target_id, .browser, targetHost(snapshot, target_id))) return .{ .err = try needsBrowserPermissionForTrace(gpa, req.id) };
    }
    if (!authorized) return ungrantedResult(gpa, req.id, pane_selector, target_id, req_scope);

    // ── 7. execute_script params 사전 검증(id 길이·args wire). 이제 authorized만 도달하므로 invalid_params가 oracle 아님. ──
    if (bmethod == .execute_script and req.id == .string and req.id.string.len > execute_script_request_id_max_bytes) {
        return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
    }
    if (bmethod == .execute_script and !try validExecuteScriptArgsWire(gpa, request_bytes)) {
        return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
    }

    // ── 8. method별 params 파싱 + arg(url/script) dupe(파싱 arena와 수명 분리 — op는 pm.deinit 뒤에도 유효해야). ──
    // execute_script의 max_result_bytes는 arg 파싱(아래) 때 함께 잡아 재파싱을 피한다(이전엔 여기·op 반환·서버 재파싱 3번).
    // execute_script가 아니면 0. 여기까지 왔으면 인가·유효 web surface라 파싱 실패만 남는다.
    var exec_max_result_bytes: usize = 0;
    const arg: []const u8 = switch (bmethod) {
        .navigate => try gpa.dupe(u8, (parseNavigateParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }).url),
        .get_url => try gpa.dupe(u8, ""), // {id}만 — 인자 없음(빈 슬라이스도 dupe해 free 규약 일관)
        .get_cookies => try gpa.dupe(u8, ""), // {id}만 — Swift가 대상 surface 현재 문서 host의 쿠키를 읽음(22차 [0] host 필터, 인자 없음)
        // screenshot: rect/scale를 compact JSON으로 arg에 실어 Swift가 WKSnapshotConfiguration 구성(둘 다 부재면 `{}`=전체 뷰·기기 배율). PNG 고정.
        .screenshot => try serializeScreenshotArg(gpa, parseScreenshotOptParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        .execute_script => blk: {
            const p = parseExecuteScriptParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
            exec_max_result_bytes = p.max_result_bytes; // 아래 step 8에서 재파싱 없이 재사용
            break :blk try serializeExecuteScriptBackendArg(gpa, p.script, p.args, p.max_result_bytes);
        },
        // cookie write: 쿠키 필드를 compact JSON으로 arg에 실어 Swift가 파싱(§9.4 D4). 파싱 슬라이스는 arena를 빌리나 serialize가 owned JSON 생성.
        .set_cookie => try serializeSetCookieArg(gpa, parseSetCookieParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        .delete_cookie => try serializeDeleteCookieArg(gpa, parseDeleteCookieParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        // localStorage: get/remove arg=`{key}`, set arg=`{key,value}`(Swift가 eval 백엔드로 실행). clear는 {id}만=빈 arg.
        .get_local_storage, .remove_local_storage => try serializeKeyArg(gpa, (parseKeyParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }).key, null),
        .set_local_storage => blk: {
            const p = parseSetLocalStorageParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
            break :blk try serializeKeyArg(gpa, p.key, p.value);
        },
        .clear_storage => try gpa.dupe(u8, ""), // {id}만 — Swift가 대상 origin 데이터를 WKWebsiteDataStore로 삭제(인자 없음)
        // act(5f-2·snapshot-2): click/scroll arg=`{selector|ref}`, type arg=`{selector|ref,text}`(Swift가 eval로 실행). base browser scope.
        .click, .scroll, .hover => try serializeActArg(gpa, (parseActParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }).locator, null),
        .press => try serializePressArg(gpa, parsePressParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        .type_text => blk: {
            const p = parseTypeParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
            break :blk try serializeActArg(gpa, p.locator, p.text);
        },
        .wait => try serializeWaitArg(gpa, parseWaitParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        // snapshot(§9.5.4): interactive_only/max_depth/selector를 arg에 실어 Swift accname JS가 소비. base browser scope.
        .snapshot => try serializeSnapshotArg(gpa, parseSnapshotParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        // console(§9.5.9): clear 플래그를 arg에 실어 Swift가 pull(서버 버퍼 반환 + clear면 비움). base browser scope.
        .console => try serializeConsoleArg(gpa, parseConsoleParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        .back, .forward, .reload, .close, .show => try gpa.dupe(u8, ""), // {id}만
        // W9c②: 대화상자 — 보기는 {id}만, 답하기는 `{accept, text?, dialog?}`.
        .dialog => blk: {
            parseDialogParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
            break :blk try gpa.dupe(u8, "");
        },
        .handle_dialog => try serializeHandleDialogArg(gpa, parseHandleDialogParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        // 권한 요청(사용자 결정 2026-11-18) — 보기는 {id}만, 답하기는 `{answer, request?}`.
        .permissions => blk: {
            parsePermissionsParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) };
            break :blk try gpa.dupe(u8, "");
        },
        .permission => try serializePermissionArg(gpa, parsePermissionParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        // W9c③: 업로드 — `{선택자 필드, files}`. 파일 열기·검사·사본은 실행 계층이 맡는다(여기서 인가된 것은 「그 탭을 다뤄도 된다」 뿐이다 —
        // 2026-11-16 전에는 실행 계층이 매번 확인 모달도 띄웠다).
        .upload => blk: {
            var why: UploadParamsWhy = .{};
            const p = parseUploadParams(req.params, &why) catch return .{ .err = try cp.serializeError(gpa, req.id, .invalid_params, why.text() orelse cp.ErrorCode.invalid_params.defaultMessage(), null) };
            break :blk try serializeUploadArg(gpa, p);
        },
        // W9d①: 네트워크 — 목록은 거르기 JSON, 자세히는 `{req}`.
        .network => try serializeNetworkArg(gpa, parseNetworkParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        .network_request => try serializeNetworkRequestArg(gpa, parseNetworkRequestParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }),
        // W9d②: 본문 기록 — `{on}`.
        .network_record => try std.fmt.allocPrint(gpa, "{{\"on\":{}}}", .{parseNetworkRecordParams(req.params) catch return .{ .err = try errorResponse(gpa, req.id, .invalid_params) }}),
        // W9d③: 막기 — 패턴은 정규형으로(거절은 `-32602` + `data.reason`·`data.index`).
        .network_block => blk: {
            var why: BlockParamWhy = .{};
            var norm_buf: [ws_net_block.max_rules][ws_net_block.max_pattern_bytes]u8 = undefined;
            const p = parseNetworkBlockParams(req.params, &why, &norm_buf) catch return .{ .err = try blockParamError(gpa, req.id, &why) };
            break :blk try serializeNetworkBlockArg(gpa, &p);
        },
        // W9e①: 흉내 — 정규형 인자(앱이 같은 파서로 다시 푼다). cap 으로 인가된 caller(부른 pane 없음)는 여기서 처음 푼다.
        .emulate => blk: {
            var why: ?web_osr_emulate.Why = null;
            const p = web_osr_emulate.parseParams(req.params, &why) catch return .{ .err = try emulateParamError(gpa, req.id, why) };
            break :blk try web_osr_emulate.serializeArg(gpa, &p);
        },
        // W9e②: trace — 정규형 인자(앱이 같은 파서로 다시 푼다).
        .trace => blk: {
            var why: ?web_osr_trace.Why = null;
            const p = web_osr_trace.parseParams(req.params, &why) catch return .{ .err = try traceParamError(gpa, req.id, why) };
            break :blk try web_osr_trace.serializeArg(gpa, p);
        },
        // W9d④: 가짜 — 패턴은 정규형, 응답은 허용 목록·상태·content_type·본문 검사(거절은 `-32602` + `data.reason`·`data.index`·`data.header`).
        .network_mock => blk: {
            var why: MockParamWhy = .{};
            var norm_buf: [ws_net_block.max_pattern_bytes]u8 = undefined;
            var p = parseNetworkMockParams(gpa, req.params, &why, &norm_buf) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .err = try mockParamError(gpa, req.id, &why) },
            };
            defer p.deinit(gpa);
            break :blk try serializeNetworkMockArg(gpa, &p);
        },
        .subscribe => unreachable, // 위에서 이미 분기
        .open, .downloads, .download => unreachable, // 위(id 파싱 앞)에서 이미 분기
    };
    // arg는 이제 gpa-owned. surface·authz는 step 6에서 이미 접혔으므로(op 반환만 남음) 여기서 free할 실패 경로가 없다
    // — 파싱 실패는 switch 각 arm이 arg 할당 전 return하고, 여기 도달하면 곧장 op에 arg 소유권을 넘긴다.

    // ── 9. op 반환(5e·L4 marshal). 여기까지 = 인가·존재하는 web surface·유효 params. ──
    const max_result_bytes = exec_max_result_bytes; // 위 arg 파싱서 이미 잡음(execute_script 아니면 0)
    return .{ .op = .{
        .surface_id = target_id,
        .method = bmethod,
        .arg = arg,
        .pane_grant = pane_grant,
        .max_result_bytes = max_result_bytes,
    } };
}

/// 실행 전 aggregate 예산 부족. 정확한 사용량은 load oracle이 되므로 노출하지 않는다.
pub fn serializeResourceBusy(gpa: std.mem.Allocator, request_bytes: []const u8, resource: []const u8) std.mem.Allocator.Error![]u8 {
    return serializeResourceBusyMessage(gpa, request_bytes, resource, cp.ErrorCode.resource_busy.defaultMessage());
}

/// `serializeResourceBusy` 에 까닭을 말하는 메시지를 단 판(W9c③ 적대 리뷰 5 회차 — 앞선 업로드의 파일 읽기가 멈춰 새 업로드를 받지 않을 때: 다시
/// 해도 그 읽기가 풀릴 때까지 같고 maru 를 다시 띄워야 풀릴 수 있다는 것을 말하지 않으면 에이전트가 하염없이 다시 부른다). 코드·data 꼴은 같다.
pub fn serializeResourceBusyMessage(gpa: std.mem.Allocator, request_bytes: []const u8, resource: []const u8, message: []const u8) std.mem.Allocator.Error![]u8 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "resource", .{ .string = resource });
    try data.put(gpa, "retryable", .{ .bool = true });
    return cp.serializeError(gpa, req.id, .resource_busy, message, .{ .object = data });
}

/// 인가 실패한 **valid**(유효 메서드·존재 web surface) browser 요청의 최종 판정(1e-confirm-1c). `pane_selector`가 있으면
/// `needs_grant`(pane이 확인 모달로 grant받을 수 있음), 없으면(self-origin 없는 caller) 균일 `unauthorized`. `req_scope`
/// null(방어 — browser.*는 항상 non-null)도 unauthorized. grant는 pane 신원에 묶이므로 pane 없이는 prompt 불가.
fn ungrantedResult(gpa: std.mem.Allocator, id: cp.Id, pane_selector: ?u64, target: u64, req_scope: ?capmod.ScopeClass) std.mem.Allocator.Error!BrowserDispatch {
    if (pane_selector) |pane| {
        if (req_scope) |sc| return .{ .needs_grant = .{ .pane = pane, .target = target, .scope = sc } };
    }
    return .{ .err = try errorResponse(gpa, id, .unauthorized) };
}

/// **전권(사용자 결정 2026-11-16)**: 이 요청이 전권 grant(`control_pane_grant.fullAccessPlan`)를 넣을 탭 — `browser.*` 이고 탭을 대상으로 하며(`list`·
/// `open` 은 탭이 없다, `close` 는 grant 를 쓰지 않는다 — 2026-11-17) `id` 가 스냅샷의 **제어할 수 있는** web surface 인 요청의 그 id. 형식이 틀렸거나 없는 id·터미널·markdown 패널이면 null —
/// 아무것도 넣지 않고 디스패치가 지금처럼 답한다(§8.3 균일 응답 — 없는 id 에 표가 바뀌지 않으니 존재 oracle 이 생기지 않는다). L4 가 신원 판정을
/// 지난 pane(`browser_pane`)이 있을 때만 부른다.
pub fn fullAccessTarget(gpa: std.mem.Allocator, request_bytes: []const u8, snapshot: cs.CollectorSnapshot) std.mem.Allocator.Error!?u64 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return null,
    };
    const method = cp.parseMethod(req.method);
    // close 는 grant 없이 인가한다(위 dispatch — 2026-11-17 A1) — 닫지 못한 close 가 전권을 남기지 않게.
    if (method.core != .browser or eq(method.rest, "list") or eq(method.rest, "open") or eq(method.rest, "close")) return null;
    const id = readIdParam(req.params) catch return null;
    const dto = snapshot.find(id) orelse return null;
    return switch (dto.detail) {
        .web => |w| if (w.controllable) id else null,
        else => null,
    };
}

test "전권 대상: 제어할 수 있는 web 탭을 가리키는 browser.* 만 — list·open·close·터미널·markdown·없는 id·틀린 꼴·다른 네임스페이스는 null" {
    const a = testing.allocator;
    const click = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":12,\"selector\":\"h1\"}}";
    try testing.expectEqual(@as(?u64, 12), try fullAccessTarget(a, click, fx_engine));
    const cookies = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}";
    try testing.expectEqual(@as(?u64, 11), try fullAccessTarget(a, cookies, fx_engine));
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.list\",\"params\":{\"id\":12}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"https://e.test/\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"id\":12}}", // 틀린 open(dispatch 가 invalid_params) — 남의 탭에 grant 를 넣지 않는다
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.close\",\"params\":{\"id\":12}}", // close 는 grant 없이(2026-11-17 A1 — 닫지 못한 close 가 전권을 남기지 않게)
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":10,\"selector\":\"h1\"}}", // 터미널
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":13,\"selector\":\"h1\"}}", // markdown
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":14,\"selector\":\"h1\"}}", // 파일 HTML 뷰
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":99,\"selector\":\"h1\"}}", // 없는 id
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":\"12\"}}", // 틀린 꼴
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session.get\",\"params\":{\"id\":12}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"browser.click\",\"params\":{\"id\":12}}", // 알림(요청 아님)
        "not json",
    }) |req| try testing.expectEqual(@as(?u64, null), try fullAccessTarget(a, req, fx_engine));
}

/// 전권 grant 표(`control_pane_grant.max_grants` — pane·탭 쌍 64 개)가 찼다 — `-32603`, `reason:"grants_full"`. 신원 판정을 지난 pane 이라 숨길
/// 것이 없다(균일 unauthorized 가 아니다 — 에이전트가 「권한이 없다」 로 읽고 사용자에게 묻지 않게). 탭을 닫으면 자리가 난다.
pub fn serializeGrantsFull(gpa: std.mem.Allocator, request_bytes: []const u8) std.mem.Allocator.Error![]u8 {
    var pm = cp.parseMessage(gpa, request_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    defer pm.deinit();
    const req = switch (pm.message) {
        .request => |r| r,
        else => return errorResponse(gpa, .null, .internal_error),
    };
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = "grants_full" });
    return cp.serializeError(gpa, req.id, .internal_error, "maru keeps browser access for at most 64 pane-and-tab pairs and they are all in use — ask the user to close tabs that are no longer needed or to choose Revoke All in the Browser Grants menu, then retry", .{ .object = data });
}

/// W9d②: 본문 기록 전에 네트워크 권한이 없다 — `-32002` 에 `data.reason:"needs_network_permission"`(확인 모달 없이).
fn needsNetworkPermission(gpa: std.mem.Allocator, id: cp.Id) std.mem.Allocator.Error![]u8 {
    return needsNetworkPermissionFor(gpa, id, .record);
}

/// W9d②·③·④: 네트워크 권한이 먼저 — 무엇을 하려 했는지 메시지에(본문 기록·요청 막기·가짜 응답).
fn needsNetworkPermissionFor(gpa: std.mem.Allocator, id: cp.Id, what: enum { record, block, mock }) std.mem.Allocator.Error![]u8 {
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = "needs_network_permission" });
    const message = switch (what) {
        .record => "recording response bodies needs this tab's network permission first — run maru browser network on this tab",
        .block => "blocking requests needs this tab's network permission first — run maru browser network on this tab",
        .mock => "mocking responses needs this tab's network permission first — run maru browser network on this tab",
    };
    return cp.serializeError(gpa, id, .unauthorized, message, .{ .object = data });
}

/// W9d④: 가짜 응답 전에 그 탭의 제어 권한(`browser` grant — 그 탭에서 스크립트를 돌리는 권한)이 없다 — `-32002` 에
/// `data.reason:"needs_browser_permission"`(확인 모달 없이). 가짜 문서·스크립트는 그 사이트로서 코드를 돌린다(계획 §13 P1-4).
fn needsBrowserPermission(gpa: std.mem.Allocator, id: cp.Id) std.mem.Allocator.Error![]u8 {
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(gpa);
    try data.put(gpa, "reason", .{ .string = "needs_browser_permission" });
    return cp.serializeError(gpa, id, .unauthorized, "mocking responses runs code as this site — it needs this tab's control permission first (any browser command on this tab asks for it, e.g. maru browser get-url)", .{ .object = data });
}

/// 코드의 default message로 에러 응답 한 줄을 만든다(1a `serializeError` 재사용). 편의 wrapper(1d와 동일).
/// 대상 탭이 없는 op(`browser.open`·다운로드)의 pane. pane 안 호출자는 부른 pane 이다(params 그대로 — `pane` 키는 각 파서가 모르는 키로
/// 거절한다). 외부 호출자(XC2 — `control_external_token.caller_id`)는 부른 pane 이 없어 요청의 `pane`(살아 있는 터미널 surface)을 쓰고,
/// 그 키를 뺀 params 를 파서에 넘긴다(docs/plans/external-control-token.md 「인가」). 없거나 살아 있는 터미널이 아니면 null.
const TablessTarget = struct {
    pane: u64,
    params: ?std.json.Value,
    rest: ?std.json.ObjectMap = null,

    fn deinit(self: *TablessTarget, gpa: std.mem.Allocator) void {
        if (self.rest) |*m| m.deinit(gpa);
    }
};

fn tablessTarget(gpa: std.mem.Allocator, caller: u64, params: ?std.json.Value, snapshot: cs.CollectorSnapshot) std.mem.Allocator.Error!?TablessTarget {
    if (caller != external_token.caller_id) return .{ .pane = caller, .params = params };
    const obj = if (params) |p| switch (p) {
        .object => |o| o,
        else => return null,
    } else return null;
    const pane: u64 = switch (obj.get("pane") orelse return null) {
        .integer => |v| if (v > 0) @intCast(v) else return null,
        else => return null,
    };
    const surface = snapshot.find(pane) orelse return null;
    if (surface.kind() != .terminal) return null;
    var rest: std.json.ObjectMap = .empty;
    errdefer rest.deinit(gpa);
    var it = obj.iterator();
    while (it.next()) |e| if (!eq(e.key_ptr.*, "pane")) try rest.put(gpa, e.key_ptr.*, e.value_ptr.*);
    return .{ .pane = pane, .params = if (rest.count() == 0) null else .{ .object = rest }, .rest = rest };
}

fn externalPaneMissing(gpa: std.mem.Allocator, id: cp.Id) std.mem.Allocator.Error![]u8 {
    return cp.serializeError(gpa, id, .invalid_params, "External caller must name a live terminal pane in params.pane", null);
}

fn errorResponse(gpa: std.mem.Allocator, id: cp.Id, code: cp.ErrorCode) std.mem.Allocator.Error![]u8 {
    return cp.serializeError(gpa, id, code, code.defaultMessage(), null);
}

// ══ ③ 테스트(헤드리스, Linux CI 포함 — 순수 로직·소켓/WKWebView 0) ═══════════════════════════════════════════
const testing = std.testing;
const wm = @import("window_membership.zig");

// fake collector snapshot: 창 1 = {10 terminal, 11 web(browser·untrusted)}. dispatchBrowser는 snapshot.find(id)만
// 쓰고 windows는 안 보지만(authz는 cap이 권위), CollectorSnapshot 계약상 windows를 채워 realism을 둔다.
const fx_surfaces = [_]cs.SurfaceDto{
    .{ .surface_id = 10, .title = "shell", .window = 1, .detail = .{ .terminal = .{ .at_prompt = .unknown } } },
    .{ .surface_id = 11, .title = "browser", .window = 1, .detail = .{ .web = .{ .url = "https://example/", .panel_kind = .browser, .loading = false, .trust = .untrusted, .controllable = true } } },
};
const fx_ids = [_]u64{ 10, 11 };
const fx_windows = [_]wm.WindowMembershipSnapshot{
    .{ .window_id = 1, .window_kind = .normal, .surface_ids = &fx_ids },
};
const fx: cs.CollectorSnapshot = .{ .surfaces = &fx_surfaces, .windows = &fx_windows };

// 유효 browser cap(web surface 11에 묶임). generation 0.
fn browserCap(sid: u64) capmod.Capability {
    return .{ .surface_id = sid, .generation = 0, .scope = .browser };
}

// 5f-4c: browser_storage cap(getCookies 전용 scope, §9.4 D5). browserCap과 surface는 같고 scope만 다르다.
fn browserStorageCap(sid: u64) capmod.Capability {
    return .{ .surface_id = sid, .generation = 0, .scope = .browser_storage };
}

// 5f-4a: 단일 cap(또는 null)을 dispatchBrowser의 cap **집합** 슬라이스로(누적 시그니처 테스트 어댑터). 슬라이스는 `buf`
// 수명 안에서만 유효(호출 중). null=빈 집합=cap 없음.
fn capsSlice(buf: *[1]capmod.Capability, cap: ?capmod.Capability) []const capmod.Capability {
    if (cap) |c| {
        buf[0] = c;
        return buf[0..1];
    }
    return &.{};
}

// 1e-confirm-1b: grant 없는 테스트용 빈 store(불변 공유). cap-only 경로는 pane grant 조회가 항상 false라 기존 동작 보존.
const no_grants: cpg.PaneGrantStore = .{};

// 게이트 실패(.err) 기대 — 응답 바이트(호출자 free). .op면 op.arg free 후 실패. cap-only(pane_selector=null·빈 grant).
fn dispatchErr(bytes: []const u8, cap: ?capmod.Capability) ![]u8 {
    var buf: [1]capmod.Capability = undefined;
    switch (try dispatchBrowser(testing.allocator, bytes, fx, capsSlice(&buf, cap), null, &no_grants, 0)) {
        .err => |e| return e,
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedErrGotOp;
        },
        .subscribe => return error.ExpectedErrGotSubscribe, // 이 헬퍼는 subscribe 요청 안 씀(navigate 등)
        .needs_grant => return error.ExpectedErrGotNeedsGrant, // pane_selector=null이라 needs_grant 안 나옴(균일 unauthorized로 접힘)
    }
}
// 게이트 통과(.op) 기대 — op(호출자 op.arg free). .err면 free 후 실패. cap-only(pane_selector=null·빈 grant).
fn dispatchOp(bytes: []const u8, cap: ?capmod.Capability) !BrowserOp {
    var buf: [1]capmod.Capability = undefined;
    switch (try dispatchBrowser(testing.allocator, bytes, fx, capsSlice(&buf, cap), null, &no_grants, 0)) {
        .op => |op| return op,
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOpGotErr;
        },
        .subscribe => return error.ExpectedOpGotSubscribe,
        .needs_grant => return error.ExpectedOpGotNeedsGrant,
    }
}

// 응답 바이트의 에러 코드를 뽑는다(성공이면 실패 단언).
fn errCode(wire: []const u8) !i64 {
    var pm = try cp.parseMessage(testing.allocator, wire);
    defer pm.deinit();
    try testing.expect(pm.message == .response);
    return pm.message.response.err.?.code;
}

// 응답 바이트의 에러 message를 뽑아 dupe(호출자 free). oracle: deny 이유가 message에 안 실림 확인용.
fn errMessage(wire: []const u8) ![]u8 {
    var pm = try cp.parseMessage(testing.allocator, wire);
    defer pm.deinit();
    try testing.expect(pm.message == .response);
    return testing.allocator.dupe(u8, pm.message.response.err.?.message);
}

// 자주 쓰는 요청 바이트.
const req_navigate_11 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":11,\"url\":\"https://a/\"}}";

// ── 1) cap 없음(null) → unauthorized ──
test "dispatchBrowser: cap 없음(null) → 균일 unauthorized(-32002)" {
    const wire = try dispatchErr(req_navigate_11, null);
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
    // oracle: message는 균일 "Unauthorized"(deny 이유 노출 없음).
    const msg = try errMessage(wire);
    defer testing.allocator.free(msg);
    try testing.expectEqualStrings("Unauthorized", msg);
}

// ── 2) scope != browser → unauthorized(scope_insufficient가 균일 접힘) ──
test "dispatchBrowser: cap.scope가 browser 아님(metadata/lifecycle) → 균일 unauthorized" {
    // metadata cap(surface 11에 묶였지만 scope가 browser 아님) → authorize scope_insufficient → unauthorized.
    {
        const meta_cap: capmod.Capability = .{ .surface_id = 11, .generation = 0, .scope = .{ .metadata = .self } };
        const wire = try dispatchErr(req_navigate_11, meta_cap);
        defer testing.allocator.free(wire);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
    }
    // lifecycle cap도 마찬가지.
    {
        const life_cap: capmod.Capability = .{ .surface_id = 11, .generation = 0, .scope = .lifecycle };
        const wire = try dispatchErr(req_navigate_11, life_cap);
        defer testing.allocator.free(wire);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
    }
}

// ── 3) surface 불일치(web cap이 다른 surface) → unauthorized(surface_mismatch 균일) ──
test "dispatchBrowser: cap.surface_id != target id → 균일 unauthorized" {
    // browser cap이 surface 99에 묶였는데 target은 11 → authorize surface_mismatch → unauthorized.
    const wire = try dispatchErr(req_navigate_11, browserCap(99));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
}

// ── 4) revoked / expired → unauthorized ──
test "dispatchBrowser: revoked cap → 균일 unauthorized" {
    var cap = browserCap(11);
    cap.revoked = true;
    const wire = try dispatchErr(req_navigate_11, cap);
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
}

test "dispatchBrowser: expired cap(now>=exp) → 균일 unauthorized" {
    var cap = browserCap(11);
    cap.expires_at = 100;
    // now=100 >= exp=100 → expired → unauthorized(균일, .err).
    switch (try dispatchBrowser(testing.allocator, req_navigate_11, fx, &[_]capmod.Capability{cap}, null, &no_grants, 100)) {
        .err => |wire| {
            defer testing.allocator.free(wire);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedErrGotOp;
        },
        .subscribe => unreachable, // navigate 요청이라 subscribe 안 옴
        .needs_grant => unreachable, // cap 있으니(만료 판정 대상) needs_grant 아님·pane=null
    }
    // 대조: now=99 < exp면 만료 아님 → 게이트 통과해 **op**라야 이 테스트가 만료를 실제로 검사.
    switch (try dispatchBrowser(testing.allocator, req_navigate_11, fx, &[_]capmod.Capability{cap}, null, &no_grants, 99)) {
        .op => |op| testing.allocator.free(op.arg),
        .err => |wire| {
            testing.allocator.free(wire);
            return error.ExpectedOpGotErr;
        },
        .subscribe => unreachable,
        .needs_grant => unreachable, // cap 유효(now<exp) → .op·pane=null
    }
}

// ── 5) 유효 browser cap + web surface target → **op 반환**(5e). 모든 게이트 통과 = 인가·유효한 실행 op.
test "dispatchBrowser: 유효 browser cap + web surface → BrowserOp{surface_id, navigate, url}(5e)" {
    const op = try dispatchOp(req_navigate_11, browserCap(11));
    defer testing.allocator.free(op.arg);
    try testing.expectEqual(@as(u64, 11), op.surface_id);
    try testing.expectEqual(BrowserMethod.navigate, op.method);
    try testing.expectEqualStrings("https://a/", op.arg); // navigate arg = url
    // getUrl은 arg 빈("").
    const op_url = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"browser.getUrl\",\"params\":{\"id\":11}}", browserCap(11));
    defer testing.allocator.free(op_url.arg);
    try testing.expectEqual(BrowserMethod.get_url, op_url.method);
    try testing.expectEqualStrings("", op_url.arg);
    // executeScript arg = Swift backend가 그대로 소비할 expression/args/cap JSON.
    const op_js = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"Promise.resolve(args[0])\",\"args\":[\"document.title\"]}}", browserCap(11));
    defer testing.allocator.free(op_js.arg);
    try testing.expectEqual(BrowserMethod.execute_script, op_js.method);
    const parsed_arg = try std.json.parseFromSlice(std.json.Value, testing.allocator, op_js.arg, .{});
    defer parsed_arg.deinit();
    try testing.expectEqualStrings("Promise.resolve(args[0])", parsed_arg.value.object.get("script").?.string);
    try testing.expectEqualStrings("document.title", parsed_arg.value.object.get("args").?.array.items[0].string);
    try testing.expectEqual(execute_script_default_max_result_bytes, op_js.max_result_bytes);
}

// ── 5f-0b-3b: browser.subscribe — async op이 아니라 동기 `.subscribe`(surface + 필터). L4가 registry 등록. ──
test "dispatchBrowser(5f-0b-3b): 유효 browser cap + web surface → .subscribe{surface, filter}" {
    // events 없음 → 전체 필터.
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.subscribe\",\"params\":{\"id\":11}}", fx, &[_]capmod.Capability{browserCap(11)}, null, &no_grants, 0)) {
        .subscribe => |s| {
            try testing.expectEqual(@as(u64, 11), s.surface_id);
            try testing.expect(s.filter.wants(.navigated) and s.filter.wants(.load_state) and s.filter.wants(.dialog)); // all
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedSubscribeGotOp;
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedSubscribeGotErr;
        },
        .needs_grant => return error.ExpectedSubscribeGotNeedsGrant, // cap 있으니 .subscribe(pane=null)
    }
    // events=["navigated","dialog"] → 그 둘만(loadState 제외).
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"browser.subscribe\",\"params\":{\"id\":11,\"events\":[\"navigated\",\"dialog\"]}}", fx, &[_]capmod.Capability{browserCap(11)}, null, &no_grants, 0)) {
        .subscribe => |s| {
            try testing.expect(s.filter.wants(.navigated) and s.filter.wants(.dialog));
            try testing.expect(!s.filter.wants(.load_state)); // 필터됨
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedSubscribe;
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedSubscribe;
        },
        .needs_grant => return error.ExpectedSubscribe,
    }
}

test "dispatchBrowser(5f-0b-3b): subscribe 미지 event 이름 → invalid_params(인가된 caller만 — authz 뒤)" {
    const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.subscribe\",\"params\":{\"id\":11,\"events\":[\"bogus\"]}}", browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(wire));
}

test "dispatchBrowser(5f-0b-3b): subscribe도 cap 없으면 균일 unauthorized(§8.3 — 필터 파싱 이전)" {
    const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.subscribe\",\"params\":{\"id\":11,\"events\":[\"bogus\"]}}", null);
    defer testing.allocator.free(wire);
    // cap 없음 → authz(step 4)서 unauthorized. bogus event도 안 노출(필터 파싱은 authz 뒤라 도달 안 함) = oracle 방지.
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
}

test "dispatchBrowser(5f-0b-3b): subscribe events:[] 빈 배열 → invalid_params(silent 무한대기 트랩 방지, 20차 [0])" {
    const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.subscribe\",\"params\":{\"id\":11,\"events\":[]}}", browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(wire));
}

test "dispatchBrowser(5f-0b-3b): subscribe events 중복 이름 → dedup되어 정상 .subscribe(길이 제한 없음, 20차 [1])" {
    // navigated 6회 반복(EventKind 5종보다 많음) — 옛 고정 5-버퍼면 invalid_params였으나 마스크 누적은 dedup해 정상.
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.subscribe\",\"params\":{\"id\":11,\"events\":[\"navigated\",\"navigated\",\"navigated\",\"navigated\",\"navigated\",\"navigated\"]}}", fx, &[_]capmod.Capability{browserCap(11)}, null, &no_grants, 0)) {
        .subscribe => |s| {
            try testing.expect(s.filter.wants(.navigated));
            try testing.expect(!s.filter.wants(.dialog)); // navigated만
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedSubscribe;
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedSubscribeGotErr;
        },
        .needs_grant => return error.ExpectedSubscribeGotNeedsGrant,
    }
}

// ── 5f-4c: browser.getCookies — D5 browser_storage scope 게이트(핵심). ──
test "dispatchBrowser(5f-4c): browser_storage cap + getCookies → BrowserOp{get_cookies, arg=빈}" {
    // getCookies는 methodRequiredScope=browser_storage(D5) → browser_storage cap이 인가 → op(arg 없음, {id}만).
    const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}", browserStorageCap(11));
    defer testing.allocator.free(op.arg);
    try testing.expectEqual(@as(u64, 11), op.surface_id);
    try testing.expectEqual(BrowserMethod.get_cookies, op.method);
    try testing.expectEqualStrings("", op.arg);
}

test "dispatchBrowser(5f-4c) D5 게이트: browser cap은 getCookies 불인가 → 균일 unauthorized(쿠키=별도 scope)" {
    // base browser cap으로 getCookies 시도 → authorize scope_insufficient(browser != browser_storage) → unauthorized.
    // D5 핵심: 페이지를 몰 수 있는 cap이 쿠키(인증 토큰)까지 자동으로 새지 않는다.
    const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}", browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
}

test "dispatchBrowser(5f-4c) D5 대칭: browser_storage cap은 navigate 불인가 → 균일 unauthorized(single-scope)" {
    // 역방향: storage cap으로 navigate 시도 → browser_storage != browser → unauthorized. 각 cap은 single-scope라
    // 세션이 둘 다 쓰려면 cap 2개 누적(§9.5.6 ③ auth.grant — 5f-4a).
    const wire = try dispatchErr(req_navigate_11, browserStorageCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
}

// ── 1e-confirm-1b: pane confirm-grant 합성 — cap 없어도 pane grant가 인가(§9.2 Model B, 가법). ──
// cap 0개 + pane_selector + grant store로 dispatchBrowser 호출하는 어댑터.
fn dispatchGrant(bytes: []const u8, pane: ?u64, grants: *const cpg.PaneGrantStore) !BrowserDispatch {
    return dispatchBrowser(testing.allocator, bytes, fx, &.{}, pane, grants, 0);
}

// 1e-confirm-1c: needs_grant 기대(+ pane·target·scope 확인). .err/.op/.subscribe면 실패(+정리).
fn expectNeedsGrant(bytes: []const u8, pane: ?u64, grants: *const cpg.PaneGrantStore, want_target: u64, want_scope: capmod.ScopeClass) !void {
    switch (try dispatchGrant(bytes, pane, grants)) {
        .needs_grant => |g| {
            try testing.expectEqual(pane.?, g.pane);
            try testing.expectEqual(want_target, g.target);
            try testing.expectEqual(want_scope, g.scope);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedNeedsGrantGotErr;
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedNeedsGrantGotOp;
        },
        .subscribe => return error.ExpectedNeedsGrantGotSubscribe,
    }
}

test "W9c①: pane grant 로 인가된 op 은 그 grant 의 번호를 싣는다 — 철회 뒤 다시 허용하면 다른 번호" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 5, .target = 9, .scope = .browser }); // 번호가 1 이 아니게 앞에 하나
    try grants.grant(.{ .pane = 5, .target = 11, .scope = .browser });
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.console\",\"params\":{\"id\":11}}";
    var first: u64 = 0;
    for (0..2) |round| {
        switch (try dispatchGrant(req, 5, &grants)) {
            .op => |op| {
                defer testing.allocator.free(op.arg);
                try testing.expectEqual(BrowserMethod.console, op.method);
                try testing.expectEqual(grants.idOf(5, 11, .browser).?, op.pane_grant.?.id);
                try testing.expect(op.pane_grant.?.id != 0);
                if (round == 0) first = op.pane_grant.?.id else try testing.expect(op.pane_grant.?.id != first);
            },
            .err => |e| {
                testing.allocator.free(e);
                return error.ExpectedOpGotErr;
            },
            .subscribe => return error.ExpectedOp,
            .needs_grant => return error.ExpectedOpGotNeedsGrant,
        }
        grants.revoke(5, 11, .browser);
        try grants.grant(.{ .pane = 5, .target = 11, .scope = .browser });
    }
}

test "dispatchBrowser(1e-confirm-1b): cap 없어도 pane grant가 browser.navigate 인가(가법)" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 5, .target = 11, .scope = .browser }); // pane 5 → web surface 11, browser
    // pane 5의 navigate(target 11) → cap 0개지만 grant가 인가 → .op.
    switch (try dispatchGrant(req_navigate_11, 5, &grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(@as(u64, 11), op.surface_id);
            try testing.expectEqual(BrowserMethod.navigate, op.method);
            try testing.expectEqual(@as(u64, 5), op.pane_grant.?.pane);
            try testing.expectEqual(@as(u64, 11), op.pane_grant.?.target);
            try testing.expectEqual(capmod.ScopeClass.browser, op.pane_grant.?.scope);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOpGotErr;
        },
        .subscribe => return error.ExpectedOp,
        .needs_grant => return error.ExpectedOpGotNeedsGrant, // grant 있으니 .op(needs_grant 아님)
    }
}

// 1e-confirm-1c: 미grant(pane 있음·존재 web surface·유효 메서드)면 **needs_grant**(확인 대기). pane_selector 없거나
// surface가 없음/비-web이면 균일 unauthorized(oracle: prompt는 self-authenticated pane + 존재 web surface에만).
test "dispatchBrowser(1e-confirm-1c): 미grant valid 요청은 needs_grant, pane 없음/비-web은 unauthorized" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 5, .target = 11, .scope = .browser }); // pane 5만 grant 보유
    // 다른 pane(6): 그 pane엔 grant 없음 but valid → needs_grant{pane 6, target 11, browser}(pane 6이 확인받을 수 있음).
    try expectNeedsGrant(req_navigate_11, 6, &grants, 11, .browser);
    // scope 불일치: pane 5의 browser grant로 getCookies(browser_storage 요구) → 미grant → needs_grant{browser_storage}.
    try expectNeedsGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}", 5, &grants, 11, .browser_storage);
    // pane_selector null(self-origin 없음) → grant 대상 아님 → 균일 unauthorized(needs_grant 아님·prompt 스팸 방지).
    {
        const w = (try dispatchGrant(req_navigate_11, null, &grants)).err;
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(w));
    }
    // 미grant + **terminal surface(10, 비-web)** → surface 검증서 unauthorized(needs_grant 아님 — 존재하는 web에만 prompt).
    {
        const w = (try dispatchGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":10,\"url\":\"u\"}}", 6, &grants)).err;
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(w));
    }
}

test "dispatchBrowser(1e-confirm-1b): browser_storage grant는 getCookies만 인가·navigate는 needs_grant(scope 대칭)" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 5, .target = 11, .scope = .browser_storage, .host = cpg.GrantHost.init("example") }); // fixture 문서 https://example/ 에서 허용
    // getCookies(browser_storage) → 인가 → .op. provenance 가 허용 호스트를 싣는다(실행 직전 재확인용).
    switch (try dispatchGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}", 5, &grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.get_cookies, op.method);
            try testing.expectEqualStrings("example", op.pane_grant.?.host.slice());
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOpGotErr;
        },
        .subscribe => return error.ExpectedOp,
        .needs_grant => return error.ExpectedOpGotNeedsGrant,
    }
    // navigate(browser) → storage grant로는 미grant(scope 불일치) → needs_grant{browser}(pane 5 확인 대기).
    try expectNeedsGrant(req_navigate_11, 5, &grants, 11, .browser);
}

test "dispatchBrowser(쿠키 권한은 사이트에): 다른 호스트에서 허용한 browser_storage grant 는 이 문서에 통하지 않는다 — needs_grant" {
    // 허용한 뒤 탭이 https://example/ 로 옮겨졌다(fixture) — 허용 호스트 github.com 이 덮지 않는다.
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 5, .target = 11, .scope = .browser_storage, .host = cpg.GrantHost.init("github.com") });
    try expectNeedsGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}", 5, &grants, 11, .browser_storage);
    try expectNeedsGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.clearStorage\",\"params\":{\"id\":11}}", 5, &grants, 11, .browser_storage);
    // 부모 도메인에서 허용했으면 통한다(하위 도메인 포함 — 사용자 결정).
    var parent: cpg.PaneGrantStore = .{};
    try parent.grant(.{ .pane = 5, .target = 11, .scope = .browser_storage, .host = cpg.GrantHost.init("EXAMPLE") });
    switch (try dispatchGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}", 5, &parent)) {
        .op => |op| testing.allocator.free(op.arg),
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOpGotErr;
        },
        .subscribe => return error.ExpectedOp,
        .needs_grant => return error.ExpectedOpGotNeedsGrant,
    }
}

test "targetHost: web surface 의 http(s) 호스트만 — 없는 surface·비 web 은 null" {
    try testing.expectEqualStrings("example", targetHost(fx, 11).?);
    try testing.expect(targetHost(fx, 10) == null); // terminal
    try testing.expect(targetHost(fx, 99) == null);
}

test "targetHost(2026-11-18): Chromium 탭이 오류 페이지면 주소창의 실패 주소(url)가 아니라 확정 문서 주소(doc_url)의 호스트 — 페이지가 실패 이동으로 고른 호스트에 grant 가 묶이지 않는다" {
    const web = struct {
        fn dto(url: ?[]const u8, doc: ?[]const u8, set: bool) cs.SurfaceDto {
            return .{ .surface_id = 21, .title = "t", .window = 1, .detail = .{ .web = .{ .url = url, .doc_url = doc, .doc_url_set = set, .panel_kind = .browser, .trust = .untrusted, .engine = .chromium, .controllable = true } } };
        }
    };
    const shown_failed = [_]cs.SurfaceDto{web.dto("https://bank.test:1/", "https://a.test/page", true)};
    try testing.expectEqualStrings("a.test", targetHost(.{ .surfaces = &shown_failed, .windows = &fx_windows }, 21).?);
    // 확정 문서가 아직 없다(첫 이동이 실패) — 호스트 없음(실패 주소로 넘어가지 않는다).
    const first_failed = [_]cs.SurfaceDto{web.dto("https://bank.test:1/", null, true)};
    try testing.expect(targetHost(.{ .surfaces = &first_failed, .windows = &fx_windows }, 21) == null);
    // WebKit 탭(`doc_url_set` 거짓)은 그대로 `url`.
    const webkit = [_]cs.SurfaceDto{web.dto("https://w.test/", null, false)};
    try testing.expectEqualStrings("w.test", targetHost(.{ .surfaces = &webkit, .windows = &fx_windows }, 21).?);
}

// ── 6) 유효 cap + browser.screenshot(5f-1) → BrowserOp{screenshot, arg={}} ── screenshot도 browser scope, rect/scale 없으면 빈 옵션 `{}`.
test "dispatchBrowser(5f-1): 유효 browser cap + web surface → BrowserOp{screenshot, arg={}}" {
    // screenshot=browser.* → methodRequiredScope=.browser → authz granted → op(op_kind=5). Swift takeSnapshot→chunk 경로.
    const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.screenshot\",\"params\":{\"id\":11}}", browserCap(11));
    defer testing.allocator.free(op.arg);
    try testing.expectEqual(@as(u64, 11), op.surface_id);
    try testing.expectEqual(BrowserMethod.screenshot, op.method);
    try testing.expectEqualStrings("{}", op.arg); // rect/scale 부재 → 빈 옵션 객체(Swift가 전체 뷰·기기 배율)
}

// D5 대칭(방어): browser_storage cap은 screenshot 불인가(screenshot=browser scope). single-scope 유지 확인.
test "dispatchBrowser(5f-1) D5: browser_storage cap은 screenshot 불인가 → 균일 unauthorized" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.screenshot\",\"params\":{\"id\":11}}";
    const wire = try dispatchErr(req, browserStorageCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
}

// 22차 리뷰 [1]: `parseBrowserMethod(rest) orelse method_not_found`(step 5) 경로 — screenshot 구현 후 dispatch 레벨
//   테스트가 사라졌다(옛 "screenshot 미구현→method_not_found"를 op 테스트로 교체). 모르는 메서드(예 `browser.pdf`)는 에이전트가
//   부르면 method_not_found여야 한다(authorized 무관 — 메서드명은 공개 API라 oracle 아님). 유효 cap이어도 이 접힘을 확인해 복원.
//   (back/forward/reload 는 W9b① 에서 구현됐다 — 아래 시험이 WebKit 탭의 -32008 을 본다.)
test "dispatchBrowser: 유효 cap + 미구현 browser 메서드(pdf) → method_not_found(-32601)" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.pdf\",\"params\":{\"id\":11}}";
    const wire = try dispatchErr(req, browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.method_not_found)), try errCode(wire));
}

test "dispatchBrowser: WebKit 탭의 back·forward·reload·hover·press 는 cap 이 있어도 -32008(W9b① — Chromium 전용, WebKit 은 걷어낼 예정)" {
    for ([_][]const u8{ "back", "forward", "reload", "hover", "press" }) |m| {
        var buf: [128]u8 = undefined;
        const req = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.{s}\",\"params\":{{\"id\":11}}}}", .{m});
        const wire = try dispatchErr(req, browserCap(11));
        defer testing.allocator.free(wire);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(wire));
    }
}

// ── 7) 유효 cap + navigate params에 url 없음 → invalid_params ──
test "dispatchBrowser: 유효 cap + navigate params에 url 없음 → invalid_params(-32602)" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":11}}";
    const wire = try dispatchErr(req, browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(wire));
}

// ── §8.3 oracle: 미인가 caller는 params가 malformed여도 invalid_params가 아니라 균일 unauthorized여야 한다. 위 테스트와
//    같은 malformed 요청이라도 cap이 없으면(미인가) surface·authz 게이트에서 접혀 params를 파싱당하지 않는다 — 미인가
//    caller가 malformed params/args로 파라미터 스키마를 탐침하는 oracle 차단(params 파싱을 authz 뒤로 옮긴 수정; subscribe
//    분기의 규율을 일반 경로에도 적용). 예전엔 params 파싱이 authz 앞이라 invalid_params가 새 스키마가 노출됐다(리뷰). ──
test "dispatchBrowser §8.3: 미인가 caller의 malformed params/args는 invalid_params가 아니라 균일 unauthorized(oracle 차단)" {
    // navigate: url 없음(위 테스트와 동일한 malformed navigate params) + cap 없음 → invalid_params가 아니라 unauthorized.
    {
        const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":11}}", null);
        defer testing.allocator.free(wire);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
        const msg = try errMessage(wire);
        defer testing.allocator.free(msg);
        try testing.expectEqualStrings("Unauthorized", msg); // 균일(deny 사유·존재 미노출)
    }
    // executeScript: args wire 부적합(unsafe integer -0). 인가됐다면 invalid_params(args wire 사전검증)지만, 미인가면 그
    // 사전검증 이전에 균일 unauthorized여야 한다(사전검증도 authz 뒤로 이동).
    {
        const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"1\",\"args\":[-0]}}", null);
        defer testing.allocator.free(wire);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
    }
}

// ── 8) 유효 cap + target이 terminal surface(cap도 그 terminal id에 묶임) → unauthorized(surface 검증 detail!=.web) ──
test "dispatchBrowser: target이 terminal surface면 authz 통과해도 surface 검증서 균일 unauthorized" {
    // cap이 terminal surface 10에 묶임(browser scope) → authorize granted(surface·scope 일치). 그러나 10은
    // terminal(detail=.terminal)이라 순서 7의 web 검증서 거부. browser cap은 web surface 전용(방어).
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":10,\"url\":\"https://a/\"}}";
    const wire = try dispatchErr(req, browserCap(10));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
    // oracle: 여기도 균일 "Unauthorized"(terminal이라는 이유·존재를 노출하지 않음).
    const msg = try errMessage(wire);
    defer testing.allocator.free(msg);
    try testing.expectEqualStrings("Unauthorized", msg);
}

// ── 8b) §8.3 oracle: 모든 authz deny가 **바이트 동일** unauthorized(deny 이유·존재가 응답으로 안 샘) ──
test "dispatchBrowser §8.3: cap 부재·scope 불충족·surface 불일치·revoked가 전부 바이트 동일 unauthorized" {
    // 같은 요청 바이트(=같은 request id echo)에 서로 다른 deny 사유의 cap을 넣으면, 응답이 **바이트 동일**해야
    // deny 이유가 응답으로 새지 않는다(§8.3 균일 unauthorized oracle). 전부 순서 4에서 접힌다.
    const w_null = try dispatchErr(req_navigate_11, null); // cap 부재
    defer testing.allocator.free(w_null);
    const w_scope = try dispatchErr(req_navigate_11, capmod.Capability{ .surface_id = 11, .generation = 0, .scope = .{ .metadata = .self } }); // scope 불충족
    defer testing.allocator.free(w_scope);
    const w_surface = try dispatchErr(req_navigate_11, browserCap(99)); // surface 불일치
    defer testing.allocator.free(w_surface);
    var revoked = browserCap(11);
    revoked.revoked = true;
    const w_revoked = try dispatchErr(req_navigate_11, revoked); // revoked
    defer testing.allocator.free(w_revoked);

    try testing.expectEqualStrings(w_null, w_scope);
    try testing.expectEqualStrings(w_null, w_surface);
    try testing.expectEqualStrings(w_null, w_revoked);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(w_null));
}

// ── 9a) parse/method 파서 단위 ──
test "parseBrowserMethod: 구현된 browser method 인식, 미지는 null" {
    try testing.expectEqual(BrowserMethod.navigate, parseBrowserMethod("navigate").?);
    try testing.expectEqual(BrowserMethod.get_url, parseBrowserMethod("getUrl").?);
    try testing.expectEqual(BrowserMethod.execute_script, parseBrowserMethod("executeScript").?);
    try testing.expectEqual(BrowserMethod.get_cookies, parseBrowserMethod("getCookies").?); // 5f-4c
    try testing.expectEqual(BrowserMethod.screenshot, parseBrowserMethod("screenshot").?); // 5f-1
    try testing.expectEqual(BrowserMethod.set_cookie, parseBrowserMethod("setCookie").?); // cookie write
    try testing.expectEqual(BrowserMethod.delete_cookie, parseBrowserMethod("deleteCookie").?);
    try testing.expectEqual(BrowserMethod.get_local_storage, parseBrowserMethod("getLocalStorage").?); // localStorage/clear
    try testing.expectEqual(BrowserMethod.set_local_storage, parseBrowserMethod("setLocalStorage").?);
    try testing.expectEqual(BrowserMethod.remove_local_storage, parseBrowserMethod("removeLocalStorage").?);
    try testing.expectEqual(BrowserMethod.clear_storage, parseBrowserMethod("clearStorage").?);
    try testing.expectEqual(BrowserMethod.click, parseBrowserMethod("click").?); // act 5f-2
    try testing.expectEqual(BrowserMethod.type_text, parseBrowserMethod("type").?);
    try testing.expectEqual(BrowserMethod.scroll, parseBrowserMethod("scroll").?);
    try testing.expectEqual(BrowserMethod.wait, parseBrowserMethod("wait").?);
    // W9b①: 방문 기록(Chromium 전용 — 엔진 판정은 dispatch 가 한다).
    try testing.expectEqual(BrowserMethod.back, parseBrowserMethod("back").?);
    try testing.expectEqual(BrowserMethod.forward, parseBrowserMethod("forward").?);
    try testing.expectEqual(BrowserMethod.reload, parseBrowserMethod("reload").?);
    try testing.expectEqual(BrowserMethod.hover, parseBrowserMethod("hover").?); // W9b①b-2
    try testing.expectEqual(BrowserMethod.press, parseBrowserMethod("press").?);
    // 미구현/미지 → null.
    try testing.expect(parseBrowserMethod("goBack") == null);
    try testing.expect(parseBrowserMethod("refresh") == null); // 옛 문서 표의 이름 — reload 다
    try testing.expect(parseBrowserMethod("get_url") == null); // snake_case는 wire 이름 아님(camelCase 엄수)
    try testing.expect(parseBrowserMethod("") == null);
    // parseMethod("browser.navigate").rest가 곧 parseBrowserMethod 입력임을 확인(1a와 결합).
    try testing.expectEqual(BrowserMethod.navigate, parseBrowserMethod(cp.parseMethod("browser.navigate").rest).?);
    try testing.expectEqual(BrowserMethod.execute_script, parseBrowserMethod(cp.parseMethod("browser.executeScript").rest).?);
}

// ── 9b) params 파서 단위(유효·오류) ──
test "params 파서: navigate·getUrl·executeScript expression와 args 유효/오류" {
    // 유효 파싱은 파싱된 Value에서 슬라이스를 빌리므로 pm(arena) 안에서 검증한다.
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":11,\"url\":\"https://a/b\"}}");
        defer pm.deinit();
        const p = try parseNavigateParams(pm.message.request.params);
        try testing.expectEqual(@as(u64, 11), p.id);
        try testing.expectEqualStrings("https://a/b", p.url);
    }
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getUrl\",\"params\":{\"id\":7}}");
        defer pm.deinit();
        const p = try parseGetUrlParams(pm.message.request.params);
        try testing.expectEqual(@as(u64, 7), p.id);
    }
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.executeScript\",\"params\":{\"id\":3,\"script\":\"Promise.resolve(args[0]+1)\",\"args\":[41,{\"ok\":true}]}}");
        defer pm.deinit();
        const p = try parseExecuteScriptParams(pm.message.request.params);
        try testing.expectEqual(@as(u64, 3), p.id);
        try testing.expectEqualStrings("Promise.resolve(args[0]+1)", p.script);
        try testing.expectEqual(@as(usize, 2), p.args.len);
        try testing.expectEqual(@as(i64, 41), p.args[0].integer);
        try testing.expect(p.args[1].object.get("ok").?.bool);
        try testing.expectEqual(execute_script_default_max_result_bytes, p.max_result_bytes);
    }
    // 오류: url 없음, id 비정수, script 비문자열, params 부재/비객체.
    try testing.expectError(error.InvalidParams, parseNavigateParamsFromWire("{\"id\":11}")); // url 없음
    try testing.expectError(error.InvalidParams, parseNavigateParamsFromWire("{\"id\":\"x\",\"url\":\"u\"}")); // id 비정수
    try testing.expectError(error.InvalidParams, parseNavigateParamsFromWire("{\"id\":-1,\"url\":\"u\"}")); // id 음수
    try testing.expectError(error.InvalidParams, parseExecuteScriptParamsFromWire("{\"id\":3,\"script\":5}")); // script 비문자열
    try testing.expectError(error.InvalidParams, parseExecuteScriptParamsFromWire("{\"id\":3,\"script\":\"x\",\"args\":{}}"));
    try testing.expectError(error.InvalidParams, parseExecuteScriptParamsFromWire("{\"id\":3,\"script\":\"x\",\"args\":[9007199254740992]}"));
    try testing.expectError(error.InvalidParams, parseExecuteScriptParamsFromWire("{\"id\":3,\"script\":\"x\",\"args\":[9007199254740993.0]}"));
    try testing.expectError(error.InvalidParams, parseExecuteScriptParamsFromWire("{\"id\":3,\"script\":\"x\",\"args\":[9.007199254740993e15]}"));
    try testing.expectError(error.InvalidParams, parseExecuteScriptParamsFromWire("{\"id\":3,\"script\":\"x\",\"args\":[1e400]}"));
    try testing.expectError(error.InvalidParams, parseExecuteScriptParamsFromWire("{\"id\":3,\"script\":\"x\",\"max_result_bytes\":0}"));
    try testing.expectError(error.InvalidParams, parseExecuteScriptParamsFromWire("{\"id\":3,\"script\":\"x\",\"max_result_bytes\":268435457}"));
    try testing.expectError(error.InvalidParams, parseGetUrlParamsFromWire("{}")); // id 없음
}

test "executeScript args wire: float-form unsafe integer, negative zero, depth 129 거부" {
    const prefix = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.executeScript\",\"params\":{\"id\":3,\"script\":\"args\",\"args\":";
    const suffix = "}}";
    for ([_][]const u8{
        "[9007199254740993.0]",
        "[9.007199254740993e15]",
        "[-0]",
        "[-0.0]",
        "[-1e-400]",
        "[1e-400]",
    }) |args| {
        const wire = try std.mem.concat(testing.allocator, u8, &.{ prefix, args, suffix });
        defer testing.allocator.free(wire);
        try testing.expect(!try validExecuteScriptArgsWire(testing.allocator, wire));
    }
    const safe = try std.mem.concat(testing.allocator, u8, &.{ prefix, "[9007199254740991,9.007199254740991e15,0,0.5]", suffix });
    defer testing.allocator.free(safe);
    try testing.expect(try validExecuteScriptArgsWire(testing.allocator, safe));

    for ([_]struct { nesting: usize, valid: bool }{
        // 첫 `[`는 args 컨테이너라 depth에 포함하지 않는다. 그 안의 단일 arg가 128중첩이면 허용, 129면 거부.
        .{ .nesting = execute_script_args_max_depth + 1, .valid = true },
        .{ .nesting = execute_script_args_max_depth + 2, .valid = false },
    }) |case| {
        var deep: std.ArrayList(u8) = .empty;
        defer deep.deinit(testing.allocator);
        try deep.appendSlice(testing.allocator, prefix);
        try deep.appendNTimes(testing.allocator, '[', case.nesting);
        try deep.append(testing.allocator, '0');
        try deep.appendNTimes(testing.allocator, ']', case.nesting);
        try deep.appendSlice(testing.allocator, suffix);
        try testing.expectEqual(case.valid, try validExecuteScriptArgsWire(testing.allocator, deep.items));
    }
}

// params-only wire(객체 한 줄)를 파싱해 각 파서에 넘기는 테스트 헬퍼(arena 수명 안에서 파서 실행).
fn parseNavigateParamsFromWire(params_json: []const u8) !NavigateParams {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, params_json, .{});
    defer parsed.deinit();
    return parseNavigateParams(parsed.value);
}
fn parseGetUrlParamsFromWire(params_json: []const u8) !GetUrlParams {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, params_json, .{});
    defer parsed.deinit();
    return parseGetUrlParams(parsed.value);
}
fn parseExecuteScriptParamsFromWire(params_json: []const u8) !ExecuteScriptParams {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, params_json, .{});
    defer parsed.deinit();
    return parseExecuteScriptParams(parsed.value);
}

// ── 9c) result 직렬화 단위(navigate {ok:true}·getUrl {url}·executeScript {result}) ──
test "result 직렬화: navigate {ok:true} — 완결 JSON-RPC 응답 한 줄" {
    const wire = try serializeNavigateResult(testing.allocator, .{ .number = 5 });
    defer testing.allocator.free(wire);
    try testing.expect(std.mem.indexOfScalar(u8, wire, '\n') == null); // 한 줄 불변식
    var pm = try cp.parseMessage(testing.allocator, wire);
    defer pm.deinit();
    try testing.expect(pm.message == .response);
    try testing.expect(cp.idEql(pm.message.response.id, .{ .number = 5 }));
    const result = pm.message.response.result.?.object;
    try testing.expect(result.get("ok").?.bool == true);
}

test "result 직렬화: getUrl {url} — url 문자열이 result에 실린다" {
    const wire = try serializeGetUrlResult(testing.allocator, .{ .number = 6 }, "https://x/y");
    defer testing.allocator.free(wire);
    var pm = try cp.parseMessage(testing.allocator, wire);
    defer pm.deinit();
    const result = pm.message.response.result.?.object;
    try testing.expectEqualStrings("https://x/y", result.get("url").?.string);
}

test "result 직렬화: executeScript {result:<value>} — 불투명 JSON 반환값이 실린다" {
    const wire = try serializeExecuteScriptResult(testing.allocator, .{ .number = 7 }, .{ .integer = 42 });
    defer testing.allocator.free(wire);
    var pm = try cp.parseMessage(testing.allocator, wire);
    defer pm.deinit();
    const result = pm.message.response.result.?.object;
    try testing.expectEqual(@as(i64, 42), result.get("result").?.integer);
}

test "result 직렬화(5f-4c): getCookies {cookies:[...]} — Swift JSON 배열이 구조화 embed(문자열 wrap 아님)" {
    // Swift가 준 쿠키 JSON 배열을 파싱해 result.cookies에 **진짜 배열**로 실린다(이중 파싱 불요).
    const cookies_json = "[{\"name\":\"sid\",\"value\":\"abc\",\"domain\":\"x.test\",\"path\":\"/\",\"secure\":true,\"httpOnly\":false}]";
    const wire = try serializeGetCookiesResult(testing.allocator, .{ .number = 9 }, cookies_json);
    defer testing.allocator.free(wire);
    try testing.expect(std.mem.indexOfScalar(u8, wire, '\n') == null); // 한 줄 불변식
    var pm = try cp.parseMessage(testing.allocator, wire);
    defer pm.deinit();
    const arr = pm.message.response.result.?.object.get("cookies").?.array; // 문자열이 아니라 배열
    try testing.expectEqual(@as(usize, 1), arr.items.len);
    const c0 = arr.items[0].object;
    try testing.expectEqualStrings("sid", c0.get("name").?.string);
    try testing.expectEqualStrings("abc", c0.get("value").?.string);
    try testing.expect(c0.get("secure").?.bool);
    // 빈 배열도 정상(쿠키 0개).
    const wire_empty = try serializeGetCookiesResult(testing.allocator, .{ .number = 1 }, "[]");
    defer testing.allocator.free(wire_empty);
    var pm2 = try cp.parseMessage(testing.allocator, wire_empty);
    defer pm2.deinit();
    try testing.expectEqual(@as(usize, 0), pm2.message.response.result.?.object.get("cookies").?.array.items.len);
}

test "result 직렬화(5f-4c): getCookies malformed/비-배열 payload → InvalidCookiesJson(Swift 버그 방어)" {
    try testing.expectError(error.InvalidCookiesJson, serializeGetCookiesResult(testing.allocator, .{ .number = 1 }, "{not json"));
    try testing.expectError(error.InvalidCookiesJson, serializeGetCookiesResult(testing.allocator, .{ .number = 1 }, "{\"cookies\":1}")); // 객체=비배열
    try testing.expectError(error.InvalidCookiesJson, serializeGetCookiesResult(testing.allocator, .{ .number = 1 }, "\"str\"")); // 문자열=비배열
}

// ── 10) dispatch 라우팅 엣지: 비-browser 메서드·비-request·malformed ──
test "dispatchBrowser: core != browser 방어 → method_not_found" {
    // 라우터가 browser.* 만 보내지만 방어적으로 확인 — session.get이 여기 오면 method_not_found.
    const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session.get\",\"params\":{\"id\":11}}", browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.method_not_found)), try errCode(wire));
}

test "dispatchBrowser: 비-request(notification)·malformed·id 형식오류" {
    // notification(id 없음) → invalid_request.
    {
        const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"method\":\"browser.navigate\",\"params\":{\"id\":11,\"url\":\"u\"}}", browserCap(11));
        defer testing.allocator.free(wire);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_request)), try errCode(wire));
    }
    // malformed JSON → parse_error(id=null).
    {
        const wire = try dispatchErr("{not json", browserCap(11));
        defer testing.allocator.free(wire);
        var pm = try cp.parseMessage(testing.allocator, wire);
        defer pm.deinit();
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.parse_error)), pm.message.response.err.?.code);
        try testing.expect(pm.message.response.id == .null);
    }
    // id 형식오류(비정수)는 authz 이전이라 invalid_params(surface oracle 아님). cap 유효여도 형식이 먼저.
    {
        const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":\"x\",\"url\":\"u\"}}", browserCap(11));
        defer testing.allocator.free(wire);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(wire));
    }
}

// 5e-2b: serializeBrowserResponse — L4 completion이 request_bytes 재파싱해 method별 result/error를 실는다.
test "serializeBrowserResponse: navigate ok·getUrl url·executeScript result·error(id·method 재파싱)" {
    // navigate ok → {result:{ok:true}}, request id echo(7).
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"browser.navigate\",\"params\":{\"id\":11,\"url\":\"u\"}}", true, "");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expect(pm.message.response.err == null);
        try testing.expect(pm.message.response.result.?.object.get("ok").?.bool);
        try testing.expect(cp.idEql(pm.message.response.id, .{ .number = 7 }));
    }
    // getUrl ok → {result:{url:<result>}}.
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getUrl\",\"params\":{\"id\":11}}", true, "https://x/y");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqualStrings("https://x/y", pm.message.response.result.?.object.get("url").?.string);
    }
    // executeScript ok → 구조화 JSON 결과를 그대로 embed한다.
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"document.title\"}}", true, "\"My Page\"");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqualStrings("My Page", pm.message.response.result.?.object.get("result").?.string);
    }
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"({a:1})\"}}", true, "{\"a\":1}");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqual(@as(i64, 1), pm.message.response.result.?.object.get("result").?.object.get("a").?.integer);
    }
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"bad\"}}", true, "not-json");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), pm.message.response.err.?.code);
    }
    // 요청별 max_result_bytes는 완료 경로에서 실제 JSON bytes에 적용된다.
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"1\",\"max_result_bytes\":1}}", true, "123");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        const err = pm.message.response.err.?;
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.result_too_large)), err.code);
        try testing.expectEqual(@as(i64, 1), err.data.?.object.get("limit_bytes").?.integer);
        try testing.expectEqual(@as(i64, 2), err.data.?.object.get("observed_bytes_at_least").?.integer);
    }
    // ok=false → internal_error + result를 message로.
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":11,\"url\":\"u\"}}", false, "webView not found");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), pm.message.response.err.?.code);
        try testing.expectEqualStrings("webView not found", pm.message.response.err.?.message);
    }
    // 5f-4c: getCookies ok → {result:{cookies:[...]}}(Swift JSON 배열을 result 재파싱해 embed).
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}", true, "[{\"name\":\"sid\",\"value\":\"v\"}]");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        const arr = pm.message.response.result.?.object.get("cookies").?.array;
        try testing.expectEqualStrings("sid", arr.items[0].object.get("name").?.string);
    }
    // 5f-4c: getCookies ok지만 payload malformed(Swift 버그) → internal_error(균일, oracle 아님).
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}", true, "{not an array");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), pm.message.response.err.?.code);
    }
}

test "executeScript length-only errors retain string JSON-RPC id ownership through serialization" {
    const request = "{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"1\",\"max_result_bytes\":8}}";
    const too_large = try serializeExecuteScriptObservedTooLarge(testing.allocator, request, 9);
    defer testing.allocator.free(too_large);
    var parsed_too_large = try cp.parseMessage(testing.allocator, too_large);
    defer parsed_too_large.deinit();
    try testing.expectEqualStrings("req-1", parsed_too_large.message.response.id.string);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.result_too_large)), parsed_too_large.message.response.err.?.code);

    const inline_wire = try serializeExecuteScriptInlineTooLarge(testing.allocator, request);
    defer testing.allocator.free(inline_wire);
    var parsed_inline = try cp.parseMessage(testing.allocator, inline_wire);
    defer parsed_inline.deinit();
    try testing.expectEqualStrings("req-1", parsed_inline.message.response.id.string);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.payload_too_large)), parsed_inline.message.response.err.?.code);
}

// ── 9d) screenshot(5f-1) chunk-streaming 직렬화·metadata·감지 단위(§9.5.7) ──

// 최소 유효 PNG 헤더(시그니처 8B + IHDR: len 13·"IHDR"·width 800·height 600). pngDimensions는 24B만 읽는다.
const test_png_800x600 = [_]u8{
    0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, // 시그니처
    0x00, 0x00, 0x00, 0x0d, // IHDR length=13
    'I',  'H',  'D',  'R',
    0x00, 0x00, 0x03, 0x20, // width=800(BE)
    0x00, 0x00, 0x02, 0x58, // height=600(BE)
};

test "serializeScreenshotChunk: notification(capture_id·seq·base64), 한 줄·프레임<1MB, 라운드트립" {
    const raw = "\x89PNG\x0d\x0a\x1a\x0a raw bytes \xff\x00\xfe"; // 비-UTF8 포함 임의 바이너리
    const w = try serializeScreenshotChunk(testing.allocator, 42, 3, raw);
    defer testing.allocator.free(w);
    try testing.expect(std.mem.indexOfScalar(u8, w, '\n') == null); // 한 줄(ndjson frame 경계)
    try testing.expect(w.len < 1024 * 1024); // default_max_frame 미만
    var pm = try cp.parseMessage(testing.allocator, w);
    defer pm.deinit();
    const note = pm.message.notification; // id 없음 = notification
    try testing.expectEqualStrings(screenshot_chunk_method, note.method);
    const params = note.params.?.object;
    try testing.expectEqual(@as(i64, 42), params.get("capture_id").?.integer);
    try testing.expectEqual(@as(i64, 3), params.get("seq").?.integer);
    try testing.expectEqualStrings("base64", params.get("encoding").?.string);
    // data는 raw의 base64 — 디코드해 원문 복원(임의 바이트 안전 증명).
    const b64 = params.get("data").?.string;
    const decoder = std.base64.standard.Decoder;
    const decoded = try testing.allocator.alloc(u8, try decoder.calcSizeForSlice(b64));
    defer testing.allocator.free(decoded);
    try decoder.decode(decoded, b64);
    try testing.expectEqualSlices(u8, raw, decoded);
}

test "serializeScreenshotChunk: 512KiB raw 조각도 프레임<1MB(base64 팽창 여유)" {
    const raw = try testing.allocator.alloc(u8, screenshot_chunk_bytes); // 512KiB
    defer testing.allocator.free(raw);
    @memset(raw, 0xAB);
    const w = try serializeScreenshotChunk(testing.allocator, 1, 0, raw);
    defer testing.allocator.free(w);
    try testing.expect(w.len < 1024 * 1024); // 683KiB base64 + JSON 오버헤드 < 1MiB
}

test "serializeExecuteScriptChunk: request/result id·seq·base64-json과 frame 상한" {
    const raw = "{\"한글\":true}";
    const wire = try serializeExecuteScriptChunk(testing.allocator, .{ .number = 12 }, 99, 0, raw);
    defer testing.allocator.free(wire);
    try testing.expect(wire.len < cp.default_max_frame);
    var pm = try cp.parseMessage(testing.allocator, wire);
    defer pm.deinit();
    const p = pm.message.notification.params.?.object;
    try testing.expectEqual(@as(i64, 12), p.get("request_id").?.integer);
    try testing.expectEqual(@as(i64, 99), p.get("result_id").?.integer);
    try testing.expectEqual(@as(i64, 0), p.get("seq").?.integer);
    try testing.expectEqualStrings("base64-json", p.get("encoding").?.string);
    const oversized = try testing.allocator.alloc(u8, execute_script_chunk_bytes + 1);
    defer testing.allocator.free(oversized);
    try testing.expectError(error.ChunkTooLarge, serializeExecuteScriptChunk(testing.allocator, .{ .number = 1 }, 1, 0, oversized));
}

test "serializeResultChunk(§9.5.10): method-generic — snapshot은 browser.snapshotChunk, executeScript delegate는 executeScriptChunk 유지" {
    const raw = "{\"tree\":[{\"role\":\"button\"}]}";
    // snapshot 메서드로 직렬화 → browser.snapshotChunk notification, body는 동일(request_id/result_id/seq/base64-json).
    {
        const wire = try serializeResultChunk(testing.allocator, cp.browser_snapshot_chunk_method, .{ .number = 7 }, 3, 1, raw);
        defer testing.allocator.free(wire);
        try testing.expect(wire.len < cp.default_max_frame);
        var pm = try cp.parseMessage(testing.allocator, wire);
        defer pm.deinit();
        try testing.expectEqualStrings("browser.snapshotChunk", pm.message.notification.method);
        const p = pm.message.notification.params.?.object;
        try testing.expectEqual(@as(i64, 7), p.get("request_id").?.integer);
        try testing.expectEqual(@as(i64, 3), p.get("result_id").?.integer);
        try testing.expectEqual(@as(i64, 1), p.get("seq").?.integer);
        // base64 라운드트립.
        const b64 = p.get("data").?.string;
        const dec = try testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(b64));
        defer testing.allocator.free(dec);
        try std.base64.standard.Decoder.decode(dec, b64);
        try testing.expectEqualSlices(u8, raw, dec);
    }
    // executeScript delegate는 여전히 executeScriptChunk(byte-identical 유지 — 무회귀).
    {
        const wire = try serializeExecuteScriptChunk(testing.allocator, .{ .number = 7 }, 3, 1, raw);
        defer testing.allocator.free(wire);
        var pm = try cp.parseMessage(testing.allocator, wire);
        defer pm.deinit();
        try testing.expectEqualStrings("browser.executeScriptChunk", pm.message.notification.method);
    }
}

test "serializeExecuteScriptBackendArg: expression과 args와 page byte cap을 손실 없이 전달" {
    const args = [_]std.json.Value{ .{ .integer = 41 }, .{ .string = "한글" } };
    const wire = try serializeExecuteScriptBackendArg(testing.allocator, "Promise.resolve(args[0]+1)", &args, 1234);
    defer testing.allocator.free(wire);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("Promise.resolve(args[0]+1)", parsed.value.object.get("script").?.string);
    try testing.expectEqual(@as(i64, 41), parsed.value.object.get("args").?.array.items[0].integer);
    try testing.expectEqualStrings("한글", parsed.value.object.get("args").?.array.items[1].string);
    try testing.expectEqual(@as(i64, 1234), parsed.value.object.get("max_result_bytes").?.integer);
}

test "executeScript script-error: typed data와 32 KiB frame 상한, malformed fallback" {
    const request = "{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"1\"}}";
    const payload = "{\"kind\":\"serialization\",\"name\":\"TypeError\",\"message\":\"cycle\",\"stack\":\"s\",\"diagnostics_truncated\":false}";
    const wire = try serializeExecuteScriptScriptError(testing.allocator, request, payload);
    defer testing.allocator.free(wire);
    try testing.expect(wire.len <= execute_script_error_frame_max_bytes);
    var parsed = try cp.parseMessage(testing.allocator, wire);
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.script_error)), parsed.message.response.err.?.code);
    try testing.expectEqualStrings("serialization", parsed.message.response.err.?.data.?.object.get("kind").?.string);

    const malformed = try serializeExecuteScriptScriptError(testing.allocator, request, "[]");
    defer testing.allocator.free(malformed);
    var fallback = try cp.parseMessage(testing.allocator, malformed);
    defer fallback.deinit();
    const data = fallback.message.response.err.?.data.?.object;
    try testing.expectEqualStrings("execution", data.get("kind").?.string);
    try testing.expect(data.get("diagnostics_truncated").?.bool);
}

test "executeScript request id는 bounded diagnostic frame을 위해 1024 bytes로 제한" {
    const escaped_id = try testing.allocator.alloc(u8, execute_script_request_id_max_bytes * 6);
    defer testing.allocator.free(escaped_id);
    for (0..execute_script_request_id_max_bytes) |i| @memcpy(escaped_id[i * 6 ..][0..6], "\\u0001");
    const accepted_request = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"method\":\"browser.executeScript\",\"params\":{{\"id\":11,\"script\":\"1\"}}}}", .{escaped_id});
    defer testing.allocator.free(accepted_request);
    const op = try dispatchOp(accepted_request, browserCap(11));
    testing.allocator.free(op.arg);

    const stack = try testing.allocator.alloc(u8, 23 * 1024);
    defer testing.allocator.free(stack);
    @memset(stack, 's');
    const diagnostic = try std.fmt.allocPrint(testing.allocator, "{{\"kind\":\"execution\",\"name\":\"Error\",\"message\":\"m\",\"stack\":\"{s}\",\"diagnostics_truncated\":false}}", .{stack});
    defer testing.allocator.free(diagnostic);
    const accepted_wire = try serializeExecuteScriptScriptError(testing.allocator, accepted_request, diagnostic);
    defer testing.allocator.free(accepted_wire);
    try testing.expect(accepted_wire.len <= execute_script_error_frame_max_bytes);

    const id = try testing.allocator.alloc(u8, execute_script_request_id_max_bytes + 1);
    defer testing.allocator.free(id);
    @memset(id, 'a');
    const request = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"method\":\"browser.executeScript\",\"params\":{{\"id\":11,\"script\":\"1\"}}}}", .{id});
    defer testing.allocator.free(request);
    const wire = try dispatchErr(request, browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(wire));
}

test "serializeExecuteScriptChunkedComplete: 원 request id와 result/seq/bytes를 terminal에 고정" {
    const request = "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"browser.executeScript\",\"params\":{\"surface_id\":1,\"script\":\"1\"}}";
    const wire = try serializeExecuteScriptChunkedComplete(testing.allocator, request, 99, 3, 1048577);
    defer testing.allocator.free(wire);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, wire, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 12), parsed.value.object.get("id").?.integer);
    const result = parsed.value.object.get("result").?.object;
    try testing.expectEqualStrings("chunked", result.get("transfer").?.string);
    try testing.expectEqual(@as(i64, 99), result.get("result_id").?.integer);
    try testing.expectEqual(@as(i64, 3), result.get("seq_total").?.integer);
    try testing.expectEqual(@as(i64, 1048577), result.get("bytes").?.integer);
    try testing.expectError(error.InvalidResultId, serializeExecuteScriptChunkedComplete(testing.allocator, request, -1, 0, 0));

    const prefix = "{\"jsonrpc\":\"2.0\",\"id\":\"";
    const suffix = "\",\"method\":\"browser.executeScript\",\"params\":{\"surface_id\":1,\"script\":\"1\"}}";
    const huge_request = try testing.allocator.alloc(u8, prefix.len + execute_script_terminal_wire_bytes + suffix.len);
    defer testing.allocator.free(huge_request);
    @memcpy(huge_request[0..prefix.len], prefix);
    @memset(huge_request[prefix.len .. prefix.len + execute_script_terminal_wire_bytes], 'x');
    @memcpy(huge_request[prefix.len + execute_script_terminal_wire_bytes ..], suffix);
    try testing.expectError(
        error.TerminalFrameTooLarge,
        serializeExecuteScriptChunkedComplete(testing.allocator, huge_request, 1, 1, 1),
    );
}

test "serializeScreenshotComplete: 최종 응답(capture_id·seq_total·bytes·width·height·format), id 재파싱 echo" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"browser.screenshot\",\"params\":{\"id\":11}}";
    const w = try serializeScreenshotComplete(testing.allocator, req, 7, 5, 1234, .{ .width = 800, .height = 600 });
    defer testing.allocator.free(w);
    try testing.expect(std.mem.indexOfScalar(u8, w, '\n') == null);
    var pm = try cp.parseMessage(testing.allocator, w);
    defer pm.deinit();
    try testing.expect(cp.idEql(pm.message.response.id, .{ .number = 9 })); // 요청 id echo
    const r = pm.message.response.result.?.object;
    try testing.expectEqual(@as(i64, 7), r.get("capture_id").?.integer);
    try testing.expectEqual(@as(i64, 5), r.get("seq_total").?.integer);
    try testing.expectEqual(@as(i64, 1234), r.get("bytes").?.integer);
    try testing.expectEqual(@as(i64, 800), r.get("width").?.integer);
    try testing.expectEqual(@as(i64, 600), r.get("height").?.integer);
    try testing.expectEqualStrings("png", r.get("format").?.string);
}

test "pngDimensions: 0 크기 IHDR은 등록 전에 거부" {
    var header = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 0, 0, 0, 0, 4 };
    try testing.expect(pngDimensions(&header) == null);
    header[19] = 3;
    header[23] = 0;
    try testing.expect(pngDimensions(&header) == null);
}

test "pngDimensions: 유효 PNG IHDR width/height 파싱, 비-PNG/짧은 바이트는 null" {
    const d = pngDimensions(&test_png_800x600).?;
    try testing.expectEqual(@as(u32, 800), d.width);
    try testing.expectEqual(@as(u32, 600), d.height);
    try testing.expect(pngDimensions("not a png at all yo") == null); // 시그니처 불일치
    try testing.expect(pngDimensions(test_png_800x600[0..20]) == null); // 24B 미만(IHDR 잘림)
    try testing.expect(pngDimensions("") == null); // 빈
    // 시그니처는 맞지만 IHDR 아님 → null.
    var bad = test_png_800x600;
    bad[12] = 'X'; // "IHDR" → "XHDR"
    try testing.expect(pngDimensions(&bad) == null);
}

test "isScreenshotRequest·parseScreenshotTargetId: screenshot 요청 감지 + 대상 surface_id" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.screenshot\",\"params\":{\"id\":11}}";
    try testing.expect(isScreenshotRequest(testing.allocator, req));
    try testing.expectEqual(@as(?u64, 11), parseScreenshotTargetId(testing.allocator, req));
    // 다른 browser 메서드·비-request는 false/null.
    try testing.expect(!isScreenshotRequest(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":11,\"url\":\"u\"}}"));
    try testing.expect(!isScreenshotRequest(testing.allocator, "not json"));
    try testing.expectEqual(@as(?u64, null), parseScreenshotTargetId(testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"browser.screenshot\"}")); // params 없음
}

test "serializeBrowserListResult(§9.6): web surface만 나열(터미널 제외), {id,url,title,panel_kind}" {
    // fx = 터미널 10 + web 11(browser, https://example/). browser.list은 11만.
    const w = try serializeBrowserListResult(testing.allocator, .{ .number = 1 }, fx);
    defer testing.allocator.free(w);
    var pm = try cp.parseMessage(testing.allocator, w);
    defer pm.deinit();
    const arr = pm.message.response.result.?.object.get("surfaces").?.array;
    try testing.expectEqual(@as(usize, 1), arr.items.len); // 터미널(10) 제외
    const o = arr.items[0].object;
    try testing.expectEqual(@as(i64, 11), o.get("id").?.integer);
    try testing.expectEqualStrings("https://example/", o.get("url").?.string);
    try testing.expectEqualStrings("browser", o.get("panel_kind").?.string);
}

// ── W9-0: 엔진별 지원 — 목록에 싣고, 지원하지 않으면 확인 모달 전에 답한다 ──

const fx_engine_surfaces = [_]cs.SurfaceDto{
    .{ .surface_id = 10, .title = "shell", .window = 1, .detail = .{ .terminal = .{ .at_prompt = .unknown } } },
    .{ .surface_id = 11, .title = "webkit", .window = 1, .detail = .{ .web = .{ .url = "https://example/", .panel_kind = .browser, .loading = false, .trust = .untrusted, .controllable = true } } },
    .{ .surface_id = 12, .title = "chromium", .window = 1, .detail = .{ .web = .{ .url = "https://example/", .panel_kind = .browser, .loading = false, .trust = .untrusted, .engine = .chromium, .controllable = true } } },
    // markdown 패널과 파일 HTML 뷰(panel_kind 는 browser 다) — 엔진은 webkit 이어도 browser.* 는 실행되지 않는다.
    .{ .surface_id = 13, .title = "readme", .window = 1, .detail = .{ .web = .{ .panel_kind = .markdown, .loading = false, .trust = .trusted, .controllable = false } } },
    .{ .surface_id = 14, .title = "page.html", .window = 1, .detail = .{ .web = .{ .panel_kind = .browser, .loading = false, .trust = .untrusted, .controllable = false } } },
};
const fx_engine_ids = [_]u64{ 10, 11, 12, 13, 14 };
const fx_engine_windows = [_]wm.WindowMembershipSnapshot{.{ .window_id = 1, .window_kind = .normal, .surface_ids = &fx_engine_ids }};
const fx_engine: cs.CollectorSnapshot = .{ .surfaces = &fx_engine_surfaces, .windows = &fx_engine_windows };

test "browserMethodWireName 은 parseBrowserMethod 의 역이다(모든 메서드)" {
    inline for (@import("type_info_fields").fields(BrowserMethod)) |f| {
        const m: BrowserMethod = @fromBackingInt(@intCast(f.value));
        try testing.expectEqual(m, parseBrowserMethod(browserMethodWireName(m)).?);
    }
}

test "W9-0: browser.list 는 탭마다 엔진과 그 엔진이 지원하는 메서드를 싣는다" {
    const w = try serializeBrowserListResult(testing.allocator, .{ .number = 1 }, fx_engine);
    defer testing.allocator.free(w);
    var pm = try cp.parseMessage(testing.allocator, w);
    defer pm.deinit();
    const arr = pm.message.response.result.?.object.get("surfaces").?.array;
    try testing.expectEqual(@as(usize, 4), arr.items.len);
    const webkit = arr.items[0].object;
    try testing.expect(webkit.get("controllable").?.bool);
    try testing.expectEqualStrings("webkit", webkit.get("engine").?.string);
    // WebKit 은 W9 전의 것만(back·forward·reload·hover·press·open·close·dialog·handleDialog·upload·show·downloads·download·permissions·permission 등 22 개는 Chromium 전용 — WebKit 은 걷어낼 예정).
    try testing.expectEqual(@as(usize, @import("type_info_fields").fields(BrowserMethod).len - 18 - 2 - 2), webkit.get("methods").?.array.items.len);
    try testing.expectEqualStrings("navigate", webkit.get("methods").?.array.items[0].string);
    const chromium = arr.items[1].object;
    try testing.expectEqualStrings("chromium", chromium.get("engine").?.string);
    // W9 단계마다 늘어난다 — W9b①a: 진짜 클릭·방문 기록, W9b①b: snapshot·type·scroll·wait·hover·press(enum 순서).
    const chromium_methods = chromium.get("methods").?.array.items;
    // W9b③: close 는 탭에(그 pane 이 연 탭), open 은 탭에 쓰지 않아 싣지 않는다. W9a①: navigate·getUrl·screenshot.
    // W9a③: 쿠키·localStorage·clearStorage. W9c②: 대화상자 보기·답하기. W9c①: console. W9c③: upload.
    const want_chromium = [_][]const u8{ "navigate", "getUrl", "executeScript", "getCookies", "screenshot", "setCookie", "deleteCookie", "getLocalStorage", "setLocalStorage", "removeLocalStorage", "clearStorage", "click", "type", "scroll", "wait", "snapshot", "console", "back", "forward", "reload", "hover", "press", "close", "dialog", "handleDialog", "upload", "network", "networkRequest", "networkRecord", "networkBlock", "networkMock", "emulate", "trace", "show", "permissions", "permission" };
    try testing.expectEqual(want_chromium.len, chromium_methods.len);
    for (want_chromium, chromium_methods) |want, got| try testing.expectEqualStrings(want, got.string);
    // 브라우저 탭이 아닌 web 패널은 엔진이 webkit 이어도 메서드가 없다(예전엔 18개를 싣고 승인 뒤 실패했다).
    for (arr.items[2..4]) |item| {
        try testing.expectEqualStrings("webkit", item.object.get("engine").?.string);
        try testing.expect(!item.object.get("controllable").?.bool);
        try testing.expectEqual(@as(usize, 0), item.object.get("methods").?.array.items.len);
    }
}

test "W9-0: 엔진이 지원하지 않는 메서드는 확인 모달(needs_grant) 전에 unsupported_by_engine 으로 답한다" {
    var grants: cpg.PaneGrantStore = .{};
    // W9a 부터 navigate·exec, W9c① 부터 console 도 Chromium 이 받는다 — 아직 받지 않는 subscribe 로 본다.
    const sub12 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.subscribe\",\"params\":{\"id\":12}}";
    for ([_][]const u8{sub12}) |bytes| {
        // pane 이 있어 WebKit 이었다면 확인 모달을 띄웠을 요청 — Chromium 탭이라 모달 없이 답한다.
        switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 6, &grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
                try testing.expect(std.mem.indexOf(u8, e, "\"engine\":\"chromium\"") != null);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // markdown 패널·파일 HTML 뷰도 확인 모달 전에 답한다 — `controllable:false` 로 이유를 싣는다.
    const others = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":13,\"url\":\"https://x/\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.subscribe\",\"params\":{\"id\":14}}",
    };
    for (others) |bytes| {
        switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 6, &grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
                try testing.expect(std.mem.indexOf(u8, e, "\"engine\":\"webkit\"") != null);
                try testing.expect(std.mem.indexOf(u8, e, "\"controllable\":false") != null);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // WebKit 탭은 그대로 확인 대기 — Chromium 탭의 navigate 도(W9a①).
    for ([_]u64{ 11, 12 }) |target| {
        const nav = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{{\"id\":{d},\"url\":\"https://x/\"}}}}", .{target});
        defer testing.allocator.free(nav);
        switch (try dispatchBrowser(testing.allocator, nav, fx_engine, &.{}, 6, &grants, 0)) {
            .needs_grant => |g| try testing.expectEqual(target, g.target),
            .err => |e| {
                testing.allocator.free(e);
                return error.TestUnexpectedResult;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // 없는 id·터미널은 지금처럼 균일 unauthorized(엔진 응답이 존재 oracle 이 되지 않게 — 엔진은 web 탭에만 답한다).
    const absent = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":99,\"url\":\"https://x/\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":10,\"url\":\"https://x/\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.subscribe\",\"params\":{\"id\":10}}",
    };
    for (absent) |bytes| {
        switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 6, &grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "W9b①b-2: Chromium 탭의 hover·press 는 op 으로 — press 는 key 필수(64 바이트까지)·대상은 없어도 된다" {
    var buf: [1]capmod.Capability = undefined;
    const caps = capsSlice(&buf, browserCap(12));
    const cases = [_]struct { req: []const u8, arg: ?[]const u8 }{
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.hover\",\"params\":{\"id\":12,\"selector\":\"#h\"}}", .arg = "{\"selector\":\"#h\"}" },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.press\",\"params\":{\"id\":12,\"key\":\"Enter\"}}", .arg = "{\"key\":\"Enter\"}" },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.press\",\"params\":{\"id\":12,\"key\":\"Meta+a\",\"ref\":\"n5\"}}", .arg = "{\"key\":\"Meta+a\",\"ref\":\"n5\"}" },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.press\",\"params\":{\"id\":12}}", .arg = null },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.press\",\"params\":{\"id\":12,\"key\":\"\"}}", .arg = null },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.press\",\"params\":{\"id\":12,\"key\":\"" ++ array_repeat.repeat("a", 65) ++ "\"}}", .arg = null },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.press\",\"params\":{\"id\":12,\"key\":\"a\",\"selector\":\"#a\",\"ref\":\"n1\"}}", .arg = null },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.hover\",\"params\":{\"id\":12}}", .arg = null },
    };
    for (cases) |c| switch (try dispatchBrowser(testing.allocator, c.req, fx_engine, caps, null, &no_grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqualStrings(c.arg.?, op.arg);
        },
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expect(c.arg == null);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        else => return error.TestUnexpectedResult,
    };
}

test "W9b②: role 로케이터는 Chromium 탭에서 op arg 로 — 모양·상한·배타는 invalid_params, WebKit 은 인가 전 -32008(param locator)" {
    var buf: [1]capmod.Capability = undefined;
    const ok_cases = [_]struct { req: []const u8, arg: []const u8 }{
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":12,\"locator\":{\"role\":\"button\",\"name\":\"Save\",\"exact\":true,\"nth\":0}}}", .arg = "{\"locator\":{\"role\":\"button\",\"name\":\"Save\",\"exact\":true,\"nth\":0}}" },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.type\",\"params\":{\"id\":12,\"locator\":{\"role\":\"textbox\"},\"text\":\"hi\"}}", .arg = "{\"locator\":{\"role\":\"textbox\"},\"text\":\"hi\"}" },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.press\",\"params\":{\"id\":12,\"key\":\"Enter\",\"locator\":{\"role\":\"heading\",\"level\":2}}}", .arg = "{\"key\":\"Enter\",\"locator\":{\"role\":\"heading\",\"level\":2}}" },
        // W9b②-2 — text·label(exact 는 이름 없이도).
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":12,\"locator\":{\"text\":\"Sign in\",\"exact\":true,\"nth\":1}}}", .arg = "{\"locator\":{\"text\":\"Sign in\",\"exact\":true,\"nth\":1}}" },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.type\",\"params\":{\"id\":12,\"locator\":{\"label\":\"Email\"},\"text\":\"a@b\"}}", .arg = "{\"locator\":{\"label\":\"Email\"},\"text\":\"a@b\"}" },
    };
    for (ok_cases) |c| switch (try dispatchBrowser(testing.allocator, c.req, fx_engine, capsSlice(&buf, browserCap(12)), null, &no_grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqualStrings(c.arg, op.arg);
        },
        .err => |e| {
            defer testing.allocator.free(e);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
    const bad = [_][]const u8{
        "{\"id\":12,\"locator\":{\"role\":\"button\"},\"selector\":\"#b\"}", // 둘
        "{\"id\":12,\"locator\":\"button\"}",
        "{\"id\":12,\"locator\":{\"label\":\"\"}}", // 빈 라벨
        "{\"id\":12,\"locator\":{\"text\":\"a\",\"name\":\"b\"}}", // text 에 role 의 키
        "{\"id\":12,\"locator\":{\"text\":\"a\",\"label\":\"b\"}}", // 둘
        "{\"id\":12,\"locator\":{\"label\":1}}",
        "{\"id\":12,\"locator\":{\"role\":\"\"}}",
        "{\"id\":12,\"locator\":{\"role\":\"button\",\"exact\":true}}", // 이름 없는 exact
        "{\"id\":12,\"locator\":{\"role\":\"button\",\"nth\":-1}}",
        "{\"id\":12,\"locator\":{\"role\":\"button\",\"level\":101}}",
        "{\"id\":12,\"locator\":{\"role\":\"button\",\"bogus\":1}}",
    };
    for (bad) |params| {
        var req_buf: [256]u8 = undefined;
        const req = try std.fmt.bufPrint(&req_buf, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{s}}}", .{params});
        switch (try dispatchBrowser(testing.allocator, req, fx_engine, capsSlice(&buf, browserCap(12)), null, &no_grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
            },
            .op => |op| {
                testing.allocator.free(op.arg);
                return error.TestUnexpectedResult;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // WebKit 탭 — 인가(모달) 전에 -32008, 값은 보지 않는다(값이 틀려도 -32008 — 미인가 caller 에게 스키마를 알려 주지 않는다).
    var grants: cpg.PaneGrantStore = .{};
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":11,\"locator\":{\"role\":\"button\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.scroll\",\"params\":{\"id\":11,\"locator\":42}}",
    }) |req| switch (try dispatchBrowser(testing.allocator, req, fx_engine, &.{}, 6, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
            try testing.expect(std.mem.indexOf(u8, e, "\"param\":\"locator\"") != null);
            try testing.expect(std.mem.indexOf(u8, e, "\"engine\":\"webkit\"") != null);
        },
        else => return error.TestUnexpectedResult,
    };
}

test "W9b②: 로케이터로 찾은 act 의 결과는 {ok, matched{ref,name}} — 모양이 틀린 엔진 답은 internal_error" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"browser.click\",\"params\":{\"id\":12,\"locator\":{\"role\":\"button\"}}}";
    const good = try serializeActMatchedResult(testing.allocator, .{ .number = 5 }, "{\"ok\":true,\"matched\":{\"ref\":\"n11\",\"name\":\"Save \\\"x\\\"\"}}");
    defer testing.allocator.free(good);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"ok\":true,\"matched\":{\"ref\":\"n11\",\"name\":\"Save \\\"x\\\"\"}}}", good);
    try testing.expectError(error.InvalidActPayload, serializeActMatchedResult(testing.allocator, .{ .number = 5 }, "{\"ok\":true}"));
    // 숨은 일치만 있었다 — {ok:false, hint}(W9b②-2).
    const hinted = try serializeActMatchedResult(testing.allocator, .{ .number = 5 }, "{\"ok\":false,\"hint\":\"1 matching element(s) are hidden\"}");
    defer testing.allocator.free(hinted);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"ok\":false,\"hint\":\"1 matching element(s) are hidden\"}}", hinted);
    try testing.expectError(error.InvalidActPayload, serializeActMatchedResult(testing.allocator, .{ .number = 5 }, "{\"ok\":false}"));
    try testing.expectError(error.InvalidActPayload, serializeActMatchedResult(testing.allocator, .{ .number = 5 }, "{nope"));
    _ = req;
}

test "W9-0: 실행 단계의 -32008 은 L2 와 같은 모양이다(원 요청의 id · engine)" {
    const w = try serializeUnsupportedByEngine(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"req-7\",\"method\":\"browser.navigate\",\"params\":{\"id\":12,\"url\":\"https://x/\"}}", .chromium);
    defer testing.allocator.free(w);
    var pm = try cp.parseMessage(testing.allocator, w);
    defer pm.deinit();
    const resp = pm.message.response;
    try testing.expectEqualStrings("req-7", resp.id.string);
    const e = resp.err.?;
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), e.code);
    try testing.expectEqualStrings("chromium", e.data.?.object.get("engine").?.string);
    try testing.expect(e.data.?.object.get("controllable") == null);
    // L2 응답과 바이트가 같다.
    const l2 = try unsupportedByEngineResponse(testing.allocator, .{ .string = "req-7" }, .chromium, true);
    defer testing.allocator.free(l2);
    try testing.expectEqualStrings(l2, w);
}

// ── cookie write(§9.4 D4) params·arg·dispatch·응답 단위 ──

fn setCookieFromWire(params_json: []const u8) !SetCookieParams {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, params_json, .{});
    defer parsed.deinit();
    return parseSetCookieParams(parsed.value);
}
fn deleteCookieFromWire(params_json: []const u8) !DeleteCookieParams {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, params_json, .{});
    defer parsed.deinit();
    return parseDeleteCookieParams(parsed.value);
}

test "params: setCookie(필수 name/value·선택 domain/path/secure)·deleteCookie(name)·오류" {
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.setCookie\",\"params\":{\"id\":11,\"name\":\"sid\",\"value\":\"abc\",\"domain\":\"x.com\",\"path\":\"/a\",\"secure\":true}}");
        defer pm.deinit();
        const p = try parseSetCookieParams(pm.message.request.params);
        try testing.expectEqual(@as(u64, 11), p.id);
        try testing.expectEqualStrings("sid", p.name);
        try testing.expectEqualStrings("abc", p.value);
        try testing.expectEqualStrings("x.com", p.domain.?);
        try testing.expectEqualStrings("/a", p.path.?);
        try testing.expect(p.secure);
    }
    // 최소(name/value) → domain/path null·secure false.
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.setCookie\",\"params\":{\"id\":11,\"name\":\"n\",\"value\":\"v\"}}");
        defer pm.deinit();
        const p = try parseSetCookieParams(pm.message.request.params);
        try testing.expect(p.domain == null and p.path == null and !p.secure);
    }
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.deleteCookie\",\"params\":{\"id\":11,\"name\":\"n\"}}");
        defer pm.deinit();
        const p = try parseDeleteCookieParams(pm.message.request.params);
        try testing.expectEqualStrings("n", p.name);
        try testing.expect(p.domain == null);
    }
    try testing.expectError(error.InvalidParams, setCookieFromWire("{\"id\":1,\"value\":\"v\"}")); // name 없음
    try testing.expectError(error.InvalidParams, setCookieFromWire("{\"id\":1,\"name\":\"n\"}")); // value 없음
    try testing.expectError(error.InvalidParams, setCookieFromWire("{\"id\":1,\"name\":\"n\",\"value\":\"v\",\"secure\":\"yes\"}")); // secure 비-bool
    try testing.expectError(error.InvalidParams, deleteCookieFromWire("{\"id\":1}")); // name 없음
}

test "serializeSetCookieArg/DeleteCookieArg: compact JSON, 선택 필드 생략" {
    {
        const a = try serializeSetCookieArg(testing.allocator, .{ .id = 11, .name = "sid", .value = "abc", .domain = "x.com", .path = "/a", .secure = true });
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        try testing.expectEqualStrings("sid", o.get("name").?.string);
        try testing.expectEqualStrings("abc", o.get("value").?.string);
        try testing.expectEqualStrings("x.com", o.get("domain").?.string);
        try testing.expect(o.get("secure").?.bool);
    }
    // domain/path 생략 → 키 부재.
    {
        const a = try serializeSetCookieArg(testing.allocator, .{ .id = 11, .name = "n", .value = "v", .domain = null, .path = null, .secure = false });
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("domain") == null);
        try testing.expect(!parsed.value.object.get("secure").?.bool);
    }
    {
        const a = try serializeDeleteCookieArg(testing.allocator, .{ .id = 11, .name = "n", .domain = "x.com", .path = null });
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("n", parsed.value.object.get("name").?.string);
        try testing.expectEqualStrings("x.com", parsed.value.object.get("domain").?.string);
        try testing.expect(parsed.value.object.get("path") == null);
    }
}

test "dispatchBrowser(cookie write): browser_storage cap + setCookie → op{set_cookie, arg JSON}; browser cap 불인가(D5)" {
    const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.setCookie\",\"params\":{\"id\":11,\"name\":\"n\",\"value\":\"v\"}}", browserStorageCap(11));
    defer testing.allocator.free(op.arg);
    try testing.expectEqual(BrowserMethod.set_cookie, op.method);
    try testing.expectEqual(@as(u64, 11), op.surface_id);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op.arg, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("n", parsed.value.object.get("name").?.string); // arg=쿠키 필드 JSON
    // D5: browser cap은 setCookie 불인가(쿠키=browser_storage, laundering-hole 방지).
    const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.setCookie\",\"params\":{\"id\":11,\"name\":\"n\",\"value\":\"v\"}}", browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
}

test "serializeBrowserResponse(cookie write): setCookie → {ok:true}, id echo" {
    const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.setCookie\",\"params\":{\"id\":11,\"name\":\"n\",\"value\":\"v\"}}", true, "");
    defer testing.allocator.free(w);
    var pm = try cp.parseMessage(testing.allocator, w);
    defer pm.deinit();
    try testing.expect(pm.message.response.result.?.object.get("ok").?.bool);
    try testing.expect(cp.idEql(pm.message.response.id, .{ .number = 3 }));
}

// ── localStorage/clear(§9.4 D4) params·arg·dispatch·응답 단위 ──

test "params: getLocalStorage {id,key}·setLocalStorage {id,key,value}·오류" {
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getLocalStorage\",\"params\":{\"id\":11,\"key\":\"tok\"}}");
        defer pm.deinit();
        const p = try parseKeyParams(pm.message.request.params);
        try testing.expectEqual(@as(u64, 11), p.id);
        try testing.expectEqualStrings("tok", p.key);
    }
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.setLocalStorage\",\"params\":{\"id\":11,\"key\":\"k\",\"value\":\"v\"}}");
        defer pm.deinit();
        const p = try parseSetLocalStorageParams(pm.message.request.params);
        try testing.expectEqualStrings("k", p.key);
        try testing.expectEqualStrings("v", p.value);
    }
    // key 없음·value 없음 오류.
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseKeyParams(parsed.value));
    }
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"key\":\"k\"}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseSetLocalStorageParams(parsed.value)); // value 없음
    }
}

test "serializeKeyArg: {key} 또는 {key,value}, 라운드트립" {
    {
        const a = try serializeKeyArg(testing.allocator, "tok", null);
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("tok", parsed.value.object.get("key").?.string);
        try testing.expect(parsed.value.object.get("value") == null);
    }
    {
        const a = try serializeKeyArg(testing.allocator, "k", "v");
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("v", parsed.value.object.get("value").?.string);
    }
}

test "dispatchBrowser(localStorage): base browser cap + getLocalStorage → op{arg=key JSON}; clearStorage는 browser_storage" {
    // getLocalStorage=base browser scope(eval 백엔드) → browser cap으로 인가.
    const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getLocalStorage\",\"params\":{\"id\":11,\"key\":\"tok\"}}", browserCap(11));
    defer testing.allocator.free(op.arg);
    try testing.expectEqual(BrowserMethod.get_local_storage, op.method);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op.arg, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("tok", parsed.value.object.get("key").?.string);
    // clearStorage=browser_storage → browser_storage cap 인가, browser cap 불인가(D5 comprehensive clear=쿠키).
    const op2 = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.clearStorage\",\"params\":{\"id\":11}}", browserStorageCap(11));
    defer testing.allocator.free(op2.arg);
    try testing.expectEqual(BrowserMethod.clear_storage, op2.method);
    const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.clearStorage\",\"params\":{\"id\":11}}", browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(wire));
}

test "serializeBrowserResponse(localStorage): getLocalStorage → {value}, set/clear → {ok}" {
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.getLocalStorage\",\"params\":{\"id\":11,\"key\":\"k\"}}", true, "hello");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqualStrings("hello", pm.message.response.result.?.object.get("value").?.string);
    }
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.clearStorage\",\"params\":{\"id\":11}}", true, "");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expect(pm.message.response.result.?.object.get("ok").?.bool);
    }
}

// ── act(5f-2) params·arg·dispatch·응답 단위 ──

test "params/arg: click/type locator selector·ref 배타·serializeActArg" {
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":11,\"selector\":\"#btn\"}}");
        defer pm.deinit();
        const p = try parseActParams(pm.message.request.params);
        try testing.expectEqualStrings("#btn", p.locator.selector);
    }
    // ref locator(§9.5.4 snapshot-2) — selector 대안.
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":11,\"ref\":\"e3\"}}");
        defer pm.deinit();
        const p = try parseActParams(pm.message.request.params);
        try testing.expectEqualStrings("e3", p.locator.ref);
    }
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.type\",\"params\":{\"id\":11,\"ref\":\"e5\",\"text\":\"hi\"}}");
        defer pm.deinit();
        const p = try parseTypeParams(pm.message.request.params);
        try testing.expectEqualStrings("e5", p.locator.ref);
        try testing.expectEqualStrings("hi", p.text);
    }
    // arg JSON: selector locator={selector}, ref locator={ref}(+text).
    {
        const a = try serializeActArg(testing.allocator, .{ .selector = "#btn" }, null);
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("#btn", parsed.value.object.get("selector").?.string);
        try testing.expect(parsed.value.object.get("ref") == null);
        try testing.expect(parsed.value.object.get("text") == null);
    }
    {
        const a = try serializeActArg(testing.allocator, .{ .ref = "e7" }, "hi");
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("e7", parsed.value.object.get("ref").?.string);
        try testing.expect(parsed.value.object.get("selector") == null);
        try testing.expectEqualStrings("hi", parsed.value.object.get("text").?.string);
    }
    // 오류: locator 없음(selector·ref 둘 다 부재), 둘 다 지정(배타 위반), text 없음.
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseActParams(parsed.value));
    }
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"selector\":\"#x\",\"ref\":\"e1\"}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseActParams(parsed.value)); // selector+ref 배타
    }
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"selector\":\"#x\"}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseTypeParams(parsed.value)); // text 없음
    }
}

test "dispatchBrowser(act): base browser cap + click → op{click, arg=selector|ref JSON}" {
    {
        const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":11,\"selector\":\"#btn\"}}", browserCap(11));
        defer testing.allocator.free(op.arg);
        try testing.expectEqual(BrowserMethod.click, op.method);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op.arg, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("#btn", parsed.value.object.get("selector").?.string);
    }
    // ref locator(§9.5.4 snapshot-2) → op.arg에 {ref}(selector 없음). 같은 op_kind(12) 재사용.
    {
        const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":11,\"ref\":\"e2\"}}", browserCap(11));
        defer testing.allocator.free(op.arg);
        try testing.expectEqual(BrowserMethod.click, op.method);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op.arg, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("e2", parsed.value.object.get("ref").?.string);
        try testing.expect(parsed.value.object.get("selector") == null);
    }
}

test "serializeBrowserResponse(act): click result true/false → {ok:bool}" {
    // eval "true"(발견+클릭) → ok:true.
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":11,\"selector\":\"#b\"}}", true, "true");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expect(pm.message.response.result.?.object.get("ok").?.bool);
    }
    // eval "false"(셀렉터 미매치) → ok:false.
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.click\",\"params\":{\"id\":11,\"selector\":\"#x\"}}", true, "false");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expect(!pm.message.response.result.?.object.get("ok").?.bool);
    }
}

test "params/arg(§9.5.7): screenshot rect/scale 파싱·직렬화, 오류(부분 rect·비양수)" {
    // rect+scale 있음 → ScreenshotOptParams + arg JSON에 {rect:{x,y,width,height}, scale}.
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.screenshot\",\"params\":{\"id\":11,\"rect\":{\"x\":10,\"y\":20,\"width\":300,\"height\":400},\"scale\":0.5}}");
        defer pm.deinit();
        const p = try parseScreenshotOptParams(pm.message.request.params);
        try testing.expectEqual(@as(f64, 10), p.rect.?.x);
        try testing.expectEqual(@as(f64, 400), p.rect.?.height);
        try testing.expectEqual(@as(f64, 0.5), p.scale.?);
        const a = try serializeScreenshotArg(testing.allocator, p);
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        // 정수값 f64(300)는 "300"으로 직렬화돼 .integer로 파싱되므로 numF64FromObj로 관대 비교.
        try testing.expectEqual(@as(f64, 300), try numF64FromObj(parsed.value.object.get("rect").?.object, "width"));
        try testing.expectEqual(@as(f64, 0.5), try numF64FromObj(parsed.value.object, "scale"));
    }
    // 부재(=id만) → 빈 옵션, arg="{}"(rect/scale 필드 없음).
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.screenshot\",\"params\":{\"id\":11}}");
        defer pm.deinit();
        const p = try parseScreenshotOptParams(pm.message.request.params);
        try testing.expect(p.rect == null and p.scale == null);
        const a = try serializeScreenshotArg(testing.allocator, p);
        defer testing.allocator.free(a);
        try testing.expectEqualStrings("{}", a);
    }
    // 정수 좌표도 허용(JSON integer → f64).
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"rect\":{\"x\":0,\"y\":0,\"width\":100,\"height\":50}}", .{});
        defer parsed.deinit();
        const p = try parseScreenshotOptParams(parsed.value);
        try testing.expectEqual(@as(f64, 100), p.rect.?.width);
    }
    // 오류: 부분 rect(height 누락)·비양수 width·scale<=0.
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"rect\":{\"x\":0,\"y\":0,\"width\":10}}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseScreenshotOptParams(parsed.value));
    }
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"rect\":{\"x\":0,\"y\":0,\"width\":0,\"height\":10}}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseScreenshotOptParams(parsed.value));
    }
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"scale\":0}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseScreenshotOptParams(parsed.value));
    }
}

test "dispatchBrowser(screenshot): base browser cap + rect/scale → op{screenshot, arg=rect/scale JSON}" {
    const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.screenshot\",\"params\":{\"id\":11,\"rect\":{\"x\":1,\"y\":2,\"width\":3,\"height\":4},\"scale\":2}}", browserCap(11));
    defer testing.allocator.free(op.arg);
    try testing.expectEqual(BrowserMethod.screenshot, op.method);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op.arg, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(f64, 4), try numF64FromObj(parsed.value.object.get("rect").?.object, "height"));
    try testing.expectEqual(@as(f64, 2), try numF64FromObj(parsed.value.object, "scale"));
}

test "dispatchBrowser(screenshot): 형식 오류 rect → invalid_params(surface oracle 아님)" {
    // 부분 rect는 invalid_params(-32602) — 존재 web surface에도 형식 오류는 균일 거부.
    const wire = try dispatchErr("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.screenshot\",\"params\":{\"id\":11,\"rect\":{\"x\":0}}}", browserCap(11));
    defer testing.allocator.free(wire);
    try testing.expectEqual(@as(i64, -32602), try errCode(wire));
}

// ── browser.wait: params/dispatch/provenance/completion ──

test "parseWaitParams: selector/load·기본 timeout·경계·형식 오류" {
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.wait\",\"params\":{\"id\":11,\"condition\":\"selector\",\"selector\":\"#ready\"}}");
        defer pm.deinit();
        const p = try parseWaitParams(pm.message.request.params);
        try testing.expectEqual(@as(u64, 11), p.id);
        try testing.expectEqual(WaitCondition.selector, p.condition);
        try testing.expectEqualStrings("#ready", p.selector.?);
        try testing.expectEqual(wait_default_timeout_ms, p.timeout_ms);
    }
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.wait\",\"params\":{\"id\":11,\"condition\":\"load\",\"timeout_ms\":1}}");
        defer pm.deinit();
        const p = try parseWaitParams(pm.message.request.params);
        try testing.expectEqual(WaitCondition.load, p.condition);
        try testing.expect(p.selector == null);
        try testing.expectEqual(@as(u32, 1), p.timeout_ms);
    }
    const invalid = [_][]const u8{
        "{\"id\":11,\"condition\":\"selector\"}",
        "{\"id\":11,\"condition\":\"selector\",\"selector\":\"\"}",
        "{\"id\":11,\"condition\":\"load\",\"selector\":\"#x\"}",
        "{\"id\":11,\"condition\":\"networkidle\"}",
        "{\"id\":11,\"condition\":\"load\",\"timeout_ms\":0}",
        "{\"id\":11,\"condition\":\"load\",\"timeout_ms\":25001}",
        "{\"id\":11,\"condition\":\"load\",\"timeout_ms\":1.5}",
    };
    for (invalid) |params_json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, params_json, .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseWaitParams(parsed.value));
    }
}

test "dispatchBrowser(wait): cap과 pane grant provenance를 구분하고 compact arg 생성" {
    const request = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"browser.wait\",\"params\":{\"id\":11,\"condition\":\"selector\",\"selector\":\"#ready\",\"timeout_ms\":500}}";
    {
        const op = try dispatchOp(request, browserCap(11));
        defer testing.allocator.free(op.arg);
        try testing.expectEqual(BrowserMethod.wait, op.method);
        try testing.expect(op.pane_grant == null); // capability-origin wait는 pane grant revoke 대상 아님
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op.arg, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("selector", parsed.value.object.get("condition").?.string);
        try testing.expectEqualStrings("#ready", parsed.value.object.get("selector").?.string);
        try testing.expectEqual(@as(i64, 500), parsed.value.object.get("timeout_ms").?.integer);
    }
    {
        var grants: cpg.PaneGrantStore = .{};
        try grants.grant(.{ .pane = 5, .target = 11, .scope = .browser });
        switch (try dispatchGrant(request, 5, &grants)) {
            .op => |op| {
                defer testing.allocator.free(op.arg);
                try testing.expectEqual(@as(u64, 5), op.pane_grant.?.pane);
                try testing.expectEqual(@as(u64, 11), op.pane_grant.?.target);
                try testing.expectEqual(capmod.ScopeClass.browser, op.pane_grant.?.scope);
            },
            .err => |e| {
                testing.allocator.free(e);
                return error.ExpectedOpGotErr;
            },
            else => return error.ExpectedOp,
        }
    }
}

test "serializeBrowserResponseStatus(wait): success·timeout data·invalid selector·surface close·grant revoke" {
    const request = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"browser.wait\",\"params\":{\"id\":11,\"condition\":\"load\",\"timeout_ms\":125}}";
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, request, .success, "");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expect(pm.message.response.result.?.object.get("ok").?.bool);
    }
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, request, .timeout, "");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        const e = pm.message.response.err.?;
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.timeout)), e.code);
        try testing.expectEqualStrings("load", e.data.?.object.get("condition").?.string);
        try testing.expectEqual(@as(i64, 125), e.data.?.object.get("timeout_ms").?.integer);
    }
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, request, .invalid_params, "Invalid selector");
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(w));
    }
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, request, .process_exited, "");
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.process_exited)), try errCode(w));
    }
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, request, .unauthorized, "");
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(w));
    }
}

test "all browser methods preserve typed lifecycle terminal codes" {
    const requests = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":11,\"url\":\"about:blank\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"browser.getCookies\",\"params\":{\"id\":11}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.screenshot\",\"params\":{\"id\":11}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"browser.setCookie\",\"params\":{\"id\":11,\"name\":\"a\",\"value\":\"b\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"browser.click\",\"params\":{\"id\":11,\"selector\":\"button\"}}",
    };
    const statuses = [_]struct { status: BrowserCompletionStatus, code: cp.ErrorCode }{
        .{ .status = .timeout, .code = .timeout },
        .{ .status = .process_exited, .code = .process_exited },
        .{ .status = .unauthorized, .code = .unauthorized },
    };
    for (requests) |request| for (statuses) |expected| {
        const wire = try serializeBrowserResponseStatus(testing.allocator, request, expected.status, "");
        defer testing.allocator.free(wire);
        try testing.expectEqual(@as(i64, @backingInt(expected.code)), try errCode(wire));
    };
}

test "executeScript lifecycle errors: resource-busy와 timeout은 stable wire code/data" {
    const request = "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"browser.executeScript\",\"params\":{\"id\":11,\"script\":\"1\",\"max_result_bytes\":64}}";
    {
        const wire = try serializeResourceBusy(testing.allocator, request, "browser-result-bytes");
        defer testing.allocator.free(wire);
        var pm = try cp.parseMessage(testing.allocator, wire);
        defer pm.deinit();
        const e = pm.message.response.err.?;
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.resource_busy)), e.code);
        try testing.expectEqualStrings("browser-result-bytes", e.data.?.object.get("resource").?.string);
        try testing.expect(e.data.?.object.get("retryable").?.bool);
        try testing.expect(e.data.?.object.get("used_bytes") == null);
    }
    {
        const wire = try serializeBrowserResponseStatus(testing.allocator, request, .timeout, "");
        defer testing.allocator.free(wire);
        var pm = try cp.parseMessage(testing.allocator, wire);
        defer pm.deinit();
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.timeout)), pm.message.response.err.?.code);
    }
}

test "params/arg(§9.5.4): snapshot 기본·선택 필드 파싱·직렬화" {
    // 기본(id만) → interactive_only=false, max_depth/selector 부재. arg={"interactive_only":false}.
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.snapshot\",\"params\":{\"id\":11}}");
        defer pm.deinit();
        const p = try parseSnapshotParams(pm.message.request.params);
        try testing.expect(!p.interactive_only and p.max_depth == null and p.selector == null);
        const a = try serializeSnapshotArg(testing.allocator, p);
        defer testing.allocator.free(a);
        try testing.expectEqualStrings("{\"interactive_only\":false}", a);
    }
    // 전체 지정 → arg에 세 필드.
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.snapshot\",\"params\":{\"id\":11,\"interactive_only\":true,\"max_depth\":3,\"selector\":\"#main\"}}");
        defer pm.deinit();
        const p = try parseSnapshotParams(pm.message.request.params);
        try testing.expect(p.interactive_only);
        try testing.expectEqual(@as(u32, 3), p.max_depth.?);
        try testing.expectEqualStrings("#main", p.selector.?);
        const a = try serializeSnapshotArg(testing.allocator, p);
        defer testing.allocator.free(a);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, a, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("interactive_only").?.bool);
        try testing.expectEqual(@as(i64, 3), parsed.value.object.get("max_depth").?.integer);
        try testing.expectEqualStrings("#main", parsed.value.object.get("selector").?.string);
    }
    // 음수 max_depth → invalid_params.
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"max_depth\":-1}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseSnapshotParams(parsed.value));
    }
}

test "dispatchBrowser(snapshot): base browser cap → op{snapshot, arg}" {
    const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.snapshot\",\"params\":{\"id\":11,\"interactive_only\":true}}", browserCap(11));
    defer testing.allocator.free(op.arg);
    try testing.expectEqual(BrowserMethod.snapshot, op.method);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op.arg, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("interactive_only").?.bool);
}

test "serializeBrowserResponse(snapshot): 트리 JSON을 {snapshot} 구조화 embed·malformed→internal_error" {
    // Swift가 준 {tree:[...]} → {result:{snapshot:{tree:[...]}}}.
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.snapshot\",\"params\":{\"id\":11}}", true, "{\"tree\":[{\"role\":\"button\",\"name\":\"OK\",\"ref\":\"e1\"}]}");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        const snap = pm.message.response.result.?.object.get("snapshot").?.object;
        const tree = snap.get("tree").?.array;
        try testing.expectEqualStrings("button", tree.items[0].object.get("role").?.string);
        try testing.expectEqualStrings("e1", tree.items[0].object.get("ref").?.string);
    }
    // malformed(비-JSON) → internal_error(Swift 버그 방어).
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.snapshot\",\"params\":{\"id\":11}}", true, "not json");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), pm.message.response.err.?.code);
    }
}

test "params/arg(§9.5.9): console clear 파싱·직렬화" {
    // 기본(id만) → clear=false. arg={"clear":false}.
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.console\",\"params\":{\"id\":11}}");
        defer pm.deinit();
        const p = try parseConsoleParams(pm.message.request.params);
        try testing.expect(!p.clear);
        const a = try serializeConsoleArg(testing.allocator, p);
        defer testing.allocator.free(a);
        try testing.expectEqualStrings("{\"clear\":false}", a);
    }
    // clear=true → arg={"clear":true}.
    {
        var pm = try cp.parseMessage(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.console\",\"params\":{\"id\":11,\"clear\":true}}");
        defer pm.deinit();
        const p = try parseConsoleParams(pm.message.request.params);
        try testing.expect(p.clear);
        const a = try serializeConsoleArg(testing.allocator, p);
        defer testing.allocator.free(a);
        try testing.expectEqualStrings("{\"clear\":true}", a);
    }
    // 비-bool clear → invalid_params.
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"clear\":\"x\"}", .{});
        defer parsed.deinit();
        try testing.expectError(error.InvalidParams, parseConsoleParams(parsed.value));
    }
}

test "dispatchBrowser(console): base browser cap → op{console, arg=clear JSON}" {
    const op = try dispatchOp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.console\",\"params\":{\"id\":11,\"clear\":true}}", browserCap(11));
    defer testing.allocator.free(op.arg);
    try testing.expectEqual(BrowserMethod.console, op.method);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op.arg, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("clear").?.bool);
}

test "serializeBrowserResponse(console): 배열 JSON을 {console} 구조화 embed·malformed→internal_error" {
    // Swift가 준 [{level,text},...] → {result:{console:[...]}}.
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.console\",\"params\":{\"id\":11}}", true, "[{\"level\":\"error\",\"text\":\"boom\"}]");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        const arr = pm.message.response.result.?.object.get("console").?.array;
        try testing.expectEqualStrings("error", arr.items[0].object.get("level").?.string);
        try testing.expectEqualStrings("boom", arr.items[0].object.get("text").?.string);
    }
    // malformed(비-JSON) → internal_error(Swift 버그 방어).
    {
        const w = try serializeBrowserResponse(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.console\",\"params\":{\"id\":11}}", true, "not json");
        defer testing.allocator.free(w);
        var pm = try cp.parseMessage(testing.allocator, w);
        defer pm.deinit();
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), pm.message.response.err.?.code);
    }
}

test {
    testing.refAllDecls(@This());
}

test "W9b②-3: wait visible — selector 면 엔진에 selector 조건으로, 로케이터는 visible 로(Chromium), 키는 엄격, 다른 조건의 locator 는 거절, WebKit 은 인가 전 -32008" {
    var buf: [1]capmod.Capability = undefined;
    const ok_cases = [_]struct { req: []const u8, arg: []const u8, surface: u64 }{
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.wait\",\"params\":{\"id\":11,\"condition\":\"visible\",\"selector\":\"#ready\",\"timeout_ms\":900}}", .arg = "{\"condition\":\"selector\",\"selector\":\"#ready\",\"timeout_ms\":900}", .surface = 11 },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.wait\",\"params\":{\"id\":12,\"condition\":\"visible\",\"locator\":{\"role\":\"button\",\"name\":\"Save\",\"nth\":1}}}", .arg = "{\"condition\":\"visible\",\"locator\":{\"role\":\"button\",\"name\":\"Save\",\"nth\":1},\"timeout_ms\":25000}", .surface = 12 },
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.wait\",\"params\":{\"id\":12,\"condition\":\"visible\",\"locator\":{\"text\":\"Done\",\"exact\":true},\"timeout_ms\":5}}", .arg = "{\"condition\":\"visible\",\"locator\":{\"text\":\"Done\",\"exact\":true},\"timeout_ms\":5}", .surface = 12 },
        // 옛 조건의 모르는 키는 그대로 둔다(뒤 호환).
        .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.wait\",\"params\":{\"id\":12,\"condition\":\"load\",\"extra\":1}}", .arg = "{\"condition\":\"load\",\"timeout_ms\":25000}", .surface = 12 },
    };
    for (ok_cases) |c| switch (try dispatchBrowser(testing.allocator, c.req, fx_engine, capsSlice(&buf, browserCap(c.surface)), null, &no_grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqualStrings(c.arg, op.arg);
        },
        .err => |e| {
            defer testing.allocator.free(e);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
    const bad = [_][]const u8{
        "{\"id\":12,\"condition\":\"visible\"}", // 대상 없음
        "{\"id\":12,\"condition\":\"visible\",\"selector\":\"#a\",\"locator\":{\"role\":\"button\"}}", // 둘
        "{\"id\":12,\"condition\":\"visible\",\"ref\":\"n3\"}", // ref 는 받지 않는다
        "{\"id\":12,\"condition\":\"visible\",\"selector\":\"\"}",
        "{\"id\":12,\"condition\":\"visible\",\"locator\":{\"role\":\"button\"},\"bogus\":1}", // 엄격 키
        "{\"id\":12,\"condition\":\"visible\",\"locator\":{\"text\":\"a\",\"name\":\"b\"}}",
        "{\"id\":12,\"condition\":\"load\",\"locator\":{\"role\":\"button\"}}", // 조용히 버리지 않는다
        "{\"id\":12,\"condition\":\"selector\",\"selector\":\"#a\",\"locator\":{\"role\":\"button\"}}",
    };
    for (bad) |params| {
        var req_buf: [256]u8 = undefined;
        const req = try std.fmt.bufPrint(&req_buf, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.wait\",\"params\":{s}}}", .{params});
        switch (try dispatchBrowser(testing.allocator, req, fx_engine, capsSlice(&buf, browserCap(12)), null, &no_grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
            },
            .op => |op| {
                testing.allocator.free(op.arg);
                return error.TestUnexpectedResult;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // WebKit 탭의 로케이터 wait — 인가(모달) 전 -32008. selector 의 visible 은 WebKit 도 된다(위).
    var grants: cpg.PaneGrantStore = .{};
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.wait\",\"params\":{\"id\":11,\"condition\":\"visible\",\"locator\":{\"role\":\"button\"}}}", fx_engine, &.{}, 6, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
            try testing.expect(std.mem.indexOf(u8, e, "\"param\":\"locator\"") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "W9b②-3: wait visible 의 결과 — 로케이터면 {ok, matched, ambiguous?}, 시한 -32004 data 에 condition visible 과 숨은 일치 수" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"browser.wait\",\"params\":{\"id\":12,\"condition\":\"visible\",\"locator\":{\"text\":\"Archive\"},\"timeout_ms\":300}}";
    const ok = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"ok\":true,\"matched\":{\"ref\":\"n41\",\"name\":\"Archive\"},\"ambiguous\":true}");
    defer testing.allocator.free(ok);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"ok\":true,\"matched\":{\"ref\":\"n41\",\"name\":\"Archive\"},\"ambiguous\":true}}", ok);
    const one = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"ok\":true,\"matched\":{\"ref\":\"n41\",\"name\":\"Archive\"}}");
    defer testing.allocator.free(one);
    try testing.expect(std.mem.indexOf(u8, one, "ambiguous") == null);
    const plain = try serializeBrowserResponseStatus(testing.allocator, req, .success, "true");
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "\"ok\":true") != null);
    const bad = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"ok\":true}");
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(bad));
    const t = try serializeBrowserResponseStatus(testing.allocator, req, .timeout, "{\"hidden\":3}");
    defer testing.allocator.free(t);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.timeout)), try errCode(t));
    try testing.expect(std.mem.indexOf(u8, t, "\"condition\":\"visible\"") != null);
    try testing.expect(std.mem.indexOf(u8, t, "\"hidden\":3") != null);
    const t2 = try serializeBrowserResponseStatus(testing.allocator, req, .timeout, "not json");
    defer testing.allocator.free(t2);
    try testing.expect(std.mem.indexOf(u8, t2, "hidden") == null);
}

// ── W9b③: 탭 열기·닫기 ─────────────────────────────────────────────────────────────────────────────────────

// 사용자 결정 2026-11-16(「AI 가 모든 접근」): pane 이 확인되면 open 은 곧 op — pane 동의(같은 날 #4731)를 걷었다. 틀린 요청은 여전히
// invalid_params, pane 을 못 찾은 연결(cap 만 든 것 포함)은 균일 unauthorized 다.
test "전권: browser.open 은 pane 이 확인되면 묻지 않고 op — grant 가 없어도, 다른 pane 이어도; pane 이 없으면 균일 unauthorized" {
    var grants: cpg.PaneGrantStore = .{};
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"https://example.com/\"}}";
    for ([_]u64{ 10, 11 }) |pane| switch (try dispatchBrowser(testing.allocator, req, fx_engine, &.{}, pane, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.open, op.method);
            try testing.expectEqual(pane, op.surface_id);
        },
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(usize, 0), grants.len); // open 은 표를 보지도 바꾸지도 않는다(탭의 grant 는 L4 가 연 뒤에 넣는다)
    var buf: [1]capmod.Capability = undefined;
    switch (try dispatchBrowser(testing.allocator, req, fx_engine, capsSlice(&buf, browserCap(10)), null, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}

test "XC2: 외부 호출자의 browser.open·downloads 는 요청의 pane(살아 있는 터미널)이 대상 — 없거나 탭·없는 id 면 invalid_params, pane 안 호출자가 pane 을 대면 invalid_params" {
    var grants: cpg.PaneGrantStore = .{};
    const ext = external_token.caller_id;
    const open_req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"pane\":10,\"url\":\"https://example.com/\"}}";
    switch (try dispatchBrowser(testing.allocator, open_req, fx_engine, &.{}, ext, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.open, op.method);
            try testing.expectEqual(@as(u64, 10), op.surface_id);
            try testing.expect(std.mem.indexOf(u8, op.arg, "pane") == null); // 대상 키는 인자에 실리지 않는다
            try testing.expect(std.mem.indexOf(u8, op.arg, "example.com") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"browser.downloads\",\"params\":{\"pane\":10}}", fx_engine, &.{}, ext, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.downloads, op.method);
            try testing.expectEqual(@as(u64, 10), op.surface_id);
        },
        else => return error.TestUnexpectedResult,
    }
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"https://example.com/\"}}", // pane 없음
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"pane\":11}}", // 웹 탭은 pane 이 아니다
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"pane\":999}}", // 없는 surface
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"pane\":\"10\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.downloads\"}",
    }) |bytes| switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, ext, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
    // pane 안 호출자는 부른 pane 이 대상이다 — `pane` 키는 모르는 키로 거절(두 기준이 섞이지 않게).
    switch (try dispatchBrowser(testing.allocator, open_req, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}

test "전권: 틀린 open 요청은 invalid_params" {
    var grants: cpg.PaneGrantStore = .{};
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"file:///etc/passwd\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"timeout_ms\":0}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"id\":12}}",
    }) |bytes| switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
}

test "전권: 표가 차면 -32603 grants_full — 무엇을 하면 되는지 말한다(균일 unauthorized 가 아니다)" {
    const w = try serializeGrantsFull(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"browser.click\",\"params\":{\"id\":12}}");
    defer testing.allocator.free(w);
    var p = try std.json.parseFromSlice(std.json.Value, testing.allocator, w, .{});
    defer p.deinit();
    const e = p.value.object.get("error").?.object;
    try testing.expectEqual(@as(i64, -32603), e.get("code").?.integer);
    try testing.expectEqual(@as(i64, 9), p.value.object.get("id").?.integer);
    try testing.expectEqualStrings("grants_full", e.get("data").?.object.get("reason").?.string);
    try testing.expect(std.mem.indexOf(u8, e.get("message").?.string, "close tabs") != null);
    try testing.expect(std.mem.indexOf(u8, e.get("message").?.string, "Revoke All") != null); // 에이전트는 사용자 탭을 닫지 못한다 — 사람의 탈출구를 말한다(적대 검증 R2)
}

test "W9b③: browser.open 은 부른 pane(1g)이 대상 — pane 이 없으면 unauthorized, 주소·키·시한이 틀리면 invalid_params, pane 이 있으면 곧 op" {
    var grants: cpg.PaneGrantStore = .{};
    const ok_cases = [_]struct { bytes: []const u8, arg: []const u8 }{
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"https://example.com/a?b=1\"}}", .arg = "{\"url\":\"https://example.com/a?b=1\",\"timeout_ms\":25000}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"timeout_ms\":500}}", .arg = "{\"timeout_ms\":500}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\"}", .arg = "{\"timeout_ms\":25000}" },
    };
    for (ok_cases) |c| switch (try dispatchBrowser(testing.allocator, c.bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.open, op.method);
            try testing.expectEqual(@as(u64, 10), op.surface_id); // 부른 pane
            try testing.expect(op.pane_grant == null);
            try testing.expectEqualStrings(c.arg, op.arg);
        },
        else => return error.TestUnexpectedResult,
    };
    // pane 을 못 찾았다(cap 만 든 연결) — 균일 unauthorized(params 를 풀기 전에).
    var buf: [1]capmod.Capability = undefined;
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"file:///etc/passwd\"}}", fx_engine, capsSlice(&buf, browserCap(12)), null, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
        },
        else => return error.TestUnexpectedResult,
    }
    const bad = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"file:///etc/passwd\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"javascript:alert(1)\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"about:blank\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":7}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"id\":12}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"background\":false}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"timeout_ms\":0}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"timeout_ms\":25001}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":[]}",
    };
    for (bad) |bytes| switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
}

test "2026-11-17 A1: browser.close 는 grant 없이 — 신원 판정을 지난 pane 이면 어느 탭이든 op(표는 그대로), pane 없는 연결·없는 id 는 unauthorized, WebKit 탭은 -32008" {
    var grants: cpg.PaneGrantStore = .{};
    const close12 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.close\",\"params\":{\"id\":12}}";
    // grant 가 없어도 — 사람의 탭·다른 pane 의 탭 모두. 앱이 닫는다(창의 마지막 탭·떠나기 확인은 앱이 답한다).
    for ([_]u64{ 10, 99 }) |pane| switch (try dispatchBrowser(testing.allocator, close12, fx_engine, &.{}, pane, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.close, op.method);
            try testing.expectEqual(@as(u64, 12), op.surface_id);
            try testing.expectEqual(pane, op.pane_grant.?.pane);
            try testing.expectEqual(@as(u64, 0), op.pane_grant.?.id); // grant 로 인가한 것이 아니다
        },
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(usize, 0), grants.len); // 표를 바꾸지 않는다
    // pane 이 없는 연결(cap 만) — 균일 unauthorized.
    switch (try dispatchBrowser(testing.allocator, close12, fx_engine, &.{}, null, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
    // 없는 id·터미널 — 균일 unauthorized(존재를 가르지 않는다).
    for ([_][]const u8{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.close\",\"params\":{\"id\":99}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.close\",\"params\":{\"id\":10}}" }) |req| switch (try dispatchBrowser(testing.allocator, req, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
    // WebKit 탭 — -32008(grant 없이도 같은 답).
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.close\",\"params\":{\"id\":11}}", fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        else => return error.TestUnexpectedResult,
    }
}

test "W9b③: open·close 결과는 엔진이 준 필드만 — 모양이 틀리면 internal_error" {
    const open_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.open\",\"params\":{\"url\":\"https://e.test/\"}}";
    const close_req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"browser.close\",\"params\":{\"id\":12}}";
    const cases = [_]struct { req: []const u8, payload: []const u8, want: []const u8 }{
        .{ .req = open_req, .payload = "{\"id\":42,\"url\":\"https://e.test/\",\"loaded\":true,\"extra\":1}", .want = "\"result\":{\"id\":42,\"url\":\"https://e.test/\",\"loaded\":true}" },
        .{ .req = close_req, .payload = "{\"closed\":true}", .want = "\"result\":{\"closed\":true}" },
        .{ .req = close_req, .payload = "{\"closed\":false,\"reason\":\"asking\"}", .want = "\"result\":{\"closed\":false,\"reason\":\"asking\"}" },
    };
    for (cases) |c| {
        const w = try serializeBrowserResponseStatus(testing.allocator, c.req, .success, c.payload);
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, c.want) != null);
    }
    const bad = [_]struct { req: []const u8, payload: []const u8 }{
        .{ .req = open_req, .payload = "{\"id\":0,\"url\":\"x\",\"loaded\":true}" },
        .{ .req = open_req, .payload = "{\"id\":4,\"loaded\":true}" },
        .{ .req = open_req, .payload = "true" },
        .{ .req = close_req, .payload = "{\"closed\":\"yes\"}" },
        .{ .req = close_req, .payload = "{\"closed\":false,\"reason\":5}" },
        .{ .req = close_req, .payload = "{" },
    };
    for (bad) |c| {
        const w = try serializeBrowserResponseStatus(testing.allocator, c.req, .success, c.payload);
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(w));
    }
}

// 탭 보이기(사용자 결정 2026-11-17·18): 사람이 탭 머리를 누르듯 에이전트가 탭을 그 pane 의 앞 탭으로 — 엔진은 Chromium 만(WebKit 은 걷어낼 예정이라
// 새 메서드를 두지 않는다), 인가는 다른 `{id}` op 과 같은 base `browser`(전권이 넣는다). 바꾸는 일(포커스·키 막기)은 앱이 한다.
test "browser.show: 35 번, Chromium 만, base browser grant 로 op(인자 없음) — 없으면 needs_grant, WebKit 은 -32008, 전권 대상" {
    try testing.expectEqual(@as(u8, 35), @as(u8, @backingInt(BrowserMethod.show)));
    try testing.expectEqual(BrowserMethod.show, parseBrowserMethod("show").?);
    try testing.expectEqualStrings("show", browserMethodWireName(.show));
    try testing.expect(engineSupports(.chromium, .show) and !engineSupports(.webkit, .show));
    try testing.expectEqual(capmod.ScopeClass.browser, capmod.methodRequiredScope("browser.show").?);
    const show12 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.show\",\"params\":{\"id\":12}}";
    var none: cpg.PaneGrantStore = .{};
    try expectEngineNeedsGrant(show12, &none, .browser);
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser, .any_host = true });
    switch (try dispatchEngine(show12, &grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.show, op.method);
            try testing.expectEqual(@as(u64, 12), op.surface_id);
            try testing.expectEqualStrings("", op.arg);
        },
        else => return error.TestUnexpectedResult,
    }
    // 틀린 id 꼴은 invalid_params.
    switch (try dispatchEngine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.show\",\"params\":{\"id\":\"12\"}}", &grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
    // WebKit 탭 — 모달 전 -32008.
    switch (try dispatchEngine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.show\",\"params\":{\"id\":11}}", &grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        else => return error.TestUnexpectedResult,
    }
    // 전권 대상 — 제어할 수 있는 탭을 가리키는 show 에도 grant 를 넣는다(다른 `{id}` op 과 같다).
    try testing.expectEqual(@as(?u64, 12), try fullAccessTarget(testing.allocator, show12, fx_engine));
}

// 다운로드(사용자 결정 2026-11-17): 대상 탭이 없는 op 둘 — `open` 처럼 부른 pane(1g)이 있어야 하고(목록은 사용자의 파일 이름·주소다), 엄격 키, 저장 자리는
// 꼴만 L2 가(절대 경로·상한·제어 문자·이름), 덮어쓰기와 폴더는 앱이 본다.
test "browser.downloads·download: 36·37, 부른 pane 이 있어야 op(없으면 unauthorized), 엄격 키, 동작 넷, 자리는 save 와만·절대 경로만, 정규형 arg" {
    try testing.expectEqual(@as(u8, 36), @as(u8, @backingInt(BrowserMethod.downloads)));
    try testing.expectEqual(@as(u8, 37), @as(u8, @backingInt(BrowserMethod.download)));
    try testing.expectEqual(BrowserMethod.downloads, parseBrowserMethod("downloads").?);
    try testing.expectEqual(BrowserMethod.download, parseBrowserMethod("download").?);
    try testing.expect(engineSupports(.chromium, .downloads) and !engineSupports(.webkit, .download));
    var grants: cpg.PaneGrantStore = .{};
    const list_req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.downloads\",\"params\":{}}";
    // pane 이 없다(cap 만 든 연결·pane 밖) — 균일 unauthorized.
    switch (try dispatchBrowser(testing.allocator, list_req, fx_engine, &.{}, null, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
    const cases = [_]struct { bytes: []const u8, method: BrowserMethod, arg: []const u8 }{
        .{ .bytes = list_req, .method = .downloads, .arg = "" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.downloads\"}", .method = .downloads, .arg = "" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"save\"}}", .method = .download, .arg = "{\"key\":3,\"action\":\"save\"}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"action\":\"save\",\"path\":\"/Users/me/Desktop/a b.pdf\",\"key\":3}}", .method = .download, .arg = "{\"key\":3,\"action\":\"save\",\"path\":\"/Users/me/Desktop/a b.pdf\"}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"discard\"}}", .method = .download, .arg = "{\"key\":3,\"action\":\"discard\"}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"cancel\"}}", .method = .download, .arg = "{\"key\":3,\"action\":\"cancel\"}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"resume\"}}", .method = .download, .arg = "{\"key\":3,\"action\":\"resume\"}" },
    };
    for (cases) |c| switch (try dispatchBrowser(testing.allocator, c.bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(c.method, op.method);
            try testing.expectEqual(@as(u64, 10), op.surface_id); // 대상은 부른 pane
            try testing.expectEqualStrings(c.arg, op.arg);
        },
        else => return error.TestUnexpectedResult,
    };
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.downloads\",\"params\":{\"id\":12}}", // 모르는 키
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"action\":\"save\"}}", // key 없음
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":0,\"action\":\"save\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":\"3\",\"action\":\"save\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"open\"}}", // 열기는 없다
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"discard\",\"path\":\"/tmp/a\"}}", // 자리는 save 와만
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"save\",\"path\":\"a.pdf\"}}", // 상대 경로
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"save\",\"path\":\"/tmp/\"}}", // 이름 없음
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"save\",\"path\":\"/tmp/a\\nb\"}}", // 제어 문자
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"save\",\"extra\":1}}", // 모르는 키
    }) |bytes| switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            std.debug.print("accepted: {s}\n", .{bytes});
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
    // 탭마다의 메서드 목록에는 싣지 않는다(open 처럼 — 탭에 쓰지 않는다), 전권 대상도 아니다(id 가 없다).
    try testing.expect(!surfaceSupports(.{ .panel_kind = .browser, .trust = .untrusted, .controllable = true, .engine = .chromium }, .downloads));
    try testing.expectEqual(@as(?u64, null), try fullAccessTarget(testing.allocator, list_req, fx_engine));
}

test "agentSavePathOk: 절대 경로·1024 바이트·UTF-8·제어 문자 없음·마지막 이름이 비지 않고 . .. 아님" {
    try testing.expect(agentSavePathOk("/Users/me/Downloads/report.pdf"));
    try testing.expect(agentSavePathOk("/a"));
    try testing.expect(agentSavePathOk("/Users/me/Library/x.plist")); // 어디든(사용자 결정) — 막는 것은 덮어쓰기뿐
    for ([_][]const u8{ "", "/", "a/b", "./a", "/tmp/", "/tmp/.", "/tmp/..", "/tmp/a\x00b", "/tmp/a\tb", "/tmp/a\x7fb", "/tmp/\xff" }) |bad| try testing.expect(!agentSavePathOk(bad));
    var buf: [download_max_path_bytes + 2]u8 = undefined;
    buf[0] = '/';
    @memset(buf[1..], 'x');
    try testing.expect(agentSavePathOk(buf[0..download_max_path_bytes]));
    try testing.expect(!agentSavePathOk(buf[0 .. download_max_path_bytes + 1]));
}

test "browser.download 결과는 ok·key·state — 모양이 틀리면 internal_error, downloads 는 객체를 그대로" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"browser.download\",\"params\":{\"key\":3,\"action\":\"save\"}}";
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"ok\":true,\"key\":3,\"state\":\"preparing\",\"x\":1}");
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "\"result\":{\"ok\":true,\"key\":3,\"state\":\"preparing\"}") != null);
    }
    for ([_][]const u8{ "{\"ok\":false,\"key\":3,\"state\":\"x\"}", "{\"ok\":true,\"key\":0,\"state\":\"x\"}", "{\"ok\":true,\"key\":3}", "[]" }) |payload| {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, payload);
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(w));
    }
    const list = "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"browser.downloads\",\"params\":{}}";
    const w = try serializeBrowserResponseStatus(testing.allocator, list, .success, "{\"downloads\":[],\"ask\":false}");
    defer testing.allocator.free(w);
    try testing.expect(std.mem.indexOf(u8, w, "\"downloads\":[]") != null);
}

test "browser.show 결과는 shown·visible·changed·key_held 넷 다 — 빠지거나 bool 이 아니거나 shown 이 거짓이면 internal_error" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"browser.show\",\"params\":{\"id\":12}}";
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"shown\":true,\"visible\":false,\"changed\":true,\"key_held\":true,\"extra\":1}");
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "\"result\":{\"shown\":true,\"visible\":false,\"changed\":true,\"key_held\":true}") != null);
    }
    for ([_][]const u8{
        "{\"shown\":true,\"visible\":true,\"changed\":true}",
        "{\"shown\":false,\"visible\":true,\"changed\":true,\"key_held\":false}",
        "{\"shown\":true,\"visible\":1,\"changed\":true,\"key_held\":false}",
        "{\"shown\":true,\"visible\":true,\"changed\":\"no\",\"key_held\":false}",
        "[]",
    }) |payload| {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, payload);
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(w));
    }
}

test "W9b③ 적대 리뷰 3 회차: act 결과의 dialog(누른 뒤 페이지가 대화상자를 띄웠다)는 ok 와 함께 싣는다 — matched 는 로케이터일 때만" {
    const plain = try serializeActMatchedResult(testing.allocator, .{ .number = 5 }, "{\"ok\":true,\"dialog\":true}");
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"ok\":true,\"dialog\":true}}", plain);
    const located = try serializeActMatchedResult(testing.allocator, .{ .number = 6 }, "{\"ok\":true,\"matched\":{\"ref\":\"n1\",\"name\":\"Go\"},\"dialog\":true}");
    defer testing.allocator.free(located);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"ok\":true,\"matched\":{\"ref\":\"n1\",\"name\":\"Go\"},\"dialog\":true}}", located);
    try testing.expectError(error.InvalidActPayload, serializeActMatchedResult(testing.allocator, .{ .number = 7 }, "{\"ok\":true}"));
}

// 사용자 결정 2026-11-20 「상한 두고 알리기」: 앱이 입력 op 의 성공에 싣는 탭 상한 알림(`tab_limit`)이 L2 를 그대로 지나야 에이전트에게 닿는다 — 전에는
// 이 함수가 아는 칸만 다시 써 그 칸이 사라졌고, `matched`·`dialog` 없는 결과는 내부 오류였다(그러면 상한에서 모든 누름이 실패로 보인다).
test "TCN L2: act 결과의 tab_limit 은 모양을 본 뒤 그대로 싣는다 — 그것만 있어도 받고, 틀린 모양은 내부 오류" {
    const cases = [_]struct { payload: []const u8, want: []const u8 }{
        .{ .payload = "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"max\":8,\"tabs\":[3,9],\"input\":true}}", .want = "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"max\":8,\"tabs\":[3,9],\"input\":true}}}" },
        .{ .payload = "{\"ok\":true,\"matched\":{\"ref\":\"n1\",\"name\":\"Go\"},\"dialog\":true,\"tab_limit\":{\"reason\":\"app\",\"tabs\":[],\"dropped\":2}}", .want = "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"ok\":true,\"matched\":{\"ref\":\"n1\",\"name\":\"Go\"},\"dialog\":true,\"tab_limit\":{\"reason\":\"app\",\"tabs\":[],\"dropped\":2}}}" },
        .{ .payload = "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"other_pane\":true,\"input\":true}}", .want = "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"other_pane\":true,\"input\":true}}}" },
    };
    for (cases) |c| {
        const w = try serializeActMatchedResult(testing.allocator, .{ .number = 5 }, c.payload);
        defer testing.allocator.free(w);
        try testing.expectEqualStrings(c.want, w);
    }
    for ([_][]const u8{
        "{\"ok\":true,\"tab_limit\":{\"reason\":\"other\",\"input\":true}}", // 모르는 까닭
        "{\"ok\":true,\"tab_limit\":{\"input\":true}}", // 까닭 없음
        "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"tabs\":[1]}}", // 알릴 것(input·dropped)이 없다
        "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"input\":false}}",
        "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"dropped\":0}}",
        "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"input\":true,\"tabs\":[-1]}}",
        "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"input\":true,\"tabs\":\"3\"}}",
        "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"input\":true,\"url\":\"x\"}}", // 모르는 칸
        "{\"ok\":true,\"tab_limit\":[1]}",
    }) |bad| try testing.expectError(error.InvalidActPayload, serializeActMatchedResult(testing.allocator, .{ .number = 5 }, bad));
    // 앱 차례의 응답(요청에서 메서드를 읽는다) — click 이 그대로 그 칸을 싣는다.
    const req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.click\",\"params\":{\"id\":1,\"selector\":\"#a\"}}";
    const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"ok\":true,\"tab_limit\":{\"reason\":\"pane\",\"max\":8,\"tabs\":[4],\"dropped\":1}}");
    defer testing.allocator.free(w);
    try testing.expect(std.mem.indexOf(u8, w, "\"tab_limit\":{\"reason\":\"pane\",\"max\":8,\"tabs\":[4],\"dropped\":1}") != null);
}

test "W9f 적대 리뷰 5 회차: WebKit snapshot 이 아주 깊어도 앱이 죽지 않는다 — Chromium 과 같은 깊이(100)에서 자식을 끊는다" {
    const depth = 300;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.appendSlice(testing.allocator, "{\"tree\":[");
    for (0..depth) |_| try src.appendSlice(testing.allocator, "{\"role\":\"group\",\"ref\":\"e1\",\"children\":[");
    for (0..depth) |_| try src.appendSlice(testing.allocator, "]}");
    try src.appendSlice(testing.allocator, "]}");
    const out = try serializeSnapshotResult(testing.allocator, .{ .number = 1 }, src.items);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, max_snapshot_node_depth), std.mem.count(u8, out, "\"role\":\"group\""));
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    parsed.deinit();
}

test "W9a: Chromium 탭의 navigate 는 loaded 를 싣고, WebKit 의 빈 결과는 {ok:true} 그대로" {
    const cases = [_]struct { result: []const u8, want: []const u8 }{
        .{ .result = "true", .want = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true,\"loaded\":true}}" },
        .{ .result = "false", .want = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true,\"loaded\":false}}" },
        .{ .result = "", .want = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true}}" },
    };
    for (cases) |c| {
        const wire = try serializeNavigateLoadedResult(testing.allocator, .{ .number = 3 }, c.result);
        defer testing.allocator.free(wire);
        try testing.expectEqualStrings(c.want, wire);
    }
    const nav_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.navigate\",\"params\":{\"id\":1,\"url\":\"https://a.test/\"}}";
    const resp = try serializeBrowserResponseStatus(testing.allocator, nav_req, .success, "false");
    defer testing.allocator.free(resp);
    try testing.expectEqualStrings(cases[1].want, resp);
    try testing.expect(engineSupports(.chromium, .navigate) and engineSupports(.chromium, .get_url) and engineSupports(.chromium, .screenshot));
}

test "오류 페이지 표시(2026-11-20 「붙이기」): navigate 결과는 불러오지 않은 끝의 net_error 를 list 와 같은 칸으로 — 막힘이면 blocked_rule 은 block_rule 과 같다" {
    const cases = [_]struct { result: []const u8, want: []const u8 }{
        .{ .result = "{\"loaded\":false,\"net_error\":-105}", .want = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true,\"loaded\":false,\"error_page\":true,\"net_error\":-105,\"net_error_name\":\"ERR_NAME_NOT_RESOLVED\"}}" },
        .{ .result = "{\"loaded\":false,\"blocked\":true,\"block_rule\":3,\"net_error\":-20}", .want = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true,\"loaded\":false,\"blocked\":true,\"block_rule\":3,\"error_page\":true,\"net_error\":-20,\"net_error_name\":\"ERR_BLOCKED_BY_CLIENT\",\"blocked_rule\":3}}" },
        .{ .result = "{\"loaded\":false,\"mocked\":true,\"mock_rule\":4,\"net_error\":-9999}", .want = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true,\"loaded\":false,\"mocked\":true,\"mock_rule\":4,\"error_page\":true,\"net_error\":-9999}}" },
        // 불러온 끝·0 이상 번호는 싣지 않는다.
        .{ .result = "{\"loaded\":true,\"mocked\":true,\"mock_rule\":4,\"net_error\":-105}", .want = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true,\"loaded\":true,\"mocked\":true,\"mock_rule\":4}}" },
        .{ .result = "{\"loaded\":false,\"net_error\":5}", .want = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"ok\":true,\"loaded\":false}}" },
    };
    for (cases) |c| {
        const wire = try serializeNavigateLoadedResult(testing.allocator, .{ .number = 3 }, c.result);
        defer testing.allocator.free(wire);
        try testing.expectEqualStrings(c.want, wire);
    }
}

test "오류 페이지 표시(2026-11-20 「붙이기」): open 결과는 app 이 준 net_error·blocked_rule 을 loaded:false 일 때만 같은 칸으로 — 꼴이 틀린 칸은 버리고 open 은 그대로" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.open\",\"params\":{\"url\":\"https://e.test/\"}}";
    const cases = [_]struct { payload: []const u8, want: []const u8 }{
        .{ .payload = "{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"net_error\":-102,\"blocked_rule\":0}", .want = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"error_page\":true,\"net_error\":-102,\"net_error_name\":\"ERR_CONNECTION_REFUSED\"}}" },
        .{ .payload = "{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"net_error\":-20,\"blocked_rule\":7}", .want = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"error_page\":true,\"net_error\":-20,\"net_error_name\":\"ERR_BLOCKED_BY_CLIENT\",\"blocked_rule\":7}}" },
        // 칸이 없거나(시한·보통) 꼴이 틀리면(글·0 이상·i32 밖·loaded:true) 칸 없이.
        .{ .payload = "{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false}", .want = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false}}" },
        .{ .payload = "{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"net_error\":\"x\"}", .want = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false}}" },
        .{ .payload = "{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"net_error\":3}", .want = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false}}" },
        .{ .payload = "{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"net_error\":-9999999999}", .want = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false}}" },
        .{ .payload = "{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":true,\"net_error\":-102}", .want = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":true}}" },
        .{ .payload = "{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"net_error\":-102,\"blocked_rule\":-1}", .want = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"id\":5,\"url\":\"http://x.test/\",\"loaded\":false,\"error_page\":true,\"net_error\":-102,\"net_error_name\":\"ERR_CONNECTION_REFUSED\"}}" },
    };
    for (cases) |c| {
        const wire = try serializeBrowserResponseStatus(testing.allocator, req, .success, c.payload);
        defer testing.allocator.free(wire);
        try testing.expectEqualStrings(c.want, wire);
    }
}

test "W9a 적대 리뷰 2 회차 재현: 진단 메시지의 \\n·\\t 는 2 바이트로 센다(WebKit escapedDiagnostic·Zig 쓰개와 같다) — 상한까지 자른 여러 줄 메시지가 폴백으로 바뀌었다" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.executeScript\",\"params\":{\"id\":1,\"script\":\"x\"}}";
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(testing.allocator);
    while (msg.items.len < 16 * 1024 - 2) try msg.appendSlice(testing.allocator, "\n");
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var s: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    try s.write(.{ .kind = "execution", .name = "Error", .message = msg.items[0 .. (16 * 1024) / 2 - 1], .stack = "", .diagnostics_truncated = true });
    const wire = try serializeExecuteScriptScriptError(testing.allocator, req, aw.written());
    defer testing.allocator.free(wire);
    try testing.expect(std.mem.indexOf(u8, wire, "\"name\":\"Error\"") != null);
    try testing.expect(std.mem.indexOf(u8, wire, "executeScript failed") == null);
}

// ── W9c②: 에이전트가 JS 대화상자에 답한다(browser.dialog·handleDialog) ─────────────────────────────────────────────

test "W9c②: dialog·handleDialog 는 close 뒤 25·26 — wire 이름은 dialog·handleDialog, Chromium 만(WebKit 은 모달 전 -32008)" {
    try testing.expectEqual(@as(u8, 25), @as(u8, @backingInt(BrowserMethod.dialog)));
    try testing.expectEqual(@as(u8, 26), @as(u8, @backingInt(BrowserMethod.handle_dialog)));
    try testing.expectEqual(BrowserMethod.dialog, parseBrowserMethod("dialog").?);
    try testing.expectEqual(BrowserMethod.handle_dialog, parseBrowserMethod("handleDialog").?);
    try testing.expect(engineSupports(.chromium, .dialog) and engineSupports(.chromium, .handle_dialog));
    try testing.expect(!engineSupports(.webkit, .dialog) and !engineSupports(.webkit, .handle_dialog));
    try testing.expectEqual(capmod.ScopeClass.browser, capmod.methodRequiredScope("browser.handleDialog").?);
    var grants: cpg.PaneGrantStore = .{};
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.dialog\",\"params\":{\"id\":11}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":11,\"accept\":true}}",
    }) |bytes| switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
    // grant 없는 Chromium 탭 — 다른 메서드처럼 확인 모달(needs_grant)로 묻는다.
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.dialog\",\"params\":{\"id\":12}}", fx_engine, &.{}, 10, &grants, 0)) {
        .needs_grant => |g| try testing.expectEqual(@as(u64, 12), g.target),
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}

test "W9c②: handleDialog params — accept 는 꼭 bool, text·dialog(번호) 는 선택, 모르는 키·긴 글·0 번은 invalid_params" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    const ok_cases = [_]struct { bytes: []const u8, method: BrowserMethod, arg: []const u8 }{
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.dialog\",\"params\":{\"id\":12}}", .method = .dialog, .arg = "" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12,\"accept\":false}}", .method = .handle_dialog, .arg = "{\"accept\":false}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12,\"accept\":true,\"text\":\"이름\",\"dialog\":42}}", .method = .handle_dialog, .arg = "{\"accept\":true,\"text\":\"이름\",\"dialog\":42}" },
    };
    for (ok_cases) |c| switch (try dispatchBrowser(testing.allocator, c.bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(c.method, op.method);
            try testing.expectEqual(@as(u64, 12), op.surface_id);
            try testing.expectEqualStrings(c.arg, op.arg);
        },
        else => return error.TestUnexpectedResult,
    };
    var long: [handle_dialog_max_text_bytes + 1]u8 = undefined;
    @memset(&long, 'a');
    const long_req = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{{\"id\":12,\"accept\":true,\"text\":\"{s}\"}}}}", .{&long});
    defer testing.allocator.free(long_req);
    const bad = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12,\"accept\":\"yes\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12,\"accept\":true,\"text\":5}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12,\"accept\":true,\"dialog\":0}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12,\"accept\":true,\"dialog\":\"7\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12,\"accept\":true,\"suppress\":true}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.dialog\",\"params\":{\"id\":12,\"all\":true}}",
        long_req,
    };
    for (bad) |bytes| switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
}

test "W9c②: dialog·handleDialog 결과는 엔진이 준 알려진 필드만 — 모양이 틀리면 internal_error" {
    const dialog_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.dialog\",\"params\":{\"id\":12}}";
    const handle_req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"browser.handleDialog\",\"params\":{\"id\":12,\"accept\":true}}";
    const cases = [_]struct { req: []const u8, payload: []const u8, want: []const u8 }{
        .{ .req = dialog_req, .payload = "{\"dialogs\":[]}", .want = "\"result\":{\"dialogs\":[]}" },
        .{
            .req = dialog_req,
            .payload = "{\"dialogs\":[{\"token\":7,\"tab\":12,\"kind\":\"prompt\",\"message\":\"m\",\"origin\":\"https://a.test\",\"default_text\":\"d\",\"cause\":\"agent\",\"may_answer\":true,\"x\":1},{\"tab\":13,\"kind\":\"alert\"}]}",
            // 옛 `may_answer` 는 모르는 키처럼 버린다(2026-11-17 — 걷은 칸).
            .want = "\"result\":{\"dialogs\":[{\"token\":7,\"tab\":12,\"kind\":\"prompt\",\"message\":\"m\",\"origin\":\"https://a.test\",\"default_text\":\"d\",\"cause\":\"agent\"},{\"tab\":13,\"kind\":\"alert\"}]}",
        },
        .{ .req = handle_req, .payload = "{\"ok\":true,\"kind\":\"alert\"}", .want = "\"result\":{\"ok\":true,\"kind\":\"alert\"}" },
        .{ .req = handle_req, .payload = "{\"ok\":true,\"kind\":\"before_unload\",\"continues\":true}", .want = "\"result\":{\"ok\":true,\"kind\":\"before_unload\",\"continues\":true}" },
    };
    for (cases) |c| {
        const w = try serializeBrowserResponseStatus(testing.allocator, c.req, .success, c.payload);
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, c.want) != null);
    }
    const bad = [_]struct { req: []const u8, payload: []const u8 }{
        .{ .req = dialog_req, .payload = "{}" },
        .{ .req = dialog_req, .payload = "{\"dialogs\":[{\"kind\":\"alert\"}]}" },
        .{ .req = dialog_req, .payload = "{\"dialogs\":[{\"tab\":12,\"kind\":\"alert\",\"token\":\"7\"}]}" },
        .{ .req = dialog_req, .payload = "{\"dialogs\":[{\"tab\":12,\"kind\":\"alert\",\"cause\":1}]}" },
        .{ .req = handle_req, .payload = "{\"ok\":true}" },
        .{ .req = handle_req, .payload = "{\"ok\":\"y\",\"kind\":\"alert\"}" },
        .{ .req = handle_req, .payload = "[" },
    };
    for (bad) |c| {
        const w = try serializeBrowserResponseStatus(testing.allocator, c.req, .success, c.payload);
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(w));
    }
}

// ── 2026-11-18: 에이전트가 권한 요청에 답한다(browser.permissions·permission) ─────────────────────────────────────────────

test "권한 요청: permissions·permission 은 download 뒤(38·39) — Chromium 만, browser scope, 엄격 키·답 셋·번호 1..2^53-1, 정규형 arg" {
    try testing.expectEqual(@as(u8, 38), @as(u8, @backingInt(BrowserMethod.permissions)));
    try testing.expectEqual(@as(u8, 39), @as(u8, @backingInt(BrowserMethod.permission)));
    try testing.expectEqualStrings("permissions", browserMethodWireName(.permissions));
    try testing.expectEqual(BrowserMethod.permission, parseBrowserMethod("permission").?);
    try testing.expect(engineSupports(.chromium, .permissions) and engineSupports(.chromium, .permission));
    try testing.expect(!engineSupports(.webkit, .permissions) and !engineSupports(.webkit, .permission));
    try testing.expectEqual(capmod.ScopeClass.browser, capmod.methodRequiredScope("browser.permission").?);
    var grants: cpg.PaneGrantStore = .{};
    // WebKit 탭 — 모달 전 -32008.
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":11,\"answer\":\"allow\"}}", fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    const ok_cases = [_]struct { bytes: []const u8, method: BrowserMethod, arg: []const u8 }{
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permissions\",\"params\":{\"id\":12}}", .method = .permissions, .arg = "" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"allow\"}}", .method = .permission, .arg = "{\"answer\":\"allow\"}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"block\",\"request\":9007199254740991}}", .method = .permission, .arg = "{\"answer\":\"block\",\"request\":9007199254740991}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"dismiss\",\"request\":null}}", .method = .permission, .arg = "{\"answer\":\"dismiss\"}" },
    };
    for (ok_cases) |c| switch (try dispatchBrowser(testing.allocator, c.bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(c.method, op.method);
            try testing.expectEqual(@as(u64, 12), op.surface_id);
            try testing.expectEqualStrings(c.arg, op.arg);
        },
        else => return error.TestUnexpectedResult,
    };
    const bad = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"deny\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":true}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"allow\",\"request\":0}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"allow\",\"request\":9007199254740992}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"allow\",\"request\":\"3\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"allow\",\"kinds\":[\"camera\"]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.permissions\",\"params\":{\"id\":12,\"all\":true}}",
    };
    for (bad) |bytes| switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
}

test "권한 요청: permissions·permission 결과와 dialog 의 permission_requests 는 알려진 필드만 — 모양이 틀리면 internal_error" {
    const list_req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.permissions\",\"params\":{\"id\":12}}";
    const answer_req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"browser.permission\",\"params\":{\"id\":12,\"answer\":\"allow\"}}";
    const dialog_req = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"browser.dialog\",\"params\":{\"id\":12}}";
    const cases = [_]struct { req: []const u8, payload: []const u8, want: []const u8 }{
        .{ .req = list_req, .payload = "{\"permissions\":[]}", .want = "\"result\":{\"permissions\":[]}" },
        .{
            .req = list_req,
            .payload = "{\"permissions\":[{\"answering\":false,\"shown\":true,\"permissions\":[\"camera\",\"microphone\"],\"origin\":\"https://meet.test\",\"tab\":12,\"request\":7,\"x\":1},{\"tab\":13}]}",
            .want = "\"result\":{\"permissions\":[{\"request\":7,\"tab\":12,\"origin\":\"https://meet.test\",\"permissions\":[\"camera\",\"microphone\"],\"shown\":true,\"answering\":false},{\"tab\":13}]}",
        },
        .{ .req = answer_req, .payload = "{\"outcome\":\"answered\",\"answer\":\"allow\",\"ok\":true,\"tab\":12,\"request\":7,\"y\":2}", .want = "\"result\":{\"ok\":true,\"answer\":\"allow\",\"outcome\":\"answered\",\"request\":7,\"tab\":12}" },
        .{ .req = dialog_req, .payload = "{\"dialogs\":[],\"permission_requests\":2}", .want = "\"result\":{\"dialogs\":[],\"permission_requests\":2}" },
    };
    for (cases) |c| {
        const w = try serializeBrowserResponseStatus(testing.allocator, c.req, .success, c.payload);
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, c.want) != null);
    }
    const bad = [_]struct { req: []const u8, payload: []const u8 }{
        .{ .req = list_req, .payload = "{}" },
        .{ .req = list_req, .payload = "{\"permissions\":[{\"request\":7}]}" },
        .{ .req = list_req, .payload = "{\"permissions\":[{\"tab\":12,\"permissions\":\"camera\"}]}" },
        .{ .req = list_req, .payload = "{\"permissions\":[{\"tab\":12,\"permissions\":[1]}]}" },
        .{ .req = list_req, .payload = "{\"permissions\":[{\"tab\":12,\"shown\":1}]}" },
        .{ .req = list_req, .payload = "{\"permissions\":[{\"tab\":12,\"request\":0}]}" },
        .{ .req = answer_req, .payload = "{\"ok\":true,\"answer\":\"allow\"}" },
        .{ .req = answer_req, .payload = "{\"ok\":true,\"answer\":\"allow\",\"outcome\":3}" },
        .{ .req = answer_req, .payload = "{\"ok\":true,\"answer\":\"allow\",\"outcome\":\"answered\",\"tab\":\"12\"}" },
        .{ .req = dialog_req, .payload = "{\"dialogs\":[],\"permission_requests\":0}" },
    };
    for (bad) |c| {
        const w = try serializeBrowserResponseStatus(testing.allocator, c.req, .success, c.payload);
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(w));
    }
}

// ── W9c③: 에이전트가 Chromium 탭의 파일 입력칸에 파일을 넣는다(browser.upload) ─────────────────────────────────────────────
// 이 시험들은 L2 의 몫만 본다 — 메서드 번호(op_kind wire)·엔진 게이트가 확인 모달 **전**에 답하는가·인자 모양·결과 모양. 모달이 매번 뜨는가는
// 실행 계층(app_host_abi)의 시험이 본다(여기서 인가된 것은 「그 탭을 다뤄도 된다」 뿐이다).

test "W9c③: upload 는 handleDialog 뒤 27 — wire 이름 upload, Chromium 만, browser scope, WebKit·파일 뷰·markdown 은 확인 모달 전에 -32008" {
    try testing.expectEqual(@as(u8, 27), @as(u8, @backingInt(BrowserMethod.upload)));
    try testing.expectEqual(BrowserMethod.upload, parseBrowserMethod("upload").?);
    try testing.expectEqualStrings("upload", browserMethodWireName(.upload));
    try testing.expect(engineSupports(.chromium, .upload));
    try testing.expect(!engineSupports(.webkit, .upload));
    try testing.expectEqual(capmod.ScopeClass.browser, capmod.methodRequiredScope("browser.upload").?);
    var grants: cpg.PaneGrantStore = .{};
    // pane 이 있고 grant 가 없다 — 지원하는 탭이었다면 확인 모달(needs_grant)을 띄웠을 요청. 인자가 틀려도(파일 없음) 인자를 보기 전에 답한다.
    for ([_]u64{ 11, 13, 14 }) |tab| for ([_][]const u8{ "\"files\":[\"/tmp/a\"]", "\"files\":[]" }) |files| {
        const bytes = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{{\"id\":{d},\"selector\":\"#f\",{s}}}}}", .{ tab, files });
        defer testing.allocator.free(bytes);
        switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
            },
            .op => |op| {
                testing.allocator.free(op.arg);
                return error.TestUnexpectedResult;
            },
            else => return error.TestUnexpectedResult,
        }
    };
    // grant 없는 Chromium 탭 — 다른 메서드처럼 먼저 탭 권한을 묻는다(그 뒤 업로드 모달이 따로 — 두 모달, 작성자 선택 Q3).
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"selector\":\"#f\",\"files\":[\"/tmp/a\"]}}", fx_engine, &.{}, 10, &grants, 0)) {
        .needs_grant => |g| {
            try testing.expectEqual(@as(u64, 12), g.target);
            try testing.expectEqual(capmod.ScopeClass.browser, g.scope);
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}

test "W9c③: upload params — 대상 하나와 1..10 개의 절대 경로, 상대·빈·제어 문자·C1·긴 경로·같은 경로 둘·모르는 키는 invalid_params" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    const ok_cases = [_]struct { bytes: []const u8, arg: []const u8 }{
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"selector\":\"#f\",\"files\":[\"/tmp/a.txt\"]}}", .arg = "{\"selector\":\"#f\",\"files\":[\"/tmp/a.txt\"]}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"ref\":\"n7\",\"files\":[\"/tmp/한.txt\",\"/tmp/invoice\\u202efdp.exe\"]}}", .arg = "{\"ref\":\"n7\",\"files\":[\"/tmp/한.txt\",\"/tmp/invoice\u{202e}fdp.exe\"]}" },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"locator\":{\"label\":\"Resume\"},\"files\":[\"/a\",\"/b\"]}}", .arg = "{\"locator\":{\"label\":\"Resume\"},\"files\":[\"/a\",\"/b\"]}" },
    };
    for (ok_cases) |c| switch (try dispatchBrowser(testing.allocator, c.bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.upload, op.method);
            try testing.expectEqual(@as(u64, 12), op.surface_id);
            try testing.expectEqualStrings(c.arg, op.arg);
        },
        else => return error.TestUnexpectedResult,
    };
    // 10 개는 받고 11 개는 거절한다(상한).
    var ten: std.ArrayList(u8) = .empty;
    defer ten.deinit(testing.allocator);
    try ten.appendSlice(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"selector\":\"#f\",\"files\":[");
    for (0..10) |i| try ten.print(testing.allocator, "{s}\"/tmp/f{d}\"", .{ if (i == 0) "" else ",", i });
    const eleven = try std.fmt.allocPrint(testing.allocator, "{s},\"/tmp/f10\"]}}}}", .{ten.items});
    defer testing.allocator.free(eleven);
    try ten.appendSlice(testing.allocator, "]}}");
    switch (try dispatchBrowser(testing.allocator, ten.items, fx_engine, &.{}, 10, &grants, 0)) {
        .op => |op| testing.allocator.free(op.arg),
        else => return error.TestUnexpectedResult,
    }
    const long_path = try std.fmt.allocPrint(testing.allocator, "/{s}", .{array_repeat.repeat("a", max_upload_path_bytes)});
    defer testing.allocator.free(long_path);
    const long_req = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{{\"id\":12,\"selector\":\"#f\",\"files\":[\"{s}\"]}}}}", .{long_path});
    defer testing.allocator.free(long_req);
    const pre = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,";
    const bad = [_][]const u8{
        pre ++ "\"selector\":\"#f\",\"files\":[\"a.txt\"]}}", // 상대 경로 — Chromium 이 렌더러를 죽였다(실측 k3)
        pre ++ "\"selector\":\"#f\",\"files\":[\"~/a.txt\"]}}",
        pre ++ "\"selector\":\"#f\",\"files\":[\"file:///tmp/a\"]}}",
        pre ++ "\"selector\":\"#f\",\"files\":[]}}",
        pre ++ "\"selector\":\"#f\",\"files\":\"/tmp/a\"}}",
        pre ++ "\"selector\":\"#f\",\"files\":[\"\"]}}",
        pre ++ "\"selector\":\"#f\",\"files\":[\"/tmp/a\\nb\"]}}", // 줄바꿈 — 모달에서 다른 파일처럼 보인다
        pre ++ "\"selector\":\"#f\",\"files\":[\"/tmp/a\\u0085b\"]}}", // C1(NEL)
        pre ++ "\"selector\":\"#f\",\"files\":[\"/tmp/a\\u007fb\"]}}", // DEL
        pre ++ "\"selector\":\"#f\",\"files\":[5]}}",
        pre ++ "\"selector\":\"#f\",\"files\":[\"/tmp/a\",\"/tmp/./a\"]}}", // 같은 경로 둘(글자로 정규화)
        pre ++ "\"selector\":\"#f\",\"files\":[\"/tmp/x/../a\",\"//tmp/a\"]}}",
        pre ++ "\"files\":[\"/tmp/a\"]}}", // 대상 없음
        pre ++ "\"selector\":\"#f\",\"ref\":\"n1\",\"files\":[\"/tmp/a\"]}}", // 대상 둘
        pre ++ "\"selector\":\"#f\"}}", // 파일 없음
        pre ++ "\"selector\":\"#f\",\"files\":[\"/tmp/a\"],\"remember\":true}}", // 모르는 키(「기억하기」 같은 것은 없다)
        eleven,
        long_req,
    };
    for (bad) |bytes| switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            std.debug.print("accepted: {s}\n", .{bytes});
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
}

// 적대 리뷰 2 회차 nit-F: 같은 경로 둘·1024 바이트를 넘는 경로·CLI 가 붙인 뒤 틀린 상대 경로가 맨 「Invalid params」 였다 — CLI 가 사용자에게 몇 번째
// 파일이 왜 틀렸는지 말할 수 없었다. 글자만 본 까닭이라 말해도 파일 시스템의 사실은 새지 않는다(경로 자체도 되돌리지 않는다).
test "W9c③ 적대 리뷰 2 회차 재현 F1: upload 의 파일 목록 -32602 는 몇 번째 파일·왜를 말한다 — 같은 경로 둘·너무 긴 경로·제어 문자·상대 경로, 경로는 싣지 않는다" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    const pre = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"selector\":\"#f\",\"files\":";
    const long_path = try std.fmt.allocPrint(testing.allocator, "/{s}", .{array_repeat.repeat("q", max_upload_path_bytes)});
    defer testing.allocator.free(long_path);
    const long_req = try std.fmt.allocPrint(testing.allocator, "{s}[\"/tmp/a\",\"{s}\"]}}}}", .{ pre, long_path });
    defer testing.allocator.free(long_req);
    const Case = struct { bytes: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .bytes = pre ++ "[\"/tmp/a\",\"/tmp/b\",\"/tmp/./a\"]}}", .want = "file 3 is the same path as file 1 (after removing . and ..) — list each file once" },
        .{ .bytes = long_req, .want = "file 2 is longer than 1024 bytes (a relative path is counted after it is joined to the current folder)" },
        .{ .bytes = pre ++ "[\"/tmp/a\\nb\"]}}", .want = "file 1 is not valid UTF-8 or contains control characters (a relative path is checked after it is joined to the current folder)" },
        .{ .bytes = pre ++ "[\"/tmp/a\",\"b.txt\"]}}", .want = "file 2 is not an absolute path (it must start with /)" },
        .{ .bytes = pre ++ "[\"/tmp/a\",7]}}", .want = "file 2 is not a string" },
        .{ .bytes = pre ++ "[]}}", .want = "files must list 1 to 10 paths (got 0)" },
    }) |c| switch (try dispatchBrowser(testing.allocator, c.bytes, fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
            const m = try errMessage(e);
            defer testing.allocator.free(m);
            try testing.expectEqualStrings(c.want, m);
            try testing.expect(std.mem.indexOf(u8, m, "/tmp") == null);
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    };
    // 파일 목록이 아닌 틀림(대상 없음)은 기본 글 그대로.
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"files\":[\"/tmp/a\"]}}", fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            const m = try errMessage(e);
            defer testing.allocator.free(m);
            try testing.expectEqualStrings(cp.ErrorCode.invalid_params.defaultMessage(), m);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "W9c③: uploadPathOk·lexicalPath — 절대·UTF-8·제어 문자 없음, 정규화는 // · . · .. 만 글자로" {
    try testing.expect(uploadPathOk("/a"));
    try testing.expect(uploadPathOk("/tmp/한 글.txt"));
    try testing.expect(uploadPathOk("/tmp/a\u{202e}b")); // 양방향 제어는 받는다 — 모달이 코드로 보인다
    try testing.expect(!uploadPathOk("a"));
    try testing.expect(!uploadPathOk(""));
    try testing.expect(!uploadPathOk("/tmp/\x00"));
    try testing.expect(!uploadPathOk("/tmp/\t"));
    try testing.expect(!uploadPathOk("/tmp/\xff")); // 깨진 UTF-8
    try testing.expect(!uploadPathOk("/tmp/\u{9b}x")); // C1 CSI
    var buf: [max_upload_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("/tmp/a", lexicalPath("//tmp/./x/../a/", &buf));
    try testing.expectEqualStrings("/", lexicalPath("/..", &buf));
    try testing.expectEqualStrings("/a", lexicalPath("/../a", &buf));
}

test "폴더 올리기(2026-11-20): upload params 의 folder — 절대 경로 하나, files 와 함께는 안 된다, 글이 아니거나 상대·제어 문자면 그 까닭" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"selector\":\"#d\",\"folder\":\"/tmp/photos\"}}", fx_engine, &.{}, 10, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqualStrings("{\"selector\":\"#d\",\"folder\":\"/tmp/photos\"}", op.arg);
        },
        else => return error.TestUnexpectedResult,
    }
    for ([_]struct { params: []const u8, why: []const u8 }{
        .{ .params = "\"folder\":\"/tmp/p\",\"files\":[\"/a\"]", .why = "give either files or folder, not both" },
        .{ .params = "\"folder\":[\"/tmp/p\"]", .why = "folder must be an absolute path" },
        .{ .params = "\"folder\":\"photos\"", .why = "the folder is not an absolute path (it must start with /)" },
        .{ .params = "\"folder\":\"/tmp/a\\nb\"", .why = "the folder path is not valid UTF-8 or contains control characters (a relative path is checked after it is joined to the current folder)" },
    }) |c| {
        const bytes = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{{\"id\":12,\"selector\":\"#d\",{s}}}}}", .{c.params});
        defer testing.allocator.free(bytes);
        switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
                const m = try errMessage(e);
                defer testing.allocator.free(m);
                try testing.expectEqualStrings(c.why, m);
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "iframe 안의 칸(2026-11-20): upload params 의 frame — 1..4 개의 비지 않은 CSS selector, 대상은 selector 이거나 없다(ref·role·text·label 은 그 까닭), 엔진 인자에 그대로" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    for ([_]struct { params: []const u8, arg: []const u8 }{
        .{ .params = "\"frame\":[\"iframe#pay\"],\"selector\":\"#f\",\"files\":[\"/a\"]", .arg = "{\"selector\":\"#f\",\"frame\":[\"iframe#pay\"],\"files\":[\"/a\"]}" },
        .{ .params = "\"frame\":[\"#outer\",\"iframe\"],\"folder\":\"/p\"", .arg = "{\"frame\":[\"#outer\",\"iframe\"],\"folder\":\"/p\"}" },
    }) |c| {
        const bytes = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{{\"id\":12,{s}}}}}", .{c.params});
        defer testing.allocator.free(bytes);
        switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
            .op => |op| {
                defer testing.allocator.free(op.arg);
                try testing.expectEqualStrings(c.arg, op.arg);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    for ([_]struct { params: []const u8, why: ?[]const u8 }{
        .{ .params = "\"frame\":[\"i\"],\"ref\":\"n4\",\"files\":[\"/a\"]", .why = "inside a frame give the file input with selector, or no locator for the frame's only file input" },
        .{ .params = "\"frame\":[\"i\"],\"locator\":{\"role\":\"button\"},\"files\":[\"/a\"]", .why = "inside a frame give the file input with selector, or no locator for the frame's only file input" },
        .{ .params = "\"frame\":[],\"files\":[\"/a\"]", .why = "frame must list 1 to 4 iframe selectors (got 0)" },
        .{ .params = "\"frame\":[\"a\",\"b\",\"c\",\"d\",\"e\"],\"files\":[\"/a\"]", .why = "frame must list 1 to 4 iframe selectors (got 5)" },
        .{ .params = "\"frame\":[\"\"],\"files\":[\"/a\"]", .why = "frame 1 must be a CSS selector of 1 to 1024 bytes" },
        .{ .params = "\"frame\":[7],\"files\":[\"/a\"]", .why = "frame 1 is not a string" },
        .{ .params = "\"frame\":\"iframe\",\"files\":[\"/a\"]", .why = "frame must be an array of 1 to 4 CSS selectors (outermost iframe first)" },
        .{ .params = "\"files\":[\"/a\"]", .why = null }, // frame 이 없으면 대상이 있어야 한다(지금처럼)
    }) |c| {
        const bytes = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.upload\",\"params\":{{\"id\":12,{s}}}}}", .{c.params});
        defer testing.allocator.free(bytes);
        switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
                if (c.why) |w| {
                    const m = try errMessage(e);
                    defer testing.allocator.free(m);
                    try testing.expectEqualStrings(w, m);
                }
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "폴더 올리기(2026-11-20): 결과의 folder 칸 — 있으면 파일 1..1000 개이고 그 수가 folder.files 와 같아야, 없으면 10 개까지(공격 A3-2)" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"selector\":\"#d\",\"folder\":\"/tmp/p\"}}";
    var files: std.ArrayList(u8) = .empty;
    defer files.deinit(testing.allocator);
    for (0..11) |i| try files.print(testing.allocator, "{s}{{\"name\":\"f{d}\",\"size\":1}}", .{ if (i == 0) "" else ",", i });
    const head = "{\"origin\":\"https://a.test\",\"files\":[";
    const tail = "],\"kept\":true,\"navigated\":false,\"dialog\":false";
    {
        const p = try std.fmt.allocPrint(testing.allocator, "{s}{s}{s},\"folder\":{{\"files\":11,\"bytes\":11,\"skipped\":{{\"hidden\":2,\"links\":0,\"packages\":1,\"other\":0}}}}}}", .{ head, files.items, tail });
        defer testing.allocator.free(p);
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, p);
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "\"dialog\":false,\"folder\":{\"files\":11,\"bytes\":11,\"skipped\":{\"hidden\":2,\"links\":0,\"packages\":1,\"other\":0}}}") != null);
    }
    for ([_][]const u8{
        "", // folder 칸 없이 11 개 — 보통 칸의 상한(10)
        ",\"folder\":{\"files\":10,\"bytes\":11,\"skipped\":{\"hidden\":0,\"links\":0,\"packages\":0,\"other\":0}}", // 수가 다르다
        ",\"folder\":{\"files\":11,\"bytes\":-1,\"skipped\":{\"hidden\":0,\"links\":0,\"packages\":0,\"other\":0}}",
        ",\"folder\":{\"files\":11,\"bytes\":11,\"skipped\":{\"hidden\":0,\"links\":0,\"packages\":0}}",
        ",\"folder\":true",
    }) |extra| {
        const p = try std.fmt.allocPrint(testing.allocator, "{s}{s}{s}{s}}}", .{ head, files.items, tail, extra });
        defer testing.allocator.free(p);
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, p);
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(w));
    }
}

test "W9c③: upload 결과는 origin·files(name·size) 만 — 모양이 틀리면 internal_error, 거부는 -32002 와 그 글(철회의 unauthorized 는 균일 글)" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"selector\":\"#f\",\"files\":[\"/tmp/a\"]}}";
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3,\"x\":1}],\"kept\":true,\"navigated\":false,\"dialog\":false,\"y\":2}");
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "\"result\":{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":true,\"navigated\":false,\"dialog\":false}") != null);
    }
    for ([_][]const u8{
        "{}",
        "{\"origin\":\"https://a.test\",\"files\":[]}",
        "{\"origin\":1,\"files\":[{\"name\":\"a\",\"size\":1}]}",
        "{\"origin\":\"o\",\"files\":[{\"name\":\"a\",\"size\":-1}]}",
        "{\"origin\":\"o\",\"files\":[{\"name\":\"a\"}]}",
        "[",
    }) |payload| {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, payload);
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(w));
    }
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .unauthorized, "the user declined the upload");
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(w));
        const m = try errMessage(w);
        defer testing.allocator.free(m);
        try testing.expectEqualStrings("the user declined the upload", m);
    }
    {
        // 다른 메서드의 unauthorized 는 글을 받아도 균일 글이다(이유를 흘리지 않는다).
        const click = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"browser.click\",\"params\":{\"id\":12,\"selector\":\"#b\"}}";
        const w = try serializeBrowserResponseStatus(testing.allocator, click, .unauthorized, "secret reason");
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "secret reason") == null);
    }
}

test "W9c③ 적대 리뷰 1 회차 재현 R9b: upload 결과는 kept(페이지가 넣은 목록을 그대로 두었나)·navigated(2 회차 — 넣고 곧 옮겨 갔다)·dialog(3 회차 — 넣자 대화상자가 떴다)를 싣는다 — 빠지거나 bool 이 아니면 internal_error" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"browser.upload\",\"params\":{\"id\":12,\"selector\":\"#f\",\"files\":[\"/tmp/a\"]}}";
    {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":false,\"dialog\":false}");
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "\"result\":{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":false,\"dialog\":false}") != null);
    }
    {
        // 2 회차: 넣은 뒤 곧 옮겨 갔다 — navigated 를 그대로 싣는다.
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":true,\"dialog\":false}");
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "\"result\":{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":true,\"dialog\":false}") != null);
    }
    {
        // 3 회차: 넣자 대화상자가 떴다 — dialog 를 그대로 싣는다.
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":false,\"dialog\":true}");
        defer testing.allocator.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "\"result\":{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":false,\"dialog\":true}") != null);
    }
    for ([_][]const u8{
        "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}]}",
        "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":1,\"navigated\":false}",
        "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false}",
        "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":\"yes\",\"dialog\":false}",
        // 3 회차: dialog 가 빠지거나 bool 이 아니다.
        "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":false}",
        "{\"origin\":\"https://a.test\",\"files\":[{\"name\":\"a.txt\",\"size\":3}],\"kept\":false,\"navigated\":false,\"dialog\":1}",
    }) |payload| {
        const w = try serializeBrowserResponseStatus(testing.allocator, req, .success, payload);
        defer testing.allocator.free(w);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(w));
    }
}

// ── W9d①: browser.network·browser.networkRequest ──

fn dispatchEngine(bytes: []const u8, grants: *const cpg.PaneGrantStore) !BrowserDispatch {
    return dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, grants, 0);
}

fn expectEngineNeedsGrant(bytes: []const u8, grants: *const cpg.PaneGrantStore, want_scope: capmod.ScopeClass) !void {
    switch (try dispatchEngine(bytes, grants)) {
        .needs_grant => |g| {
            try testing.expectEqual(@as(u64, 12), g.target);
            try testing.expectEqual(want_scope, g.scope);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedNeedsGrantGotErr;
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedNeedsGrantGotOp;
        },
        else => return error.ExpectedNeedsGrant,
    }
}

test "W9d①: network 은 browser_network grant 를 따로 묻는다 — browser grant 만으로는 needs_grant{browser_network}, 사이트에 묶여 다른 사이트면 다시 묻는다" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.network\",\"params\":{\"id\":12}}";
    try expectEngineNeedsGrant(req, &grants, .browser_network);
    try expectEngineNeedsGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRequest\",\"params\":{\"id\":12,\"req\":3}}", &grants, .browser_network);
    // 다른 사이트에 묶인 grant — 지금 문서(https://example/)를 덮지 않으면 다시 묻는다.
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("bank.test") });
    try expectEngineNeedsGrant(req, &grants, .browser_network);
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    switch (try dispatchEngine(req, &grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.network, op.method);
            try testing.expectEqual(capmod.ScopeClass.browser_network, op.pane_grant.?.scope);
            try testing.expectEqualStrings("example", op.pane_grant.?.host.slice());
            try testing.expect(op.pane_grant.?.id != 0);
            try testing.expectEqualStrings("{\"page\":0,\"page_size\":50,\"types\":[],\"clear\":false}", op.arg);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
    // browser_network grant 는 browser 를 함의하지 않는다(따로 묻는 peer scope).
    var only_net: cpg.PaneGrantStore = .{};
    try only_net.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try expectEngineNeedsGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.navigate\",\"params\":{\"id\":12,\"url\":\"https://a/\"}}", &only_net, .browser);
}

test "W9d①: WebKit 탭·파일 패널의 network 은 확인 모달 전에 -32008, Chromium 탭은 확인 대기" {
    var grants: cpg.PaneGrantStore = .{};
    for ([_]u64{ 11, 14 }) |sid| {
        var buf: [160]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.network\",\"params\":{{\"id\":{d}}}}}", .{sid});
        switch (try dispatchBrowser(testing.allocator, bytes, fx_engine, &.{}, 10, &grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
            },
            else => return error.ExpectedErr,
        }
    }
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRequest\",\"params\":{\"id\":12,\"req\":1}}", fx_engine, &.{}, 10, &grants, 0)) {
        .needs_grant => |g| try testing.expectEqual(capmod.ScopeClass.browser_network, g.scope),
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedNeedsGrant;
        },
        else => return error.ExpectedNeedsGrant,
    }
}

test "W9d①: network 거르기 params — 쪽·크기(1..200)·종류 이름·메서드 토큰·상태(정수 100..599 또는 4xx)·주소 조각·clear, 모르는 키는 거절" {
    const P = struct {
        fn parse(json: []const u8) !NetworkParams {
            const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
            defer v.deinit();
            var p = try parseNetworkParams(v.value);
            // 문자열은 파싱 arena 를 빌린다 — 시험은 값 비교만 하므로 슬라이스를 비운다.
            p.method = if (p.method != null) "M" else null;
            p.url_contains = if (p.url_contains != null) "U" else null;
            p.type_count = p.type_count;
            return p;
        }
    };
    const a = try P.parse("{\"id\":1,\"page\":2,\"page_size\":200,\"types\":[\"xhr\",\"document\"],\"method\":\"POST\",\"status\":\"4xx\",\"url_contains\":\"/api\",\"clear\":true}");
    try testing.expectEqual(@as(u32, 2), a.page);
    try testing.expectEqual(@as(u32, 200), a.page_size);
    try testing.expectEqual(@as(usize, 2), a.type_count);
    try testing.expectEqual(@as(?u8, 4), a.status_class);
    try testing.expect(a.clear and a.method != null and a.url_contains != null);
    const b = try P.parse("{\"id\":1,\"status\":404}");
    try testing.expectEqual(@as(?u16, 404), b.status);
    try testing.expectEqual(@as(u32, 50), b.page_size);
    try testing.expectEqual(@as(?u64, null), b.before_req);
    // W9d① 적대 리뷰 1 회차 F7: 커서 — 1..2^53-1, op.arg 에 그대로 실린다.
    const c = try P.parse("{\"id\":1,\"before_req\":9007199254740991}");
    try testing.expectEqual(@as(?u64, 9_007_199_254_740_991), c.before_req);
    {
        const arg = try serializeNetworkArg(testing.allocator, .{ .before_req = 11 });
        defer testing.allocator.free(arg);
        try testing.expectEqualStrings("{\"page\":0,\"page_size\":50,\"types\":[],\"before_req\":11,\"clear\":false}", arg);
    }
    for ([_][]const u8{
        "{\"id\":1,\"before_req\":0}",
        "{\"id\":1,\"before_req\":9007199254740992}",
        "{\"id\":1,\"before_req\":\"11\"}",
        "{\"id\":1,\"page_size\":0}",
        "{\"id\":1,\"page_size\":201}",
        "{\"id\":1,\"page\":-1}",
        "{\"id\":1,\"types\":[\"fetch\"]}",
        "{\"id\":1,\"types\":\"xhr\"}",
        "{\"id\":1,\"method\":\"GE T\"}",
        "{\"id\":1,\"status\":99}",
        "{\"id\":1,\"status\":\"6xx\"}",
        "{\"id\":1,\"status\":\"40x\"}",
        "{\"id\":1,\"url_contains\":\"\"}",
        "{\"id\":1,\"bogus\":1}",
    }) |bad| try testing.expectError(error.InvalidParams, P.parse(bad));
    // 자세히 — req 는 1..2^53-1.
    for ([_][]const u8{ "{\"id\":1}", "{\"id\":1,\"req\":0}", "{\"id\":1,\"req\":\"3\"}", "{\"id\":1,\"req\":3,\"x\":1}", "{\"id\":1,\"req\":9007199254740992}" }) |bad| {
        const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, bad, .{});
        defer v.deinit();
        try testing.expectError(error.InvalidParams, parseNetworkRequestParams(v.value));
    }
    try testing.expectEqual(net_ring_max_page_size, @as(u32, @intCast(@import("web_osr_network.zig").max_page_size)));
}

test "W9d①: network 결과는 앱이 준 객체를 그대로 싣고, networkRequest 의 모르는·버려진 번호는 -32603 에 data.reason" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"browser.network\",\"params\":{\"id\":12}}";
    const ok = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"requests\":[{\"req\":1,\"url\":\"https://a/\"}],\"hidden_before_grant\":2,\"dropped\":0}");
    defer testing.allocator.free(ok);
    var pm = try cp.parseMessage(testing.allocator, ok);
    defer pm.deinit();
    const result = pm.message.response.result.?.object;
    try testing.expectEqual(@as(i64, 2), result.get("hidden_before_grant").?.integer);
    try testing.expectEqual(@as(usize, 1), result.get("requests").?.array.items.len);
    const bad_payload = try serializeBrowserResponseStatus(testing.allocator, req, .success, "[1]");
    defer testing.allocator.free(bad_payload);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(bad_payload));
    const dreq = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"browser.networkRequest\",\"params\":{\"id\":12,\"req\":7}}";
    const gone = try serializeBrowserResponseStatus(testing.allocator, dreq, .failed, "{\"reason\":\"evicted\",\"message\":\"request 7 was dropped\"}");
    defer testing.allocator.free(gone);
    var gm = try cp.parseMessage(testing.allocator, gone);
    defer gm.deinit();
    const err = gm.message.response.err.?;
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), err.code);
    try testing.expectEqualStrings("evicted", err.data.?.object.get("reason").?.string);
    try testing.expectEqualStrings("request 7 was dropped", err.message);
}

// ── W9d②: browser.networkRecord·networkRequest 의 본문 ──

test "W9d②: networkRecord 는 30 — Chromium 만, browser_network_body 를 따로 묻는다(사이트에 묶인다), 네트워크 grant 가 없으면 모달 없이 -32002 needs_network_permission, 끄기는 본문 grant 없이 모달 없이 거절" {
    try testing.expectEqual(@as(u8, 30), @as(u8, @backingInt(BrowserMethod.network_record)));
    try testing.expectEqual(BrowserMethod.network_record, parseBrowserMethod("networkRecord").?);
    try testing.expectEqualStrings("networkRecord", browserMethodWireName(.network_record));
    try testing.expect(!engineSupports(.webkit, .network_record) and engineSupports(.chromium, .network_record));
    const on = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":true}}";
    const off = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":false}}";
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    // 네트워크 grant 가 없다 — 모달 없이.
    switch (try dispatchEngine(on, &grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
            try testing.expect(std.mem.indexOf(u8, e, "needs_network_permission") != null);
        },
        else => return error.ExpectedErr,
    }
    // 다른 사이트에 묶인 네트워크 grant 도 덮지 않는다.
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("bank.test") });
    switch (try dispatchEngine(on, &grants)) {
        .err => |e| testing.allocator.free(e),
        else => return error.ExpectedErr,
    }
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try expectEngineNeedsGrant(on, &grants, .browser_network_body); // 이제 본문 모달
    switch (try dispatchEngine(off, &grants)) { // 끄기 — 본문 grant 가 없으면 모달 없이 거절
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
        },
        else => return error.ExpectedErr,
    }
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_body, .host = cpg.GrantHost.init("example") });
    for ([_][]const u8{ on, off }, [_][]const u8{ "{\"on\":true}", "{\"on\":false}" }) |req, want| switch (try dispatchEngine(req, &grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.network_record, op.method);
            try testing.expectEqual(capmod.ScopeClass.browser_network_body, op.pane_grant.?.scope);
            try testing.expectEqualStrings(want, op.arg);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    };
    // 다른 사이트에 묶인 본문 grant — 다시 묻는다.
    var other: cpg.PaneGrantStore = .{};
    try other.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try other.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_body, .host = cpg.GrantHost.init("bank.test") });
    try expectEngineNeedsGrant(on, &other, .browser_network_body);
    // WebKit 탭 — 모달 전 -32008.
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":11,\"on\":true}}", fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        else => return error.ExpectedErr,
    }
    // 인자: on 은 bool 필수, 모르는 키는 거절(인가된 caller 에게만).
    for ([_][]const u8{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":1}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":true,\"x\":1}}" }) |bad| switch (try dispatchEngine(bad, &grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedErr;
        },
        else => return error.ExpectedErr,
    };
}

test "W9d②: networkRequest 의 본문 인자 — body·body_offset(1 MiB 까지)·body_max_bytes(1..64 KiB), 본문 칸은 body 와 함께만, op.arg 에 그대로" {
    const P = struct {
        fn parse(json: []const u8) !NetworkRequestParams {
            const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
            defer v.deinit();
            return parseNetworkRequestParams(v.value);
        }
    };
    const a = try P.parse("{\"id\":1,\"req\":3,\"body\":true,\"body_offset\":65536,\"body_max_bytes\":100}");
    try testing.expect(a.body and a.body_offset == 65536 and a.body_max_bytes == 100);
    const b = try P.parse("{\"id\":1,\"req\":3}");
    try testing.expect(!b.body and b.body_max_bytes == max_network_body_read_bytes);
    for ([_][]const u8{
        "{\"id\":1,\"req\":3,\"body\":true,\"body_max_bytes\":0}",
        "{\"id\":1,\"req\":3,\"body\":true,\"body_max_bytes\":65537}",
        "{\"id\":1,\"req\":3,\"body\":true,\"body_offset\":1048577}",
        "{\"id\":1,\"req\":3,\"body_offset\":5}",
        "{\"id\":1,\"req\":3,\"body\":1}",
        "{\"id\":1,\"req\":3,\"body\":true,\"body_offset\":-1}",
    }) |bad| try testing.expectError(error.InvalidParams, P.parse(bad));
    const arg = try serializeNetworkRequestArg(testing.allocator, a);
    defer testing.allocator.free(arg);
    try testing.expectEqualStrings("{\"req\":3,\"body\":true,\"body_offset\":65536,\"body_max_bytes\":100}", arg);
    const arg2 = try serializeNetworkRequestArg(testing.allocator, b);
    defer testing.allocator.free(arg2);
    try testing.expectEqualStrings("{\"req\":3}", arg2); // 본문 없는 판은 W9d① 그대로
    // networkRecord 결과는 앱이 준 객체를 그대로.
    const ok = try serializeBrowserResponseStatus(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":true}}", .success, "{\"recording\":true,\"state\":\"starting\"}");
    defer testing.allocator.free(ok);
    try testing.expect(std.mem.indexOf(u8, ok, "\"recording\":true") != null);
}

test "W9d②: browser.list 는 응답 본문을 기록하는 탭에만 recording:true 를 싣는다(탭 제목의 ◉ 와 같은 신호)" {
    const web: cs.WebMeta = .{ .url = "https://a.test/", .panel_kind = .browser, .trust = .untrusted, .engine = .chromium, .controllable = true, .recording = true };
    var quiet = web;
    quiet.recording = false;
    const surfaces = [_]cs.SurfaceDto{
        .{ .surface_id = 31, .title = "rec", .window = 1, .detail = .{ .web = web } },
        .{ .surface_id = 32, .title = "quiet", .window = 1, .detail = .{ .web = quiet } },
    };
    const w = try serializeBrowserListResult(testing.allocator, .{ .number = 1 }, .{ .surfaces = &surfaces, .windows = &.{} });
    defer testing.allocator.free(w);
    var pm = try cp.parseMessage(testing.allocator, w);
    defer pm.deinit();
    const arr = pm.message.response.result.?.object.get("surfaces").?.array.items;
    try testing.expect(arr[0].object.get("recording").?.bool);
    try testing.expect(arr[1].object.get("recording") == null);
}

test "오류 페이지 표시(2026-11-20 「더하기」): browser.list 는 오류 페이지를 보이는 탭에만 error_page·net_error·net_error_name(표에 있을 때)·blocked_rule(있을 때)을 싣는다" {
    const loaded: cs.WebMeta = .{ .url = "https://a.test/", .panel_kind = .browser, .trust = .untrusted, .engine = .chromium, .controllable = true };
    var blocked = loaded;
    blocked.net_error = -20;
    blocked.blocked_rule = 5;
    var unknown = loaded;
    unknown.net_error = -9999;
    const surfaces = [_]cs.SurfaceDto{
        .{ .surface_id = 41, .title = "ok", .window = 1, .detail = .{ .web = loaded } },
        .{ .surface_id = 42, .title = "blocked", .window = 1, .detail = .{ .web = blocked } },
        .{ .surface_id = 43, .title = "unknown", .window = 1, .detail = .{ .web = unknown } },
    };
    const w = try serializeBrowserListResult(testing.allocator, .{ .number = 1 }, .{ .surfaces = &surfaces, .windows = &.{} });
    defer testing.allocator.free(w);
    var pm = try cp.parseMessage(testing.allocator, w);
    defer pm.deinit();
    const arr = pm.message.response.result.?.object.get("surfaces").?.array.items;
    for ([_][]const u8{ "error_page", "net_error", "net_error_name", "blocked_rule" }) |k| try testing.expect(arr[0].object.get(k) == null);
    try testing.expect(arr[1].object.get("error_page").?.bool);
    try testing.expectEqual(@as(i64, -20), arr[1].object.get("net_error").?.integer);
    try testing.expectEqualStrings("ERR_BLOCKED_BY_CLIENT", arr[1].object.get("net_error_name").?.string);
    try testing.expectEqual(@as(i64, 5), arr[1].object.get("blocked_rule").?.integer);
    try testing.expect(arr[2].object.get("error_page").?.bool);
    try testing.expectEqual(@as(i64, -9999), arr[2].object.get("net_error").?.integer);
    try testing.expect(arr[2].object.get("net_error_name") == null and arr[2].object.get("blocked_rule") == null);
}

test "오류 페이지 표시(2026-11-20 「더하기」): getUrl 은 app 이 준 오류 페이지 꼴을 풀어 url 과 표시를 싣고, 보통 주소는 그대로, 풀지 못하면 주소로 내지 않고 internal_error" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"browser.getUrl\",\"params\":{\"id\":3}}";
    const body = try getUrlErrorPageResult(testing.allocator, "https://b.test/x?q=\"{", -105, 0);
    defer testing.allocator.free(body);
    // 완료 길(실제 라우팅)로.
    const ok = try serializeBrowserResponseStatus(testing.allocator, req, .success, body);
    defer testing.allocator.free(ok);
    var pm = try cp.parseMessage(testing.allocator, ok);
    defer pm.deinit();
    const r = pm.message.response.result.?.object;
    try testing.expectEqualStrings("https://b.test/x?q=\"{", r.get("url").?.string);
    try testing.expect(r.get("error_page").?.bool);
    try testing.expectEqual(@as(i64, -105), r.get("net_error").?.integer);
    try testing.expectEqualStrings("ERR_NAME_NOT_RESOLVED", r.get("net_error_name").?.string);
    try testing.expect(r.get("blocked_rule") == null);
    // 막기 규칙.
    const body2 = try getUrlErrorPageResult(testing.allocator, "https://b.test/y", -20, 2);
    defer testing.allocator.free(body2);
    const w2 = try serializeGetUrlResult(testing.allocator, .{ .number = 1 }, body2);
    defer testing.allocator.free(w2);
    var pm2 = try cp.parseMessage(testing.allocator, w2);
    defer pm2.deinit();
    try testing.expectEqual(@as(i64, 2), pm2.message.response.result.?.object.get("blocked_rule").?.integer);
    // 보통 주소 — 칸이 없다.
    const plain = try serializeBrowserResponseStatus(testing.allocator, req, .success, "https://a.test/");
    defer testing.allocator.free(plain);
    var pm3 = try cp.parseMessage(testing.allocator, plain);
    defer pm3.deinit();
    const r3 = pm3.message.response.result.?.object;
    try testing.expectEqualStrings("https://a.test/", r3.get("url").?.string);
    try testing.expect(r3.get("error_page") == null and r3.get("net_error") == null);
    // 풀지 못하는 꼴(모르는 칸·번호 없음·0 이상 번호) — JSON 덩이를 주소로 내지 않는다.
    for ([_][]const u8{ "{\"url\":\"https://a.test/\"}", "{\"url\":\"https://a.test/\",\"net_error\":-2,\"x\":1}", "{\"url\":\"https://a.test/\",\"net_error\":0}", "{" }) |bad| {
        const e = try serializeGetUrlResult(testing.allocator, .{ .number = 1 }, bad);
        defer testing.allocator.free(e);
        var pe = try cp.parseMessage(testing.allocator, e);
        defer pe.deinit();
        try testing.expect(pe.message.response.result == null);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), pe.message.response.err.?.code);
    }
}

// W9d② 적대 리뷰 3 회차 D6: 사용자가 메뉴에서 네트워크 grant 만 철회하면 본문 grant 는 남는다 — 그 grant 로 인가된 켜기도 모달 전 검사처럼
// -32002 `needs_network_permission`(전에는 인가되지 않은 때만 봐 앱까지 가서 이유 없는 실패였다), 끄기는 그대로 op. 앱이 실행 단계에서 지켜보기가
// 없다고 답해도(그 사이 철회) 같은 코드·이유로 싣는다. 에이전트는 이유로 다음 일(`maru browser network`)을 안다.
test "W9d② 적대 리뷰 3 회차 D6: 본문 grant 만 남은 켜기는 -32002 needs_network_permission — 끄기는 op, 앱의 실행 단계 답도 같은 코드·이유" {
    const on = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":true}}";
    const off = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":false}}";
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_body, .host = cpg.GrantHost.init("example") });
    switch (try dispatchEngine(on, &grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
            try testing.expect(std.mem.indexOf(u8, e, "needs_network_permission") != null);
        },
        else => return error.ExpectedErr,
    }
    switch (try dispatchEngine(off, &grants)) {
        .op => |op| testing.allocator.free(op.arg),
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
    // 다른 사이트에 묶인 네트워크 grant 는 덮지 않는다 — 같은 답.
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("bank.test") });
    switch (try dispatchEngine(on, &grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expect(std.mem.indexOf(u8, e, "needs_network_permission") != null);
        },
        else => return error.ExpectedErr,
    }
    const w = try serializeBrowserResponseStatus(testing.allocator, on, .failed, "{\"reason\":\"needs_network_permission\",\"message\":\"m\"}");
    defer testing.allocator.free(w);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(w));
    try testing.expect(std.mem.indexOf(u8, w, "\"reason\":\"needs_network_permission\"") != null);
}

// ── W9d② v20 A R7(적대 검증 — 권한): 모달 전 -32008(WebKit·markdown·파일 뷰 — grant 가 없어도), 본문 grant 는 networkRequest 의 네트워크 권한을
// 대신하지 않는다, 본문 인자의 경계(1 MiB·64 KiB·1 바이트, 소수·u32 넘침·null), 형식이 틀린 켜기는 인가 전에 실행되지 않는다.
test "W9d② v20 A R7: networkRecord 는 Chromium 탭이 아니면 grant 와 무관하게 모달 전 -32008, 본문 grant 만으로는 networkRequest 를 인가하지 않는다, 본문 인자의 경계" {
    var none: cpg.PaneGrantStore = .{};
    for ([_]u64{ 11, 13, 14 }) |target| {
        var b: [160]u8 = undefined;
        const req = try std.fmt.bufPrint(&b, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{{\"id\":{d},\"on\":true}}}}", .{target});
        switch (try dispatchBrowser(testing.allocator, req, fx_engine, &.{}, 10, &none, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                errdefer std.debug.print("R7 -32008: target {d} got {s}\n", .{ target, e });
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
            },
            .op => |op| {
                testing.allocator.free(op.arg);
                return error.ExpectedErr;
            },
            else => return error.ExpectedErr,
        }
    }
    // 본문 grant 만 — networkRequest(본문 포함)는 네트워크 권한을 따로 묻는다.
    var body_only: cpg.PaneGrantStore = .{};
    try body_only.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_body, .host = cpg.GrantHost.init("example") });
    try expectEngineNeedsGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRequest\",\"params\":{\"id\":12,\"req\":1,\"body\":true}}", &body_only, .browser_network);
    // 형식이 틀린 켜기(on 이 글) — 네트워크 grant 를 쥔 caller 에게도 op 로 실행되지 않는다(모달이든 오류든).
    var net: cpg.PaneGrantStore = .{};
    try net.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    switch (try dispatchEngine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":\"false\"}}", &net)) {
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.MalformedRecordExecuted;
        },
        .err => |e| testing.allocator.free(e),
        else => {},
    }
    // 본문 인자의 경계.
    const P = struct {
        fn parse(json: []const u8) !NetworkRequestParams {
            const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
            defer v.deinit();
            return parseNetworkRequestParams(v.value);
        }
    };
    const edge = try P.parse("{\"id\":1,\"req\":9007199254740991,\"body\":true,\"body_offset\":1048576,\"body_max_bytes\":65536}");
    try testing.expect(edge.req == 9_007_199_254_740_991 and edge.body_offset == 1024 * 1024 and edge.body_max_bytes == 64 * 1024);
    try testing.expectEqual(@as(u32, 1), (try P.parse("{\"id\":1,\"req\":1,\"body\":true,\"body_max_bytes\":1}")).body_max_bytes);
    try testing.expectEqual(@as(u32, 0), (try P.parse("{\"id\":1,\"req\":1,\"body\":true,\"body_offset\":null}")).body_offset);
    for ([_][]const u8{
        "{\"id\":1,\"req\":9007199254740992,\"body\":true}",
        "{\"id\":1,\"req\":1,\"body\":true,\"body_offset\":4294967296}",
        "{\"id\":1,\"req\":1,\"body\":true,\"body_offset\":5.0}",
        "{\"id\":1,\"req\":1,\"body\":true,\"body_max_bytes\":\"10\"}",
        "{\"id\":1,\"req\":1,\"body\":null,\"body_offset\":0}",
        "{\"id\":1,\"req\":1,\"body\":false,\"body_max_bytes\":1}",
        "{\"id\":1,\"req\":1,\"body\":\"true\"}",
        "{\"id\":1,\"req\":1,\"body\":true,\"out\":\"/tmp/x\"}",
    }) |bad| {
        errdefer std.debug.print("R7 bad params accepted: {s}\n", .{bad});
        try testing.expectError(error.InvalidParams, P.parse(bad));
    }
}

// W9d② 적대 검증 13 회차(v20b): 모달 전 -32008 — WebKit 탭·markdown 패널·파일 HTML 뷰는 grant 가 하나도 없어도, 모든 grant 가 있어도 모달
// (needs_grant) 없이 unsupported_by_engine 이다(networkRecord 켬·끔, 본문 읽기). 대조: 같은 상태의 Chromium 탭은 모달·op 로 간다.
test "W9d② v20b 13 회차: networkRecord·본문 읽기는 WebKit 탭·파일 뷰·markdown 패널에서 grant 와 무관하게 모달 전 -32008 — Chromium 탭은 모달로" {
    const reqs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":TAB,\"on\":true}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":TAB,\"on\":false}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRequest\",\"params\":{\"id\":TAB,\"req\":1,\"body\":true}}",
    };
    var none: cpg.PaneGrantStore = .{};
    var all: cpg.PaneGrantStore = .{};
    for ([_]u64{ 11, 13, 14 }) |tab| {
        for ([_]capmod.ScopeClass{ .browser, .browser_network, .browser_network_body, .browser_storage }) |sc| try all.grant(.{ .pane = 10, .target = tab, .scope = sc, .any_host = sc == .browser_network or sc == .browser_network_body, .host = if (sc == .browser_storage) cpg.GrantHost.init("example") else .{} });
    }
    var buf: [256]u8 = undefined;
    for ([_]u64{ 11, 13, 14 }) |tab| for (reqs) |tmpl| for ([_]*const cpg.PaneGrantStore{ &none, &all }) |store| {
        const at = std.mem.indexOf(u8, tmpl, "TAB").?;
        const req = try std.fmt.bufPrint(&buf, "{s}{d}{s}", .{ tmpl[0..at], tab, tmpl[at + 3 ..] });
        switch (try dispatchEngine(req, store)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
            },
            .op => |op| {
                testing.allocator.free(op.arg);
                std.debug.print("v20b-13 tab {d} {s}: op\n", .{ tab, req });
                return error.ExpectedUnsupported;
            },
            else => {
                std.debug.print("v20b-13 tab {d} {s}: not -32008\n", .{ tab, req });
                return error.ExpectedUnsupported;
            },
        }
    };
    // 대조: Chromium 탭(12)에 browser·네트워크 grant 만 — 본문 기록은 모달.
    var chrome: cpg.PaneGrantStore = .{};
    try chrome.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    try chrome.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try expectEngineNeedsGrant("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkRecord\",\"params\":{\"id\":12,\"on\":true}}", &chrome, .browser_network_body);
}

// ── W9d③: browser.networkBlock ──
// 시험이 증명하는 것: 메서드 번호(op_kind 31 — Swift·앱의 wire)·이름·엔진(Chromium 만), 모달 전 검사의 차례(WebKit -32008 → 네트워크 grant 없음
// -32002 needs_network_permission → block grant 없는 remove·clear·list·strict off 는 모달 없이 -32002 → add·strict on 은 needs_grant), 인자의
// 엄격한 키·까닭(`pattern_invalid:<why>`·`not_ascii`·`types_invalid`·`too_many_rules`·`strict_needs_on` 과 `data.index`), op.arg 의 정규형.

fn blockReq(comptime params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{\"id\":12," ++ params ++ "}}";
}

fn expectBlockErr(bytes: []const u8, grants: *const cpg.PaneGrantStore, code: cp.ErrorCode, reason: ?[]const u8, index: ?i64) !void {
    switch (try dispatchEngine(bytes, grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(code)), try errCode(e));
            if (reason) |r| {
                const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, e, .{});
                defer parsed.deinit();
                const data = parsed.value.object.get("error").?.object.get("data").?.object;
                try testing.expectEqualStrings(r, data.get("reason").?.string);
                if (index) |i| try testing.expectEqual(i, data.get("index").?.integer);
            }
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedErr;
        },
        else => return error.ExpectedErr,
    }
}

test "W9d③: networkBlock 은 31 — Chromium 만, 모달 전 검사의 차례(-32008 → needs_network_permission → block grant 없는 remove·clear·list·strict off 는 -32002 → add·strict on 은 모달)" {
    try testing.expectEqual(@as(u8, 31), @as(u8, @backingInt(BrowserMethod.network_block)));
    try testing.expectEqual(BrowserMethod.network_block, parseBrowserMethod("networkBlock").?);
    try testing.expectEqualStrings("networkBlock", browserMethodWireName(.network_block));
    try testing.expect(!engineSupports(.webkit, .network_block) and engineSupports(.chromium, .network_block));
    const add = blockReq("\"action\":\"add\",\"patterns\":[\"*://*.track.test/*\"]");
    const list = blockReq("\"action\":\"list\"");
    const strict_on = blockReq("\"action\":\"strict\",\"on\":true");
    const strict_off = blockReq("\"action\":\"strict\",\"on\":false");
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    // WebKit 탭 — 모달 전 -32008.
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{\"id\":11,\"action\":\"list\"}}", fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        else => return error.ExpectedErr,
    }
    // 네트워크 grant 가 없다 — 어느 action 이든 모달 없이 needs_network_permission.
    for ([_][]const u8{ add, list, strict_on }) |req| try expectBlockErr(req, &grants, .unauthorized, "needs_network_permission", null);
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    // block grant 가 없다 — 바꾸기를 더하는 꼴만 모달로 묻는다.
    try expectEngineNeedsGrant(add, &grants, .browser_network_block);
    try expectEngineNeedsGrant(strict_on, &grants, .browser_network_block);
    try expectBlockErr(list, &grants, .unauthorized, null, null);
    try expectBlockErr(strict_off, &grants, .unauthorized, null, null);
    try expectBlockErr(blockReq("\"action\":\"clear\""), &grants, .unauthorized, null, null);
    try expectBlockErr(blockReq("\"action\":\"remove\",\"rules\":[1]"), &grants, .unauthorized, null, null);
    // block grant — op(정규형 인자).
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_block, .host = cpg.GrantHost.init("example") });
    switch (try dispatchEngine(blockReq("\"action\":\"add\",\"patterns\":[\"HTTPS://A.test:443/x?q=%2f\"],\"types\":[\"image\",\"preload\"]"), &grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.network_block, op.method);
            try testing.expectEqual(capmod.ScopeClass.browser_network_block, op.pane_grant.?.scope);
            try testing.expectEqualStrings("{\"action\":\"add\",\"patterns\":[\"https://a.test/x?q=%2F\"],\"types\":1572880}", op.arg);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
    // 네트워크 grant 가 다른 사이트로 바뀌면(block grant 는 남았다) — add·strict on 은 다시 needs_network_permission, list 는 그대로 된다.
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("bank.test") });
    try expectBlockErr(add, &grants, .unauthorized, "needs_network_permission", null);
    switch (try dispatchEngine(list, &grants)) {
        .op => |op| testing.allocator.free(op.arg),
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
}

test "W9d③: networkBlock 인자 — action 마다 키, 패턴의 까닭과 index, ASCII 밖, 종류(서비스 워커는 고를 수 없다), 32 개 넘음, strict 의 on" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_block, .host = cpg.GrantHost.init("example") });
    try expectBlockErr(blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\",\"ws://a.test/\"]"), &grants, .invalid_params, "pattern_invalid:scheme", 1);
    try expectBlockErr(blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/#x\"]"), &grants, .invalid_params, "pattern_invalid:fragment", 0);
    try expectBlockErr(blockReq("\"action\":\"add\",\"patterns\":[\"https://u@a.test/\"]"), &grants, .invalid_params, "pattern_invalid:userinfo", 0);
    try expectBlockErr(blockReq("\"action\":\"add\",\"patterns\":[\"https://한.test/\"]"), &grants, .invalid_params, "not_ascii", 0);
    try expectBlockErr(blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"],\"types\":[\"image\",\"service_worker\"]"), &grants, .invalid_params, "types_invalid", 1);
    try expectBlockErr(blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"],\"types\":[\"websocket\"]"), &grants, .invalid_params, "types_invalid", 0);
    try expectBlockErr(blockReq("\"action\":\"strict\""), &grants, .invalid_params, "strict_needs_on", null);
    try expectBlockErr(blockReq("\"action\":\"strict\",\"on\":1"), &grants, .invalid_params, "strict_needs_on", null);
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{\"id\":12,\"action\":\"add\",\"patterns\":[");
    for (0..33) |i| try w.print("{s}\"https://a.test/{d}\"", .{ if (i == 0) "" else ",", i });
    try w.writeAll("]}}");
    try expectBlockErr(w.buffered(), &grants, .invalid_params, "too_many_rules", null);
    // 까닭 없는 형식 오류 — 균일 invalid_params.
    for ([_][]const u8{
        blockReq("\"action\":\"nope\""),
        blockReq("\"action\":\"add\""),
        blockReq("\"action\":\"add\",\"patterns\":[]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"],\"rules\":[1]"),
        blockReq("\"action\":\"list\",\"patterns\":[\"https://a.test/\"]"),
        blockReq("\"action\":\"remove\""),
        blockReq("\"action\":\"remove\",\"rules\":[0]"),
        blockReq("\"action\":\"clear\",\"on\":true"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"],\"x\":1"),
    }) |bad| try expectBlockErr(bad, &grants, .invalid_params, null, null);
}

test "W9d③: 앱의 거절 까닭은 까닭마다 코드 — 권한은 -32002, 바꾸기 상한은 -32603, 규칙·사이트는 -32602(data.reason·index)" {
    const req = blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"]");
    const Case = struct { payload: []const u8, code: cp.ErrorCode, reason: []const u8 };
    for ([_]Case{
        .{ .payload = "{\"reason\":\"needs_network_permission\",\"message\":\"m\"}", .code = .unauthorized, .reason = "needs_network_permission" },
        .{ .payload = "{\"reason\":\"resource_busy\",\"message\":\"m\"}", .code = .internal_error, .reason = "resource_busy" },
        .{ .payload = "{\"reason\":\"no_site\",\"message\":\"m\"}", .code = .invalid_params, .reason = "no_site" },
        .{ .payload = "{\"reason\":\"unknown_rule\",\"message\":\"m\",\"index\":2}", .code = .invalid_params, .reason = "unknown_rule" },
    }) |c| {
        const out = try serializeBrowserResponseStatus(testing.allocator, req, .failed, c.payload);
        defer testing.allocator.free(out);
        try testing.expectEqual(@as(i64, @backingInt(c.code)), try errCode(out));
        try testing.expect(std.mem.indexOf(u8, out, c.reason) != null);
    }
}

test "W9d③: navigate 의 결과 — 막기 규칙이 막았으면 loaded:false·blocked:true·block_rule, 아니면 그대로" {
    const req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.navigate\",\"params\":{\"id\":12,\"url\":\"https://a.test/\"}}";
    const blocked = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"loaded\":false,\"blocked\":true,\"block_rule\":7}");
    defer testing.allocator.free(blocked);
    try testing.expect(std.mem.indexOf(u8, blocked, "\"loaded\":false,\"blocked\":true,\"block_rule\":7") != null);
    const plain = try serializeBrowserResponseStatus(testing.allocator, req, .success, "true");
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "blocked") == null and std.mem.indexOf(u8, plain, "\"loaded\":true") != null);
}

test "W9d③ 변이: networkBlock 인자 — 패턴 32 개까지 받는다, 빈 patterns 배열은 remove 에서도 거절, 형식이 틀린 바꾸기는 묻는 쪽으로(권한 없음으로 숨기지 않는다), navigate 결과는 blocked 표시가 있을 때만" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    // block grant 가 없다 — 모르는 action 은 모달로(모달 뒤의 파싱이 invalid_params 로 답한다).
    try expectEngineNeedsGrant(blockReq("\"action\":\"nope\""), &grants, .browser_network_block);
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_block, .host = cpg.GrantHost.init("example") });
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{\"id\":12,\"action\":\"add\",\"patterns\":[");
    for (0..32) |i| try w.print("{s}\"https://a.test/{d}\"", .{ if (i == 0) "" else ",", i });
    try w.writeAll("]}}");
    switch (try dispatchEngine(w.buffered(), &grants)) {
        .op => |op| testing.allocator.free(op.arg),
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
    try expectBlockErr(blockReq("\"action\":\"remove\",\"patterns\":[],\"rules\":[1]"), &grants, .invalid_params, null, null);
    const req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.navigate\",\"params\":{\"id\":12,\"url\":\"https://a.test/\"}}";
    const not_blocked = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"loaded\":true,\"blocked\":false,\"block_rule\":7}");
    defer testing.allocator.free(not_blocked);
    try testing.expect(std.mem.indexOf(u8, not_blocked, "blocked") == null);
}

// ── W9d③ v20b(적대 검증 11–20 회차, 검증자 B) ──

test "W9d③ v20b R11a: 막기는 peer scope — browser·browser_storage·browser_network·browser_network_body grant 를 다 쥐어도 add 는 모달(needs_grant block), list 는 모달 없이 -32002; 다른 scope 의 cap 은 인가하지 않는다" {
    var grants: cpg.PaneGrantStore = .{};
    for ([_]capmod.ScopeClass{ .browser, .browser_storage, .browser_network, .browser_network_body }) |sc|
        try grants.grant(.{ .pane = 10, .target = 12, .scope = sc, .host = if (sc == .browser) .{} else cpg.GrantHost.init("example") });
    try expectEngineNeedsGrant(blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"]"), &grants, .browser_network_block);
    try expectEngineNeedsGrant(blockReq("\"action\":\"strict\",\"on\":true"), &grants, .browser_network_block);
    for ([_][]const u8{ blockReq("\"action\":\"list\""), blockReq("\"action\":\"clear\""), blockReq("\"action\":\"strict\",\"on\":false"), blockReq("\"action\":\"remove\",\"rules\":[1]") }) |r|
        try expectBlockErr(r, &grants, .unauthorized, null, null);
    // 세션 cap — 다른 scope 의 cap 은 networkBlock 을 인가하지 않는다, block cap 만.
    for ([_]capmod.Scope{ .{ .browser = {} }, .{ .browser_storage = {} }, .{ .browser_network = {} }, .{ .browser_network_body = {} } }) |sc| {
        const cap: capmod.Capability = .{ .surface_id = 12, .generation = 0, .scope = sc };
        try testing.expect(capmod.authorize(cap, 12, 0, "browser.networkBlock", 0) == .deny);
    }
    try testing.expect(capmod.authorize(.{ .surface_id = 12, .generation = 0, .scope = .{ .browser_network_block = {} } }, 12, 0, "browser.networkBlock", 0) == .granted);
    // 대조: block cap 은 다른 메서드(network·networkRecord·navigate)를 인가하지 않는다.
    for ([_][]const u8{ "browser.network", "browser.networkRecord", "browser.navigate", "browser.getCookies" }) |m|
        try testing.expect(capmod.authorize(.{ .surface_id = 12, .generation = 0, .scope = .{ .browser_network_block = {} } }, 12, 0, m, 0) == .deny);
}

test "W9d③ v20b R11b: pane 을 못 찾은 연결(cap 만) — block cap 이 있으면 op 은 나가되 pane grant 가 없다(앱은 실패로 답한다), 없으면 균일 -32002" {
    const req = blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"]");
    var grants: cpg.PaneGrantStore = .{};
    switch (try dispatchBrowser(testing.allocator, req, fx_engine, &.{}, null, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unauthorized)), try errCode(e));
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedErr;
        },
        else => return error.ExpectedErr,
    }
    const caps = [_]capmod.Capability{.{ .surface_id = 12, .generation = 0, .scope = .{ .browser_network_block = {} } }};
    switch (try dispatchBrowser(testing.allocator, req, fx_engine, &caps, null, &grants, 0)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expect(op.pane_grant == null);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.Unexpected,
    }
    // 앱은 그 op 에 막기의 grant 이름으로 실패한다(B N7 — 전에는 「network reads need a browser_network grant」). 사용자에게 가는 글.
    const out = try serializeBrowserResponseStatus(testing.allocator, req, .failed, "request blocking needs a browser_network_block grant for this pane");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "-32603") != null and std.mem.indexOf(u8, out, "browser_network_block grant") != null);
}

test "W9d③ v20b R11c: block grant 가 다른 사이트(bank.test)에 묶였다 — 지금 문서(example)에서는 add 가 다시 묻고, list 는 묻지 않고 -32002(그 사이트의 규칙을 보이지 않는다)" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_block, .host = cpg.GrantHost.init("bank.test") });
    try expectEngineNeedsGrant(blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"]"), &grants, .browser_network_block);
    try expectBlockErr(blockReq("\"action\":\"list\""), &grants, .unauthorized, null, null);
    // 하위 도메인 grant 는 상위를 덮지 않는다: block grant sub.example, 문서 example.
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_block, .host = cpg.GrantHost.init("sub.example") });
    try expectEngineNeedsGrant(blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"]"), &grants, .browser_network_block);
    // 대조: 같은 pane 의 다른 탭(11 — WebKit)은 모달 전 -32008.
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{\"id\":11,\"action\":\"add\",\"patterns\":[\"https://a.test/\"]}}", fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        else => return error.ExpectedErr,
    }
    // 파일 뷰(14)·markdown(13)·터미널(10)·없는 탭(99).
    for ([_]struct { u64, cp.ErrorCode }{ .{ 13, .unsupported_by_engine }, .{ 14, .unsupported_by_engine }, .{ 10, .unauthorized }, .{ 99, .unauthorized } }) |c| {
        var b: [256]u8 = undefined;
        const r = try std.fmt.bufPrint(&b, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{{\"id\":{d},\"action\":\"list\"}}}}", .{c[0]});
        switch (try dispatchBrowser(testing.allocator, r, fx_engine, &.{}, 10, &grants, 0)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(c[1])), try errCode(e));
            },
            .op => |op| {
                testing.allocator.free(op.arg);
                return error.ExpectedErr;
            },
            else => return error.ExpectedErr,
        }
    }
}

test "W9d③ v20b R14d: 인자 경계·나쁜 입력 — 규칙 번호 u32 끝·넘음·실수·음수·문자열, 규칙 33 개, NUL·ESC·양방향 글자·빈칸 패턴, 512/513 바이트, 종류 21 개, on:null, 중복 키" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_block, .host = cpg.GrantHost.init("example") });
    const okOp = struct {
        fn f(bytes: []const u8, g: *const cpg.PaneGrantStore) ![]const u8 {
            switch (try dispatchEngine(bytes, g)) {
                .op => |op| return op.arg,
                .err => |e| {
                    testing.allocator.free(e);
                    return error.ExpectedOp;
                },
                else => return error.ExpectedOp,
            }
        }
    }.f;
    const a1 = try okOp(blockReq("\"action\":\"remove\",\"rules\":[4294967295]"), &grants);
    defer testing.allocator.free(a1);
    try testing.expectEqualStrings("{\"action\":\"remove\",\"rules\":[4294967295]}", a1);
    for ([_][]const u8{
        blockReq("\"action\":\"remove\",\"rules\":[4294967296]"),
        blockReq("\"action\":\"remove\",\"rules\":[1.0]"),
        blockReq("\"action\":\"remove\",\"rules\":[-1]"),
        blockReq("\"action\":\"remove\",\"rules\":[\"1\"]"),
        blockReq("\"action\":\"remove\",\"rules\":1"),
        blockReq("\"action\":\"add\",\"patterns\":\"https://a.test/\""),
        blockReq("\"action\":\"strict\",\"on\":null"),
        blockReq("\"action\":\"ADD\",\"patterns\":[\"https://a.test/\"]"),
        blockReq("\"action\":1"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"],\"types\":[]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\"],\"types\":\"image\""),
    }) |bad| try expectBlockErr(bad, &grants, .invalid_params, null, null);
    // 33 개 규칙 번호.
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{\"id\":12,\"action\":\"remove\",\"rules\":[");
    for (0..33) |i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", i + 1 });
    try w.writeAll("]}}");
    try expectBlockErr(w.buffered(), &grants, .invalid_params, null, null);
    // 패턴의 제어·보이지 않는 글자 — 모두 까닭과 index.
    for ([_][]const u8{
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\\u0000x\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\\u001b[31mx\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\\u202ex\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/a b\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test/\\nx\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://*evil.test/\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test:0/\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"https://a.test:65536/\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"//a.test/\"]"),
        blockReq("\"action\":\"add\",\"patterns\":[\"a.test/x\"]"),
    }) |bad| {
        switch (try dispatchEngine(bad, &grants)) {
            .err => |e| {
                defer testing.allocator.free(e);
                try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(e));
                const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, e, .{});
                defer parsed.deinit();
                // 까닭이 늘 실린다(pattern_invalid:<why> 또는 not_ascii).
                const data = parsed.value.object.get("error").?.object.get("data") orelse return error.MissingReason;
                const reason = data.object.get("reason").?.string;
                try testing.expect(std.mem.startsWith(u8, reason, "pattern_invalid:") or std.mem.eql(u8, reason, "not_ascii"));
            },
            .op => |op| {
                testing.allocator.free(op.arg);
                return error.AcceptedBadPattern;
            },
            else => return error.Unexpected,
        }
    }
    // 512 바이트 패턴은 받고 513 은 거절.
    var p512: [512]u8 = undefined;
    @memcpy(p512[0..15], "https://a.test/");
    @memset(p512[15..], 'p');
    var rb: [1200]u8 = undefined;
    const r512 = try std.fmt.bufPrint(&rb, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{{\"id\":12,\"action\":\"add\",\"patterns\":[\"{s}\"]}}}}", .{&p512});
    const a2 = try okOp(r512, &grants);
    testing.allocator.free(a2);
    var p513: [513]u8 = undefined;
    @memcpy(p513[0..15], "https://a.test/");
    @memset(p513[15..], 'p');
    const r513 = try std.fmt.bufPrint(&rb, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkBlock\",\"params\":{{\"id\":12,\"action\":\"add\",\"patterns\":[\"{s}\"]}}}}", .{&p513});
    try expectBlockErr(r513, &grants, .invalid_params, null, null);
    // 같은 키 둘(JSON 중복 키) — 거절(-32700, 어느 값이 이기는지 고르지 않는다).
    switch (try dispatchEngine(blockReq("\"action\":\"list\",\"action\":\"clear\""), &grants)) {
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.AcceptedDuplicateKey;
        },
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, -32700), try errCode(e));
        },
        else => return error.Unexpected,
    }
}

// ── W9d④: browser.networkMock ──
// 시험이 증명하는 것: 메서드 번호(op_kind 32)·이름·엔진(Chromium 만), 모달 전 검사의 차례(WebKit -32008 → 네트워크 grant 없음 -32002
// needs_network_permission → browser grant 없는 add·strict on 은 -32002 needs_browser_permission → mock grant 없는 remove·clear·list·strict off 는
// 모달 없이 -32002 → add·strict on 은 needs_grant), 인자의 엄격한 키와 까닭(패턴·종류·메서드·상태·Location·본문·머리·content_type — `data.index`·
// `data.header`), op.arg 의 정규형(본문은 base64), 앱의 거절 까닭(needs_browser_permission·tab_bytes_exceeded·resource_busy 의 resource),
// navigate 결과의 mocked.

fn mockReq(comptime params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkMock\",\"params\":{\"id\":12," ++ params ++ "}}";
}

fn expectMockErr(bytes: []const u8, grants: *const cpg.PaneGrantStore, code: cp.ErrorCode, reason: ?[]const u8, extra: ?struct { index: ?i64 = null, header: ?[]const u8 = null }) !void {
    switch (try dispatchEngine(bytes, grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(code)), try errCode(e));
            if (reason) |r| {
                const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, e, .{});
                defer parsed.deinit();
                const data = parsed.value.object.get("error").?.object.get("data").?.object;
                try testing.expectEqualStrings(r, data.get("reason").?.string);
                if (extra) |x| {
                    if (x.index) |i| try testing.expectEqual(i, data.get("index").?.integer);
                    if (x.header) |h| try testing.expectEqualStrings(h, data.get("header").?.string);
                }
            }
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedErr;
        },
        else => return error.ExpectedErr,
    }
}

test "W9d④: networkMock 은 32 — Chromium 만, 모달 전 검사의 차례(-32008 → needs_network_permission → needs_browser_permission → mock grant 없는 remove·clear·list·strict off 는 -32002 → add·strict on 은 모달)" {
    try testing.expectEqual(@as(u8, 32), @as(u8, @backingInt(BrowserMethod.network_mock)));
    try testing.expectEqual(BrowserMethod.network_mock, parseBrowserMethod("networkMock").?);
    try testing.expectEqualStrings("networkMock", browserMethodWireName(.network_mock));
    try testing.expect(!engineSupports(.webkit, .network_mock) and engineSupports(.chromium, .network_mock));
    const add = mockReq("\"action\":\"add\",\"pattern\":\"https://example/api/*\",\"types\":[\"xhr\"],\"response\":{\"body\":\"{}\",\"content_type\":\"application/json\"}");
    const list = mockReq("\"action\":\"list\"");
    const strict_on = mockReq("\"action\":\"strict\",\"on\":true");
    const strict_off = mockReq("\"action\":\"strict\",\"on\":false");
    var grants: cpg.PaneGrantStore = .{};
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkMock\",\"params\":{\"id\":11,\"action\":\"list\"}}", fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        else => return error.ExpectedErr,
    }
    for ([_][]const u8{ add, list, strict_on }) |req| try expectMockErr(req, &grants, .unauthorized, "needs_network_permission", null);
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    // browser grant 가 없다 — 바꾸기를 더하는 꼴은 모달 없이 needs_browser_permission(가짜는 그 사이트로서 코드를 돌린다).
    try expectMockErr(add, &grants, .unauthorized, "needs_browser_permission", null);
    try expectMockErr(strict_on, &grants, .unauthorized, "needs_browser_permission", null);
    try expectMockErr(list, &grants, .unauthorized, null, null);
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    try expectEngineNeedsGrant(add, &grants, .browser_network_mock);
    try expectEngineNeedsGrant(strict_on, &grants, .browser_network_mock);
    try expectMockErr(list, &grants, .unauthorized, null, null);
    try expectMockErr(strict_off, &grants, .unauthorized, null, null);
    try expectMockErr(mockReq("\"action\":\"clear\""), &grants, .unauthorized, null, null);
    try expectMockErr(mockReq("\"action\":\"remove\",\"rules\":[1]"), &grants, .unauthorized, null, null);
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_mock, .host = cpg.GrantHost.init("example") });
    switch (try dispatchEngine(mockReq("\"action\":\"add\",\"pattern\":\"HTTPS://Example/api/*\",\"types\":[\"xhr\"],\"methods\":[\"get\",\"POST\"],\"response\":{\"status\":201,\"content_type\":\"application/json\",\"headers\":{\"X-Mock\":\"1\"},\"body\":\"hi\"}"), &grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.network_mock, op.method);
            try testing.expectEqual(capmod.ScopeClass.browser_network_mock, op.pane_grant.?.scope);
            try testing.expectEqualStrings("{\"action\":\"add\",\"pattern\":\"https://example/api/*\",\"types\":8192,\"methods\":5,\"response\":{\"status\":201,\"content_type\":\"application/json\",\"headers\":[[\"X-Mock\",\"1\"]],\"body_base64\":\"aGk=\"}}", op.arg);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
    // browser grant 를 잃으면(메뉴 철회) mock grant 가 있어도 바꾸기는 needs_browser_permission, 보기는 그대로 된다.
    grants.revoke(10, 12, .browser);
    try expectMockErr(add, &grants, .unauthorized, "needs_browser_permission", null);
    switch (try dispatchEngine(list, &grants)) {
        .op => |op| testing.allocator.free(op.arg),
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
}

test "W9d④: networkMock 인자 — action 마다 키, 패턴·종류·메서드·상태·Location·본문·머리·content_type 의 까닭과 index·header" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_mock, .host = cpg.GrantHost.init("example") });
    const Case = struct { req: []const u8, reason: []const u8, index: ?i64 = null, header: ?[]const u8 = null };
    for ([_]Case{
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"ws://a.test/\""), .reason = "pattern_invalid:scheme" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://한.test/\""), .reason = "not_ascii" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"types\":[\"xhr\",\"service_worker\"]"), .reason = "types_invalid", .index = 1 },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"types\":[\"preload\"]"), .reason = "types_invalid", .index = 0 },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"types\":[\"script\",\"image\",\"shared_worker\"]"), .reason = "types_invalid", .index = 2 }, // 결정 A 2026-11-11
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"methods\":[\"GET\",\"PROPFIND\"]"), .reason = "methods_invalid", .index = 1 },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"status\":101}"), .reason = "status_invalid" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"status\":302}"), .reason = "location_required" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"status\":302,\"headers\":{\"Location\":\"//evil.test/\"}}"), .reason = "location_invalid", .header = "Location" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"status\":204,\"body\":\"x\"}"), .reason = "body_not_allowed" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"headers\":{\"Set-Cookie\":\"a=1\"}}"), .reason = "header_forbidden", .header = "Set-Cookie" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"headers\":{\"Accept-CH\":\"Sec-CH-UA\"}}"), .reason = "header_forbidden", .header = "Accept-CH" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"headers\":{\"X-A\":\"caf\\u00e9\"}}"), .reason = "header_invalid", .header = "X-A" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"content_type\":\"nope\"}"), .reason = "content_type_invalid" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"body_base64\":\"AAA=\"}"), .reason = "content_type_downloads" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"body\":\"a\",\"body_base64\":\"YQ==\"}"), .reason = "body_both" },
        .{ .req = mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"types\":[\"xhr\"],\"response\":{\"body_base64\":\"Y Q==\"}"), .reason = "base64_invalid" },
        .{ .req = mockReq("\"action\":\"strict\""), .reason = "strict_needs_on" },
    }) |c| try expectMockErr(c.req, &grants, .invalid_params, c.reason, .{ .index = c.index, .header = c.header });
    // 종류로 문서를 빼면 바이트 본문도 된다.
    switch (try dispatchEngine(mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"types\":[\"xhr\"],\"response\":{\"body_base64\":\"AAA=\"}"), &grants)) {
        .op => |op| testing.allocator.free(op.arg),
        else => return error.ExpectedOp,
    }
    // 513 KiB 본문 — body_too_large.
    const big = try testing.allocator.alloc(u8, 513 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    const req = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.networkMock\",\"params\":{{\"id\":12,\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{{\"body\":\"{s}\"}}}}}}", .{big});
    defer testing.allocator.free(req);
    try expectMockErr(req, &grants, .invalid_params, "body_too_large", null);
    for ([_][]const u8{
        mockReq("\"action\":\"nope\""),
        mockReq("\"action\":\"add\""),
        mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"rules\":[1]"),
        mockReq("\"action\":\"list\",\"pattern\":\"https://a.test/\""),
        mockReq("\"action\":\"remove\""),
        mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"x\":1}"),
        mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"response\":{\"headers\":{\"X-A\":1}}"),
    }) |bad| try expectMockErr(bad, &grants, .invalid_params, null, null);
}

test "W9d④: 앱의 거절 까닭 — needs_browser_permission 은 -32002, 앱 본문 상한은 -32603 resource, tab_bytes_exceeded 는 -32602, navigate 결과의 mocked" {
    const req = mockReq("\"action\":\"list\"");
    const Case = struct { payload: []const u8, code: cp.ErrorCode, reason: []const u8 };
    for ([_]Case{
        .{ .payload = "{\"reason\":\"needs_browser_permission\",\"message\":\"m\"}", .code = .unauthorized, .reason = "needs_browser_permission" },
        .{ .payload = "{\"reason\":\"resource_busy\",\"message\":\"m\",\"resource\":\"browser-mock-bytes\"}", .code = .internal_error, .reason = "browser-mock-bytes" },
        .{ .payload = "{\"reason\":\"tab_bytes_exceeded\",\"message\":\"m\"}", .code = .invalid_params, .reason = "tab_bytes_exceeded" },
    }) |c| {
        const out = try serializeBrowserResponseStatus(testing.allocator, req, .failed, c.payload);
        defer testing.allocator.free(out);
        try testing.expectEqual(@as(i64, @backingInt(c.code)), try errCode(out));
        try testing.expect(std.mem.indexOf(u8, out, c.reason) != null);
    }
    const nav = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"browser.navigate\",\"params\":{\"id\":12,\"url\":\"https://a.test/\"}}";
    const mocked = try serializeBrowserResponseStatus(testing.allocator, nav, .success, "{\"loaded\":true,\"mocked\":true,\"mock_rule\":4}");
    defer testing.allocator.free(mocked);
    try testing.expect(std.mem.indexOf(u8, mocked, "\"loaded\":true,\"mocked\":true,\"mock_rule\":4") != null);
}

// W9d④ 스모크에서 찾은 빈 곳: `network --mocked` 의 `mocked` 키가 거르기 params 에 없어 -32602 였다. 받고(참·거짓만), 앱으로 넘기는 인자에 싣는다.
test "W9d④: network 거르기 params 의 mocked — 받아서 앱 인자에 싣고, 참·거짓이 아니면 거절, 없으면 싣지 않는다" {
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"mocked\":true}", .{});
    defer v.deinit();
    const p = try parseNetworkParams(v.value);
    try testing.expect(p.mocked and !p.blocked);
    const arg = try serializeNetworkArg(testing.allocator, p);
    defer testing.allocator.free(arg);
    try testing.expect(std.mem.indexOf(u8, arg, "\"mocked\":true") != null);
    const bad = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1,\"mocked\":1}", .{});
    defer bad.deinit();
    try testing.expectError(error.InvalidParams, parseNetworkParams(bad.value));
    const none = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"id\":1}", .{});
    defer none.deinit();
    const plain = try serializeNetworkArg(testing.allocator, try parseNetworkParams(none.value));
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "mocked") == null);
}

test "W9d④ 변이: networkMock 인자 — 빈 methods 배열은 거절(0 은 「모든 메서드」 라 빈 목록이 그 뜻이 되면 안 된다)" {
    var grants: cpg.PaneGrantStore = .{};
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network_mock, .host = cpg.GrantHost.init("example") });
    try expectMockErr(mockReq("\"action\":\"add\",\"pattern\":\"https://a.test/\",\"methods\":[]"), &grants, .invalid_params, null, null);
}

// ── W9e①: browser.emulate ──
// 시험이 증명하는 것: 메서드 번호(op_kind 33 — Swift·앱의 wire)·이름·엔진(Chromium 만), 모달 전 검사의 차례(WebKit -32008 → 인자 -32602 + 까닭 →
// grant 없는 clear·get 은 모달 없이 -32002 → set 은 needs_grant{browser_emulation}), browser grant 는 요구하지 않는다, op.arg 의 정규형, 앱의 거절
// 까닭마다 코드(resource_busy 는 -32603, needs_grant 는 -32002), browser.list 의 emulation 요약.

fn emuReq(comptime params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.emulate\",\"params\":{\"id\":12," ++ params ++ "}}";
}

fn expectEmuErr(bytes: []const u8, grants: *const cpg.PaneGrantStore, code: cp.ErrorCode, reason: ?[]const u8) !void {
    switch (try dispatchEngine(bytes, grants)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(code)), try errCode(e));
            if (reason) |r| {
                const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, e, .{});
                defer parsed.deinit();
                try testing.expectEqualStrings(r, parsed.value.object.get("error").?.object.get("data").?.object.get("reason").?.string);
            }
        },
        .op => |op| {
            testing.allocator.free(op.arg);
            return error.ExpectedErr;
        },
        else => return error.ExpectedErr,
    }
}

test "W9e①: emulate 는 33 — Chromium 만, 모달 전 검사의 차례(-32008 → 인자 -32602 + 까닭 → grant 없는 clear·get 은 -32002 → set 은 모달), browser grant 없이도 묻는다" {
    try testing.expectEqual(@as(u8, 33), @as(u8, @backingInt(BrowserMethod.emulate)));
    try testing.expectEqual(BrowserMethod.emulate, parseBrowserMethod("emulate").?);
    try testing.expectEqualStrings("emulate", browserMethodWireName(.emulate));
    try testing.expect(!engineSupports(.webkit, .emulate) and engineSupports(.chromium, .emulate));
    var grants: cpg.PaneGrantStore = .{};
    // WebKit 탭 — 모달 전 -32008(인자가 틀려도).
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.emulate\",\"params\":{\"id\":11,\"action\":\"nope\"}}", fx_engine, &.{}, 10, &grants, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
        },
        else => return error.ExpectedErr,
    }
    // 인자 — 모달 전에 까닭.
    try expectEmuErr(emuReq("\"action\":\"set\",\"viewport\":{\"width\":0,\"height\":1}"), &grants, .invalid_params, "viewport_invalid");
    try expectEmuErr(emuReq("\"action\":\"set\",\"bogus\":1"), &grants, .invalid_params, "unknown_key");
    try expectEmuErr(emuReq("\"action\":\"set\",\"timezone\":\"Asia/Kolkata;\""), &grants, .invalid_params, "timezone_invalid");
    // grant 가 없다 — clear·get 은 모달 없이, set 은 모달(browser grant 가 없어도 — peer scope).
    try expectEmuErr(emuReq("\"action\":\"get\""), &grants, .unauthorized, null);
    try expectEmuErr(emuReq("\"action\":\"clear\""), &grants, .unauthorized, null);
    try expectEngineNeedsGrant(emuReq("\"action\":\"set\",\"timezone\":\"UTC\""), &grants, .browser_emulation);
    // browser·network grant 는 흉내를 함의하지 않는다.
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try expectEngineNeedsGrant(emuReq("\"action\":\"set\",\"timezone\":\"UTC\""), &grants, .browser_emulation);
    // emulation grant — op(정규형 인자).
    try grants.grant(.{ .pane = 10, .target = 12, .scope = .browser_emulation, .host = cpg.GrantHost.init("example") });
    switch (try dispatchEngine(emuReq("\"action\":\"set\",\"locale\":\"fr-FR\",\"vision\":null,\"reload\":false"), &grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.emulate, op.method);
            try testing.expectEqual(capmod.ScopeClass.browser_emulation, op.pane_grant.?.scope);
            try testing.expectEqualStrings("{\"action\":\"set\",\"locale\":\"fr-FR\",\"vision\":null}", op.arg);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
    // 다른 사이트로 묶인 grant(지금 문서 https://example/ 를 덮지 않는다) — set 은 다시 묻는다, get 은 모달 없이 거절.
    var other: cpg.PaneGrantStore = .{};
    try other.grant(.{ .pane = 10, .target = 12, .scope = .browser_emulation, .host = cpg.GrantHost.init("bank.test") });
    try expectEngineNeedsGrant(emuReq("\"action\":\"set\",\"timezone\":\"UTC\""), &other, .browser_emulation);
    try expectEmuErr(emuReq("\"action\":\"get\""), &other, .unauthorized, null);
}

test "W9e①: 앱의 거절 까닭은 까닭마다 코드 — 바꾸기 상한은 -32603, 권한은 -32002" {
    const req = emuReq("\"action\":\"set\",\"timezone\":\"UTC\"");
    const Case = struct { payload: []const u8, code: cp.ErrorCode, reason: []const u8 };
    for ([_]Case{
        .{ .payload = "{\"reason\":\"resource_busy\",\"message\":\"m\"}", .code = .internal_error, .reason = "resource_busy" },
        .{ .payload = "{\"reason\":\"needs_grant\",\"message\":\"m\"}", .code = .unauthorized, .reason = "needs_grant" },
    }) |c| {
        const out = try serializeBrowserResponseStatus(testing.allocator, req, .failed, c.payload);
        defer testing.allocator.free(out);
        try testing.expectEqual(@as(i64, @backingInt(c.code)), try errCode(out));
        try testing.expect(std.mem.indexOf(u8, out, c.reason) != null);
    }
    const ok = try serializeBrowserResponseStatus(testing.allocator, req, .success, "{\"emulation\":{},\"active\":false}");
    defer testing.allocator.free(ok);
    try testing.expect(std.mem.indexOf(u8, ok, "\"result\":{\"emulation\":{},\"active\":false}") != null);
}

test "W9e①: browser.list 는 흉내가 설정된 탭에 emulation{summary, active} 를 싣는다" {
    const surfaces = [_]cs.SurfaceDto{
        .{ .surface_id = 12, .title = "chromium", .window = 1, .detail = .{ .web = .{ .url = "https://example/", .panel_kind = .browser, .loading = false, .trust = .untrusted, .engine = .chromium, .controllable = true, .emulation = cs.WebMeta.Emulating.init("390\u{00D7}844 mobile, fr-FR, off-site", false) } } },
    };
    const ids = [_]u64{12};
    const windows = [_]wm.WindowMembershipSnapshot{.{ .window_id = 1, .window_kind = .normal, .surface_ids = &ids }};
    const w = try serializeBrowserListResult(testing.allocator, .{ .number = 1 }, .{ .surfaces = &surfaces, .windows = &windows });
    defer testing.allocator.free(w);
    try testing.expect(std.mem.indexOf(u8, w, "\"emulation\":{\"summary\":\"390\u{00D7}844 mobile, fr-FR, off-site\",\"active\":false}") != null);
}

// ── W9e②: browser.trace ──
// 시험이 증명하는 것: 메서드 번호(op_kind 34 — Swift·앱의 wire)·이름·엔진(Chromium 만)·scope(browser_network), 검사의 차례(WebKit -32008 →
// browser grant 가 없으면 -32002 needs_browser_permission → 인자 -32602 + 까닭), 인가된 탭은 op(정규형 인자) — **사용자 탭도**(탭과 함께
// 생긴 grant 가 아니어도 — 사용자 결정 2026-11-17 「사용자 탭 trace 열기」, 그 전의 -32008 trace_user_tab_unsupported 는 없다), 앱의 거절 까닭
// (trace_busy 는 -32603 + retry_after_ms), emulate 의 W9e② 거절(no_agent_process)은 -32602.

fn traceReq(comptime params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.trace\",\"params\":{\"id\":12," ++ params ++ "}}";
}

fn expectTraceOp(bytes: []const u8, grants: *const cpg.PaneGrantStore) !void {
    switch (try dispatchEngine(bytes, grants)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.trace, op.method);
            try testing.expectEqual(capmod.ScopeClass.browser_network, op.pane_grant.?.scope);
            try testing.expectEqual(@as(u64, 10), op.pane_grant.?.pane);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
}

test "W9e②: trace 는 34 — Chromium 만, 사용자 탭도 op(2026-11-17), browser grant 없으면 -32002, 인자 까닭, grant 가 없으면 needs_grant" {
    try testing.expectEqual(@as(u8, 34), @as(u8, @backingInt(BrowserMethod.trace)));
    try testing.expectEqual(BrowserMethod.trace, parseBrowserMethod("trace").?);
    try testing.expect(!engineSupports(.webkit, .trace) and engineSupports(.chromium, .trace));
    try testing.expectEqual(capmod.ScopeClass.browser_network, capmod.methodRequiredScope("browser.trace").?);
    // 아무 grant 도 없다 — 다른 메서드처럼 needs_grant(앱은 전권을 넣지 못한 것 — 표가 꽉 찼다 — 으로 끝낸다). -32008 이 아니다.
    var none: cpg.PaneGrantStore = .{};
    try expectEngineNeedsGrant(traceReq("\"action\":\"start\""), &none, .browser_network);
    // 사용자 탭 — 전권이 넣은 grant 둘(탭과 함께 생긴 것이 아니다): 이제 trace 가 된다.
    var user: cpg.PaneGrantStore = .{};
    try user.grant(.{ .pane = 10, .target = 12, .scope = .browser, .any_host = true });
    try user.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .any_host = true });
    try expectTraceOp(traceReq("\"action\":\"start\""), &user);
    try expectTraceOp(traceReq("\"action\":\"status\""), &user);
    // 사이트에 묶인 grant 도 지금 문서의 호스트를 덮으면 된다(예전 모달이 준 꼴).
    var host_bound: cpg.PaneGrantStore = .{};
    try host_bound.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    try host_bound.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .host = cpg.GrantHost.init("example") });
    try expectTraceOp(traceReq("\"action\":\"start\""), &host_bound);
    // 네트워크 grant 는 있는데 browser grant 가 없다(사용자 탭이든 에이전트 탭이든) — -32002 needs_browser_permission.
    var no_browser: cpg.PaneGrantStore = .{};
    try no_browser.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .any_host = true });
    try expectEmuErr(traceReq("\"action\":\"start\""), &no_browser, .unauthorized, "needs_browser_permission");
    var agent: cpg.PaneGrantStore = .{};
    try agent.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .any_host = true, .birth = true });
    try expectEmuErr(traceReq("\"action\":\"start\""), &agent, .unauthorized, "needs_browser_permission");
    try agent.grant(.{ .pane = 10, .target = 12, .scope = .browser });
    // 인자 — 인가된 뒤 까닭.
    try expectEmuErr(traceReq("\"action\":\"start\",\"duration_ms\":50"), &agent, .invalid_params, "duration_invalid");
    try expectEmuErr(traceReq("\"action\":\"start\",\"bogus\":1"), &agent, .invalid_params, "unknown_key");
    switch (try dispatchEngine(traceReq("\"action\":\"start\",\"duration_ms\":2000"), &agent)) {
        .op => |op| {
            defer testing.allocator.free(op.arg);
            try testing.expectEqual(BrowserMethod.trace, op.method);
            try testing.expectEqual(capmod.ScopeClass.browser_network, op.pane_grant.?.scope);
            try testing.expectEqualStrings("{\"action\":\"start\",\"reload\":false,\"duration_ms\":2000,\"screenshots\":true}", op.arg);
        },
        .err => |e| {
            testing.allocator.free(e);
            return error.ExpectedOp;
        },
        else => return error.ExpectedOp,
    }
    // 다른 pane 이 연 탭 — 그 pane 의 grant 는 이 pane 을 인가하지 않는다(needs_grant — 전권이 이 pane 에 넣으면 된다).
    var other_pane: cpg.PaneGrantStore = .{};
    try other_pane.grant(.{ .pane = 99, .target = 12, .scope = .browser_network, .any_host = true, .birth = true });
    try other_pane.grant(.{ .pane = 99, .target = 12, .scope = .browser });
    try expectEngineNeedsGrant(traceReq("\"action\":\"status\""), &other_pane, .browser_network);
    // …전권이 이 pane 에 넣은 뒤에는 된다(다른 pane 이 연 에이전트 탭도 이 pane 에게는 「자기가 열지 않은 탭」).
    try other_pane.grant(.{ .pane = 10, .target = 12, .scope = .browser, .any_host = true });
    try other_pane.grant(.{ .pane = 10, .target = 12, .scope = .browser_network, .any_host = true });
    try expectTraceOp(traceReq("\"action\":\"status\""), &other_pane);
    // WebKit 탭은 엔진이 먼저(-32008 — 엔진 까닭이고 사용자 탭 까닭은 어디에도 없다).
    switch (try dispatchBrowser(testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"browser.trace\",\"params\":{\"id\":11,\"action\":\"start\"}}", fx_engine, &.{}, 10, &agent, 0)) {
        .err => |e| {
            defer testing.allocator.free(e);
            try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.unsupported_by_engine)), try errCode(e));
            try testing.expect(std.mem.indexOf(u8, e, "trace_user_tab_unsupported") == null);
        },
        else => return error.ExpectedErr,
    }
}

test "W9e②: 앱의 거절 까닭 — trace_busy 는 -32603 + retry_after_ms, emulate 의 no_agent_process 는 -32602" {
    const busy = try serializeBrowserResponseStatus(testing.allocator, traceReq("\"action\":\"start\""), .failed, "{\"reason\":\"trace_busy\",\"message\":\"m\",\"retry_after_ms\":4000}");
    defer testing.allocator.free(busy);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(busy));
    try testing.expect(std.mem.indexOf(u8, busy, "\"retry_after_ms\":4000") != null);
    // 사용자 탭의 옛 거절(offline_user_tab·network_preset_only·흉내의 no_site)은 걷었다(사용자 결정 2026-11-17 — 에이전트는 사용자와 같은 힘).
    for ([_][]const u8{"no_agent_process"}) |r| {
        var pb: [128]u8 = undefined;
        const payload = try std.fmt.bufPrint(&pb, "{{\"reason\":\"{s}\",\"message\":\"m\"}}", .{r});
        const out = try serializeBrowserResponseStatus(testing.allocator, emuReq("\"action\":\"set\",\"cpu\":4"), .failed, payload);
        defer testing.allocator.free(out);
        try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(out));
        try testing.expect(std.mem.indexOf(u8, out, r) != null);
    }
    // 엔진·탭 쪽의 시작 실패는 -32603(인자가 아니다), 결과가 없는 read 는 -32602.
    const late = try serializeBrowserResponseStatus(testing.allocator, traceReq("\"action\":\"start\""), .failed, "{\"reason\":\"start_timeout\",\"message\":\"m\"}");
    defer testing.allocator.free(late);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.internal_error)), try errCode(late));
    const none = try serializeBrowserResponseStatus(testing.allocator, traceReq("\"action\":\"read\""), .failed, "{\"reason\":\"not_tracing\",\"message\":\"m\"}");
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(i64, @backingInt(cp.ErrorCode.invalid_params)), try errCode(none));
    const ok = try serializeBrowserResponseStatus(testing.allocator, traceReq("\"action\":\"stop\""), .success, "{\"state\":\"done\",\"summary\":{}}");
    defer testing.allocator.free(ok);
    try testing.expect(std.mem.indexOf(u8, ok, "\"result\":{\"state\":\"done\",\"summary\":{}}") != null);
}
