# 세션 컨트롤 플레인 — 보안 (§8)

> **구현 이력 안내:** 이 문서에서 1e·1g·5b 같은 슬라이스 번호와 함께 쓰는 완료·후속·구현 상태 표기는 보안 경계가 형성된 순서를 보존하는 연대기이며 현재 진행 상태가 아니다. 현재 검증 범위와 남은 gate는 [검증 매트릭스](verification-matrix.md)가 소유한다.

웹 브리지 노출 게이트, 소켓 권한과 peer-cred, capability 인가, self-origin 증명, 환경변수 redaction, WebDriver 어댑터와 SSH 원격의 신뢰 경계다.

> **절 번호는 파일을 넘어 이어진다.** 본문이 `§8.1`처럼 절만 가리키면 아래에서 소유 파일을 찾는다 — §1~§3·§5~§7·§10·§13~§15 [control-plane.md](control-plane.md) · §4 [transport·프로토콜](control-plane-protocol.md) · §8 [보안](control-plane-security.md) · §9.1·§9.6 [browser.\* 코어와 CLI](control-plane-browser.md) · §9.2~§9.3 [라이브 배선](control-plane-browser-wiring.md) · §9.4 [프로토콜 리뷰](control-plane-browser-review.md) · §9.5 [지속 세션·이벤트·대용량 결과](control-plane-browser-session.md) · §11~§12·§16 [구현 Phase와 검증](plans/control-plane.md)

## 8. 보안

컨트롤 플레인은 같은 uid 안에서도 신뢰가 다른 코드(웹 콘텐츠·저권한 자동화·sudo 세션)가 공존한다고 가정한다. "uid가 같으면 신뢰가 같다"고 보지 않는다.

### 8.1 웹 브리지 노출 게이트
- `window.maru.*`는 신뢰 콘텐츠에만 주입한다. maru가 빌드해 `maru-app://` 커스텀 스킴으로 서빙하는 콘텐츠(마크다운 등)만 브리지를 받고, `panel_kind=browser`(임의 URL)에는 주입하지 않는다.
- 브리지를 isolated `WKContentWorld`에만 등록한다(spike 실측: 임의 페이지 page-world에서 `window.maru` 접근 불가, isolated world에서만 가능). 단 **`forMainFrameOnly`는 주입 user script에만 적용**되고 메시지 핸들러 등록은 world-scope라 프레임을 안 가린다 — 따라서 **핸들러 진입에서 `frameInfo.isMainFrame`+`securityOrigin`을 검사**해 서브프레임·clickjacking을 막는다(enforcement 디테일은 [web-panel.md] §7).
- 신뢰 콘텐츠도 자기 surface(또는 명시 위임)만 제어한다.
- **브리지는 sanitizer에 전적으로 의존하지 않는다(origin 격리 명시).** `.md`는 비신뢰 데이터(§8.1 위 문단·[web-panel.md] §7)인데 브리지가 그 콘텐츠를 서빙하는 origin에 살면, sanitizer 한 번 우회(mXSS·DOM clobbering·SVG/MathML)로 브리지에 도달한다. 따라서 (a) 브리지는 **신뢰 viewer shell origin에만** 붙이고 md-derived 문서는 브리지가 없는 **별도 origin**으로 렌더한다(sanitizer 우회는 script 실행까지만, 브리지 미도달), (b) `securityOrigin` 검사는 scheme(`maru-app://`) 수준이 아니라 **정확한 shell origin**으로 pin, (c) `panel_kind=browser`(untrusted) `WKWebViewConfiguration`에는 `maru-app://` scheme handler와 message handler를 **애초에 등록하지 않고** `maru-app://` 네비게이션도 `decidePolicyForNavigationAction`에서 차단한다(origin 위장으로 브리지 탈취 방지). 상세는 [web-panel.md] §7.

#### 8.1.1 5b — trusted bridge 설계 (isolated world 주입/미주입 + 프레임 검증)

Phase 5 두 번째 슬라이스. §8.1 브리지 게이트를 **구현**한다: 신뢰 콘텐츠(maru-app:// UI, Phase 7)가 `window.maru.*`로 maru에 콜백하는 브리지를 **isolated `WKContentWorld`에만** 주입해, 임의 page-world JS(md sanitizer 우회 mXSS 등)가 브리지에 못 닿게 한다(2026-06 spike 실측: isolated world만 접근 가능).

**의존성·시퀀싱(정직)**: 브리지 origin **exact-pin**(§8.1 (b))은 신뢰 origin `maru-app://`가 필요한데 그건 **5c**다. 그리고 브리지는 **신뢰 콘텐츠 전용**인데 현재는 `browser`(untrusted, 빈 흰 HTML)만 있다. 따라서 5b는 **브리지 메커니즘 + `isMainFrame` 검증 + 격리 자동 E2E**를 **fixture 신뢰 config**로 확립하고, 실 `maru-app://` origin-pin·CSP·스킴 샌드박스는 5c, 실 `window.maru.*` API 표면·신뢰 UI는 5d+/Phase 7로 둔다. untrusted(browser) 패널엔 브리지를 **애초에 미등록**(§8.1 (c)).

**① 브리지 등록(신뢰 패널만)** — 신뢰 `WKWebViewConfiguration`에: `WKContentWorld.world(name:"MaruBridge")`(page-world와 격리된 named isolated world) + `userContentController.addScriptMessageHandler(_, contentWorld: bridgeWorld, name:"maru")`(**WKScriptMessageHandlerWithReply** — async 응답, macOS 11+) + `WKUserScript(<window.maru shim>, .atDocumentStart, forMainFrameOnly: true, in: bridgeWorld)`. shim은 isolated world에 `window.maru.request(method, params) → Promise`(핸들러 postMessage + reply)를 깐다. `forMainFrameOnly`는 **user script에만** 적용되고 핸들러 등록은 world-scope(프레임 무관)라 → ②로 별도 검증.

**② 핸들러 진입 검증(§8.1·[web-panel.md] §7)** — 매 메시지: `frameInfo.isMainFrame`(서브프레임 거부 — clickjacking·중첩 차단) + `securityOrigin` **exact 신뢰 origin 일치**(**5c에서 `maru-app://` origin으로 pin** — 5b는 fixture origin 자리만, scheme 수준 매칭 아님). 둘 중 하나라도 불일치면 거부(reply 에러). 통과 시 신뢰 method subset으로 라우팅(5b 최소: round-trip 증명 `maru.hello()`→server_version 응답 **1개**; 실 method는 5d+/Phase 7).

**③ untrusted(browser) 격리** — `browser` 패널 config엔 message handler·isolated shim **미등록**(브리지 부재 — 힙 격리 1차). `maru-app://` 네비 차단·per-surface `WKProcessPool`/`WKWebsiteDataStore` 분리는 5c/후속(§7).

**④ 격리 자동 E2E(macOS smoke)** — 신뢰 fixture 패널에 테스트 페이지 로드 후: `evaluateJavaScript("typeof window.maru", in: bridgeWorld)`→`"object"`(isolated 접근) · `evaluateJavaScript(…, in: .page)`→`"undefined"`(page-world 미접근 — §8.1 spike 자동화) · `maru.hello()` round-trip→version(핸들러 도달) · 미등록 browser 패널→window.maru 부재. smoke 요약에 `bridge_isolated_ok`/`bridge_pageworld_absent` 단언(WKWebView·evaluateJavaScript async라 헤드리스 Zig 아니라 macos smoke E2E).

**⑤ 슬라이스 경계** — 5b=브리지 메커니즘·`isMainFrame`·격리 E2E(fixture). **5c**=`maru-app://` origin exact-pin·엄격 CSP·realpath/symlink/traversal 스킴 샌드박스. **5d**=browser.* 실 ops(browser 패널 navigate/evaluate). 실 `window.maru.*` API·신뢰 UI=Phase 7.

**⑥ 구현 상태 — 5b 구현 완료(5b-1 코어 + 5b-2 Swift 배선)**
- **5b-1(브리지 디스패치 코어 — L2 순수·헤드리스)**: `src/session/control_bridge.zig` — `dispatchBridge(gpa, request_bytes, server_version)`가 신뢰 브리지 요청 한 줄(JSON-RPC 2.0)을 처리해 응답 한 줄을 만든다. **auth 없음**(신뢰는 Swift가 origin/frame으로 확립 — 위 ②). 5b 최소 method = `hello`→`{protocol, server_version}`(round-trip 증명), 미지원 method→`method_not_found`, 비-request→`invalid_request`. wire 스키마는 소켓과 동일(cp.parseMessage/serializeError/writeId 재사용). C-ABI = `maru_macos_app_bridge_dispatch`(app_host_abi.{zig,h}). server_version은 소켓 hello와 같은 단일 출처(`control_hello_version`). 헤드리스 테스트(hello round-trip·method_not_found·invalid_request·parse 실패·minified).
- **5b-2(Swift 브리지 배선 + 격리 E2E — 구현 완료)**: `MaruAppHost.swift`의 `MaruBridgeHandler`(WKScriptMessageHandlerWithReply). 신뢰(markdown) 패널 config에만 `WKContentWorld.world(name:"MaruBridge")`(page-world와 격리) + `addScriptMessageHandler(_, contentWorld: world, name:"maru")` + `WKUserScript(shim, .atDocumentStart, forMainFrameOnly:true, in: world)`을 등록한다. shim은 isolated world에 `window.maru.request/hello`(postMessage→Promise)를 깔고 로드 시 `maru.hello()` 결과를 공유 DOM(#bridge-status)에 적는다. 핸들러 진입서 **`frameInfo.isMainFrame` + `securityOrigin`(protocol=`maru-app`·host=`app`) exact-pin**을 검사(둘 중 하나라도 불일치=reply 에러)한 뒤 통과분만 `maru_macos_app_bridge_dispatch`(5b-1)로 넘긴다. browser(비신뢰) 패널엔 브리지 **미등록**(bridgeWorld=nil). **격리 자동 E2E(macos smoke, MARU_WEB_PANEL_MARKDOWN)**: `bridge_isolated_probe=object`(isolated world 접근) · `bridge_pageworld_probe=undefined`(page-world 미접근=격리) · `bridge_hello_version=0.1.0`(callAsyncJavaScript로 `await maru.hello()` round-trip) · browser 패널 `bridge_world_registered=false`. placeholder(index.html)의 #status(page-world app.js: `typeof window.maru`)·#bridge-status(isolated shim)로 GUI 손 테스트도 격리를 눈으로 확인. **범위 밖**: 실 `window.maru.*` API 표면(navigate/read 등)=5d+/Phase 7, per-surface `WKProcessPool`/`WKWebsiteDataStore` 격리=후속(§7).

### 8.2 소켓 권한·peer-cred
- 0700 전용 디렉터리 + socket path 0600. **1b 구현 확정(`control_socket.zig`)**: 권한은 `umask`가 아니라 **bind 후 `chmod(path,0600)`** 로 고정한다 — 프로세스 전역 `umask`는 멀티스레드 앱에서 다른 스레드와 경합하므로 배제하고, bind~chmod 사이 창은 부모 dir 0700이 덮는다(same-uid는 신뢰 경계 안). `fchmod(fd)`는 쓰지 않는다(spike -1). 심볼릭 링크·소유자 검증은 `fstatat(SYMLINK_NOFOLLOW)`로 bind 결과가 S_IFSOCK·소유자==우리·0600인지 확인.
- **stale 소켓 판별(§4.2)**: `flock`은 소켓 fd가 아니라 **별도 `<key>.lock` regular 파일**에 건다(macOS는 소켓 fd `flock`이 `ENOTSUP`). lock 취득 성공=옛 소유자 부재→unlink-then-bind, 실패(EWOULDBLOCK)=살아있는 인스턴스→소켓 unlink 금지·중단. bind 이후 단계 실패 시 자기 lock 파일도 errdefer로 정리(빈 잔해 누적 방지). **다른 인스턴스**의 crash 잔해는 start마다 같은 flock 메커니즘으로 회수한다(§4.2 stale prune — `pruneStaleSockets`).
- accept마다 peer uid 검증. **1b 구현**: `getpeereid(2)`(LOCAL_PEERCRED/xucred·SO_PEERCRED/ucred 이식 wrapper, uid만; pid/LOCAL_PEERPID는 1e/1g)로 peer 유효 uid를 읽어 서버 uid와 비교, 불일치 시 연결 종료. 파일 권한에만 의존하지 않는다.

### 8.3 capability 인가
- **2026-11-16 이후의 읽는 법(§8.9 「전권」)**: 아래 browser scope 문단들이 말하는 「확인 모달·사이트마다 한 번 묻는다·pane 동의」 는 사용자
  결정 2026-11-16 으로 걷혔다 — 신원 판정(§8.4 1g)을 지난 pane 은 탭에 닿는 순간 그 탭의 모든 browser scope 를 어느 호스트든 묻지 않고 받는다.
  각 문단은 그 grant 가 **무엇을 보이고 무엇을 지우는지**(투영·철회·수명)의 출처로 남는다. 모달을 전제한 문장은 그 결정 전의 이력이다.
- 같은 uid의 임의 프로세스가 모든 surface를 제어·열람하면 sudo 세션·다른 보안등급 탭에 대한 권한 상승이 된다. capability는 `metadata:self`(자기 surface 열거/조회), `metadata:window`(호출 surface가 현재 속한 window 안의 surface 열거/조회), `metadata:all`(primary+quick 포함 전체 열거/조회), `bind`(`panel.bindSession`), `read-output`(`capture`/`subscribeOutput`), `write`(`send*`), `lifecycle`(`spawn`/`close`/`resize`/`focus`/`panel.open`), `browser`(페이지 조작/관찰=`browser.getCookies` 외 `browser.*`), `browser-storage`(`browser.getCookies`/`setCookie`/`deleteCookie`/`clearStorage` — 쿠키/스토리지 **읽기·쓰기·comprehensive 삭제**, §9.4 D5로 `browser`에서 분리·`allowedViaInheritedFd=false`)로 나눈다(§6 매핑의 단일 출처).
- unix socket path와 peer-cred는 "같은 사용자"와 "같은 인스턴스 발견"만 증명한다. 특정 surface 권한은 (a) capability fd(§8.5)로 받은 nonce, 또는 (b) `metadata:self`에 한정된 self-origin 증명(§8.4)으로만 생긴다. fd가 없거나 scope/generation/surface가 맞지 않으면 `unauthorized`다.
- **authz 실패는 surface 존재 여부와 무관하게 균일한 `unauthorized`를 존재검사 이전에 반환한다.** `surface_id`가 monotonic u64라 추측 가능하므로(§3), "존재하나 unauthorized" vs "없음/`process-exited`"의 에러가 다르면 live surface·generation 열거 oracle이 된다. `session.get`/`capture` 등 surface-scoped 메서드는 scope 판정을 존재·generation 확인보다 먼저 수행한다. **`browser.*` 의 예외 둘**: 발견용 `browser.list` 는 ungated 라(control-plane-browser.md §9.6) 거기 나오는 web 탭은 이미 알려진 것이다. 그래서 (1) 그 탭에 대한 제어 요청은 cap 이 없으면 pane 이 확인될 때 전권 grant 를 받아 실행되고(§8.9 — 2026-11-16 전에는 확인 모달(needs_grant)이었다), (2) 그 탭의 엔진이 그 메서드를 지원하지 않거나 브라우저 탭이 아니면 인가 판정 **전에** `-32008 unsupported_by_engine` 으로 답한다(W9-0 — 목록의 `engine`·`controllable`·`methods` 가 이미 알려 준 것만 되풀이한다). 목록에 없는 id·터미널은 여전히 균일 unauthorized 다.
- **출처가 OS로 확인된 Maru pane의 CLI·MCP는 §8.10의 자동 전체 제어 정책을 따른다.** 아래 보수적 profile은 그 증명이 없는 경로에 관한 계약이다. 일반 login shell 자식은 `$MARU_SESSION` 기반 발견과 self-origin 증명을 통과한 `metadata:self`까지만 기본으로 둔다. self-origin 증명이 구현·실측되지 않았거나 실패하면 일반 login shell CLI도 metadata를 열지 않는다. `read-output:self`는 capability fd 보존이 실측된 non-login trusted agent/control profile 또는 별도 one-shot grant UX에만 붙인다. `write`·`lifecycle`·`browser`·cross-surface 권한은 기본 거부 또는 사용자 확인이다.
- **`sessions.list`와 `events.subscribe`는 전역 표면이라 `metadata:self`만으로 다른 surface 상태(cwd·생성/종료)가 누설되면 안 된다.** `metadata:self`는 응답을 자기 `(surface_id, generation)` 하나로 필터링하고, `events.subscribe` filter도 self-surface로 강제한다. 같은 창 전체는 현재 WindowGraph membership에 대한 `metadata:window`, quick 포함 전체는 `metadata:all`이 필요하다(filter 스키마 §13).
- **`lsp.trust.*`(언어 서버 신뢰 조회·철회·잊기, [워크스페이스 신뢰 계획](plans/workspace-trust.md) WT4b — 2026-10-09 사용자 결정; 감사 기록 조회 `lsp.trust.log` 도 같은 관문이다 — [계획](plans/workspace-trust-audit.md) TA2)는 scope 가 없다.** 셀렉터 없이 붙은 연결(같은 uid 의 그 사용자 자신 — §8.4 「셀렉터 없음」, SSH 로 붙은 폰 포함)이면 확인 없이 열고, 셀렉터를 댄 연결은 params 검사 이전에 균일 `unauthorized` 다(「나는 이 패인 하나」라고 주장한 연결이 앱 전역 표에 닿을 근거가 없다). 근거: 같은 uid 는 신뢰 파일(`~/Library/Application Support/maru/lsp-trust`)을 직접 고칠 수 있다(이 메서드가 그 사용자에게 없던 힘을 주지 않는다). 신뢰를 **주는** 메서드는 없다(부여는 앱 안 사용자 클릭으로만, 계획 WT2; 판정자 LSPB23 이 그 자리 수를 센다). 철회는 권한을 낮추기만 한다. **잊기는 거부를 「결정 없음」으로 되돌릴 수 있다** — 그 저장소의 파일을 다시 열면 시트가 다시 뜨므로, 패인 안 에이전트가 거부를 잊힌 뒤 사용자에게 허용 클릭을 유도하는 흐름이 생긴다. 이 위험을 알고 「같은 사용자면 확인 없이」를 택했다(사용자 결정 — 대안 「잊기만 앱 안 확인」을 함께 보였다). 완화: 잊기는 곧바로 묻지 않고 「결정 없음 — 묻기」로 두며, 시트는 처음 포커스가 거부고 키보드 허용은 재확인 뒤 ⌘⏎ 뿐이다(tooling §8.2a). **셀렉터 거절은 방어 경계가 아니다** — 셀렉터는 클라이언트의 주장이라 같은 uid 는 빼고 붙으면 된다(§8.4). 「자기 패인 하나」라고 주장한 연결을 앱 전역 표에서 일관되게 떼어 두는 정리일 뿐이다. maru 패인 안의 CLI 도 이 명령에서는 셀렉터를 보내지 않는다(`control_client.Anchor.none`).
- **`browser.upload`(W9c③) — 2026-11-16 부터 확인 모달이 없다(§8.9).** 앱이 파일을 열고(연 파일과 페이지가 받는 바이트가 같다는 사본 규칙은
  그대로) 넣기 전 확인이 끝나면 곧 사본을 넣는다. 아래는 그 전의 계약이다: **`browser.upload` 는 인가를 지나도 부를 때마다 확인 모달을 거쳤다.** `browser` scope(grant·cap)는 「그 탭을 다뤄도 된다」 까지이고, 사용자의 파일을
  페이지로 보내는 것은 op 마다 앱이 띄우는 모달(파일마다 실제 경로·크기·엿보기, 출처만 — 목록이 다 보이지 않으면 허용이 막힌다)이 정한다 — cap 으로 붙은 연결도
  건너뛰지 못하고 결정은 기억하지 않는다. **관문은 그 모달뿐이다**: 앱(같은 uid, 샌드박스 없음)이 파일을 읽으므로 샌드박스에 갇힌 에이전트가 자기는 못 읽는 파일을
  올리자고 물을 수 있다(confused deputy — 사용자 결정 2026-10-15 로 경로 방식을 택했다; CLI 가 에이전트 권한으로 연 fd 를 넘기는 방식은 뒤로 미뤘다). 시험의
  자동 결정은 `-Dweb-upload-test-decision=true` 로 만든 빌드에만 있다(배포본은 comptime 으로 없다). 상세는 [웹 OSR 계획 「W9c③ 결정」](plans/web-osr-backend.md).
- **`browser_network`(W9d① — `browser.network`·`browser.networkRequest`)는 `browser` 와 따로 묻는 peer scope 다**(§9.4 D5 — `browser_storage` 와
  같은 성격: 요청 헤더에 그 사이트의 로그인 쿠키·인증 토큰이 그대로 실린다). 상속 fd 로 발급하지 않고(`allowedViaInheritedFd` 거짓), 확인 grant 는 모달이 보인
  호스트와 그 하위 도메인에 묶인다(`control_pane_grant.hostBound`). 예외는 하나 — 에이전트가 `browser.open` 으로 연 탭(그 탭의 페이지가 연 탭 포함)은 `browser` 와
  함께 **어느 호스트든** 인가하는 grant 를 묻지 않고 받는다(사용자 결정 2026-10-15 — 에이전트가 연 탭에는 사용자가 지나온 사이트가 없다; 첫 읽기 전에 사용자가
  그 탭을 몰면 그 읽기는 그때부터다). **그 근거는 쿠키 저장소를 빠뜨렸다**(W9d① 적대 리뷰 3 회차 D1): 탭들은 같은 프로필의 쿠키를 나눈다 — 에이전트가
  연 탭이 은행을 열어도 사용자의 은행 로그인 쿠키(HttpOnly 세션 쿠키 포함)가 실리고, `browser.open` 은 모달이 없어 아무 pane 이나 그렇게 은행의
  `Cookie` 를 읽었다(`browser_storage` 는 은행에 허락되지 않았는데). 그래서 **자격 증명 값(`Cookie`·`Set-Cookie`·`Authorization`·`Proxy-Authorization`)과 주소의
  사용자 정보는 읽는 pane 이 그 탭에 쥔 `browser_storage` grant 가 그 헤더를 보내거나 받은 호스트를 덮을 때만 보인다**(사용자 결정 2026-10-15 「쿠키 권한 있을
  때만 보임」 — 설정과 무관, 어느 호스트든 grant 여도; 아니면 이름만). 전권(§8.9)이 넣는 쿠키 권한은 어느 호스트든이라 모든 호스트를 덮는다 —
  전권에서는 그 값이 보인다(`net_policy.cookieCovers`). 쿠키 권한의 사이트 경계(W9a)가 네트워크 기록으로 새지 않게 하는
  자리다. 그 밖의 헤더·다른 사이트의 자세한 것은 설정대로다. 첫 읽기 **뒤에** 사용자가 그 탭을 몰면 그 근거가 깨진다 — 설정이 켜져 있으면 그대로 두고(사용자 결정 2026-10-15
  「그대로 둠」 — 에이전트는 그 탭에서의 사용자 브라우징을 본다), 꺼져 있으면 그 grant 를 몰기 전의 사이트로 좁힌다(W9d① 적대 리뷰 1 회차 F5 — 몰 때 곧, sidecar 의
  지켜보기도 그때 좁혀 그 뒤 다른 사이트의 값은 덜어 낸다 — 2 회차 N2; 켜진 동안 몬 탭은 끄는 순간 처음 몰기 전의 사이트로 — N3). 그 탭의 제어 grant 를
  철회하면 이 grant 도 함께 거둔다(F3 — 탭은 에이전트 탭으로 남고 다음 요청의 전권이 태어날 때 grant 를 다시 넣는다, 사용자 결정 2026-11-17 B). 사이트에 묶인 grant 는 「그 사이트에 있을 때」 만 본다 — 다른 사이트로 다시 허용하면 새 동의라 그때부터고(F1),
  탭이 grant 가 덮지 않는 사이트를 보이는 동안의 요청은 돌아온 뒤에도 수만이다(F2 — `browser` 로 탭을 되돌려도 마찬가지다). 덮지 않는 사이트에서 **시작해**
  리다이렉트로 돌아온 주 프레임 이동도 수만이다 — 주 프레임 이동은 처음 주소와 홉의 대상이 모두 덮일 때만 보인다(2 회차 N1, 설정과 무관). 전에는 마지막 주소만 봐서
  `browser` 를 쥔 에이전트가 그 탭을 은행의 열린 리다이렉트로 옮기면 은행의 HttpOnly 세션 쿠키를 읽었다 — `browser_storage` 의 사이트 경계를 넘는 길이었다.
  덮이는지는 sidecar 가 **자르기 전의 온 주소**에서 읽은 호스트로만 가른다(3 회차 T1 — 2 KiB 에서 자른 주소가 긴 사용자 정보 안에서 끊겨 `https://yyy…a.test`
  가 a.test 의 하위 도메인으로 읽혔고, 같은 길로 은행의 쿠키가 보였다).
  숨긴 수(`hidden_other_site_pages`)는 `hidden_before_grant` 처럼 받아들인다(수와 때만 — N8). 설정 `browser.agent-network-full`(기본 켬)이면 헤더 값·다른
  사이트와 다른 사이트 iframe 의 요청까지 보인다 — 사용자 결정이다(자격 증명 값·주소의 사용자 정보는 위의 쿠키 권한이 있을 때만). 끄면 허용 목록 투영이고 sidecar 가 보내기 전에 덜어 낸다. 어느 쪽이든 앱 로그에 주소·헤더를
  쓰지 않는다. 철회(하나·모두)·탭 닫힘으로 그 탭의 마지막 grant 가 사라지면 지켜보기를 끄고 기록을 지운다. 상세는 [웹 OSR 계획 「W9d① 결정·구현」](plans/web-osr-backend.md).
- **`browser_network_body`(W9d② — `browser.networkRecord`, 그리고 `browser.networkRequest` 의 본문)는 `browser`·`browser_network` 와 따로 묻는 peer scope 다** —
  응답 본문에는 그 사이트의 개인 자료(메일·계정·토큰)가 그대로 있다. 상속 fd 로 발급하지 않고, 확인 grant 는 모달이 보인 호스트와 그 하위 도메인에 묶인다(다른 호스트로
  다시 허용하면 새 번호 — 본문의 시작점도 새로). 사용자 탭은 사이트마다 한 번 묻고, 에이전트가 연 탭은 묻지 않는다(사용자 결정 UB2 2026-10-15 — 기록을 켜는 것은
  에이전트의 `networkRecord` 이고 그동안 탭 제목 앞에 빨간 ◉ 가 선다 — 사용자가 아는 신호다). 본문은 네트워크 기록 위에 선다 — 그 탭의 `browser_network` grant 가
  지금 문서를 덮지 않으면 본문 모달을 띄우지 않고 `needs_network_permission` 으로 답하고, 네트워크 grant 가 사라지면 기록도 끈다. 보이는 규칙은 헤더의 투영(설정·덮임·
  그 사이트에 있을 때)에 둘을 더한다: 본문 grant 뒤에 시작한 요청만(사용자 탭), 그리고 **UB1**(사용자 결정 2026-10-15 「적용」) — 본문 grant 가 덮지 않는 호스트에서
  쿠키·인증이 **실제로 실린** 응답(CDP 가 알린 보낸 쿠키·인증 캐시의 `Authorization` — 스크립트·스타일·문서까지; 다른 사이트의 `<script>` 는 쿠키로 만든 본문도
  받혔다, W9d②-0 J13)은 그 호스트를 덮는 `browser_storage` grant 가 있어야 보인다 — 다른 사이트의 로그인으로 받은 개인 본문이 본문 권한 하나로 새지 않게(D1 의 쿠키
  권한 경계를 본문에도). 설정이 꺼졌으면 덮이지 않는 호스트의 본문은 브라우저 프로세스를 나가지 않는다 — sidecar 는 응답을 보낸 호스트(리다이렉트 뒤)가
  덮이는지를 CEF 응답이 정한 뒤에만 받으러 가고(CDP 의 끝이 그보다 먼저 와도, W9d② 적대 리뷰 1 회차 MED-1 — 고치기 전에는 덮이는 주소가 덮이지 않는
  호스트로 리다이렉트하면 본문이 나갔다), maru 는 꺼진 동안 적은 응답의 본문을 설정을 다시 켜도 꺼졌을 때의 투영으로만 보인다(적을 때 찍는다). 기록은 sidecar 가 그 탭에만 CDP `Network.enable` 을 걸어 하고(`maxPostDataSize` 1 — 요청 본문은 적지 않는다), maru 를 거친 에이전트의
  `Network.enable`·`Network.disable`·`Fetch.*` 는 보내지 않는다(한 세션이라 기록의 상한을 바꾸거나 기록을 끌 수 있었다). 본문은 메모리에만(하나 1 MiB·탭 8 MiB·앱
  32 MiB) — 마지막 본문 grant 의 철회·네트워크 grant 의 철회·탭 닫힘·설정 끔은 받은 본문을 지운다(지우기 전에 이미 오던 본문 frame 도 받지 않는다 — 탭마다 지운 때의 세션 바닥; 기록 끄기는 지우지 않는다). 상세는 [웹 OSR 계획 「W9d② 결정·구현」](plans/web-osr-backend.md).
- **`browser_network_block`(W9d③ — `browser.networkBlock`)은 `browser`·`browser_network`·`browser_network_body` 와 따로 묻는 peer scope 다** —
  막기는 읽기가 아니라 **사용자의 페이지를 바꾸는 쓰기**다(페이지가 깨질 수 있고, 엄격 모드는 그 탭에서 사이트의 서비스 워커를 건너뛰어 오프라인 페이지·캐시 답을 멈춘다).
  상속 fd 로 발급하지 않고, 확인 grant 는 모달이 보인 호스트와 그 하위 도메인에 묶인다(모달 문구가 해를 말한다). 사용자 탭은 사이트마다 한 번 묻고, 에이전트가 연 탭은
  묻지 않는다(그 탭의 birth grant — 그래서 에이전트 탭의 birth grant 자리는 셋이다). 막기는 네트워크 기록 위에 선다 — 그 탭의 `browser_network` grant 가 지금 문서를
  덮지 않으면 모달 없이 `needs_network_permission`, 네트워크 grant 나 막기 grant 가 사라지면(철회·다른 사이트로 다시 허용) 그 pane 의 규칙과 엄격 모드를 지운다.
  **엄격 모드도 사용자 탭에서 같은 사이트 확인으로 켤 수 있다**(사용자 결정 Q1 2026-10-21; 허락 판정은 `app_host_abi.zig` 의 `strictAllowedOn` 한 곳). 규칙은
  추가한 때 탭이 보이던 사이트에 묶여 그 사이트에서만 일한다. **주인 넘기기**(사용자 결정 2026-11-17 「에이전트는 사용자와 같은 힘」 A2 — 옛
  「다른 pane 의 규칙은 수만·지우지 못함」 과 엄격의 `other_pane` 거절을 걷었다): 규칙 하나·엄격마다 주인 pane 이 하나고, 어느 pane 이든 남의 것을 보고 지우고
  바꾼다. 실제로 바꾼 호출의 pane 이 주인이 되고, 그대로 두는 호출(같은 규칙 다시 넣기·같은 사이트에서 다시 엄격 켬)은 주인을 옮기지 않는다 — 20 회 검증
  B DEF-3(다른 pane 이 다시 켜 주인이 되고 그 pane 의 철회가 처음 pane 의 엄격을 지웠다)의 뜻을 이 꼴로 지킨다. 철회·pane 닫힘은 그 순간 주인인 것만 거둔다. **사용자가 몬 에이전트 탭**: 설정
  `browser.agent-network-full` 이 켜져 있으면(기본) 에이전트 탭의 어느 호스트든 막기 grant 는 사용자가 그 탭을 다른 사이트(예: 은행)로 몰아도 남는다(W9d①
  F5 「그대로 둠」과 D1) — 그래서 에이전트는 **그 사이트에서도 묻지 않고** 규칙을 더하고 엄격 모드를 켤 수 있다(규칙의 사이트는 그 사이트, ⊘ 와 Browser
  Grants 줄로 보인다 — 20 회 검증 B R13 관찰). 설정을 끄면 몰기 전 사이트로 좁혀져 그 사이트에서는 다시 묻는다. **사람의 이동도 막는다**(사용자 결정 2026-11-18 「막기도 넓히기」): 사람이 친 주소·뒤로·앞으로·
  새로 고침·누른 링크·폼의 주 프레임 이동도 규칙대로 막힌다 — 옛 D2 예외(「사용자를 제 탭에서 가두지 못하게」 — 그 몸짓의 이동 한 번은 지나간다)와 그 장치
  (몸짓의 토큰, 에이전트의 읽기 허용 목록 밖 DevTools 호출이 토큰을 「다툼」 으로 두기, 떠나기 확인 동안의 멈춤, 기록 토큰 거두기)를 모두 걷었다. 받아들인 위험:
  에이전트가 규칙을 둔 사이트 안에서는 사람이 그 페이지에 닿지 못한다 — 그래도 갇히지는 않는다: 규칙은 추가한 사이트에 묶여 다른 사이트·새 탭으로는 늘 가고,
  ⊘·알림·Browser Grants 줄이 알리며 거기서 철회한다(에이전트 탭은 철회해도 다음 요청에서 태어날 때 grant 가
  되살아나 에이전트가 같은 규칙을 다시 둘 수 있다 — 오래가는 탈출은 다른 사이트·새 탭·탭 닫기·pane 닫기). 사람이 보는 것: Chromium 의 오류 페이지 「<호스트> is blocked — This page has been blocked by Chromium — ERR_BLOCKED_BY_CLIENT」 와 그 페이지의 Reload 단추(다시 막힌다), 주소창은 막힌 주소(사람이 가려던 주소 — Chrome 과 같다, 사용자 결정 2026-11-18 「사람이 친 주소」; grant 호스트는 확정 문서 주소 그대로), 탭 제목의 ⊘, 그 탭·규칙 세대마다 한 번 앱 알림 「에이전트 규칙(⊘)이 이 탭의 요청을 막고 있습니다 — Browser Grants 에서 관리하세요.」
  (서비스 워커가 받는 사이트는 -2). 서비스 워커·공유 워커의 요청은(CEF 가 둘을 가르지 않는다)
  그 출처를 보이는 모든 탭이 맞는 종류 없는 규칙을 가질 때만 막는다(규칙 없는 탭의 페이지를 대신 깨지 않게 — D3a). 그 출처를 **보인다고 증명된** 탭(확정된 프레임
  주소·진행 중 이동 기록 — 문서 없이 끝난 iframe 이동의 기록은 그 끝에서 놓는다, 3 차 검증 MED-A3-1: 남은 기록이 30 초 동안 그 탭을 「보이는」 탭으로 두어
  아무도 보이지 않는 출처의 요청이 다른 사이트 규칙에 막혔다)만 덮을 수 있고 — 그 탭은 늦게 뜨는 iframe 같은 모르는 프레임이 있어도 덮였다(20 회 검증 A MED-2) — 증명되지 않은 모르는 탭은 규칙을
  쥐었으면 빠지고(그 탭의 다른 사이트 규칙이 아무도 보이지 않는 출처의 요청을 막거나 무관한 탭에 「적용 안 됨」 을 세지 않게 — 2 차 검증 MED-A2-1) 규칙이 없으면
  보수적으로 거부권만 갖는다(막지 않고 「적용 안 됨」 으로 센다). 사용자에게 보이는 신호: 규칙·엄격이 있는 동안 탭 제목 앞의 호박색 ⊘,
  Browser Grants 의 「request blocking (N rules[, strict])」 줄(거기서 철회), 사용자가 그 탭을 몰 때 알림(그 사이 규칙이 모두 철회됐으면 띄우지 않는다). 설정
  `browser.agent-network-full` 이 꺼지면 서비스 워커 수(`sw_hits`·`sw_not_applied`)와 엄격 모드가 다른 사이트의 서비스 워커를 건너뛴 수
  (`redirects_bypassed_other_site`)를 **적지 않는다**(끄는 순간 켜진 동안의 수도 지운다 — W9d② 의 본문처럼; 2 차 검증 NEW-2: 숨기기만 해 나중에 켜면 꺼진 동안의
  수가 보였다; 3 차 검증 N-B3-d: sidecar 도 꺼진 동안 세지 않는다) — 그 수가 규칙 없는 탭의 요청·사용자의 이동을 엿보는 오라클이 된다. 규칙·엄격이 모두 사라지면(철회·grant 를 다른 사이트로 다시 허용·지켜보기 끝)
  수도 지우고 그 앞 세대의 늦은 수는 버린다(2 차 검증 NEW-3 — 다음 pane 의 결과에 옛 수가 보였다; sidecar 는 수를 센 때의 세대로 보낸다 — 3 차 검증 NEW-B3-1: 보낼 때의 세대를 실어 철회
  직전에 센 수가 빈 세대를 달고 받혔다), 엄격을 끄거나 다른 사이트로 옮기면 엄격의 리다이렉트 수도. maru 를 거친 에이전트의 `Network.setBypassServiceWorker`·`Network.setBlockedURLs`·`Network.setRequestInterception`·
  `Network.continueInterceptedRequest`·`Network.emulateNetworkConditions`·`Network.emulateNetworkConditionsByRule`(주소 패턴마다 offline — 실측 CEF 154 에서
  규칙 없이 막았다, 20 회 검증 B DEF-4)·`Network.loadNetworkResource`(프로필의 쿠키로 탭 길 밖에서 받아 온다)·`Fetch.*` 는 보내지 않는다(엄격 모드·막기를
  그 세션에서 우회하거나 흉내 낼 수 있다). `Browser.executeBrowserCommand` 도 보내지 않는다(CEF 154 에서 답하지 않고 그 탭의 DevTools 를 모두 멈췄다 — 3 차 검증
  N-B3-f, 막기와 무관한 방어). `Target.*` 도 인자 없는 `getTargetInfo`(읽기 — 저장소 op 가 쓴다; `targetId` 를 준 꼴은 다른 탭을 보므로 막는다 — W9d② 재검증 6 차 F11) 말고는 보내지 않는다 — 지킴은 바깥 메서드 이름만
  보는데 `Target.attachToTarget`·`attachToBrowserTarget`·`setAutoAttach`·`sendMessageToTarget`·`exposeDevToolsProtocol` 은 그 안에 다른 CDP 를 실어 보낸다(2 차
  검증 NEW-1 실측: `sendMessageToTarget` 이 실은 `Network.setBlockedURLs` 가 fetch 를 막았다). 남긴 것과 까닭(`setCacheDisabled` — HTTP 캐시 응답도
  막기가 본다, 헤더·쿠키 바꾸기 — 패턴은 주소만 본다; `overrideNetworkState` 는 막기와 무관하나 W9e① 흉내의 한 주인 몫으로 막는다 — 아래)은 `devtools_table.forbiddenMethod` 주석이 단일 출처다.
  상세는 [웹 OSR 계획 「W9d③ 결정·실측」](plans/web-osr-backend.md).
- **`browser_network_mock`(W9d④ — `browser.networkMock`)은 `browser`·`browser_network`·`browser_network_body`·`browser_network_block` 과 따로 묻는 peer scope 다** —
  가짜 응답은 **사용자의 페이지를 에이전트가 만든 것으로 바꾸는 쓰기**이고, 문서·스크립트를 바꾸면 에이전트가 **그 사이트로서 코드를 돌린다**(그 사이트의 로그인·저장소·
  권한으로 — 주소창은 진짜 주소를 보인다). 상속 fd 로 발급하지 않고, 확인 grant 는 모달이 보인 호스트와 그 하위 도메인에 묶인다(모달 문구가 해를 말한다). 사용자 탭은
  사이트마다 한 번 묻고, 에이전트가 연 탭은 묻지 않는다(그 탭의 birth grant — 그래서 에이전트 탭의 birth grant 자리는 넷이다; 그 탭에서 에이전트는 이미 어느 사이트로든
  옮겨 eval 할 수 있다). **세 겹 위에 선다**: 그 탭의 `browser_network` grant 가 지금 문서를 덮어야 하고(`needs_network_permission`), 바꾸기를 더하는 꼴은 그 탭의
  `browser` grant 도 있어야 한다(`needs_browser_permission` — 가짜의 힘을 그 탭의 `executeScript` 와 mock grant 의 사이트의 겹침 안에 둔다). 셋 중 하나라도 사라지면 그
  pane 이 주인인 규칙·본문·가짜 엄격을 지운다. 가짜도 막기와 같은 주인 넘기기(A2)다 — 같은 (패턴·종류·메서드·사이트)를 다른 응답으로 넣거나 엄격을 다른
  사이트로 옮긴 pane 이 주인이 되고, 같은 응답·같은 사이트의 다시 넣기·다시 켬은 주인을 옮기지 않는다(W9d④ v2 검증 R13 — 다른 pane 이 다시 켜 주인이 된 뒤 그
  pane 의 철회와 함께 사라졌다 — 의 뜻). **가짜가 돌 출처를 grant 가 덮을 때만**: 가짜 iframe·object 문서는 그 주소의 출처로 돌아 사용자의 그 사이트 쿠키로 읽었다
  (실측 M25) — 사이트에 묶인 grant 의 규칙은 주 프레임·하위 프레임·object 문서 주소의 호스트를 grant 가 덮을 때만 맞는다. 문서가 아닌 가짜(스크립트·워커·이미지·
  fetch 의 자료…)는 그것을 부른 iframe·워커의 출처로 쓰인다 — 다른 사이트 iframe 이 부른 가짜 스크립트·워커가 그 iframe 의 출처로 돌아 그 사이트 쿠키를 읽고
  credentialed fetch 로 진짜 답을 읽었다(주소가 grant 사이트 안이어도 — W9d④ v1 검증 SEVERE-1). 그래서 **grant 가 덮지 않는 사이트의 iframe·워커가 낸 요청은 어떤
  종류도 가짜가 되지 않는다**(사용자 결정 2026-11-11 「허락 밖 iframe 요청은 모두 진짜」 — 요청을 낸 문맥은 CEF 의 `request_initiator`, 모르면 진짜; 규칙의
  `frame_not_mocked`·경고 `cross_site_frame_not_mocked` 로 보인다). 에이전트가 연 탭의 규칙은 문맥을 묻지 않는다 — 그 탭의 birth grant 는 어느 사이트든 덮는다(에이전트는
  이미 그 탭을 어느 사이트로든 옮겨 스크립트를 돌린다). **응답 머리는 허용 목록**이다: 가짜의
  `Set-Cookie` 는 HttpOnly 까지 저장됐고(M7) `Accept-CH` 는 출처에 남아 다음 진짜 요청에 실렸다(M24) — 브라우저 프로세스가 처리하는 머리는 모두 셀 수 없어 목록 밖은
  거절한다(`header_forbidden`). 쿠키는 거절에 더해 가짜 요청의 모든 처리기에 쿠키 필터(`can_save_cookie` 0 — M22)를 단다(두 겹). **다운로드가 되는 가짜는 거절**한다
  (`Content-Disposition` 은 목록 밖, 문서로 맞을 수 있는 규칙은 그려지는 `content_type` 만 — 첨부 머리 없이도 다운로드가 됐다, M11·M27). 늘 `Cache-Control: no-store`
  (지운 뒤 뒤로 가기가 bfcache 의 가짜 문서를 되살렸다 — M18·M21; bfcache 는 W9e① 뒤 꺼졌지만(2026-11-12) 그대로 둔다). **서비스 워커는 가짜를 어떤 길로도 보지 않는다**(사용자 결정 Q1 2026-10-21): 서비스·공유 워커가 내는
  요청(브라우저가 없는 요청 — CEF 가 둘을 가르지 않는다, 막기와 같은 길)·공유 워커의 주 스크립트·navigation preload 는 가짜로 바꾸지 않는다(엄격 모드도 공유 워커는 덮지 않는다; 주 스크립트는 만든 탭의 하위 자원으로 오지만 가짜 워커는 같은 출처의 다른 탭 — 규칙 없는 사용자 탭도 — 이 같은 주소로 붙으면 그 탭에도 쓰이고 만든 탭을 닫아도 살았다(옮긴 판 실측) — 사용자 결정 A 2026-11-11: 종류 `shared_worker` 규칙은 거절, 맞는 종류 없는 규칙은 진짜를 보내고 `sw_not_mocked` 로 센다) — 서비스 워커가 가짜를 Cache Storage 에 넣으면 규칙·탭·maru 재시작을 넘어 남았다(M12·M26). 가짜를 줄 수 없으면
  (처리기 풀이 참·본문 시한) **진짜로 보내지 않고 실패**한다(CEF 는 처리기가 없으면 진짜 네트워크로 보냈다 — M17). **사용자의 이동**: 사용자가 친 주소·뒤로·앞으로·
  새로 고침의 주 문서도 규칙대로 가짜다(사용자 결정 2026-11-18 「그것까지 넓히기」 — 옛 D2 예외 — 막기도 같은 날 「막기도 넓히기」 로 걷었다; 받아들인 위험: 사람이 직접 친 주소의
  문서도 에이전트가 만든 것일 수 있다 — ▣ 와 「주 프레임 문서가 가짜였다」 알림이 알린다), 사람이 누른 링크·폼으로 시작한 이동의 주 문서는
  **모든 탭에서 규칙대로 가짜**다(사용자 결정 2026-11-17 A8 — 옛 Q2(2026-10-21)의 「사용자 탭에서는 진짜」 를 걷었다; sidecar 의 사람 누름 판정·깃발
  `human_nav_real` 은 남고 maru 가 싣지 않는다). 받아들인 위험: 사람이 링크를 눌러 간 문서가 에이전트가 만든 것일 수 있다 — 아래 신호(▣·알림)가 알린다. 사용자
  에게 보이는 신호: 규칙·엄격이 있는 동안 탭 제목 앞의 보라 ▣(◉⊘▣), Browser Grants 의 「response mocking (N rules[, strict])」 줄(거기서 철회), 사용자가 그 탭을 몰거나
  그 탭의 주 문서가 가짜였을 때 알림. 설정 `browser.agent-network-full` 이 꺼지면 서비스 워커 수(`sw_not_mocked`)를 숨긴다(오라클). maru 를 거친 에이전트의 `Fetch.*`·
  `Network.setRequestInterception` 은 이미 보내지 않는다(scope·▣ 없는 가짜 길). **남는 흔적**: 가짜 문서·스크립트가 그 출처로 쓴 localStorage·IndexedDB·Cache Storage
  (페이지 스크립트의 `caches.put`)·`document.cookie`(HttpOnly 아님)는 규칙을 지워도 남는다 — `browser`(eval)와 같은 힘의 흔적이고 사이트 데이터 지우기로 지운다. 상세는
  [웹 OSR 계획 「W9d④ 결정·실측」](plans/web-osr-backend.md).
- **`browser_emulation`(W9e① — `browser.emulate`)은 `browser`·`browser_storage`·`browser_network*` 와 따로 묻는 peer scope 다** — 기기 흉내는 페이지를 바꾸지 않지만
  **사이트가 사용자를 누구로 보는지**를 바꾼다(화면·UA·client hints·언어·시간대·위치가 서버에 그렇게 전해진다 — 로그인된 사이트는 「새 기기」 로 보거나 다른 값을 저장할 수
  있다). 상속 fd 로 발급하지 않고, 확인 grant 는 모달이 보인 호스트와 그 하위 도메인에 묶인다(다른 호스트로 다시 허용하면 새 동의 — 흉내가 지워진다). 사용자 탭은 사이트마다
  한 번 묻고 **그 사이트를 맨 위 페이지가 보일 때만** 걸린다(사용자 결정 Q1 2026-10-22 — 사용자가 은행으로 가면 풀린다; 리다이렉트로 떠나는 홉 요청 하나는 흉내 UA·언어를
  새 사이트에 싣는다 — 실측 E12, 문서화; 문서 없이 끊긴 이동(204·다운로드·멈춤)은 남은 옛 문서의 사이트로 되돌린다 — 판정
  `emu-site-bound-aborted-hop`, main 으로 옮길 때 고침; 사이트 밖 문서에서 묶인 사이트로 가는 이동은 새 문서가 설 때까지 탭에 아무것도 걸지 않고 그 이동의 문서
  요청 하나에만 흉내 UA·client hints 를 머리로 넣는다 — 응답을 기다리는 동안 옛 문서가 흉내 화면·배율을 봤고(옮긴 판 검증), 홉에서 건 UA 는 옛 문서가 그동안 만든
  iframe(같은·다른 사이트)·form 대상·Worker 의 요청에 실려 허락하지 않은 사이트로 갔다(집중 검증 — 기다림의 길이는 밖의 페이지가 정한다; 사용자 결정 2026-11-12
  「그 한 요청만 머리를 직접 넣기」, 그 문서 요청 하나의 `Accept-Language` 는 CEF 154 가 진짜로 되돌려 한 요청 늦다; 그 사이트의 렌더러가 이미 떠
  있으면(밖의 문서가 품은 그 사이트 iframe·응답을 기다리는 동안 미리 뜬 렌더러) 새 문서의 첫 스크립트는 흉내 전 값을 수 ms 본다 — 허락한 사이트가 진짜 값을 보는 쪽이라 받아들였다, 사용자 결정 2026-11-12·넓힌 조건은 2026-11-14, 막는 길(디버거 문)은 사이트 밖 문서가 대가를 치른다), 판정 `emu-site-bound-slow-hop`·`-hop-headers`·`-reused-renderer`; 뒤로·앞으로의 bfcache 복원은 사이트 갈림을 지나지 않아 복원된 밖의 문서가 pageshow 에서
  흉내를 보고 그 요청이 흉내 UA·언어를 실었다 — maru 의 Chromium 은 bfcache 를 끈다, 사용자 결정 2026-11-12, 판정 `emu-site-bound-bfcache`; 사이트 안 문서에서 maru 가 시작한 이동(주소창·에이전트의 `browser.navigate`·뒤로·앞으로·우클릭 메뉴의 뒤로·앞으로)이 밖으로 가면 흉내 지움의 답을 받은 뒤(최대 100 ms) 시작한다 — bfcache 를 끈 뒤에도 HTTP 캐시에서 오는 뒤로는 홉에서 낸 지움이 새 렌더러에 늦게 닿아 돌아간 밖의 문서가 첫 스크립트·pageshow 에서 흉내를 보고 그 요청이 흉내 UA·언어를 실었다(부하에서 maru 의 뒤로 27/40 — 게이트 뒤 0/40); 떠나기 확인이 뜬 동안은 흉내가 이미 꺼져 있고 머무르기면 다시 걸린다; 페이지가 시작한 이동(링크·`location`·폼·meta refresh·`history.back()`·`go()`)과 에이전트 CDP 의 `browser.back`·`forward` 는 흉내를 그 탭의 page 타깃에 붙인 전용 자식 세션으로 걸고 떠나는 문서의 응답에서 그 세션을 떼어 막는다 — 홉에서 낸 지움은 이동 동안 붙잡혀 새 렌더러에 옛 흉내가 선 뒤에야 닿았다(그 사이트의 렌더러가 이미 떠 있으면 보통 부하 39/100·무거운 부하 50/50 → 고친 뒤 0/180·0/90, 사용자 결정 2026-11-17 「틈 막기」); 서비스 워커가 답한 밖 문서는 응답 콜백이 없어 커밋에서 떼므로 지금과 같은 경주가 남는다, 판정 `emu-site-bound-gate*`·`emu-page-nav-*`). **#4737(전권, §8.9) 뒤의 묶기**(사용자 결정 2026-11-17 「건 사이트에만 다시 묶기」): 전권이 넣는 흉내 grant 는 어느 호스트든이라 grant 로는 사이트를 알 수 없다 — 사용자 탭(탭과 함께 생긴 grant 가 아닌 것 — `web_osr_emulate.bindSite`)의 `set` 은 부를 때 보이는 페이지의 호스트에 묶인다(다른 사이트에서 다시 걸면 옮긴다; 웹 페이지가 아니거나 이동 중이면 거절하지 않고 아직 묶이지 않았으면 탭 전체·이미 묶였으면 그대로 — 사용자 결정 2026-11-17 「그냥 사용자가 하듯이 다 권한」), 에이전트가 연 탭은 탭 전체. 그 전(2026-11-16 ~ #4742)에는 사용자 탭 흉내가 모든 사이트에 걸렸다(격리 앱 실측). #4742 가 되살린 사용자 탭의 네트워크 조건 제한(프리셋만·offline 없음)은 같은 날 사용자 결정으로 다시 걷었다. 에이전트가 연 탭은 묻지 않는다(birth grant 다섯째 자리 — 흉내는 그 탭에만 가고 에이전트는 그 탭에서 이미 어느 사이트로든 간다).
  `browser` grant 는 요구하지 않는다 — 흉내는 페이지에서 코드를 돌리지 않는다(머리는 eval 로 바꿀 수 없어 peer scope 로 따로 묻는다). 설정 `browser.agent-network-full`
  과 무관하다(읽기가 아니다 — 몰기의 좁히기도 하지 않는다). **한 주인**: 흉내의 CDP 는 sidecar 의 `emulation.zig` 만 낸다 — maru 를 거친 DevTools 호출의 `Emulation.*`·
  `Network.setUserAgentOverride`·`Network.emulateNetworkConditionsByRule`·`Network.overrideNetworkState`·`Browser.grantPermissions`·`Browser.setPermission`·
  `Browser.resetPermissions` 는 보내지 않는다: 렌더러가 죽은 탭에 `setDeviceMetricsOverride` 를 보내면 sidecar 가 통째로 죽어 **모든 Chromium 탭이 다시 떴다**(실측 E11 —
  흉내 바꾸기는 렌더러가 없는 동안 쌓았다가 새 렌더러에서 낸다), `Browser.grantPermissions` 는 context 전체라 사용자의 같은 출처 탭도 granted 가 됐다(E15). **위치**(사용자
  결정 Q2 2026-10-22): 위치 덮어쓰기는 W5b2 와 한 칸이다 — 에이전트 좌표가 걸린 탭에서는 maru 의 CoreLocation 좌표·「없음」 을 걸지 않고(지금 코드는 허용 순간 에이전트
  좌표를 지웠다 — E14), 그 탭의 위치**만** 묻는 프롬프트는 묻지 않고 허용으로 답한다 — 좌표는 에이전트 것이라 진짜 위치는 나가지 않는다. Chromium 은 그 허용을 출처에
  저장하므로 그때 설정이 기본이었으면 출처를 적어 두고(탭마다 8 — 넘치면 가장 오래된 것부터 되돌린다) 흉내가 끝나면(지움·철회·사이트 떠남·탭 닫힘·종료) 기본으로 되돌린다
  (sidecar 가 다시 뜨면 maru 가 기억한 목록으로). 저장된 허용이 남은 동안 같은 출처의 다른 탭이 위치를 물으면 maru 에 묻는다(에이전트 좌표를 받지 않는다). **정직**: 다른 사이트
  iframe·서비스 워커·흉내 전에 시작한 worker 는 진짜 정체를 낸다(실측 E8–E10) — 결과의 `not_covered` 가 늘 말한다, 시간대·언어는 같은 렌더러 프로세스의 팝업에도
  걸린다(`process_shared` — E13). 사용자에게 보이는 신호: 탭 제목 앞의 청록 ◫(`◉⊘▣◫`), 흉내 화면을 줄여 보이면 그 밖을 어둡게·테두리, Browser Grants 의 「device emulation
  (…)」 줄(거기서 철회하면 곧 풀린다), 사용자가 흉내 중인 에이전트 탭을 처음 몰 때 알림. **남는 흔적**: 서버가 흉내를 보고 한 일(언어 쿠키·「새 기기」 메일), 페이지
  스크립트가 흉내 값으로 쓴 저장소. 상세는 [웹 OSR 계획 「W9e① 결정·실측」](plans/web-osr-backend.md).
- **성능 trace(W9e② — `browser.trace`)는 새 scope 가 아니다** — 그 탭의 `browser_network` grant 와 `browser` grant 를 요구한다. 처음(사용자 결정 4
  2026-10-29)에는 에이전트가 연 탭(둘 다 birth grant)만이고 사용자 탭은 `-32008` 이었는데, **사용자 결정 2026-11-17 「사용자 탭 trace 열기」** 로 그 조건을 걷었다 —
  전권(§8.9)이 사용자 탭·다른 pane 이 연 탭에도 둘을 넣으므로 어느 탭이든 trace 된다(stop·status·read·abort 는 누가 시작했든 그 탭의 trace 를 본다 — A2; 주인은 start·stop 을 부른 pane, 결과 칸은 탭에 하나). 아래 거르기·
  사람이 쓰면 버리기는 탭 종류와 무관하게 그대로다. Chromium 의 trace 는 브라우저 전체에 하나이고 **프로세스 단위**로 모여 다른 탭의 주소·입력 시각,
  같은 렌더러 프로세스에 든 사용자 iframe·팝업이 섞인다(실측 o1–o3·a1·a2) — 그래서 범주를 고정하고(`loading`·`latencyInfo`·원문 범주를 뺀다) maru 가 작업 스레드에서
  **허용 목록으로 거르며**(브라우저·GPU 는 메타·주 프레임 커밋·스크린샷만, 렌더러는 그 탭 주 프레임의 pid 만이고 그 안에서도 주 스레드·컴포지터와 주 스레드
  isolate 의 V8 표본만 — 워커·스레드 풀·래스터 등 주인을 가를 수 없는 스레드와 프로세스 전체 수는 버림(적대 검증 v20c N1 HIGH: 같은 프로세스 사용자 iframe 의
  전용 워커 표본이 함수 이름·토큰 든 스크립트 주소째 남았다), 요청 이벤트의 머리 값·자격 증명은 지움) **그 탭 가족 밖의 프레임 id 가 하나라도 보이면 — 그
  프로세스에 남의 프레임이 만든 워커가 있어도 — 통째로 버린다**(`mixed_content`) — 프레임 칸이 없는 컴포지터 이벤트는 가족 프레임에 묶인
  layer tree 의 것만 남기고 묶이지 않은 layer tree(같은 프로세스 사용자 iframe 의 컴포지터 애니메이션)가 보여도 버린다(W9e② 적대 검증 1 회차 A1-1). 사람이 그 탭을
  쓰면(누름·키·IME·굴림·편집 명령·놓음·이동, 그리고 maru 의 sheet 로 낸 대화상자·파일·권한의 답과 제안 목록·알림 누름 — v20c N3; 에이전트의 `handleDialog` 는
  아니다) 버린다(사용자 결정 2 — 사람의 입력 시각·화면이 trace 에 든다; 3 회차 A3-1 전에는 굴림·IME 조합·붙여넣기·놓기가 빠져
  스크린샷에 사람이 친 글이 남았다). 거절·폐기 이유는 **횟수 제한 없이** 싣는다(사용자 결정 6) — 남는 틈: 에이전트가 「사용자가 사이트 X 를 품은 페이지를 열고 있는가」 를 제한
  없이 물을 수 있다(이유 글은 범주만 — 그 탭·주소는 싣지 않는다). 파일(스크린샷 ≤ 450 장 — 로그인된 화면이 든다)은 에이전트가 경로를 줄 때만 쓴다(사용자 결정 1 —
  덮지 않는다, 0600). maru 를 거친 DevTools 호출의 `Tracing.*`·`IO.*`·`HeapProfiler.*`·`Profiler.*`·`Performance.*`·`Memory.*`·`SystemInfo.*` 는 보내지 않는다(한 주인
  — 힙 스냅숏은 isolate 전체라 사용자 iframe 의 비밀·입력 값이 든다, 실측 h1). 숨은 탭은 측정하는 동안만 focus 흉내(그 WebContents 만 — 다른 탭·붙잡힌 권한 프롬프트는
  그대로, 실측). 신호: 탭 제목 앞의 파랑 ◔, Browser Grants 의 「performance trace (…)」(거기서 철회하면 거른 결과도 지운다).
- **CPU·네트워크 조건(W9e② — `browser.emulate` 의 `cpu`·`network`)은 `browser_emulation` 을 넓힌다**(모달 문구에 「느린 CPU·네트워크」). CPU 는 렌더러 프로세스
  전체에 걸리므로 그 탭 가족 밖의 프레임이 같은 프로세스에 들 수 있으면 걸지 않고(이유 `process_shared`) 걸린 뒤 그렇게 되면 곧 푼다 — 사이트를 모르는 가족 밖
  하위 프레임·연 탭(`data:`·불투명 출처 — 그것을 시작한 쪽의 프로세스에 든다)도 위험으로 친다(적대 검증 7 회차 A7-1 HIGH: 사용자 탭 안 같은 사이트
  iframe 이 제 문서를 `blob:`·`data:` 로 바꾸자 사이트 0 이 되어 안전으로 쳤고 그 iframe 이 4 배 느려졌다; `blob:`·`filesystem:` 은 안쪽 주소의 사이트). 출처를
  물려받는 하위 프레임(`about:blank`·`about:srcdoc`·`javascript:`·빈 주소)은 제 주소가 있는 가장 가까운 조상의 자리로 보되, 그 탭의 하위 프레임이 **그 주 문서에서**
  가졌던 사이트도 있는 것으로 친다(제 문서를 `about:blank` 로 바꾼 같은 사이트 iframe 은 제 프로세스에 남는다 — v20b V-A7; 다른 사이트 사용자 탭의 흔한 광고·분석
  iframe 으로는 거절하지 않는다; 기록은 커밋한 문서만·주 문서마다이고 뒤로·앞으로는 그 문서의 옛 기록으로 — bfcache 가 그 iframe 을 되살린다, v20c N2; W9e① 옮긴 판부터 bfcache 를 끄므로 뒤로·앞으로도 다시 불러온 문서라 옛 기록은 더 거절하는 쪽일 뿐이다). 요청 지연·막기는
  그 탭만이고(그 탭이 연 팝업의 요청은 아니다 — `not_covered` 의 `popups`, 8 회차 A8-1) offline 의 `navigator.onLine` 만
  같은 렌더러 프로세스의 사용자 iframe·연 탭에도 번진다(사용자 결정 3 — 결과 `process_shared` 가 말한다), 사용자 탭도 프리셋·수치·offline 을 모두 받는다(사용자 결정 2026-11-17 「허용으로 바꾸기」 — 에이전트는 브라우저에 사용자와 같은 힘; 남는 정리는 사람이 그 탭을 몰면 풀림·주인 프로세스가 끝나면 풀림). 사이트에 묶인 사용자 탭이 묶인 사이트 밖 문서에서 그 사이트로 가는 이동을 기다리는 동안은 CPU·네트워크 조건도 걸지 않는다(W9e① 의 「기다리는 동안 탭 전체에 아무것도」 — 커밋에서 건다). **수명은 부른 프로세스**
  (사용자 결정 7): 주인은 1g 출처의 foreground 작업 맨 위(에이전트 — pid 와 시작 µs, pid 재사용을 가른다)와, `maru mcp`·`maru browser repl` 이면 그 프로세스(요청의
  `holder:true` — 주장은 주인을 더할 뿐이라 위조해도 수명이 늘지 않는다). 하나라도 끝나면 maru 가 0.5 s 안에 지운다. 사람이 셸에서 직접 친 한 번짜리 CLI 는 그 명령을 띄운 셸이
  주인이다(사용자 확인 결정 9 — 셸이 끝나거나 지우면 푼다). 이 길은 에이전트에게 새 수명을 열지 않는다 — 같은 세션의 에이전트 자식이 foreground 를 빼앗아
  「사람인 척」 하면 그 부모(에이전트 자신)가 주인이다. 다만 결정 9 전부터 있던 길(같은 세션에 오래 사는 프로세스를 남겨 foreground 를 빼앗기, 셸 프롬프트에서
  `&` 로 띄운 명령, 에이전트가 스스로 멈춰(`SIGSTOP`) 셸이 foreground 로 돌아온 뒤의 호출)로는 에이전트보다 오래 사는 주인(그 프로세스·셸)을 얻을 수 있다.
  **제 pane 셸의 입력 큐에 명령을 밀어 넣는 길**도 같다(적대 검증 9 회차 A9-1): 제어 터미널을 가진 에이전트 자식(Codex 꼴 — Claude Code 의 명령은 setsid 라 못
  한다)이 `TIOCSTI` 로 `maru browser emulate … --cpu 20` 을 넣고 끝나면, 에이전트가 끝난 뒤 셸이 그 줄을 사람이 친 명령으로 실행해 셸이 주인이 된다(이 macOS 는
  `TIOCSTI` 를 막지 않는다 — 실측, §8.5 의 same-ctty). 막는 길을 넣지 않았다: 넣은 바이트는 pty 의 slave 입력 큐로 바로 가 master 를 쥔 maru 가 보지 못하고, 「사람이
  방금 쳤는가」 를 maru 가 pane 에 쓴 키 입력 시각으로 가르면 사람이 대본·`sleep 5; maru …`·히스토리로 띄운 명령까지 주인을 잃어 확인 결정 9 의 동작이 바뀐다. 피해는
  그 pane 이 grant 를 쥔 탭(대개 에이전트 탭)이 느린 채 남는 것뿐이다 —
  조건 풀기는 보안 경계가 아니고, 사람이 그 탭을 몰면 풀리며 Browser Grants 철회·`clear` 가 끈다. 주인을 못 찾는 호출(cap 으로 인가된 호출, 셸이 `exec` 로
  그 명령이 된 경우)은 걸 수 없다(`no_agent_process`). 사람이 그 탭을 몰면(대화상자·파일·권한의 sheet 답 포함 — v20c N3) 곧 풀고 알린다 — CPU 는 그 탭과 같은
  팝업 가족(연 탭 사슬 — 같은 렌더러 프로세스) 어느 탭을 몰아도 풀리고(v20c N4), 네트워크는 그 탭의 요청만이라 그 탭을 몰 때만 풀린다. 상세는 [웹 OSR 계획 「W9e② 결정·실측」](plans/web-osr-backend.md).
- `capture`·`subscribeOutput`은 비밀(스크롤백·실시간 출력)을 노출하므로 `read-output` capability가 필요하다. `capture`가 처음 노출되는 Phase 1 안에서 capability fd 발급·auth·거부 테스트까지 함께 구현한다. "read-only라 토큰은 나중"으로 미루지 않는다.

### 8.4 self-origin metadata 증명(일반 login shell)

일반 login shell에서는 현재 macOS login wrapper가 capability fd를 닫는 것으로 실측됐다(§8.5). 그래도 자기 surface의 최소 metadata는 CLI UX에 필요하므로, **비밀 토큰이 아니라 OS가 관측한 프로세스 출처**로 `metadata:self`만 연다. 이 경로는 `read-output`·`write`·`lifecycle`·`browser`·`bind`·cross-surface metadata에는 절대 쓰지 않는다.

인증 순서:

1. CLI가 `$MARU_SESSION` selector(`instance_nonce`, `surface_id`, `generation`)를 auth frame에 보낸다.
2. server는 selector가 현재 registry의 live surface를 가리키는지 확인한다. `surface_id`는 앱 인스턴스 전역 unique라 window별 충돌을 허용하지 않는다.
3. server는 unix socket peer uid/pid를 OS에서 읽고 same-uid를 확인한다.
4. server는 peer pid의 controlling tty identity와 foreground process group을 읽어, 후보 surface가 spawn할 때 기록한 PTY slave identity 및 현재 foreground process group과 비교한다. 둘 중 하나라도 불일치하면 `unauthorized`다.
5. 통과하면 해당 연결/request에만 `metadata:self`를 부여한다. 응답은 항상 자기 surface 하나로 필터링한다.

**A2b 구현 상태(정직 — same-uid+selector까지, tty 검증 없음. 4단계는 뒤에 1g 로 구현 — 아래)**: 라이브 서버 A2b는 위 **1·3·5만** 구현한다. peer-cred(3, same-uid gate)는 `acceptOne`이, 셀렉터(1)는 wire의 `auth.self` 프레임(`control_plane.serializeAuthSelf`/`parseAuthFrame` — 후자는 selector와 optional `cap_nonce`[1e]를 함께 뽑는다)이, `metadata:self` 부여+self 필터(5)는 dispatch(1d)가 한다(**셀렉터를 댄 연결에 한한다** — 안 댄 연결은 아래 `metadata:all` 문단을 따른다). **4단계(peer pid의 tty/foreground pgrp ↔ surface PTY 일치 검증)는 1g 에서 「서버가 스스로 찾기」로 바꿔 구현했다(아래 「1g 구현」 — 셀렉터를 검증하지 않고 출처에서 pane 을 찾는다).** 그리고 **셀렉터의 실제 전달 매개는 `$MARU_SESSION`이 아니라 `$MARU_PANE_ID`**(=surface.id, `pty/macos.zig`가 각 팬 셸에 주입하는 실제 env; `$MARU_SESSION` 복합 selector는 미도입)다. CLI(`main.runSessionRequest`)가 `MARU_PANE_ID`를 읽어 `auth.self{surface_id}`로 보낸다.

**⚠️ 이 auth의 경계 한계(A2b, §8.3/§8.4 대비 — 1g 전 기록. 1g 뒤로는 셀렉터가 찾은 pane 과 다르면 버려져, 아래 열람은 셀렉터 없는 연결의 전체 목록과 같은 등급이 된다)**: same-uid peer는 tty 검증이 없으므로 **임의 `surface_id`를 self로 주장**할 수 있다 — 즉 같은 uid의 임의 프로세스가 아무 surface_id나 셀렉터로 보내 그 **한 surface의 metadata(cwd·git_branch·focused·at_prompt)를 열람**할 수 있다. surface_id가 monotonic이라 낮은 값부터 셀렉터를 훑으면 여러 surface metadata를 순차 수집할 수 있다(실측으로 확인 — 한 번의 훑기로 첫 surface 의 메타데이터가 그대로 나왔다). read-output/write/lifecycle은 A2b에서 애초에 안 열린다(§8.3). **1g가 4단계 tty/pgrp 검증을 붙이기 전까지 `metadata:self`는 "같은 uid면 selector로 임의 surface metadata 열람 가능"이라는 한계를 갖는다.**

**셀렉터를 안 댄 연결은 `metadata:all`이다(2026-08-29).** 앞 문단이 예전에는 "scope 가 `metadata:self` 고정이라 `sessions.list` 전역 열거는 안 된다" 를 완화 요소로 들었는데, **그 완화는 실효가 없었다** — 같은 문단이 인정하듯 셀렉터를 훑으면 같은 것이 나온다. 그리고 그 좁힘은 실제로는 **정상 사용을 막고 있었다**: 폰이 SSH `exec` 채널로 여는 중계에는 `MARU_PANE_ID`가 없어 셀렉터를 못 대는데, 그때 `.self`(anchor=0)로 두면 목록이 언제나 비어 폰 화면에 "세션이 없다" 만 떴다([컨트롤 플레인 §4a](control-plane.md)가 그 계약을 이미 "앵커가 필요 없는 것은 된다" 로 적어 두었으나 코드가 어긋나 있었다).

- **셀렉터 있음** → 종전대로 `metadata:self`(그 surface 하나). 바뀐 것 없다.
- **셀렉터 없음** → `metadata:all`. 근거는 이 소켓의 등급이다: same-uid peer-cred + 0700 이라 붙은 쪽은 **그 사용자 자신**이고, SSH 로 붙은 폰도 같다 — 그 사용자로 아무 명령이나 돌릴 수 있으므로 목록이 권한을 넓히지 않는다(§4a "왜 이 모양인가").
- **넓어진 것은 metadata 뿐이다.** `session.capture`(read-output)·write·`browser.*` 는 그대로다 — 각각 cap 이나 target 앵커를 따로 요구하고, 이 규칙은 그 경로에 닿지 않는다.

**1g 구현(사용자 결정 2026-10-09) — 위 4단계를 「서버가 스스로 찾기」로 바꿨다.** 셀렉터(`$MARU_PANE_ID`)를 검증하는 대신
서버가 붙은 프로세스의 출처에서 pane 을 직접 찾는다(`maru.session.control_self_origin` + macOS 공급자
`control_self_origin_macos.zig`). 바꾼 이유가 둘이다. (1) **에이전트**: Claude Code 는 Bash 도구의 명령을 새 세션(setsid)으로
띄워 명령 자체에는 제어 터미널이 없다(실측 — `claude` 는 pane 의 tty·foreground, 그 자식 `zsh -c` 는 tty 없음). 「peer 자신의
tty」 검사는 이 길을 전부 막는다. (2) **세션 유지 pane(기본)에는 셀렉터가 없다** — 재실행 뒤 낡은 번호가 다른 pane 을 가리키지
않게 일부러 비운다(`persistentSpawnRequest`). 그래서 그 pane 의 에이전트는 browser 확인 모달(§9.2 Model B)을 아예 받지 못했다.

- **연결 스레드**(auth 프레임을 읽은 직후 — `LOCAL_PEERPID` 는 그 소켓을 마지막으로 다룬 프로세스라, 프레임을 읽은 직후가
  그 프레임을 쓴 프로세스에 가장 가깝다): peer 에서 부모 쪽으로 거슬러 올라가 **자기 제어 터미널의 foreground 그룹에 속한 첫
  조상**(`pgid == tpgid`)을 찾는다(`proc_pidinfo(PROC_PIDTBSDINFO)`) — 요청이 「지금 그 pane 의 foreground 작업(셸이 프롬프트에
  있으면 셸)」에서 나왔는가(사용자 결정 2026-10-09). Claude Code(명령을 setsid — 터미널 없음)와 Codex(새 process group — 터미널은
  있지만 foreground 아님)가 둘 다 이것으로 통과한다(둘 다 실측). **처음 만난 제어 터미널의 세션을 벗어나면 멈춘다** — pane 안에서
  연 안쪽 터미널(`script`·편집기 내장 터미널 등)의 백그라운드 작업이 바깥 pane 의 foreground 조상으로 통과하지 않게(적대 리뷰 2
  회차). 거치는 프로세스는 모두 서버와 같은 uid 여야 한다. 연결을 받은
  뒤에 시작한 peer, 자식보다 늦게 시작한 조상은 pid 를 물려받은 다른 프로세스라 거절한다(시작 시각). 깊이 상한 16. 찾은 프로세스의
  **세션 번호**(`getsid`)를 남긴다.
- **메인**(요청마다): 그 프로세스가 지금도 같은 프로세스(시작 시각)·foreground·같은 세션인지 다시 보고, 세션 번호와 같은
  뿌리 pid(`TermRuntimeBackend.sessionLeaderPid` — in-process 는 PTY 의 `child_pid`, 세션 호스트는 host 가 관측에 실어 보낸
  `child_pid`)를 가진 살아 있는 터미널 pane 을 찾는다. pane 의 셸은 뿌리(`/usr/bin/login`)가 연 세션 안에 있어 세션 번호 = 뿌리
  pid 다(실측 — in-process·세션 호스트 pane 모두). 뿌리 `login` 은 root 소유라 앱이 `proc_pidinfo` 로 읽을 수 없어(EPERM) 이
  관계(권한 검사 없는 `getsid`)로 잇는다.
- **결과**: 찾은 pane 이 **browser grant 의 pane** 이 된다(셀렉터 불필요 — 2026-11-16 부터 확인 없이 전권, §8.9). 셀렉터는 찾은 pane 과 같을 때만 metadata 앵커로
  남고, 다르거나 못 찾았으면 버린다 — metadata 는 셀렉터 없는 연결처럼 전체(아래 문단, 사용자 결정 「목록은 지금처럼」), browser 는
  찾은 pane 으로만 grant 를 받는다. 그래서 남의 pane 번호를 대도 그 pane 의 기억된 grant 를 못 탄다(1g 전에는 in-process pane 의 grant 를
  모달 없이 탔다).
- **통과·거절**(실측 — `mise run macos-control-self-origin-smoke`, 세션 유지·in-process 두 모드): pane 셸에서 직접, pane 안
  setsid 자식(Claude Code 모양), 새 process group 자식(Codex 모양), 셸이 쉬는 동안의 `&` → 통과. 다른 작업이 foreground 인
  동안의 `&`, pane 밖에서 pane 번호를 댐 → 거절. launchd 아래 데몬·고아는 제어 터미널 조상이 없어 거절, 다른 터미널은 세션이 달라
  거절. 업로드는 파일을 연 뒤 사본을 만들기 전에 그 조상이 아직 foreground 인지 한 번 더 본다(떠났으면 `-32002` — 2026-11-16 전에는 확인
  모달을 승인한 뒤의 재처리 전에도 다시 봤다).
- **누가 grant 를 쓰나**: grant 는 pane 단위(Model B)라, 그 pane 의 foreground 작업의 **자손 전부**가 쓴다 — 에이전트 본체만이
  아니라 그것이 띄운 도구·MCP 서버·플러그인, pane 셸이 쉬는 동안 그 셸이 띄워 둔 setsid 데몬도. 연결 하나의 출처는 연결에
  고정되고, 같은 fd 를 물려받은 프로세스는 그 조상이 foreground 인 동안 같은 출처로 요청한다.
- **pane 안 tmux(사용자 결정 2026-11-16 「AI 가 모든 접근」 — 같은 날 구현)**: tmux 안 명령의 사슬은 tmux **서버**(launchd 아래 데몬)에서 끊겨
  찾은 세션이 어느 pane 의 뿌리와도 맞지 않는다(실측: `Unauthorized (-32002)`, 앱 로그 `session N matches no maru pane`). 그 세션의 리더의 부모가
  같은 uid·제어 터미널 없음·이름 `tmux`·리더보다 먼저 시작한 프로세스면 tmux 서버로 보고, 그 서버가 받은 unix 소켓의 상대 pcb 를 제 소켓으로 쥔
  **pane 안 foreground** 클라이언트(`tmux`)의 세션을 pane 의 뿌리와 맞춘다(`control_self_origin.tmuxClientSessions` — L2 순수, macOS 공급자는
  `proc_listallpids`·`proc_pidfdinfo(PROC_PIDFDSOCKETINFO)` 의 `soi_pcb`·`unsi_conn_pcb`; tmux 3.6b 실측). 여럿이면 클라이언트 pid 가 작은 쪽의
  pane — 같은 서버에 Maru pane 클라이언트가 둘 이상이면 tmux 안의 모든 호출이 그 한 pane 으로 판정된다(`open` 이 다른 창에 탭을 열 수 있고, 그
  클라이언트가 떠나면 pane 이 바뀌어 앞서 세운 막기·가짜·흉내가 다른 pane 의 것(`other_pane` 표시 — 바꿀 수는 있다)이 된다). 요청마다 다시 본다(클라이언트가 떠나면 곧 거절). **받아들인 한계**: 같은 tmux 서버의 다른 세션(예: ssh 로 붙은 클라이언트의 세션)과 Maru
  클라이언트의 세션을 OS 만으로는 가를 수 없다 — 그 서버에 Maru pane 의 foreground 클라이언트가 하나라도 있으면 서버의 모든 tmux pane 이 통과한다.
  screen·tmux 안의 tmux(두 겹)·`ssh localhost` 는 잇지 않는다. 이름 `tmux` 는 거름일 뿐 증명은 소켓 고리다.
- **pane 동의(사용자 결정 2026-11-16 — 같은 날 걷힘, §8.9)**: 아래는 걷기 전의 계약(#4731)이다. 에이전트 탭(`browser.open`·그 탭의 페이지가 연 탭)은 사용자의 Chromium 쿠키 통을 그대로 쓴다 —
  통을 나누지 않는다(사용자 결정). 대신 pane 이 처음 탭을 열 때 확인 모달로 한 번 묻는다. 허용은 `(pane, pane, browser_agent_tabs)`
  grant 로 남아(그 scope 는 상속 fd 로 발급하지 않는다) 위 「누가 grant 를 쓰나」 의 자손 전부가 쓰고, pane 이 닫히거나 앱이 끝나면 사라진다
  (grant 저장소와 같은 메모리 모델). 거부는 `control_agent_tab_consent.PaneMemory` 가 **그 pane 이 사는 동안** 기억해 모달 없이
  `agent_tabs_declined` 로 거절한다 — 거부한 에이전트가 곧 다시 열어 모달을 거듭 띄우지(허용을 조르지) 못하게(사용자 결정 2026-11-16 원문 「팬이
  살아있는 동안인데 거부나 허용 해제할 수 있는 UI를 주세요」). 되돌리기는 앱 메뉴 ▸ Browser Grants: 허용 줄(wire 7)은 거두고, 「Agent tabs:
  denied — 제목」 줄은 그 거부를 지운다(다음 open 이 다시 묻는다), 「Revoke All」 은 grant 와 거부를 모두 지운다. 줄의 pane 제목은 결정 순간의
  것을 모달과 같은 규칙(`sanitizeTitle`)으로 거른 것이다. 사용자의 단추·키 답만 거부로 치고, 다른 모달이 덮은 것·시한(120 초 — `agent_tabs_unanswered`)은
  기억하지 않는다(§8.2a 신뢰 프롬프트와 같은 규칙). 동의를 Browser Grants 메뉴에서 거두면(wire 7) 그 pane 의 에이전트 탭도 사람의 탭이
  되고(탭과 함께 생긴 권한은 뿌리와 함께 간다 — §8.3 F3), 그 pane 의 남은 탭은 에이전트의 장으로 새 에이전트 탭을 만들지 못한다. 동의
  한 번 뒤의 위험은 이 결정 전과 같다 — 그 pane 의 에이전트(와 자손)는 묻지 않고 로그인된 사이트에서 행동할 수 있다(§8.3 browser_network 문단
  의 쿠키 통). 모달은 pane 제목(프로그램이 정한다 — 제어·양방향·폭 0 글자를 공백으로(`sanitizeTitle` → 중립 leaf `invisible_text.isInvisible`, CLI 의 되비춘 낱말과 같은 목록) 바꾸고 40 칸)을 보여 줄 뿐 그 pane 을 화면에서 가리키지는 않는다.
- **앞으로 write·read-output·lifecycle 을 연결할 때(경고)**: 1g 는 확인되지 않은 셀렉터를 null 로 바꾸고, 지금의 ambient 폴백은
  「앵커 없음 = metadata 전체」다. 그 폴백을 metadata 밖 scope 로 넓히면 1g 가 버린 셀렉터가 오히려 권한 확장이 된다 — 새 scope
  는 앵커가 없으면 거절해야 한다. auth.grant 로 받은 metadata cap 도 앵커가 셀렉터라 1g 뒤로는 셀렉터가 버려지면 무효가 된다(지금은
  라이브 발급이 없다).
- **CLI 안내**: `maru browser` 가 까닭 없는 unauthorized 를 받으면 「maru pane(foreground job 과 그 자손, pane 안 tmux)에서 — 다른 터미널·screen·
  ssh·다른 작업이 터미널을 쥔 동안의 백그라운드·maru 밖 프로그램이 아니라」 와 「maru 는 묻지 않는다」 를 붙인다(서버는 이유를 주지 않는다 —
  클라이언트가 이미 아는 사실만).
- **진단**: browser 요청이나 셀렉터를 댄 요청에서 pane 을 못 찾은 이유(출처 거절 사유·foreground 를 잃음·maru pane 의 세션이
  아님)는 앱 로그(`control` info)에 남는다. 클라이언트에게는 §8.3 균일 unauthorized 다. 업로드의 사본 전 재확인 실패(2026-11-16 전에는
  모달 승인 뒤 재확인)도 앱 로그에 남고, 그 답은 까닭 글을 싣는 `-32002` 다(부른 쪽 자신의 상태라 숨길 것이 없다).
- **한계**: 최선의 노력이지 하드 경계가 아니다 — 같은 uid 는 그 pane 안에서 명령을 띄울 수 있다(rc 파일, 접근성 키 입력 등).
  pane 과 출처를 세션 번호 = 뿌리 pid 라는 숫자로만 잇는다 — pane 의 셸이 끝난 뒤 앱이 그것을 보기 전의 짧은 틈에 같은 pid 를 받은
  세션은 가리지 못한다(터미널 장치 대조는 세션 호스트 쪽 PTY 장치 번호가 필요해 후속). pane 안에서 띄운 터미널 안의 터미널(screen·
  `ssh localhost`·`script`·편집기 내장 터미널, 두 겹 tmux — 한 겹 tmux 는 위 「pane 안 tmux」 가 잇는다) 안의 명령은 그 안쪽 터미널의 세션이라 거절된다 — 도구 명령을 PTY 로 돌리는
  에이전트(node-pty 등)도 같다. 「다른 작업이 foreground 인 동안의 백그라운드 거절」은 협조적인 프로세스의 오귀속을 막을 뿐이다 —
  `SIGTTOU` 를 무시하고 `tcsetpgrp` 로 잠깐 foreground 를 쥐는 프로세스는 가리지 못한다. 시작 시각은 벽시계라 시계를 뒤로 맞추는
  동안 생긴 프로세스는 잘못 거절될 수 있다. 비대화형 대본의 `&`(job
  control 꺼짐)는 foreground 대본과 같은 process group 이다. 구 host(관측에 `child_pid` 없음)나 재접속 뒤 관측이 오기 전의 pane 은
  찾지 못한다. `browser.subscribe` 이벤트 스트림은 등록 뒤 출처를 다시 보지 않는다.

셀렉터를 대는 쪽이 **더 좁다**는 것이 낯설게 읽히지만 그 방향이 맞다 — 셀렉터는 권한이 아니라 "나는 이 surface 다" 라는 **주장**이고, 주장한 만큼만 보는 것이 self-origin 의 뜻이다. 1g 뒤로는 그 주장이 서버가 찾은 pane 과 같을 때만 남으므로, 이 비대칭은 "확인된 좁힘 vs 셀렉터 없는 전체" 라는 뜻을 갖는다.

멀티윈도우와 quick terminal 처리:

- 일반 창 A/B와 quick terminal은 모두 앱 전역 `surface_id` 공간을 공유하므로 ID 충돌을 만들지 않는다. 창 A의 CLI가 창 B의 selector를 복사해 보내면 그 셀렉터는 서버가 찾은 pane(A)과 달라 버려진다(1g) — metadata 는 셀렉터 없는 연결처럼 전체, browser 는 A 로만 grant 를 받는다.
- quick terminal은 `window_kind=quick`인 window에 속한 surface다. quick 안의 CLI는 quick 자기 surface의 `metadata:self`만 얻는다. 일반 창의 CLI는 quick을 기본으로 보지 못하고, quick CLI도 primary 창을 기본으로 보지 못한다.
- quick이 숨겨져 있어도 PTY/session이 살아 있으면 selector는 live일 수 있다. 단, lifecycle/write는 기본 거부이고 quick 제어는 별도 explicit grant가 필요하다.

**경계 강도 정직(적대적 리뷰 반영 — 1g 전 설계 기록. 1g 는 tty 장치 비교 대신 세션 번호로 잇고, pid 는 auth 프레임 직후에 읽으며, foreground 판정은 「foreground 작업의 자손」이다 — 위 「1g 구현」이 우선한다)**: 이 경로가 실제로 증명하는 것은 "peer가 surface의 controlling tty를 공유한다"뿐이지 "peer가 그 surface의 셸 자신이다"가 아니다. `childExec`는 셸에 `setsid`+`TIOCSCTTY(slave)`를 한 번 걸므로 **그 셸의 모든 자손**(background job, `disown`/`nohup`, subshell, 사용자가 실행한 도구의 하위 프로세스)이 같은 ctty를 물려받는다. 따라서:
- **4단계의 foreground pgrp 비교는 보안 경계가 아니라 UX 휴리스틱이다.** CLI 자신이 실행 순간 foreground이므로 정상 경로엔 제약이 0이고, background 형제는 `SIGTTOU`를 무시하고 `tcsetpgrp(getpgrp())`로 잠깐 자기를 foreground로 올려 통과할 수 있다(POSIX 허용). 실제 boundary는 **ctty identity binding(step 4의 tty 비교)뿐**이고, `metadata:self`는 사실상 **surface 세션 단위 grant**다. cross-surface 위장(다른 창/quick selector 복사)만 막힌다.
- **same-ctty 프로세스는 이미 tty를 소유하므로 `write` capability(§8.3) 밖에 있다.** macOS는 `TIOCSTI`를 게이팅하지 않아 same-ctty 코드는 컨트롤 플레인을 우회해 PTY에 직접 입력을 주입할 수 있다. write-cap이 방어하는 것은 cross-session same-uid 코드지 same-session 코드가 아니다.
- **`LOCAL_PEERPID`→pid 검사는 TOCTOU이며 best-effort다.** macOS엔 소켓 연결과 peer ctty를 원자적으로 묶는 primitive가 없다(`xucred`는 uid만). pid는 connect-time이고 ctty/pgrp는 별도 `proc_pidinfo`로 사후 조회하므로 pid 재사용 창이 존재한다. 하드 경계로 취급하지 않고 metadata-only에만 쓴다.
- **"PTY slave identity"를 구체화한다.** 현재 코드는 `openpty(name=null)`로 slave 이름을 안 잡는다. 기록 대상(`ptsname`/`st_rdev`)을 정하되 device number는 pty 해제 후 재사용되므로 **live surface 집합 안에서만** 비교하고 시간에 걸쳐 안정하다고 가정하지 않는다.
- **self-origin grant는 per-connection 캐시가 아니라 per-request 재평가**로 둔다(foreground였다가 background로 내려 연결을 유지해도 grant가 잔존하지 않게). self-origin에는 TTL/liveness 재확인을 붙인다.

**실측 필수 gate**(1g 전 계획 — 1g 는 `mise run macos-control-self-origin-smoke` 가 대신한다: 세션 유지·in-process 두 모드에서 셸 직접·에이전트 모양 둘·백그라운드 둘·pane 밖 번호. 「`sessions.list` 가 자기 surface 하나」는 사용자 결정 「목록은 지금처럼」으로 기준이 아니다. 창 2 + quick·zsh/bash 별 행은 측정하지 않았다): 이 모델은 구현 PR에서 제품 경로로 측정하기 전까지 완료 처리하지 않는다. 최소 실측 행렬은 primary 창 2개 + quick terminal 1개를 띄우고, 각 shell 안에서 `sessions.list`가 자기 surface 하나만 반환하는지, 다른 창/quick의 selector로 변조하면 거부되는지, maru 밖 일반 shell에서 복사한 selector가 거부되는지 확인한다. zsh/bash login shell, background child, tmux/screen pane, sudo/su는 별도 행으로 기록한다. tmux/screen처럼 nested PTY가 original Maru PTY와 다르면 기본 허용하지 말고 실제 결과를 `tests/artifacts/control-plane/self-origin.summary.txt`에 남긴다.

### 8.5 환경변수 노출·redaction·capability fd
- `$MARU_SESSION`은 키名에 `SESSION` 토큰을 포함하므로 [project-rules.md] §redaction의 deny-by-default 대상이다. trace/artifact에서 값을 마스킹한다. env는 보안 경계가 아니라 편의 채널이다(소켓 경로는 결정론적이라 env 없이도 발견됨). capability fd 번호를 담는 `MARU_CONTROL_CAP_FD`는 비밀이 아니지만, 그 fd에서 읽은 nonce는 절대 로그·trace·artifact에 쓰지 않는다.
- capability 발급: server가 256-bit random nonce를 만들고 server-side에는 `hash(nonce) -> {surface_id, generation, scopes, expires_at?, revoked}`만 저장한다. nonce는 0600 임시 파일에 쓴 뒤 read-only fd로 다시 열고 즉시 unlink한다. child spawn에는 그 read-only fd만 상속한다(다른 fd는 `CLOEXEC`, capability fd만 의도적으로 상속). CLI는 `MARU_CONTROL_CAP_FD`의 fd에서 offset 0 `pread`로 payload를 읽어 control socket의 첫 auth frame에 보낸다(여러 CLI 호출이 공유 file offset에 의존하지 않게). server는 hash를 constant-time 비교하고 surface generation·scope·TTL·revocation을 확인한다.
- fd payload는 magic/version/header를 포함한다. shell startup script가 같은 fd 번호를 닫거나 재사용하면 CLI는 임의 데이터를 nonce로 오해하지 말고 `capability-fd-invalid`로 실패한다. CLI는 nonce를 읽은 직후 capability fd를 닫거나 `FD_CLOEXEC`로 바꿔 pager/editor/helper 프로세스에 fd가 새지 않게 한다.
- **위협: capability fd는 셸 서브트리 전체가 읽는 ambient grant다(headline).** CLI가 fd를 상속하려면 **셸**이 그 fd를 `CLOEXEC` 없이 열어둬야 하는데(§8.5 실측: 셸이 fd를 닫으면 grant 실패로 취급), 그러면 그 셸이 exec하는 **모든 명령**(사용자가 실행한 curl·python·untrusted 자동화 포함 — 위협모델이 격리하려던 바로 그 저권한 코드)이 `pread(MARU_CONTROL_CAP_FD, 0)`로 같은 nonce를 얻는다. nonce는 bytes라 SCM_RIGHTS 없이 다른 프로세스로 forward도 된다. CLI가 자기 복사본을 닫아도 셸 복사본·형제 프로세스는 못 막는다. TTL/revocation은 창을 좁힐 뿐 형제 상속 자체는 못 막는다. 따라서 "fd 상속 = 프로세스 신원 증명"이라는 가정을 폐기한다:
  - `read-output`을 default grant에서 제외하고 **per-invocation 짧은 TTL + 명시 one-shot UX**로만 발급한다(현 §8.3 보수화에 "서브트리 전체 노출·과거 스크롤백 history 유출" 위협을 명시적 근거로 추가).
  - cap fd는 **single-scope**만 싣는다. `write`/`lifecycle`은 어떤 상속 fd 경로로도 발급하지 않는다(상속 fd로 `write`가 새면 same-uid untrusted 코드가 셸에 키 주입 = macOS `TIOCSTI` 제거 후 새로 생기는 권한). 이 둘은 per-request `SCM_RIGHTS` fd-passing 또는 명시 확인 UX로만. **1e 구현(`control_capability.zig` `validateFdIssuance`)**: `write`/`lifecycle` fd 발급 거부, `read-output`은 TTL(`expires_at`) 필수. `bind`/`browser`는 §8.5가 명시 금지하지 않아 현재 fd 허용이나, 그 채널을 실제 여는 Phase 5(`browser`)·Phase 7(`bind`)이 자체 발급 UX에서 더 조일지 재검토한다(코드는 `Scope.allowedViaInheritedFd` 한 곳). **재검토 결과(browser, 2026-07-13)**: `browser`의 **대화형 주 경로는 fd 상속이 아니라 pane-bound confirm-grant**(§9.2 Model B — grant를 tty-검증 pane 신원에 묶고 확인 모달로 게이트, bearer nonce/fd 없음)로 정한다(2026-11-16 부터 확인 모달은 없다 — 신원 판정을 지난 pane 이 전권 grant 를 받는다, §8.9; pane 에 묶인 grant 가 주 경로이고 fd 를 쓰지 않는 것은 그대로다). fd 경로(`allowedViaInheritedFd=true`)는 비대화형/상속 시나리오·스모크용으로 남기되 주 경로 아님. `browser_storage`는 fd 금지(§9.4 D5) — grant도 pane grant로만(2026-11-16 전에는 confirm-grant, 지금은 전권이 넣는다).
  - 대안 배포: 셸 통합이 rc에서 fd를 1회 읽고 즉시 `CLOEXEC`/close해 이후 명령이 상속하지 않게 한 뒤, CLI 호출마다 fresh per-invocation 채널을 mint한다.
- 실측 gate(2026-06-29, macOS Darwin 25.5): read-only unlinked fd는 offset 0 `pread` 재호출이 같은 payload를 돌려주고 write는 `EBADF`로 실패했다. 현재 macOS PTY login wrapper(`/usr/bin/login -flp ... /bin/bash --noprofile --norc -c "exec -l <shell> ..."`)는 `MARU_CONTROL_CAP_FD` env는 보존하지만 fd 자체는 닫았다(zsh/bash 모두 `EBADF`). 반면 non-login 직접 exec의 zsh/bash/sh 자식은 fd payload를 읽었다. 따라서 Phase 1의 `read-output` capability fd grant는 일반 login shell이 아니라 non-login trusted agent/control profile에서 먼저 구현한다. login shell에서 read-output이 필요하면 env bearer token으로 후퇴하지 말고 별도 one-shot grant UX를 설계한다.
- shell·daemon 영향 실측: synthetic `ZDOTDIR/.zshenv`가 fd를 닫으면 CLI는 fd read 실패로 닫힌다. 일반 background child는 fd를 유지했다. 이 환경의 tmux/screen pane은 env는 보존했지만 fd는 닫혀 있었다. 그래서 tmux/screen이 fd를 늘린다고 단정하지 않되, fd가 background/daemon에 남는 경우를 TTL+revocation 테스트로 계속 막는다. `sudo -n -E`는 로컬에서 비밀번호 요구로 미검증이므로 controlled sudoers 환경 또는 수동 gate로 둔다.
- revocation: surface close, generation 변경, grant 취소, TTL 만료 시 capability는 즉시 무효다. auth 성공 후에도 dispatch 시점과 streaming chunk 경계마다 `{surface_id, generation, scopes, revoked}`를 재검증한다. in-flight `capture`는 `capture-invalidated` 또는 `capability-revoked`로 성공 완료 없이 종료하고, `subscribeOutput`은 구독을 끊는다. **revoke·close 시 재검증은 생산 측(dispatch·chunk 경계)만이 아니라 outbound 큐도 대상이다** — 이미 직렬화돼 per-connection outbound 큐(§4.3)에 쌓인 해당 `capture_id`/구독의 잔여 프레임을 **즉시 폐기**하고 종료 오류만 보낸다(그러지 않으면 클라이언트가 일부러 느리게 read해 큐를 채운 뒤 close→revoke해도 큐 용량만큼 데이터가 revoke 이후 계속 나가, revocation의 보안 목적과 충돌한다). 같은 uid의 외부 프로세스가 결정적 socket path만 알아도 nonce fd를 상속하지 않았으면 `capture`/`subscribeOutput`을 호출할 수 없다.

### 8.6 WebDriver 어댑터
- TCP가 아니라 unix 소켓 위 HTTP(또는 loopback + 무작위 bearer 토큰 0600 파일) + Origin/Host 화이트리스트 + 기본 off. 인증 없는 localhost TCP는 cross-uid·CSRF로 `execute_script`/`get_cookies`를 노출하므로 금지한다.

### 8.7 SSH 원격 (2026-08-20 확정 — 단일 출처는 [컨트롤 플레인 §4a](control-plane.md))
- **토큰을 새로 만들지 않는다.** 예전 이 자리는 "원격이면 컨트롤 플레인 **자체 인증(토큰)** 필수" 였으나, 실제 결정은 **SSH 사용자 인증이 곧 신원**이다 — 별도 토큰은 그 수명·폐기·저장을 또 설계하게 만들고, 폐기 수단이 SSH(`authorized_keys`)와 두 곳으로 갈린다. (§8.11 의 외부 제어 토큰은 원격 인증이 아니라 **같은 기계·같은 계정의 pane 밖 프로세스**를 위한 것이라 이 결정과 별개다.)
- **소켓은 여전히 로컬이다.** 원격에서 붙는 것은 그 PC 에서 **그 사용자로** 도는 중계 프로세스(`maru control --stdio`)라 peer-cred(same-uid)가 그대로 성립한다. 조건은 **SSH 로그인 사용자 == 앱을 돌리는 사용자**이고, 아니면 소켓 권한(0700)에서 막히는 것이 옳다.
- **포워딩을 안 쓴다.** `direct-streamlocal` opt-in 대신 SSH **`exec` 채널**을 쓴다 — 우리 코어가 그 채널 타입을 모르고, 써도 원격 쪽 버전·정책을 우리 코드가 볼 수 없다.
- **신뢰 등급은 데스크톱 클라이언트와 동등**(조회·구독·세션 전환·생성·`browser.*`). 폰은 이미 셸 열쇠를 들고 있어 좁혀도 실질 노출이 안 준다. 예외는 `command=`/`ForceCommand` 로 셸을 제한한 키인데, 그 서버에서는 `hello` 가 안 와 **축이 애초에 안 열린다**.
- **§8 의 per-surface capability 규칙은 원격에서도 그대로**다 — 등급이 같다는 말이지 인가를 건너뛴다는 말이 아니다.

### 8.8 CLI 가 쓰는 파일(`--out`)
- `maru browser` 의 `--out`(exec·screenshot·network-request·trace, repl·`maru mcp` 포함)은 **새 파일만**, **현재 폴더·`$TMPDIR`·`/tmp` 아래만**, **숨은 이름(점으로 시작하는 조각·`~/Library`) 금지**다 — 판정은 앱에 닿기 전에 한다. 에이전트가 묻지 않고 부를 수 있는 명령(`Bash(maru browser *)`)이 셸 설정·자동 시작 자리를 쓰거나 사용자 파일을 덮지 못하게 하는 경계다. 단일 출처는 [`browser.*` 코어와 CLI §9.6 「`--out` 규칙」](control-plane-browser.md).
- `network-request --out` 은 **임시 폴더만**이다 — 본문은 서버가 정한 바이트 그대로라 현재 폴더에 두면 `conftest.py`·`Makefile`·`CLAUDE.md` 처럼 도구가 읽는 파일이 될 수 있다(사용자 결정 2026-11-15).
- 남는 것: exec·screenshot·trace 는 현재 폴더 안의 보이는 새 이름을 막지 않는다(exec 결과는 strict JSON, screenshot 은 PNG, trace 는 gzip — 실행 코드가 되기 어렵다). 숨은 폴더 아래(`.claude/worktrees/x`)에서는 현재 폴더에 못 쓴다(받아들인 대가).

### 8.9 전권 — 신원 판정을 지난 pane 은 묻지 않는다 (사용자 결정 2026-11-16)

사용자 결정(원문): 「원인부터 고치고 판단」 → 「그 권한요청 이런거 다 없애주세요 그냥 AI가 모든 접근 가능하게」 · 「모든 권한 다 줘버리는게 좋을것
같아요」. 배경은 사용자가 `maru browser` 를 직접 돌렸다가 권한 오류(`Unauthorized (-32002)`)를 받은 것이다 — 재현(이 Mac 의 격리 앱)에서 원인은
pane 안 **tmux** 의 거절(§8.4 「pane 안 tmux」 가 고친다)과 확인 모달들(거부·무응답이 -32002·-32004)이었다.

- **계약**: 신원 판정(§8.4 1g — pane 의 foreground 작업과 그 자손, pane 안 tmux)을 지난 요청이 제어할 수 있는 web 탭을 가리키면, 디스패치 전에 그
  (pane, 탭) 에 `browser`·`browser_storage`·`browser_network`·`browser_network_body`·`browser_network_block`·`browser_network_mock`·`browser_emulation`
  grant 를 **어느 호스트든** 넣는다(`app_host_abi.grantFullAccess` ← 순수 계획 `control_pane_grant.fullAccessPlan`, 대상 `control_browser.fullAccessTarget`).
  그다음 디스패치는 늘 인가된다. 이미 덮이면 표를 바꾸지 않는다(번호가 그대로 — 네트워크·콘솔의 읽는 쪽이 다시 시작하지 않는다). 설정
  `browser.agent-network-full` 을 끈 채 사용자가 몬 탭의 좁혀진 자리는 **지금 호스트로** 다시 넣는다(예전 모달 허용과 같은 값 — 끈 설정 아래 사이트
  경계의 뜻을 지킨다). `browser.open` 은 pane 이 확인되면 곧 연다(pane 동의 scope `browser_agent_tabs` 를 걷었다 — ABI 262).
- **걷힌 것**: 사용자 탭 제어(Model B)·쿠키·저장소 지우기·네트워크·본문·막기·가짜·흉내의 확인 모달, 업로드의 부를 때마다 모달, pane 동의와 그
  거부 기억·Browser Grants 의 동의·거부 줄, 시험 결정 소스(`MARU_TEST_GRANT_DECISION`·`MARU_TEST_UPLOAD_DECISION`·`-Dweb-upload-test-decision`).
- **남는 것**: 신원 판정 자체(pane 밖·launchd 아래 데몬·다른 터미널은 균일 -32002 — 모달 없이. 설정 `control.external-access` 를 켜고 토큰을 낸 연결만 예외 — §8.11), `--out` 규칙(§8.8 — 파일 시스템 경계), 창의 마지막
  탭은 `close` 하지 않음(상한), 파일 선택은 `browser.handleDialog` 로 닫기만(파일은 검사·사본을 지나는 `browser.upload`), **아무도 몰지 않은** 실행 파일 다운로드의 보류(사용자 탭에서 페이지가 사람·에이전트의
  동작 없이 스스로 — 브라우저 자체의 안전), ◈ 에이전트 탭 표지(권한이 아니라 정보).
- **더 연 것(사용자 결정 2026-11-17, 원문 「실행 파일 다운로드 보류 없애기」·「사용자 탭 trace 열기」)**: ① 사용자 탭 trace — 위 §8.3 trace 문단(옛 -32008
  `trace_user_tab_unsupported` 는 없다). ② **에이전트가 몬** 실행 파일 다운로드는 보류하지 않고 다른 다운로드처럼 `~/Downloads` 에 받는다 — 에이전트 탭(◈ — 어느
  pane 의 것이든)이거나, 그 탭에 에이전트가 움직이는 op(누름·키·이동·스크립트·업로드 넣기·대화상자 답 — 읽기는 아니다)를 보낸 3 초 안이고 그 뒤 새 문서가 오지 않았을
  때(사람의 몸짓과 같은 규칙 — 누른 `target=_blank` 첨부의 팝업은 연 탭의 것을 물려받는다). 규칙은 `session/web_osr_download.zig`(L2 순수)가 소유한다. 받은 실행
  파일은 다운로드 목록 창이 사람에게 보인다(예전의 보류가 창을 내던 그 다운로드 — 정보). 격리 표지(`com.apple.quarantine`)는 Chromium 이 그대로 붙인다 — 열 때
  Gatekeeper 가 본다. 「매번 묻기」(`browser.download-ask`)를 켰으면 에이전트가 몬 것도 사람의 다운로드와 똑같이 저장 창으로 묻고 사람이 고를 때까지 기다린다(사용자 결정
  2026-11-17 「저장 창 띄우기」 — 저장 창은 그 탭을 보이는 키 창에만 뜨므로, 숨은 에이전트 탭이면 1 초 뒤 목록 창이 앞으로 오고 사람이 「저장할 곳 고르기」 를 누른다). 사람이 시작한 다운로드는 바뀌지
  않았다. 위험: pane 안의 모든 프로세스가 사용자 탭의 화면(스크린샷 ≤ 450 장)·그 페이지의 스크립트 표본·요청 주소를 trace 로 가져가고, 실행될 수 있는 파일을 사람 모르게
  `~/Downloads` 에 떨굴 수 있다(목록 창이 뜨지만 막지 않는다). 숨은 사용자 탭의 trace 는 측정 동안 그 탭에 focus 흉내를 건다(페이지가 「보였다」 고 여긴다 — 30 초
  상한, 끝나면 끈다). 에이전트가 사용자 탭을 움직인 3 초 안에는 그 페이지가 스스로 시작한 실행 파일도 보류되지 않는다(사람의 누름 뒤와 같은 크기의 틈).
  Browser Grants 메뉴는 「에이전트가 손댄 탭」 의 목록이고 철회·Revoke All 은 「지금 세운 것(막기·가짜·흉내·기록·trace)을 거둔다」 — 다음 요청은
  다시 전권을 받는다. 에이전트가 연 탭은 철회 뒤에도 에이전트 탭이다(◈ — 사용자 결정 2026-11-17 B: 그 전권이 태어날 때 grant 를 다시 넣는다; pane 이 닫히거나
  앱이 다시 뜨면 사람의 탭).
- **에이전트는 사용자와 같은 힘(사용자 결정 2026-11-17 — `user_tab_full` 목록의 답)**: ① `browser.close` 는 어느 탭이든(사람의 탭·다른 pane 이 연 탭 — 사람의
  ⌘W 처럼 떠나기 확인을 묻는다), grant 를 쓰지 않는다(신원 판정만 — 닫지 못한 close 가 전권을 남기지 않게). ② `browser.handleDialog` 는 어느 대화상자든 — 사람이
  띄운 것·누가 띄웠는지 모르는 것·사람이 입력한 문서의 떠나기 확인의 「떠나기」 도(옛 계획 C6''·C13). ③ 사용자 탭에서 에이전트의 누름도 새 탭·팝업을 연다 — 누른
  pane 의 에이전트 탭(◈·뒤쪽·8 개 상한). ④ 가짜가 사람이 누른 이동의 문서도 바꾼다(위 §8.3). ⑤ 어느 pane 이든 다른 pane 의 막기·가짜·흉내·trace 를 바꾸고
  지운다 — 바꾼 pane 이 주인(위 §8.3 주인 넘기기). 위험: 다른 탭의 저장하지 않은 입력(에이전트가 보지 못한 것)을 닫기·떠나기로 잃을 수 있고, 한 에이전트가
  다른 에이전트의 준비를 말없이 바꿀 수 있다 — 사용자가 받아들였다. 사람이 띄운 대화상자에 답한 것도 에이전트의 움직이는 op 이라 그 뒤 3 초의 실행
  파일 보류 틈(위 ②)이 사람의 대화상자까지 닿는다. 그대로 둔 것: 늦은 페이지 시작 실행 파일의 보류, 사용자 탭 흉내의 사이트 묶기, 사람 입력이
  조건을 풀고 trace 를 버리는 규칙, 상한(에이전트 탭 8·규칙 32·초당 10·trace 하나), `--out`, 신원 판정. 사람이 주소를 넣거나 뒤로·앞으로·새로 고침으로 간 문서의 옛 D2 예외는
  2026-11-18 가짜(「그것까지 넓히기」)·막기(「막기도 넓히기」) 모두 걷었다 — 사람에게 진짜로만 남는 이동 종류는 없다(위 §8.3).
- **더 연 것(사용자 결정 2026-11-17·18, 원문 「탭 고르기·앞으로 보이기」 추가 — 갈래 「바꾸되 키는 막기」·「그 pane 안에서만 바꾸기」)**: `browser.show` 로 에이전트가 탭을 그 pane 의 앞 탭으로 한다(사람의 탭 머리 누름). 사람의 키를 받는 pane 이면 페이지는 보이되 사람이 그 페이지를 누를 때까지 사람의 키·조합·포커스·sheet 를 그 페이지에 주지 않는다 — 사람이 에이전트에게 치던 글(비밀번호·명령)이 화면이 바뀐 사이 그 사이트로 가지 않게. 워크스페이스를 바꾸거나 창을 올리지 않는다. 위험: 에이전트가 사람의 화면(그 pane)을 페이지로 바꿀 수 있고(사람이 탭을 눌러 되돌린다), 되풀이하면 사람과 다툰다 — 막지 않는다(`navigate` 로 사람의 탭을 옮기는 것과 같은 힘). 계약은 [`browser.*` 코어](control-plane-browser.md) `browser.show` 행.
- **더 연 것(사용자 결정 2026-11-17, 「다운로드 — 사람처럼 어디든」)**: `browser.downloads`·`browser.download` 로 에이전트가 앱 전체의 다운로드를 보고(사람의 목록 창과 같은 행 — 다른 창·사람의 탭 것도), 보류(아무도 몰지 않은 늦은 실행 파일의 자동 보류 포함 — 보류 자체는 그대로 자동)·묻는 행을 받고·버리고, 받는 중인 것을 그만두고, 끊긴 것을 다시 받는다. 묻기 모드(`browser.download-ask`)의 저장 창·행에도 답한다(떠 있는 사람의 저장 창은 거둬진다). 저장 자리는 사람의 저장 창처럼 어디든이고 `--out` 규칙(§8.8)을 쓰지 않는다 — 다만 **있는 파일은 절대 덮어쓰지 않는다**(번호). 대상 탭이 없는 op 이라 부른 pane(1g)이 있어야 한다. **위험(받아들인 것)**: pane 안의 모든 프로세스가 사용자가 받은 파일의 이름·출처·경로를 보고, 실행될 수 있는 파일을 사용자가 고르지 않은 자리(예: 아직 없는 `~/Library/LaunchAgents/…`·셸 시작 파일 자리)에 새 파일로 둘 수 있다 — 앱이 쓰므로 샌드박스에 갇힌 에이전트도 그렇다. 격리 표지(`com.apple.quarantine`)는 Chromium 이 그대로 붙인다(열 때 Gatekeeper 가 본다 — 다만 표지를 보지 않는 소비자도 있다). 있는 파일을 바꾸지는 못한다. 계약은 [`browser.*` 코어](control-plane-browser.md) `browser.download` 행.
- **더 연 것(사용자 결정 2026-11-18, 「권한 요청 — 모든 종류, 허용·차단 둘 다」)**: `browser.permissions`·`browser.permission` 으로 에이전트가 탭(사람의 탭도)의 권한 요청을 보고 사람의 sheet 단추처럼 답한다 — 위치·카메라·마이크·화면 공유·알림을 포함한 모든 종류, 허용·차단·닫기. 에이전트의 허용·차단은 사람의 답과 **똑같이** 그 사이트에 기억된다(같은 프로필 — 미디어 요청은 사람의 것도 기억하지 않는다). 떠 있는 사람의 sheet 는 거둬진다. 허용은 사람의 허용 단추와 같은 길이라 macOS 의 장치 권한(TCC)은 그대로 문지기다: Maru 가 아직 받지 않은 장치면 macOS 가 **사용자에게** 묻고, 막았으면 페이지는 「못 물음」 을 받는다(에이전트에게는 `macos_blocked` — 사람에게 안내 sheet 를 띄우지 않는다). 받아들인 위험: Maru 가 이미 카메라·마이크·화면 기록·위치 권한을 가졌으면 에이전트의 허용 하나로 그 사이트가 녹화·녹음·화면 공유를 시작하거나 **Mac 의 진짜 위치**를 받고, 에이전트는 `exec`·`network` 로 그 결과를 읽을 수 있다(사람의 허용과 같은 힘 — macOS 의 카메라 표시등·메뉴 막대 표시는 그대로 켜진다). 알림 허용으로 그 사이트가 사람에게 알림을 띄울 수 있다. 사람은 그 사이트의 기억된 허용·차단을 앱 메뉴 「Site Permissions…」 창에서 보고 지운다(사용자 결정 2026-11-18 「만들기」 — 에이전트의 답도 같은 줄로 보인다; [OSR 백엔드 계획](plans/web-osr-backend.md) 「사이트 권한 창」). 계약은 [`browser.*` 코어](control-plane-browser.md) `browser.permission` 행.
- **더 연 것(사용자 결정 2026-11-20, 원문 「iframe·폴더 둘 다」)**: `browser.upload` 가 ① **iframe 안의 칸**(`frame` — 바깥 → 안의 iframe selector,
  같은 사이트든 다른 사이트(OOPIF)든)과 ② **폴더 칸**(`folder` — `webkitdirectory`)에 넣는다. 사람은 iframe 안의 칸에서도 고르고 폴더도 고른다 — 같은 힘이다.
  그대로 둔 것: 정규 파일만·사본만·사본 전 foreground 다시 보기(이제 사본 뒤 넣으러 가기 전에도 한 번 더)·보통 칸의 10 개와 다른 볼륨 복사의 1 GiB/4 GiB·
  경로 허용 목록 없음(숨긴 경로를 **명시해** 올리는 것은 지금처럼 된다 — 넓히지도 좁히지도 않았다). 폴더 **안** 의 숨긴 것·링크·패키지는 사람의 폴더 고르기
  (`MaruAppHost.swift` `osrFolderFiles`)처럼 뺀다(상한과 넘길 수 없는 이름은 다르다 — `web_upload_stage.enumerateFolder`)(`.env`·`.git`·`.ssh` 가 폴더째 딸려 가지 않는다 — 작성자 선택의 안전한 기본값). 폴더 상한은 파일 `max_folder_files`(1000 개)·
  크기 합 `max_folder_bytes`(4 GiB)·사본 경로 `max_devtools_params_bytes`(64 KiB)(통째로 실패 — 일부만 올리지 않는다). 다른 사이트 iframe 의 칸은 sidecar 가 그 frame 의 DevTools 타깃에 붙인 자식 세션
  (wire 30)으로 넣는다 — 그 세션으로는 업로드가 쓰는 메서드만 가고(`devtools_frames.frameMethodAllowed`), 붙기는 그 frame 이 `Target.getTargets` 목록(브라우저 전체)에
  `iframe` 타깃으로 있고 그 부모 사슬(`parentId`)이 그 탭 자신의 page 타깃(`Target.getTargetInfo`)에 닿을 때만(다른 탭의 iframe 에 붙지 않는다), 에이전트가 `Target.*` 를 부를 길은 여전히 없다. **위험(받아들인 것)**: 한 번의 부름으로 폴더의 파일 1000 개(4 GiB)가 페이지로
  간다 — 샌드박스에 갇힌 에이전트도 앱이 읽는 폴더를 통째로(숨긴 것은 빼고) 올리고, 답의 이름 목록으로 그 폴더의 파일 이름을 안다(전에는 이름을 알아야
  올릴 수 있었다). 다른 사이트 iframe(제3자 위젯)에도 넣을 수 있다 — 그 iframe 의 출처가 답의 `origin` 이다. 같은 볼륨의 복제는 공간을 거의 쓰지 않지만
  원본이 바뀌면 탭이 닫힐 때까지 옛 블록을 붙잡는다(탭 예산은 다른 볼륨 복사만 센다). 넣는 동안 그 폴더 칸의 `webkitdirectory` 가 잠깐 빠진다(창·조상의
  캡처 처리기와 `MutationObserver` 가 본다 — 페이지가 사람의 고르기와 가를 수 있다).
- **표 상한**: 보통 grant 는 쌍 64 개 × 일곱(`control_pane_grant.max_grants`, 앱 전체), 자리가 모자라면 들어가는 만큼(`browser` 부터) 넣고 디스패치에 맡긴다 —
  이미 가진 scope 의 요청은 그대로 되고, 끝내 없으면(표가 꽉 찼다) `grants_full`(-32603 — 「탭을 닫거나 Browser Grants ▸ Revoke All」)로 분명히 끝난다. grant 는 시한 없이 탭·pane 이 닫힐 때까지
  남으므로 에이전트가 탭 64 개에 닿으면 사람이 탭을 닫거나 Revoke All 할 때까지 다른 pane 의 새 탭 접근도 막힌다(남은 틈 — 오래된 쌍 비우기는 하지 않았다).
- **위험(받아들인 것)**: pane 안의 모든 프로세스(에이전트·그 도구·npm 스크립트, pane 안 tmux 의 모든 세션 — 같은 서버의 ssh 세션 포함)가 사용자의
  모든 탭에서 로그인된 사이트로 행동하고, 쿠키·인증 헤더 값·응답 본문을 읽고, 페이지를 가짜로 바꾸고, 사용자의 파일을 올릴 수 있다. 업로드는 앱이
  파일을 읽으므로 샌드박스에 갇혀 제 손으로는 못 읽는 에이전트도 `~/.ssh` 같은 파일을 자기 탭에 올리고 `exec` 로 되읽을 수 있다(경로 허용 목록은 원래 없다 —
  옛 관문은 모달뿐이었다). pane 안 tmux 의 클라이언트가 붙어 있는 동안에는 같은 uid 의 **아무 프로세스나** 그 서버에 `tmux new -d` 로 세션을 만들어
  그 안에서 부르면 통과한다 — 사람이 그 세션에 붙어 있을 필요가 없다(§8.4 「pane 안 tmux」 의 받아들인 한계가 뜻하는 것). 1g 는 최선의
  노력이지 하드 경계가 아니다(§8.4 「한계」).
- **남은 틈(이 결정 밖)**: 원격 — 다른 기계의 Maru pane 에서 ssh 로 이 기계에 붙은 에이전트는 그 클라이언트의 브라우저에 닿는 길이 없다(이 기계에는
  붙을 앱이 없어 「no running maru instance」 — 거꾸로 가는 컨트롤 채널은 새 설계라 따로 정한다, control-plane §4a). 사용자 탭의 네트워크 기록은
  그 pane 이 처음 닿은 뒤의 요청만 보인다(기록은 grant 가 생길 때 켜진다).

### 8.10 pane 출처가 확인된 CLI·MCP 자동화

2026-12-04 사용자 결정은 pane·터미널·Maru 앱 조작을 CLI와 MCP 모두에서 자동 허용하는 것이다.
별도 앱 승인창이나 AI 계정 인증을 추가하지 않는다. 서버가 매 요청 `resolveSelfOrigin`으로 확인한
살아 있는 pane 출처만 근거로 삼는다. 클라이언트가 보낸 pane/window ID·selector·도구 인자는
권한을 만들지 않는다. 출처를 확인하지 못하면 대상의 존재·인자 오류를 알리기 전에 동일한
unauthorized로 거절한다. same-uid 접속 검사와 기존 실행 중 작업·미저장 파일 닫기 보호는 유지한다.

AppKit 소유 작업은 main queue에서 실행 직전 출처를 다시 확인한다. 연결 스레드는 세션 포인터를
보관하지 않고 서버 소유 요청 ID만 전달하며, 취소·연결 종료·대상 삭제 뒤에는 대상을 새로 해석한다.
요청 도착은 main queue를 깨운다. 화면의 깜빡임·렌더 타이머가 다음 요청 처리의 전제여서는 안 된다.
이 정책은 Maru 자체 조작에 적용하며 다른 OS 앱을 제어하는 API를 추가하지 않는다.

### 8.11 창 밖 프로그램의 외부 제어 토큰 (사용자 결정 2026-12-13)

사용자 요청: launchd 서비스처럼 **Maru 창 밖에서 실행된 프로그램**도 탭을 열고 입력을 보낼 수 있게 한다. 설계·조각은
[외부 제어 토큰 계획](plans/external-control-token.md)이 소유한다.

- **설정**: `control.external-access`(기본 꺼짐, 앱 전체 — [설정](configuration.md)). 켜면 앱이 실행마다 32바이트 무작위 값을
  `~/Library/Application Support/maru/control-token` 에 소문자 hex 64자와 개행으로 쓴다. 같은 디렉터리의 임시 파일(0600, `O_EXCL|O_NOFOLLOW`)에 쓰고
  `rename` 한다 — 그 자리에 링크가 있어도 따라가지 않는다. 켜진 동안은 값이 바뀌지 않고, 끄거나 정상 종료하면 지운다. 꺼진 채 시작하면 지난 실행의
  파일을 지운다(비정상 종료의 잔재).
- **wire**: 연결이 `auth.self` 뒤에 요청 `auth.external {token, client?}` 을 보낸다(중계 `maru control --stdio` 가 첫 `auth.self` 를 직접 보내므로
  토큰은 그 뒤에 온다 — 외부 프로그램이 파일을 읽어 싣는다, 중계는 파일을 읽지 않는다). 연결 스레드가 상수 시간으로 견주어 맞으면 `{external:true}`,
  꺼졌거나 없거나 틀리면 **균일 -32002**(설정 상태를 가르지 않는다), 꼴이 틀리면 토큰을 보기 전에 -32602. `client` 는 기록용 신고 이름(64바이트,
  제어 문자 불가)이고 권한을 만들지 않는다.
- **인가**: 받아들인 연결은 그 토큰의 **세대**를 든다. `resolveSelfOrigin` 이 요청마다·흐름(출력·캡처·이벤트)의 조각마다 세대를 지금 값과 견주어
  같을 때만 「부른 pane」 자리에 예약 번호(`control_external_token.caller_id` = 2^53−1)를 넣는다 — 설정을 끄거나 앱이 토큰을 바꾸면 열린 연결도 곧
  권한을 잃는다. pane 출처가 있으면 pane 이 이긴다. 그 뒤는 §8.9·§8.10 과 같다(대상을 명시하는 자동화 op·metadata 전체·`lsp.trust.*`·대상 탭이 있는
  `browser.*` 의 전권 grant). 다른 점 셋:
  - 대상 탭이 없는 `browser.open`·`browser.downloads`·`browser.download` 는 요청의 `pane`(살아 있는 터미널 surface)이 대상이다. 없거나 탭·없는 id 면
    -32602. pane 안 호출자가 `pane` 을 대면 모르는 키로 -32602(두 기준이 섞이지 않게).
  - `hub.*` 는 요청에 `window` 를 명시해야 한다(없으면 -32602 `ExternalCallerMustNameWindow`). 그 뒤 hub 는 외부 호출자를 에이전트가 아닌 사람의
    조작으로 다룬다 — 컨트롤러·감독자 전용 op 은 그대로 막힌다. `agent.*`(에이전트끼리의 메시지)는 -32002(`ExternalCallerIsNotAPaneAgent`).
  - `browser.emulate` 의 `cpu`·`network` 는 그 조건을 건 프로세스(pane 출처의 foreground 작업)가 살아 있는 동안만 이어지는데, 외부 호출자는 pane
    출처가 없어 주인이 없으므로 -32602 `no_agent_process` 로 거절된다(그 둘을 싣지 않은 기기 흉내는 받는다).
- **기록**: `~/Library/Logs/maru/control-external.log`(0600, 1 MiB 를 넘으면 `.1` 로 하나 돌린다)에 `auth.external` 의 결과와 외부 권한 연결의 요청마다
  한 줄 — 시각, 연결, peer pid·이름, 부모 pid·이름(중계를 거치면 peer 는 `maru` 이고 실제 프로그램은 부모다), 신고 이름, method, 대상 id(`id`·`window`·
  `pane`·`workspace`·`targets`), 결과(성공·오류 코드·흐름). 거절한 `auth.external` 도 꼴이 맞으면 신고 이름을 싣는다(누가 두드렸나). 흐름(출력·캡처·이벤트
  구독)의 줄은 그 흐름이 끝난 때 적힌다 — 연결 스레드가 흐름 동안 다음 요청을 읽지 않는다. **params 본문은 적지 않는다** — 보낸 입력과 스크립트가 남지 않게.
- **한계(받아들인 위험)**: 0600 은 **다른 계정만** 막는다. 같은 계정의 **어떤 프로그램이든** 토큰 파일을 읽어 Maru pane 과 같은 힘(§8.9 전권 포함 —
  로그인된 사이트로 행동, 쿠키·응답 본문 읽기, 터미널에 입력)을 얻는다. 설정을 켜는 것은 「이 계정의 모든 프로그램에 창 안과 같은 힘을 준다」는
  뜻이다. 막는 것은 다른 계정(소켓 권한·peer-cred), 앱을 다시 켜기 전의 옛 토큰, 설정을 끈 뒤의 토큰뿐이다. 토큰은 원격 인증이 아니다 —
  원격은 §8.7(SSH 인증이 곧 신원, 토큰을 만들지 않는다)이 그대로다.

### 8.12 로컬 Slack 연결

`slack.bind`와 `slack.revoke`는 OS가 확인한 pane 출처로 호출한다. 연결은 로컬 Claude 프로세스와 세션 신원을 함께 고정한다. 로컬 Slack 봇에는 `slack.submit`과 `slack.status`에만 쓰는 연결 토큰을 발급한다. 토큰을 제시해도 일반 pane 조작 권한은 생기지 않는다. 제출 대상은 연결된 pane으로 고정되고, 외부 입력에서 받은 Notion 페이지 ID로만 분석 요청을 구성한다. 외부 제어 토큰(§8.11)으로는 연결을 만들거나 해제할 수 없다. 연결 상태와 토큰 해시는 앱 메모리에 둔다. [연결 및 사용 방법](plans/slack-pane-integration.md)
